import Foundation
import CoreAudio
import AVFoundation
import AppKit
import AudioRing
import os

public struct AudioSource: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public init(id: String, name: String) { self.id = id; self.name = name }
    public static let chrome = AudioSource(id: "com.google.Chrome", name: "Chrome")
    public static let system = AudioSource(id: "system", name: "所有系统声音")
}

/// The hardware callback only writes a C ring. HAL, conversion and delivery run
/// on a serial worker, never on AppKit or the hardware callback thread.
public final class CoreAudioTap: @unchecked Sendable {
    public let frames: AsyncThrowingStream<AudioPacket, Error>
    public var onLevel: (@Sendable (Float) -> Void)?
    private static let log = Logger(subsystem: "app.saylori.mac", category: "system-audio")
    private static let startupLock = NSLock()
    private static var halStarting = false
    private let queue = DispatchQueue(label: "app.saylori.audio-tap", qos: .userInitiated)
    private let lock = NSLock()
    private let startup = AudioCaptureStart()
    private let continuation: AsyncThrowingStream<AudioPacket, Error>.Continuation
    private var started = false
    private var stopped = false
    private var timeout: DispatchWorkItem?
    // Owned by queue. The C ring has its own atomic producer/consumer positions.
    private var tap: AudioObjectID = 0
    private var aggregate: AudioObjectID = 0
    private var io: AudioDeviceIOProcID?
    private var ring: OpaquePointer?
    private var timer: DispatchSourceTimer?
    private var resampler: TapResampler?
    private var pending = Data()
    // Bytes captured before `pending`, including any which were lost.
    private var position = 0
    private var lastLevel = 0.0
    private var formatListener: AudioObjectPropertyListenerBlock?
    private var processListener: AudioObjectPropertyListenerBlock?
    private var selectedProcesses: Set<AudioObjectID> = []
    private var source = AudioSource.system
    private var description: CATapDescription?

