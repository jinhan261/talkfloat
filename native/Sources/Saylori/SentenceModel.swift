import Foundation
import os

/// A slower, better translator for finished sentences. It may refuse at any
/// time: the system's translation is already on screen and in the record.
protocol SentenceTranslationService: Sendable {
    func open(_ id: String) async
    func close(_ id: String) async
    func answer(_ prompt: String, limit: Int) async throws -> String
}

/// Tencent Hy-MT3 in a llama.cpp server on this Mac, shared by both channels.
/// It listens on a socket file in the user's private temporary folder, so no
/// other computer, web page or network port can reach it.
actor SentenceModel: SentenceTranslationService {
    static let shared = SentenceModel()
    static let root = URL.applicationSupportDirectory.appending(path: "TalkFloat/Translator")
    static let weights = "Hy-MT3-1.8B-Q4_K_M.gguf"
    static var missingResources: [String] { missingResources(in: root) }
    static func missingResources(in directory: URL) -> [String] {
        let manager = FileManager.default
        var result: [String] = []
        if !manager.isExecutableFile(atPath: directory.appending(path: "runtime/llama-server").path) { result.append("llama.cpp 运行程序") }
        if !manager.isReadableFile(atPath: directory.appending(path: weights).path) { result.append("模型文件 " + weights) }
        return result
    }

    struct Unavailable: Error {}
    private struct Server {
        let process: Process
        let lifeline: FileHandle
        let socket: String
    }
    private let directory: URL
    private var server: Server?
    private var starting: Task<Void, Never>?
    private var ready = false
    private var users: Set<String> = []
    private var warm = false
    private var retire: Task<Void, Never>?
    private var waiting = 0
    private var failures = 0
    private var restarts = 0
    private static let warmLimit: Duration = .seconds(180)
    // A sentence that waits longer than this has been read already.
    private static let patience: Duration = .milliseconds(2500)

    init(directory: URL = SentenceModel.root) { self.directory = directory }

    func open(_ id: String) {
        retire?.cancel()
        retire = nil
        if users.isEmpty { restarts = 0 }
        users.insert(id)
        if server == nil { launch() }
    }

    func close(_ id: String) {
        users.remove(id)
        if users.isEmpty { release() }
    }

    /// Like the recognizer, stay loaded for a few minutes while a meeting is paused.
    func keepWarm(_ enabled: Bool) {
        warm = enabled
        if users.isEmpty { release() }
    }

    func answer(_ prompt: String, limit: Int) async throws -> String {
        // Behind by two sentences, a third would come too late to be useful.
        guard ready, waiting < 3, let server else { throw Unavailable() }
        waiting += 1
        defer { waiting -= 1 }
        do {
            let text = try await Self.complete(prompt, limit: limit, socket: server.socket, timeout: Self.patience)
            failures = 0
            return text
        } catch {
            guard !Task.isCancelled, self.server?.process === server.process else { throw error }
            failures += 1
            // Slow three times in a row, or gone altogether.
            if failures >= 3 || error is LocalSocket.Unreachable {
                shutdown()
                if restarts < 2, !users.isEmpty { restarts += 1; launch() }
            }
            throw error
        }
    }

    private func launch() {
        guard Self.missingResources(in: directory).isEmpty else { return }
        let socket = FileManager.default.temporaryDirectory
            .appending(path: "talkfloat-\(UUID().uuidString.prefix(8)).sock").path
        let task = Process(), lifeline = Pipe()
        task.executableURL = URL(filePath: "/bin/sh")
        // The server itself does not notice when its parent dies. The shell
        // waits on a pipe which macOS closes with this app, even after a crash,
        // and then ends the server. A loaded model must never stay behind.
        task.arguments = ["-c", """
            "$0" "$@" </dev/null >/dev/null 2>&1 & child=$!
            cat >/dev/null
            kill $child 2>/dev/null
            for i in 1 2 3 4 5 6 7 8; do kill -0 $child 2>/dev/null || exit 0; sleep 0.25; done
            kill -9 $child
            """, directory.appending(path: "runtime/llama-server").path,
            "--model", directory.appending(path: Self.weights).path, "--host", socket, "--offline",
            "--gpu-layers", "99", "--ctx-size", "1024", "--batch-size", "512", "--ubatch-size", "256", "--parallel", "1",
            // By default old prompts pile up in memory, and logs would hold what was said.
            "--cache-ram", "0", "--no-slots", "--no-webui", "--log-disable"]
        task.environment = ["HOME": FileManager.default.homeDirectoryForCurrentUser.path, "PATH": "/usr/bin:/bin",
                            "LANG": "en_US.UTF-8", "TMPDIR": FileManager.default.temporaryDirectory.path]
        task.standardInput = lifeline
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return }
        server = Server(process: task, lifeline: lifeline.fileHandleForWriting, socket: socket)
        starting = Task { [weak self] in
            for _ in 0..<240 {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard (try? await LocalSocket.request("GET", "/health", socket: socket, timeout: .seconds(1))) != nil else { continue }
                // The first request also prepares the graphics processor.
                _ = try? await Self.complete("将以下文本翻译为中文，注意只需要输出翻译后的结果，不要额外解释：\n\nHello.",
                                             limit: 16, socket: socket, timeout: .seconds(20))
                await self?.started(task)
                return
            }
            await self?.gaveUp(task)
        }
    }

    private func started(_ task: Process) {
        guard server?.process === task else { return }
        ready = true
        Task { @MainActor in TestDiagnostics.record("sentence-model-ready") }
    }

    private func gaveUp(_ task: Process) {
        if server?.process === task { shutdown() }
    }

    private func release() {
        retire?.cancel()
        retire = nil
        guard warm, server != nil else { shutdown(); return }
        retire = Task { [weak self] in
            do { try await Task.sleep(for: Self.warmLimit) } catch { return }
            await self?.expire()
        }
    }

    private func expire() {
        guard users.isEmpty else { return }
        warm = false
        shutdown()
    }

    private func shutdown() {
        starting?.cancel()
        starting = nil
        ready = false
        failures = 0
        guard let old = server else { return }
        server = nil
        try? old.lifeline.close()
        try? FileManager.default.removeItem(atPath: old.socket)
    }

    private struct Request: Encodable {
        struct Message: Encodable { let role: String; let content: String }
        let messages: [Message]
        let max_tokens: Int
        // The same sentence always gives the same translation.
        var temperature = 0.0
        var repeat_penalty = 1.05
    }
    private struct Response: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable { let content: String }
            let finish_reason: String
            let message: Message
        }
        let choices: [Choice]
    }
    private static func complete(_ prompt: String, limit: Int, socket: String, timeout: Duration) async throws -> String {
        let body = try JSONEncoder().encode(Request(messages: [.init(role: "user", content: prompt)], max_tokens: limit))
        let reply = try await LocalSocket.request("POST", "/v1/chat/completions", body: body, socket: socket, timeout: timeout)
        // A translation cut off at the limit is not a translation.
        guard let choice = try JSONDecoder().decode(Response.self, from: reply).choices.first,
              choice.finish_reason == "stop" else { throw Unavailable() }
        return choice.message.content.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// One HTTP exchange over a socket file. URLSession only speaks to ports, and
/// NWConnection can report a closed connection before the reply it carried.
enum LocalSocket {
    struct Failure: Error {}
    /// Nothing is listening on the socket file.
    struct Unreachable: Error {}
    private static let queue = DispatchQueue(label: "app.saylori.sentence", qos: .userInitiated, attributes: .concurrent)

    static func request(_ method: String, _ path: String, body: Data = Data(), socket: String, timeout: Duration) async throws -> Data {
        var message = Data("""
            \(method) \(path) HTTP/1.1\r
            Host: localhost\r
            Content-Type: application/json\r
            Content-Length: \(body.count)\r
            Connection: close\r
            \r

            """.utf8)
        message.append(body)
        let exchange = Exchange(message: message, path: socket, deadline: ContinuousClock.now + timeout)
        let reply = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { continuation.resume(with: Result { try exchange.run() }) }
            }
        } onCancel: { exchange.cancel() }
        return try content(of: reply)
    }

    static func content(of reply: Data) throws -> Data {
        guard let end = reply.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: reply[..<end.lowerBound], encoding: .utf8),
              head.hasPrefix("HTTP/1.1 200 ") else { throw Failure() }
        return Data(reply[end.upperBound...])
    }

    private final class Exchange: Sendable {
        private struct State { var descriptor: Int32 = -1; var cancelled = false }
        private let state = OSAllocatedUnfairLock(initialState: State())
        private let message: Data
        private let path: String
        private let deadline: ContinuousClock.Instant

        init(message: Data, path: String, deadline: ContinuousClock.Instant) {
            self.message = message
            self.path = path
            self.deadline = deadline
        }

        /// Wakes `run`, and tells the server to stop working on the answer.
        func cancel() {
            state.withLock {
                $0.cancelled = true
                if $0.descriptor >= 0 { shutdown($0.descriptor, SHUT_RDWR) }
            }
        }

        func run() throws -> Data {
            let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard descriptor >= 0 else { throw Failure() }
            defer {
                state.withLock { $0.descriptor = -1 }
                close(descriptor)
            }
            // A server which has just gone must not end this app with a signal.
            var on: Int32 = 1
            setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            try connect(descriptor)
            _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
            try state.withLock {
                guard !$0.cancelled else { throw CancellationError() }
                $0.descriptor = descriptor
            }
            var sent = 0
            while sent < message.count {
                try wait(descriptor, for: POLLOUT)
                let count = message.withUnsafeBytes { write(descriptor, $0.baseAddress! + sent, $0.count - sent) }
                if count > 0 { sent += count } else if count == 0 || !Self.retry { throw Failure() }
            }
            var reply = Data(), buffer = [UInt8](repeating: 0, count: 1 << 14)
            while reply.count < 1 << 20 {
                try wait(descriptor, for: POLLIN)
                let count = read(descriptor, &buffer, buffer.count)
                if count > 0 { reply.append(contentsOf: buffer[..<count]) }
                else if count == 0 { break }
                else if !Self.retry { throw Failure() }
            }
            if state.withLock({ $0.cancelled }) { throw CancellationError() }
            return reply
        }

        private static var retry: Bool { errno == EAGAIN || errno == EINTR }

        private func connect(_ descriptor: Int32) throws {
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let name = Array(path.utf8)
            guard name.count < MemoryLayout.size(ofValue: address.sun_path) else { throw Failure() }
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: name) }
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard result == 0 else { throw Unreachable() }
        }

        private func wait(_ descriptor: Int32, for events: Int32) throws {
            while true {
                let left = ContinuousClock.now.duration(to: deadline) / .milliseconds(1)
                guard left > 0 else { throw Failure() }
                var item = pollfd(fd: descriptor, events: Int16(events), revents: 0)
                let result = poll(&item, 1, Int32(left.rounded(.up)))
                if result > 0 { return }
                if result < 0, errno != EINTR { throw Failure() }
            }
        }
    }
}
