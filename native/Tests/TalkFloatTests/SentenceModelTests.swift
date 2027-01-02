import XCTest
import SayloriCore
@testable import TalkFloat

@MainActor private final class SystemTranslation: EnglishTranslationService {
    let replies: [String: String]
    init(_ replies: [String: String]) { self.replies = replies }
    func chinese(_ input: String) async throws -> String {
        guard let reply = replies[input] else { throw CocoaError(.fileReadUnknown) }
        return reply
    }
    func cancel() {}
}

private actor Sentences: SentenceTranslationService {
    var reply: Result<String, Error>
    private(set) var prompts: [String] = []
    private(set) var users: Set<String> = []
    private let gate = AsyncStream<Void>.makeStream()
    private let held: Bool
    init(_ reply: Result<String, Error>, held: Bool = false) { self.reply = reply; self.held = held }
    func open(_ id: String) { users.insert(id) }
    func close(_ id: String) { users.remove(id) }
    nonisolated func resume() { gate.continuation.finish() }
    func answer(_ prompt: String, limit: Int) async throws -> String {
        prompts.append(prompt)
        if held { for await _ in gate.stream {} }
        return try reply.get()
    }
}

@MainActor final class SentenceModelTests: XCTestCase {
    private let source = "This is a pilot, as I said."
    private let system = "正如我所说，这是一个飞行员。"

    private func captions(_ sentences: Sentences, during: (FastPreview) async throws -> Void = { _ in }) async throws -> [CaptionSegment] {
        let pipeline = FastPreview(sessionID: "s", origin: .system, mode: .cohereNano,
                                   session: SystemTranslation([source: system, "We ship on Friday then.": "那我们周五发布。"]), sentences: sentences)
        var received: [CaptionSegment] = []
        pipeline.onCaption = { if $0.hasReadableTranslation { received.append($0) } }
        await pipeline.receiveNano(source, start: 0, end: 2000, final: true)
        for _ in 0..<200 where received.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        try await during(pipeline)
        for _ in 0..<40 { try await Task.sleep(for: .milliseconds(5)) }
        await pipeline.stop()
        return received
    }

    func testTheSystemTranslationShowsFirstAndIsReplacedInPlace() async throws {
        let received = try await captions(Sentences(.success("正如我所说，这是一个试点项目。")))
        XCTAssertEqual(received.map(\.translation), [system, "正如我所说，这是一个试点项目。"])
        XCTAssertEqual(Set(received.map(\.id)).count, 1)
        // Already complete the first time, so nothing is lost if the second never comes.
        XCTAssertTrue(received.allSatisfy { $0.translationFinal && $0.sourceFinal })
        var state = CaptionState()
        received.forEach { state.upsertLocal($0) }
        XCTAssertEqual(state.segments.map(\.translation), ["正如我所说，这是一个试点项目。"])
    }

    func testFailureOrDoubtKeepsTheSystemTranslation() async throws {
        for reply: Result<String, Error> in [.failure(SentenceModel.Unavailable()), .success("正如我所说，这不是试点项目。"), .success(system)] {
            let received = try await captions(Sentences(reply))
            XCTAssertEqual(received.map(\.translation), [system])
        }
    }

    func testASlowAnswerDoesNotHoldUpTheNextSentence() async throws {
        let sentences = Sentences(.success("正如我所说，这是一个试点项目。"), held: true)
        let received = try await captions(sentences) { pipeline in
            await pipeline.receiveNano("We ship on Friday then.", start: 2000, end: 4000, final: true)
            try await Task.sleep(for: .milliseconds(100))
            sentences.resume()
        }
        XCTAssertEqual(received.prefix(2).map(\.translation), [system, "那我们周五发布。"])
        XCTAssertEqual(received.last(where: { $0.source == source })?.translation, "正如我所说，这是一个试点项目。")
    }

    func testStoppingDropsAnAnswerOnItsWayAndReleasesTheModel() async throws {
        let sentences = Sentences(.success("正如我所说，这是一个试点项目。"), held: true)
        await sentences.open("s")
        let received = try await captions(sentences) { pipeline in
            await pipeline.stop()
            sentences.resume()
        }
        XCTAssertEqual(received.map(\.translation), [system])
        let users = await sentences.users
        XCTAssertTrue(users.isEmpty)
    }