    public init() {
        let pair = AsyncThrowingStream<AudioPacket, Error>.makeStream(bufferingPolicy: .bufferingNewest(AudioPacket.buffered))
        frames = pair.stream; continuation = pair.continuation
    }
    private var isStopped: Bool { lock.withLock { stopped } }
    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        .init(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }
    private static func check(_ status: OSStatus, _ context: String) throws {
        guard status == noErr else {
            throw SayError.message("\(context)失败（\(status)）。请检查声音输出设备，并在首次设置中检测系统声音；首次使用或刚升级时，也请检查“仅系统录音”权限。无需开启录屏。")
        }
    }
    public static func processIDs() -> [AudioObjectID] {
        var a = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        let status = ids.withUnsafeMutableBytes { AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, $0.baseAddress!) }
        guard status == noErr else { return [] }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }
    public static func bundleID(_ process: AudioObjectID) -> String {
        var a = address(kAudioProcessPropertyBundleID)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(process, &a, 0, nil, &size, &value) == noErr else { return "" }
        return value?.takeRetainedValue() as String? ?? ""
    }
    private static func processPID(_ process: AudioObjectID) -> pid_t {
        var a = address(kAudioProcessPropertyPID)
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        _ = AudioObjectGetPropertyData(process, &a, 0, nil, &size, &pid)
        return pid
    }
    // Safari and other WebKit apps play through a system process which shares
    // one bundle ID across every host app. Only the responsible process tells
    // them apart. The symbol is private, so a missing one means "unknown".
    private static let responsiblePID: (@convention(c) (pid_t) -> pid_t)? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(symbol, to: (@convention(c) (pid_t) -> pid_t).self)
    }()
    static func isSharedPlayer(_ bundle: String) -> Bool { bundle.hasPrefix("com.apple.WebKit.") }
    /// The app a user would recognize as the origin of this process's sound.
    public static func ownerID(_ process: AudioObjectID) -> String {
        let bundle = bundleID(process)
        guard isSharedPlayer(bundle), let responsiblePID else { return bundle }
        let pid = processPID(process), host = responsiblePID(pid)
        guard pid > 0, host > 0, host != pid,
              let owner = NSRunningApplication(processIdentifier: host)?.bundleIdentifier else { return bundle }
        return owner
    }
    /// A shared player's bundle ID would widen the tap to every WebKit app, so
    /// those processes are selected one by one and never by name.
    private func applyIdentity(_ desc: CATapDescription, processes: [AudioObjectID]) {
        let names = processes.map(Self.bundleID)
        desc.bundleIDs = Array(Set([source.id] + names.filter { !Self.isSharedPlayer($0) }))
        desc.isProcessRestoreEnabled = !names.contains(where: Self.isSharedPlayer)
    }
    /// True when the source has an open output stream, even if it is silent.
    public static func isPlaying(_ source: AudioSource) -> Bool {
        let active = activeOutputBundles()
        return source.id == AudioSource.system.id ? !active.isEmpty : active.contains(where: source.matches)
    }
    /// HAL output state is a hint, never permission to switch to a broader tap.
    public static func activeOutputBundles() -> Set<String> {
        Set(processIDs().compactMap { process in
            guard processPID(process) != getpid() else { return nil }
            var property = address(kAudioProcessPropertyIsRunningOutput)
            var running: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(process, &property, 0, nil, &size, &running) == noErr,
                  running != 0 else { return nil }
            let bundle = ownerID(process)
            return bundle.isEmpty ? nil : bundle
        })
    }

    public func start(source: AudioSource) async throws {
        guard lock.withLock({ if started || stopped { return false }; started = true; return true }) else { throw CancellationError() }
        let deadline = DispatchWorkItem { [weak self] in
            self?.finish(error: SayError.message("系统采音启动超时。请处理仍未关闭的系统授权提示，检查输出设备后重试；无需开启录屏。"))
        }
        lock.withLock { timeout = deadline }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 15, execute: deadline)
        queue.async { [self] in
            guard !isStopped else { return }
            // HAL permission calls cannot be force-cancelled. Prevent retries
            // from accumulating devices and blocked startup threads.
            guard Self.startupLock.withLock({ if Self.halStarting { return false }; Self.halStarting = true; return true }) else {
                finish(error: SayError.message("系统仍在完成上一次采音授权，请处理系统提示后重新打开 TalkFloat。")); return
            }
            defer { Self.startupLock.withLock { Self.halStarting = false } }
            do {
                try setup(source)
                guard !isStopped else { teardown(); return }
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(2))
                timer.setEventHandler { [weak self] in self?.drain() }
                self.timer = timer; timer.resume()
                lock.withLock { timeout?.cancel(); timeout = nil }
                startup.resolve(.success(()))
                Self.log.info("Core Audio tap started; screen capture is not used")
            } catch { finish(error: error) }
        }
        try await withTaskCancellationHandler { try await startup.wait() } onCancel: { self.stop() }
    }

    private func setup(_ source: AudioSource) throws {
        self.source = source
        let ids = Self.processIDs()
        let own = ids.filter { Self.processPID($0) == getpid() }
        let selected = ids.filter { source.matches(Self.ownerID($0)) }
        let desc = source.id == "system" ? CATapDescription(monoGlobalTapButExcludeProcesses: own) : CATapDescription(monoMixdownOfProcesses: selected)
        desc.name = "TalkFloat System Audio"; desc.uuid = UUID(); desc.isPrivate = true; desc.muteBehavior = .unmuted
        if source.id == "system" {
            desc.bundleIDs = [Bundle.main.bundleIdentifier ?? "app.saylori.mac"]
            desc.isProcessRestoreEnabled = true
        } else { applyIdentity(desc, processes: selected) }
        description = desc; selectedProcesses = Set(selected)
        Self.log.info("Creating private process tap")
        try Self.check(AudioHardwareCreateProcessTap(desc, &tap), "创建音源")
        guard !isStopped else { throw CancellationError() }
        var a = Self.address(kAudioTapPropertyFormat)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try Self.check(AudioObjectGetPropertyData(tap, &a, 0, nil, &size, &asbd), "读取音频格式")
        resampler = try TapResampler(format: asbd)
        // Keep this address stable for the callback's entire lifetime.
        guard let ring = say_ring_create(TapResampler.ringCapacity, 1, 0) else {
            throw SayError.message("无法准备系统音频缓冲区。")
        }
        self.ring = ring
        // A tap-only aggregate never opens physical microphone channels and
        // does not pin system capture to one speaker/headphone device.
        let config: [String: Any] = [
            kAudioAggregateDeviceNameKey: "TalkFloat Private Capture",
            kAudioAggregateDeviceUIDKey: "app.saylori.capture.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: desc.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]]
        ]
        Self.log.info("Creating tap-only aggregate device")
        try Self.check(AudioHardwareCreateAggregateDevice(config as CFDictionary, &aggregate), "创建采音设备")
        guard !isStopped else { throw CancellationError() }
        try Self.check(AudioDeviceCreateIOProcID(aggregate, say_audio_callback, UnsafeMutableRawPointer(ring), &io), "创建采音回调")
        Self.log.info("Starting aggregate device")
        try Self.check(AudioDeviceStart(aggregate, io), "启动系统采音")
        say_ring_discard(ring)
        guard !isStopped else { throw CancellationError() }
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.validateTapFormat()
        }
        formatListener = listener
        try Self.check(AudioObjectAddPropertyListenerBlock(tap, &a, queue, listener), "监听音频格式")
        if source.id != "system" {
            let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.refreshProcesses() }
            processListener = listener
            var processes = Self.address(kAudioHardwarePropertyProcessObjectList)
            try Self.check(AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &processes, queue, listener), "监听应用声音")
        }
    }

    private func validateTapFormat() {
        guard !isStopped, tap != 0 else { return }
        var a = Self.address(kAudioTapPropertyFormat)
        var current = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(tap, &a, 0, nil, &size, &current)
        guard status == noErr, let ring, let resampler else {
            finish(error: SayError.message("无法读取系统声音的采样格式。已保留文字，请重新开始翻译。"))
            return
        }
        do {
            // The tap, process filter and IOProc stay in place. Only the
            // serial consumer changes, keeping its already converted PCM.
            let updated = try resampler.follow(current, ring: ring, into: &pending)
            guard updated !== resampler else { return }
            self.resampler = updated
            deliverPending()
            position += resampler.takeMissing() * 2
            Self.log.info("Updated system audio resampling after route change")
        } catch { finish(error: error) }
    }

    private func refreshProcesses() {
        guard !isStopped, tap != 0, let description else { return }
        let ids = Set(Self.processIDs().filter { source.matches(Self.ownerID($0)) })
        guard ids != selectedProcesses else { return }
        description.processes = Array(ids)
        applyIdentity(description, processes: Array(ids))
        var value = Unmanaged.passUnretained(description).toOpaque()
        var a = Self.address(kAudioTapPropertyDescription)
        let status = withExtendedLifetime(description) {
            AudioObjectSetPropertyData(tap, &a, 0, nil, UInt32(MemoryLayout<UnsafeMutableRawPointer>.size), &value)
        }
        if status != noErr { finish(error: SayError.message("\(source.name) 音频进程已改变，更新收听失败（\(status)）。请重新开始翻译。")) }
        else { selectedProcesses = ids }
    }

    private func drain(flushing: Bool = false) {
        guard flushing || !isStopped, let ring, let resampler else { return }
        do { try resampler.drain(ring, into: &pending, finishing: flushing) }
        catch { finish(error: error); return }
        let input = resampler.input
        let now = ProcessInfo.processInfo.systemUptime
        if input.frameLength > 0, now - lastLevel >= 0.2 {
            lastLevel = now
            let samples = input.floatChannelData![0]
            var peak: Float = 0
            for i in 0..<Int(input.frameLength) { let v = samples[i]; if v.isFinite { peak = max(peak, abs(v)) } }
            onLevel?(min(1, peak))
        }
        deliverPending()
        position += resampler.takeMissing() * 2
    }

    private func deliverPending() {
        let now = ProcessInfo.processInfo.systemUptime
        while pending.count >= 2_560 {
            let queuedAt = now - Double(pending.count) / 32_000
            let packet = AudioPacket(data: Data(pending.prefix(2_560)), queuedAt: queuedAt, position: position)
            pending.removeFirst(2_560)
            position += 2_560
            // A full stream gives up its oldest packet. AudioRelay sees the jump
            // in position and decides whether the meeting can go on.
            continuation.yield(packet)
        }
    }

    public func stop() { finish(error: nil) }
    private func finish(error: Error?) {
        guard lock.withLock({ if stopped { return false }; stopped = true; timeout?.cancel(); timeout = nil; return true }) else { return }
        startup.resolve(.failure(error ?? CancellationError()))
        if let error { continuation.finish(throwing: error) }
        queue.async { [self] in
            timer?.cancel(); timer = nil
            if error == nil {
                drain(flushing: true)
                if !pending.isEmpty { continuation.yield(AudioPacket(data: pending, queuedAt: ProcessInfo.processInfo.systemUptime - Double(pending.count) / 32_000, position: position)) }
            }
            pending.removeAll(); continuation.finish(); teardown()
        }
        // A pending HAL permission dialog must not keep an ended session alive.
        let continuation = continuation
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { continuation.finish() }
    }
    private func teardown() {
        timer?.cancel(); timer = nil
        if let processListener {
            var a = Self.address(kAudioHardwarePropertyProcessObjectList)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, queue, processListener)
        }
        processListener = nil
        if tap != 0, let formatListener {
            var a = Self.address(kAudioTapPropertyFormat)
            AudioObjectRemovePropertyListenerBlock(tap, &a, queue, formatListener)
        }
        formatListener = nil
        if aggregate != 0, let io { AudioDeviceStop(aggregate, io); AudioDeviceDestroyIOProcID(aggregate, io) }
        io = nil
        if aggregate != 0 { AudioHardwareDestroyAggregateDevice(aggregate); aggregate = 0 }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap); tap = 0 }
        if let ring { say_ring_destroy(ring); self.ring = nil }
        resampler = nil; description = nil
        Self.log.info("Core Audio tap released")
    }
}

