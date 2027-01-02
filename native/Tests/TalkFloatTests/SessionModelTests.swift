import XCTest
import SayloriCore
@testable import TalkFloat

private final class Output: MeetingOutputCapture, @unchecked Sendable {
    let channel = AsyncThrowingStream<AudioPacket, Error>.makeStream()
    var frames: AsyncThrowingStream<AudioPacket, Error> { channel.stream }
    var onLevel: (@Sendable (Float) -> Void)?
    func start(source: AudioSource) async throws {}
    func stop() { channel.continuation.finish() }
}

private final class DeniedInput: MeetingInputCapture, @unchecked Sendable {
    let frames = AsyncThrowingStream<AudioPacket, Error> { $0.finish() }
    var onLevel: ((Float) -> Void)?
    var onDiagnostics: (([String: Double]) -> Void)?
    var onDevice: ((String) -> Void)?
    var onProcessingMode: ((Int) -> Void)?
    func start() async throws { throw CocoaError(.fileReadNoPermission) }
    func stop() async {}
}

private final class WorkingInput: MeetingInputCapture, @unchecked Sendable {
    let channel = AsyncThrowingStream<AudioPacket, Error>.makeStream()
    var frames: AsyncThrowingStream<AudioPacket, Error> { channel.stream }
    var onLevel: ((Float) -> Void)?
    var onDiagnostics: (([String: Double]) -> Void)?
    var onDevice: ((String) -> Void)?
    var onProcessingMode: ((Int) -> Void)?
    func start() async throws {}
    func stop() async { channel.continuation.finish() }
}

private actor StubEngine: TranslationEngine {
    nonisolated let sessionID = UUID().uuidString
    nonisolated let channel = AsyncThrowingStream<TranslationUpdate, Error>.makeStream()
    nonisolated var updates: AsyncThrowingStream<TranslationUpdate, Error> { channel.stream }
    nonisolated let gate = AsyncStream<Void>.makeStream()
    let holdAbort: Bool
    nonisolated let delivered = DispatchSemaphore(value: 0)
    private(set) var aborts = 0
    private(set) var finishes = 0
    private(set) var packets = 0
    private(set) var starts = 0
    nonisolated let startGate = AsyncStream<Void>.makeStream()
    let holdStart: Bool
    let failStart: Bool
    init(holdAbort: Bool = false, holdStart: Bool = false, failStart: Bool = false) {
        self.holdAbort = holdAbort
        self.holdStart = holdStart
        self.failStart = failStart
    }
    func start() async throws {
        starts += 1
        if failStart { throw CocoaError(.fileReadUnknown) }
        if holdStart { for await _ in startGate.stream { break } }
        try Task.checkCancellation()
    }
    func send(_ audio: Data) async throws { packets += 1; delivered.signal() }
    func finish() async -> Bool {
        finishes += 1
        channel.continuation.finish()
        return true
    }
    func abort() async {
        aborts += 1
        startGate.continuation.finish()
        if holdAbort { for await _ in gate.stream { break } }
        channel.continuation.finish()
    }
}

