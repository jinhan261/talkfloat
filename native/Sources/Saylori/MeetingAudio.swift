import Foundation
import SayloriCore

protocol MeetingOutputCapture: AnyObject, Sendable {
    var frames: AsyncThrowingStream<AudioPacket, Error> { get }
    var onLevel: (@Sendable (Float) -> Void)? { get set }
    func start(source: AudioSource) async throws
    func stop()
}
extension CoreAudioTap: MeetingOutputCapture {}

protocol MeetingInputCapture: AnyObject, Sendable {
    var frames: AsyncThrowingStream<AudioPacket, Error> { get }
    var onLevel: ((Float) -> Void)? { get set }
    var onDevice: ((String) -> Void)? { get set }
    var onDiagnostics: (([String: Double]) -> Void)? { get set }
    var onProcessingMode: ((Int) -> Void)? { get set }
    func start() async throws
    func stop() async
}
extension MicrophoneAudio: MeetingInputCapture {}

/// The sender never awaits the UI. If AppKit stalls, only older meter
/// readings can be discarded. Audio and captions have independent streams.
struct AudioMonitor<Event: Sendable>: Sendable {
    private let continuation: AsyncStream<Event>.Continuation

    @MainActor init(_ receive: @escaping @MainActor (Event) -> Void) {
        let pair = AsyncStream<Event>.makeStream(bufferingPolicy: .bufferingNewest(32))
        continuation = pair.continuation
        Task { @MainActor in
            for await value in pair.stream { receive(value) }
        }
    }

    func publish(_ event: Event) { continuation.yield(event) }
    func finish() { continuation.finish() }
}