/// One converter per rate, owned exclusively by the tap's serial worker.
/// Receives mono Float32 from the C ring and appends 16 kHz mono Int16.
final class TapResampler {
    private static let rates = 8_000.0...192_000.0
    // One read. A longer backlog takes several.
    private static let chunk = 0.32
    // One second at the highest rate, four at the usual 48 kHz.
    static let ringCapacity = Int(rates.upperBound)
    let input: AVAudioPCMBuffer
    private var missing = 0.0
    private let output: AVAudioPCMBuffer
    private let converter: AVAudioConverter
    private var hasInput = false

    private static func validate(_ format: AudioStreamBasicDescription) throws {
        guard format.mFormatID == kAudioFormatLinearPCM,
              format.mBitsPerChannel == 32, format.mBytesPerFrame == 4,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
              format.mChannelsPerFrame == 1, format.mSampleRate.isFinite, rates.contains(format.mSampleRate) else {
            throw SayError.message("系统音频格式不可用，请检查声音输出设备后重新开始。")
        }
    }

    init(format: AudioStreamBasicDescription) throws {
        try Self.validate(format)
        let rate = format.mSampleRate
        let capacity = AVAudioFrameCount(rate * Self.chunk) + 1
        guard let source = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: source, to: target),
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: capacity),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 8_192) else {
            throw SayError.message("无法准备系统音频重采样。")
        }
        self.converter = converter
        self.input = input
        self.output = output
    }

    func follow(_ format: AudioStreamBasicDescription, ring: OpaquePointer, into pending: inout Data) throws -> TapResampler {
        try Self.validate(format)
        guard format.mSampleRate != input.format.sampleRate else { return self }
        // Drain up to the notification boundary and flush the old converter's
        // internal tail. A partial 16 kHz packet continues at the new rate.
        try drain(ring, into: &pending, finishing: true)
        return try TapResampler(format: format)
    }

    /// 16 kHz samples lost right after the audio which was drained last.
    func takeMissing() -> Int {
        let whole = Int(missing)
        missing -= Double(whole)
        return whole
    }

    func drain(_ ring: OpaquePointer, into pending: inout Data, finishing: Bool = false) throws {
        while true {
            let count = say_ring_read(ring, input.floatChannelData![0], Int(input.frameCapacity))
            let empty = count < Int(input.frameCapacity)
            try convert(count, into: &pending, finishing: finishing && empty)
            if empty { break }
        }
        missing += Double(say_ring_take_lost(ring)) * 16_000 / input.format.sampleRate
    }

    private func convert(_ count: Int, into pending: inout Data, finishing: Bool) throws {
        input.frameLength = AVAudioFrameCount(count)
        guard count > 0 || (finishing && hasInput) else { return }
        hasInput = !finishing
        var supplied = count == 0
        repeat {
            output.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { [input] _, state in
                if supplied {
                    state.pointee = finishing ? .endOfStream : .noDataNow
                    return nil
                }
                supplied = true
                state.pointee = .haveData
                return input
            }
            if let error { throw error }
            guard status != .error else { throw SayError.message("系统音频重采样失败。") }
            guard output.frameLength > 0 else { return }
            let bytes = UnsafeRawPointer(output.int16ChannelData![0]).assumingMemoryBound(to: UInt8.self)
            pending.append(bytes, count: Int(output.frameLength) * 2)
            if !finishing || status != .haveData { return }
        } while true
    }
}