@MainActor final class SessionModelTests: XCTestCase {
    private func session(_ output: Output, _ service: StubEngine, mic: StubEngine? = nil) -> SessionModel {
        let model = SessionModel(reviewOnly: true, systemInput: { output }, micInput: { DeniedInput() },
                                 engineFactory: { $0 == .system ? service : mic ?? service })
        model.appleModelsReady = true
        model.setPrivacy(true)
        model.microphoneEnabled = mic != nil
        model.start()
        return model
    }
    private func waitUntil(_ ready: () async -> Bool) async throws {
        for _ in 0..<500 {
            if await ready() { return }
            try await Task.sleep(for: .milliseconds(8))
        }
        throw CocoaError(.executableRuntimeMismatch)
    }
    // Intentionally block AppKit. All packets must get through while this
    // function is still on the main thread, including ones after 400 ms.
    private func stallUI(_ output: Output, _ engine: StubEngine) {
        let data = Data(count: 2560)
        for _ in 0..<8 {
            output.channel.continuation.yield(AudioPacket(data: data, queuedAt: ProcessInfo.processInfo.systemUptime))
            guard engine.delivered.wait(timeout: .now() + 1) == .success else {
                XCTFail("Audio sender waited for the UI")
                return
            }
            Thread.sleep(forTimeInterval: 0.08)
        }
    }
    func testAudioKeepsMovingDuringUIStall() async throws {
        let output = Output(), engine = StubEngine()
        let model = session(output, engine)
        try await waitUntil { model.phase == .live }
        stallUI(output, engine)
        let packets = await engine.packets
        XCTAssertEqual(packets, 8)
        await model.stop()
        XCTAssertTrue(model.resourcesReleased)
    }
    func testFailureRacingStopJoinsAbort() async throws {
        let engine = StubEngine(holdAbort: true)
        let model = session(Output(), engine)
        try await waitUntil { model.phase == .live }
        engine.channel.continuation.finish(throwing: CocoaError(.fileReadUnknown))
        try await waitUntil { await engine.aborts == 1 }
        let end = Task { await model.stop() }
        await Task.yield()
        engine.gate.continuation.finish()
        await end.value
        let counts = await (engine.aborts, engine.finishes)
        XCTAssertEqual(counts.0, 1)
        XCTAssertEqual(counts.1, 0)
        XCTAssertTrue(model.resourcesReleased && !model.hasMeeting)
    }
    func testMicrophoneFailureAllowsRetryAndPauseRacingEnd() async throws {
        let mic = StubEngine(), engine = StubEngine()
        let model = session(Output(), engine, mic: mic)
        try await waitUntil { !model.microphoneBusy && !model.microphoneNotice.isEmpty }
        XCTAssertEqual(model.phase, .live)
        model.setMicrophone(true)
        try await waitUntil { await mic.aborts == 2 && !model.microphoneBusy }
        let pause = Task { await model.stop(paused: true) }
        await Task.yield()
        await model.stop()
        await pause.value
        let finishes = await engine.finishes
        XCTAssertEqual(finishes, 1)
        XCTAssertTrue(model.resourcesReleased && !model.hasMeeting)
    }
    /// A new capture and engine for every connection, in the order given.
    private func sequence(_ engines: [StubEngine], recoveryDelays: [TimeInterval] = RecoveryBudget.delays) -> SessionModel {
        var queue = engines
        let model = SessionModel(reviewOnly: true, systemInput: { Output() }, micInput: { DeniedInput() },
                                 engineFactory: { _ in queue.count > 1 ? queue.removeFirst() : queue[0] },
                                 recoveryDelays: recoveryDelays)
        model.appleModelsReady = true
        model.setPrivacy(true)
        model.microphoneEnabled = false
        model.start()
        return model
    }
    func testExhaustedRecoveryPausesTheMeetingAndCanContinue() async throws {
        let first = StubEngine(), last = StubEngine()
        let model = sequence([first] + (0..<3).map { _ in StubEngine(failStart: true) } + [last], recoveryDelays: [0.01, 0.01, 0.01])
        try await waitUntil { model.phase == .live }
        say(model, "Before the failure.")
        first.channel.continuation.finish(throwing: CocoaError(.fileReadUnknown))
        try await waitUntil { model.phase == .paused }
        XCTAssertTrue(model.hasMeeting && model.visible && model.resourcesReleased)
        XCTAssertFalse(model.pauseNote.isEmpty)
        XCTAssertFalse(model.notice.isEmpty)
        model.start()
        try await waitUntil { model.phase == .live }
        XCTAssertTrue(model.pauseNote.isEmpty)
        XCTAssertEqual(model.captions.segments.map(\.source), ["Before the failure."])
        await model.stop()
        XCTAssertTrue(model.resourcesReleased && !model.hasMeeting)
    }
    func testOldAudioIsLeftOutWithoutRestartingTheMeeting() async throws {
        let output = Output(), engine = StubEngine()
        let model = session(output, engine)
        try await waitUntil { model.phase == .live }
        let now = ProcessInfo.processInfo.systemUptime
        func send(_ index: Int, age: Double) {
            output.channel.continuation.yield(AudioPacket(data: Data(count: 2560), queuedAt: now - age, position: index * 2560))
        }
        send(0, age: 0)
        // 1.5 seconds late is translated late. Three seconds late is left out.
        send(1, age: 1.5)
        for i in 2..<12 { send(i, age: 3) }
        send(12, age: 0)
        // Two packets, the silence and the packet after it.
        try await waitUntil { await engine.packets == 4 }
        try await waitUntil { model.notice.contains("约 1 秒会议声音未识别") }
        XCTAssertEqual(model.phase, .live)
        let starts = await engine.starts
        XCTAssertEqual(starts, 1)
        await model.stop()
    }

