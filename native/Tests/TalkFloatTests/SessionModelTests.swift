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
    init(holdAbort: Bool = false) { self.holdAbort = holdAbort }
    func start(_ credentials: Credentials) async throws {}
    func send(_ audio: Data) async throws { packets += 1; delivered.signal() }
    func finish() async -> Bool {
        finishes += 1
        channel.continuation.finish()
        return true
    }
    func abort() async {
        aborts += 1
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
        for _ in 0..<250 {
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
        guard #available(macOS 26.4, *) else { throw XCTSkip("Local translation requires 26.4") }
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
        guard #available(macOS 26.4, *) else { throw XCTSkip("Local translation requires 26.4") }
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
        guard #available(macOS 26.4, *) else { throw XCTSkip("Local translation requires 26.4") }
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