    func testMissingFilesAreNamedAndNeverAnswer() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        XCTAssertEqual(SentenceModel.missingResources(in: folder), ["llama.cpp 运行程序", "模型文件 Hy-MT3-1.8B-Q4_K_M.gguf"])
        let model = SentenceModel(directory: folder)
        await model.open("s")
        do { _ = try await model.answer("x", limit: 1); XCTFail("answered without a model") } catch {}
        await model.close("s")
    }

    func testOnlyACompleteSuccessfulReplyIsRead() throws {
        XCTAssertEqual(try LocalSocket.content(of: Data("HTTP/1.1 200 OK\r\nA: b\r\n\r\n{}".utf8)), Data("{}".utf8))
        for reply in ["HTTP/1.1 503 Service Unavailable\r\n\r\n{}", "HTTP/1.1 200 OK\r\nA: b", ""] {
            XCTAssertThrowsError(try LocalSocket.content(of: Data(reply.utf8)))
        }
    }

    /// A stand-in program answers over a real socket file, then the app goes away.
    func testTheServerIsReachedOverItsSocketAndEndsWithItsUser() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "tf-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder.appending(path: "runtime"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appending(path: SentenceModel.weights))
        let program = folder.appending(path: "runtime/llama-server")
        try Data("""
            #!/usr/bin/python3
            import json, os, socket, sys
            open(os.path.join(os.path.dirname(sys.argv[0]), "pid"), "w").write(str(os.getpid()))
            s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[sys.argv.index("--host") + 1]); s.listen(8)
            while True:
                c, _ = s.accept(); data = b""
                while b"\\r\\n\\r\\n" not in data: data += c.recv(65536)
                head, body = data.split(b"\\r\\n\\r\\n", 1)
                size = int([l for l in head.split(b"\\r\\n") if l.lower().startswith(b"content-length")][0].split(b":")[1])
                while len(body) < size: body += c.recv(65536)
                cut = b"long" in body
                out = json.dumps(dict(choices=[dict(finish_reason="length" if cut else "stop", message=dict(content=" 你好。 "))])).encode()
                c.sendall(b"HTTP/1.1 200 OK\\r\\nContent-Length: %d\\r\\n\\r\\n" % len(out) + out); c.close()
            """.utf8).write(to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        let model = SentenceModel(directory: folder)
        await model.open("s")
        var answer: String?
        for _ in 0..<200 where answer == nil {
            answer = try? await model.answer("Hello.", limit: 8)
            if answer == nil { try await Task.sleep(for: .milliseconds(50)) }
        }
        XCTAssertEqual(answer, "你好。")
        // The server closes each connection as soon as it has answered. The
        // reply is still in the socket then and must not be lost.
        for _ in 0..<40 {
            let again = try await model.answer("Hello.", limit: 8)
            XCTAssertEqual(again, "你好。")
        }
        do { _ = try await model.answer("long", limit: 8); XCTFail("accepted a cut off answer") } catch {}
        func running() throws -> pid_t {
            try XCTUnwrap(pid_t(String(contentsOf: folder.appending(path: "runtime/pid"), encoding: .utf8)))
        }
        let first = try running()
        XCTAssertEqual(kill(first, 0), 0)
        // It crashes during the meeting: one sentence is lost, the next ones are not.
        kill(first, SIGKILL)
        answer = nil
        for _ in 0..<200 where answer == nil {
            answer = try? await model.answer("Hello.", limit: 8)
            if answer == nil { try await Task.sleep(for: .milliseconds(50)) }
        }
        XCTAssertEqual(answer, "你好。")
        let pid = try running()
        XCTAssertNotEqual(pid, first)
        await model.close("s")
        for _ in 0..<100 where kill(pid, 0) == 0 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(kill(pid, 0), -1)
    }

    func testTheChoiceIsFixedDuringAMeeting() {
        let model = SessionModel(reviewOnly: true)
        XCTAssertFalse(model.refinesSentences)
        model.setRefinesSentences(true)
        model.phase = .live
        model.setRefinesSentences(false)
        XCTAssertTrue(model.refinesSentences)
    }
}