    // MARK: Microphone recovery

    /// Saves a real record in a temporary folder, so its text can be checked.
    private func microphoneSession(_ mics: [StubEngine], store: TranscriptStore, delays: [TimeInterval]) -> SessionModel {
        var queue = mics
        let system = StubEngine()
        let model = SessionModel(reviewOnly: true, archiveStore: store, systemInput: { Output() }, micInput: { WorkingInput() },
                                 engineFactory: { $0 == .system ? system : queue.count > 1 ? queue.removeFirst() : queue[0] },
                                 recoveryDelays: delays)
        model.appleModelsReady = true
        model.microphoneEnabled = true
        model.start()
        return model
    }
    private func temporaryStore() throws -> (URL, TranscriptStore) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("TalkFloat-microphone-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (root, TranscriptStore(directory: root, recoveryDirectory: root.appendingPathComponent("Recovery")))
    }
    func testMicrophoneReconnectsAndTheRecordShowsTheEndOfTheGap() async throws {
        let (root, store) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = StubEngine(), second = StubEngine()
        let model = microphoneSession([first, second], store: store, delays: [0.15])
        try await waitUntil { model.phase == .live && model.microphoneReady }
        XCTAssertNil(model.microphoneTrouble)
        say(model, "Meeting sound goes on.")
        first.channel.continuation.finish(throwing: CocoaError(.fileReadUnknown))
        try await waitUntil { model.microphoneTrouble == .recovering && !model.microphoneBusy }
        XCTAssertEqual(model.phase, .live)
        try await waitUntil { model.microphoneReady }
        let starts = await second.starts
        XCTAssertEqual(starts, 1)
        XCTAssertNil(model.microphoneTrouble)
        XCTAssertTrue(model.microphoneNotice.isEmpty)
        await model.stop()
        let text = try String(contentsOf: XCTUnwrap(model.archiveURL), encoding: .utf8)
        XCTAssertTrue(text.contains("## 连接中断"))
        XCTAssertFalse(text.contains("未恢复"))
        XCTAssertTrue(model.resourcesReleased)
    }
    func testMicrophoneStopsRetryingThenReopensOnRequest() async throws {
        let (root, store) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = StubEngine(), last = StubEngine()
        let model = microphoneSession([first, StubEngine(failStart: true), StubEngine(failStart: true), last], store: store, delays: [0.01, 0.01])
        try await waitUntil { model.phase == .live && model.microphoneReady }
        first.channel.continuation.finish(throwing: CocoaError(.fileReadUnknown))
        try await waitUntil { model.microphoneTrouble == .lost }
        XCTAssertEqual(model.phase, .live)
        var starts = await last.starts
        XCTAssertEqual(starts, 0)
        model.setMicrophone(true)
        try await waitUntil { model.microphoneReady }
        starts = await last.starts
        XCTAssertEqual(starts, 1)
        XCTAssertNil(model.microphoneTrouble)
        await model.stop()
        XCTAssertTrue(model.resourcesReleased)
    }
    func testTurningTheMicrophoneOffOrPausingCancelsAPendingRetry() async throws {
        let (root, store) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: root) }
        for pausing in [false, true] {
            let first = StubEngine(), second = StubEngine()
            let model = microphoneSession([first, second], store: store, delays: [0.2])
            try await waitUntil { model.phase == .live && model.microphoneReady }
            first.channel.continuation.finish(throwing: CocoaError(.fileReadUnknown))
            try await waitUntil { model.microphoneTrouble == .recovering && !model.microphoneBusy }
            if pausing { await model.stop(paused: true) } else { model.setMicrophone(false) }
            XCTAssertNil(model.microphoneTrouble)
            try await Task.sleep(for: .milliseconds(350))
            let starts = await second.starts
            XCTAssertEqual(starts, 0)
            await model.stop()
            XCTAssertTrue(model.resourcesReleased)
        }
    }
    private func say(_ model: SessionModel, _ text: String) {
        var item = CaptionSegment(sessionID: "fixture-\(text)", startMS: 0)
        item.source = text
        item.sourceFinal = true
        model.consume(.local(item), sessionID: item.sessionID, origin: .system)
    }
    func testLocalEngineFailureRestartsWithinTheSameMeeting() async throws {
        let first = StubEngine(), second = StubEngine()
        let model = sequence([first, second])
        try await waitUntil { model.phase == .live }
        say(model, "Before the failure.")
        first.channel.continuation.finish(throwing: CocoaError(.fileReadUnknown))
        try await waitUntil { model.recovering }
        XCTAssertTrue(model.hasMeeting && model.visible)
        try await waitUntil { model.phase == .live }
        XCTAssertEqual(model.captions.segments.map(\.source), ["Before the failure."])
        await model.stop()
        XCTAssertTrue(model.resourcesReleased && !model.hasMeeting)
    }
    func testFirstStartFailureStillEndsInsteadOfRetrying() async throws {
        let model = sequence([StubEngine(failStart: true)])
        try await waitUntil { model.phase == .failed }
        XCTAssertTrue(model.resourcesReleased && !model.hasMeeting)
    }
    func testCancellingOrFailingAResumeReturnsToThePausedMeeting() async throws {
        let held = StubEngine(holdStart: true)
        let model = sequence([StubEngine(), held, StubEngine(failStart: true), StubEngine()])
        try await waitUntil { model.phase == .live }
        say(model, "Keep this.")
        await model.stop(paused: true)
        model.start()
        XCTAssertEqual(model.phase, .connecting)
        try await waitUntil { await held.starts == 1 }
        model.cancelStart()
        try await waitUntil { model.phase == .paused }
        XCTAssertTrue(model.hasMeeting && model.resourcesReleased)
        model.start()
        try await waitUntil { model.phase == .paused && !model.notice.isEmpty }
        XCTAssertTrue(model.hasMeeting)
        XCTAssertEqual(model.captions.segments.map(\.source), ["Keep this."])
        model.start()
        try await waitUntil { model.phase == .live }
        await model.stop()
        XCTAssertFalse(model.hasMeeting)
    }
    func testNanoReadinessExplainsMissingFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("TalkFloat-resources-\(UUID())")
        let nano = root.appendingPathComponent("nano")
        try FileManager.default.createDirectory(at: nano, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("{}".utf8).write(to: nano.appendingPathComponent("config.json"))
        XCTAssertEqual(CohereWorker.missingResources(in: root, hasScript: true), ["Python 运行环境", "Nano 权重", "分词器"])
    }
    func testCohereHelpOpensAdvancedSettings() async {
        XCTAssertEqual(RecoveryAdvice.forMessage("Cohere 资源不可用").action, .connection)
    }
}
