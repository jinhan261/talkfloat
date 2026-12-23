import XCTest
import AVFoundation
import AudioRing
@testable import SayloriCore

final class AudioCaptureStartTests: XCTestCase {
    func testCancellationBeforeHALReturnsRejectsLateSuccess() async {
        let start = AudioCaptureStart()
        XCTAssertTrue(start.resolve(.failure(CancellationError())))
        XCTAssertFalse(start.resolve(.success(())))
        do { try await start.wait(); XCTFail("Cancelled capture must not become live") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    func testSuccessBeforeAwaitingIsDelivered() async throws {
        let start = AudioCaptureStart()
        XCTAssertTrue(start.resolve(.success(())))
        try await start.wait()
        XCTAssertFalse(start.resolve(.failure(CancellationError())))
    }

    func testConcurrentTimeoutAndHALReturnResolveExactlyOnce() async {
        for _ in 0..<100 {
            let start = AudioCaptureStart()
            let waiting = Task { try await start.wait() }
            async let success = Task.detached { start.resolve(.success(())) }.value
            async let cancel = Task.detached { start.resolve(.failure(CancellationError())) }.value
            let winners = await (success, cancel)
            XCTAssertNotEqual(winners.0, winners.1)
            _ = try? await waiting.value
        }
    }

    func testStopBeforeStartDoesNotOpenHAL() async {
        let capture = CoreAudioTap()
        capture.stop()
        do { try await capture.start(source: .system); XCTFail("Stopped capture must not open HAL") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    func testStoppedMicrophoneCannotRequestAccess() async {
        let mic = MicrophoneAudio()
        await mic.stop()
        do {
            try await mic.start(requestAccess: {
                XCTFail("An ended route must not ask for microphone permission")
                return false
            })
            XCTFail("A stopped stream cannot restart")
        } catch { XCTAssertTrue(error is CancellationError) }
    }

    func testLatePermissionAfterStopCannotRestartMicrophone() async throws {
        let mic = MicrophoneAudio()
        do {
            try await mic.start(requestAccess: {
                await mic.stop()
                return true
            })
            XCTFail("The old permission request cannot open an ended microphone")
        } catch { XCTAssertTrue(error is CancellationError) }
        var ended = mic.frames.makeAsyncIterator()
        let next = try await ended.next()
        XCTAssertNil(next)
    }
}

/// Inject directly into the same C ring used by the IOProc, without opening a
/// tap, changing the Mac's output route or requesting recording permission.
final class TapResamplerTests: XCTestCase {
    private func format(_ rate: Double) -> AudioStreamBasicDescription {
        let source = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        return withExtendedLifetime(source) { source.streamDescription.pointee }
    }

    private func write(_ ring: OpaquePointer, frames: Int, value: Float) {
        var samples = [Float](repeating: value, count: frames)
        samples.withUnsafeMutableBytes { bytes in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: 1, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
            say_ring_write_frames(ring, &list, frames)
        }
    }

    func testCompatibleChangesKeepOldTailAndNewAudioInOrder() throws {
        let ring = try XCTUnwrap(say_ring_create(TapResampler.ringCapacity, 1, 0))
        defer { say_ring_destroy(ring) }
        let original = try TapResampler(format: format(48_000))
        var pending = Data()
        write(ring, frames: 960, value: 0.25)
        try original.drain(ring, into: &pending)
        XCTAssertFalse(pending.isEmpty)
        let prefix = pending
        write(ring, frames: 960, value: 0.25)
        let second = try original.follow(format(24_000), ring: ring, into: &pending)
        XCTAssertTrue(pending.starts(with: prefix))
        XCTAssertEqual(pending.count / 2, 640, accuracy: 8)
        write(ring, frames: 960, value: -0.25)
        let third = try second.follow(format(16_000), ring: ring, into: &pending)
        write(ring, frames: 640, value: 0.5)
        try third.drain(ring, into: &pending, finishing: true)
        // Three 40 ms segments at 16 kHz. Check the middle of each segment,
        // far enough from the converter's interpolation boundary.
        XCTAssertEqual(pending.count / 2, 1920, accuracy: 16)
        guard pending.count > 3202 else { return XCTFail("Missing audio after rate change") }
        pending.withUnsafeBytes { bytes in
            XCTAssertGreaterThan(bytes.loadUnaligned(fromByteOffset: 640, as: Int16.self), 7000)
            XCTAssertLessThan(bytes.loadUnaligned(fromByteOffset: 1920, as: Int16.self), -7000)
            XCTAssertGreaterThan(bytes.loadUnaligned(fromByteOffset: 3200, as: Int16.self), 14000)
        }
    }

    func testUnchangedAndUnsupportedFormatsLeaveQueuedFramesUntouched() throws {
        let ring = try XCTUnwrap(say_ring_create(TapResampler.ringCapacity, 1, 0))
        defer { say_ring_destroy(ring) }
        let original = try TapResampler(format: format(16_000))
        var pending = Data()
        write(ring, frames: 1280, value: 0.25)
        let same = try original.follow(format(16_000), ring: ring, into: &pending)
        XCTAssertTrue(same === original)
        var invalid = format(16_000)
        invalid.mChannelsPerFrame = 2
        XCTAssertThrowsError(try original.follow(invalid, ring: ring, into: &pending))
        invalid = format(16_000)
        invalid.mSampleRate = .nan
        XCTAssertThrowsError(try original.follow(invalid, ring: ring, into: &pending))
        XCTAssertTrue(pending.isEmpty)
        try original.drain(ring, into: &pending, finishing: true)
        XCTAssertEqual(pending.count, 2560)
    }

    func testBacklogOfSeveralReadsIsKeptAtTheNewDeviceRate() throws {
        let ring = try XCTUnwrap(say_ring_create(TapResampler.ringCapacity, 1, 0))
        defer { say_ring_destroy(ring) }
        var pending = Data()
        let original = try TapResampler(format: format(48_000))
        let updated = try original.follow(format(16_000), ring: ring, into: &pending)
        // Two seconds, where one read holds 320 ms.
        for _ in 0..<25 { write(ring, frames: 1280, value: 0.25) }
        try updated.drain(ring, into: &pending, finishing: true)
        XCTAssertEqual(pending.count, 25 * 2560)
        XCTAssertEqual(updated.takeMissing(), 0)
    }

    func testFullRingKeepsWhatItHasAndReportsTheRestOnce() throws {
        let ring = try XCTUnwrap(say_ring_create(24_000, 1, 0))
        defer { say_ring_destroy(ring) }
        var pending = Data()
        let resampler = try TapResampler(format: format(48_000))
        // One second at 48 kHz into a ring which holds half of it.
        for _ in 0..<50 { write(ring, frames: 960, value: 0.25) }
        try resampler.drain(ring, into: &pending)
        XCTAssertEqual(resampler.takeMissing(), 8_000)
        XCTAssertEqual(pending.count / 2, 8_000, accuracy: 200)
        XCTAssertEqual(resampler.takeMissing(), 0)
        // Capture goes on afterwards.
        let before = pending.count
        write(ring, frames: 960, value: 0.25)
        try resampler.drain(ring, into: &pending)
        XCTAssertGreaterThan(pending.count, before)
    }
}
