import AppKit
import AVFoundation
import SayloriCore

/// Offline integration harness. Only synthetic text and the bundled sample are
/// used. It has no code path to the microphone or system tap.
@MainActor enum MeetingSmokeCheck {
    static func run() async throws {
        let base = FileManager.default.temporaryDirectory
        let root = base.appendingPathComponent("TalkFloat-Experience-\(UUID())", isDirectory: true)
        let recovery = root.appendingPathComponent("Recovery")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            if root.deletingLastPathComponent().standardizedFileURL == base.standardizedFileURL &&
               root.lastPathComponent.hasPrefix("TalkFloat-Experience-") {
                try? FileManager.default.removeItem(at: root)
            }
        }
        let store = TranscriptStore(directory: root, recoveryDirectory: recovery)
        let model = SessionModel(reviewOnly: true, archiveStore: store)
        model.compact = false
        model.setPrivacy(true)
        model.beginMeeting()
        model.phase = .live
        model.visible = true
        model.setPrivacy(false)
        try require(model.offRecord, "privacy changed during capture")
        var item = CaptionSegment(sessionID: "fixture", startMS: 0)
        item.source = "Could we meet on Friday?"
        item.translation = "周五开会可以吗？"
        item.translationFinal = true
        item.sourceFinal = true
        model.consume(.local(item), sessionID: item.sessionID, origin: .system)
        model.reviewHistory()
        let pinned = model.reviewing?.first?.id
        item.id = UUID()
        item.origin = .microphone
        item.source = "Yes."
        item.translation = "可以。"
        item.sessionID = "mic"
        item.receivedAt.addTimeInterval(3)
        model.consume(.local(item), sessionID: item.sessionID, origin: .microphone)
        try require(pinned != nil && pinned == model.reviewing?.first?.id && model.displayCurrent?.id == item.id, "readback lost position")
        model.backToLive()
        model.setShield(true)
        model.command(.visibility)
        model.resetCaption()
        try require(!model.visible && model.phase == .live, "shield leak")
        model.setShield(false)
        model.command(.visibility)
        try require(model.visible, "caption did not return")
        try await Task.sleep(for: .milliseconds(1100))
        await model.stop(paused: true)
        try require(model.phase == .paused && model.captions.segments.count == 2, "pause lost text")
        await model.stop()
        try require(model.captions.segments.isEmpty && model.displayCurrent == nil && !model.hasMeeting, "private captions retained")
        let privateFiles = try FileManager.default.contentsOfDirectory(atPath: root.path)
        try require(privateFiles.isEmpty && model.archiveURL == nil, "private text or checkpoint on disk")
        model.setPrivacy(false)
        model.setupInProgress = true
        model.beginMeeting()
        model.phase = .live
        model.consume(.local(item), sessionID: item.sessionID, origin: .microphone)
        await model.stop()
        model.setupInProgress = false
        let sampleFiles = try FileManager.default.contentsOfDirectory(atPath: root.path)
        try require(sampleFiles.isEmpty && model.captions.segments.isEmpty, "setup persisted sample content")
        model.beginMeeting()
        model.phase = .live
        model.consume(.local(item), sessionID: item.sessionID, origin: .microphone)
        await model.stop()
        let docs = try MeetingLibrary.documents(in: root, query: "可以")
        try require(docs.count == 1 && docs[0].markdown.contains("麦克风声音"), "normal archive missing")
        print("PASS private pause/end, shield, readback, setup isolation and searchable archive")
        let shortcuts = model.shortcuts
        shortcuts.install { _ in }
        defer { shortcuts.stop() }
        if let pause = shortcuts.keys[.pause] {
            shortcuts.assign(pause, to: .toggle, persist: false)
            try require(!shortcuts.message.isEmpty && shortcuts.keys[.toggle] != pause, "duplicate key accepted")
        }
        print("Global shortcuts registered: \(shortcuts.keys.count)/3")
        if CommandLine.arguments.contains("--offline-audio") {
            if await FastPreview.available() { try await replay(.local) }
            else { print("SKIP Apple speech resources missing") }
            if CohereWorker.installed, await FastPreview.translationInstalled() {
                try await replay(.cohereNano)
                try await checkBilingualSpeech()
                let pipeline = FastPreview(sessionID: "mixed-fixture", origin: .system, mode: .cohereNano)
                let sentence = "预算已经确认，please send the report by Friday，下午开会。"
                let zh = try await pipeline.translatedText(sentence, final: true)
                await pipeline.stop()
                try require(zh.hasPrefix("预算已经确认，") && zh.hasSuffix("，下午开会。") && !zh.contains("send") && !zh.contains("TFQ"), "mixed text")
                print("Mixed text: " + zh)
            }
            else { print("SKIP mixed speech resources missing") }
        }
    }

    private static func checkBilingualSpeech() async throws {
        for origin in [AudioOrigin.system, .microphone] {
            let channel = "bilingual-\(origin.rawValue)"
            let pipeline = FastPreview(sessionID: channel, origin: origin, mode: .cohereNano)
            var state = CaptionState()
            var received = 0
            pipeline.onCaption = { item in
                state.upsertLocal(item)
                received += 1
            }
            pipeline.onWithdrawDraft = { id in state.withdrawDraft(id, sessionID: channel) }
            await pipeline.receiveNano("لا, boa tarde.", start: 0, end: 900, final: false)
            await pipeline.receiveNano("Boa tarde a todos.", start: 0, end: 1800, final: true)
            try require(received == 0, "unsupported caption reached UI")
            await pipeline.receiveNano("Yes", start: 2000, end: 2900, final: false)
            try require(state.current?.source == "Yes", "valid draft lost")
            await pipeline.receiveNano("Obrigado pela ajuda.", start: 2000, end: 3800, final: true)
            try require(state.segments.isEmpty, "unconfirmed draft remained")
            await pipeline.receiveNano("明天 review 一下 API。", start: 4000, end: 6100, final: true)
            try require(state.segments.count == 1 && state.current?.source.contains("API") == true,
                        "mixed speech did not recover")
            await pipeline.stop()
        }
        print("PASS bilingual previews, finals and withdrawal on system and microphone fixtures")
    }

    private static func require(_ ok: Bool, _ reason: String) throws {
        if !ok { throw SayError.message(reason) }
    }

    // Offline test only. Hold the UI thread while eight real packets are
    // delivered by the background sender. A hop to MainActor would time out.
    private static func checkBackgroundDelivery(_ delivered: DispatchSemaphore) throws {
        try require(delivered.wait(timeout: .now() + 2) == .success, "audio waited for main thread")
    }

    private static func replay(_ mode: TranslationMode) async throws {
        guard let url = Bundle.main.url(forResource: "EnglishSample", withExtension: "aiff") else { throw CocoaError(.fileNoSuchFile) }
        let file = try AVAudioFile(forReading: url)
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: file.processingFormat, to: format),
              let raw = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000 * 30) else { throw SayError.message("sample format") }
        try file.read(into: raw)
        var sent = false
        var error: NSError?
        _ = converter.convert(to: pcm, error: &error) { _, status in
            if sent { status.pointee = .endOfStream; return nil }
            sent = true
            status.pointee = .haveData
            return raw
        }
        if let error { throw error }
        guard let words = pcm.int16ChannelData?[0], pcm.frameLength > 0 else { throw SayError.message("empty sample") }
        let bytes = Data(bytes: words, count: Int(pcm.frameLength) * 2)
        let service = LocalTranslationEngine(origin: .system, mode: mode)
        try await service.start()
        let stress = CommandLine.arguments.contains("--dual-audio")
        let second = stress && mode.isCohere ? LocalTranslationEngine(origin: .microphone, mode: mode) : nil
        try await second?.start()
        let start = ProcessInfo.processInfo.systemUptime
        let receiver = Task { @MainActor in
            var state = CaptionState()
            var first = true
            for try await event in service.updates {
                if case .withdrawDraft(let id) = event {
                    state.withdrawDraft(id, sessionID: service.sessionID)
                }
                if case .local(let item) = event {
                    state.upsertLocal(item)
                    if first && item.hasReadableTranslation {
                        print("\(mode.label) first translation \(Int((ProcessInfo.processInfo.systemUptime - start) * 1000)) ms")
                        first = false
                    }
                }
            }
            return state.segments
        }
        if CommandLine.arguments.contains("--stall-audio") {
            try await stall(bytes, into: service, receiver: receiver, mode: mode)
            return
        }
        let delivered = DispatchSemaphore(value: 0)
        let sender = Task.detached {
            for i in stride(from: 0, to: bytes.count, by: 2560) {
                let packet = bytes.subdata(in: i..<min(i + 2560, bytes.count))
                try await service.send(packet)
                if i < 32_000 { try await second?.send(packet) }
                else if i == 13 * 2560 { await second?.abort() }
                try await Task.sleep(for: .milliseconds(80))
                if i == 7 * 2560 { delivered.signal() }
            }
        }
        if stress { try checkBackgroundDelivery(delivered) }
        try await sender.value
        let finished = await service.finish()
        let segments = try await receiver.value
        for item in segments { print("\(item.source) → \(item.translation)") }
        try require(finished && !segments.isEmpty && segments.allSatisfy { !$0.translation.contains("TFQ") }, "sample failed")
        print("\(mode.label) complete final pairs: \(SampleCoverage.isComplete(segments))")
        if stress {
            try require(SampleCoverage.isComplete(segments), "missing final after background send")
            print("PASS \(mode.label) background delivery, second stream cancelled: \(second != nil)")
        }
    }

    /// Nothing is sent for 3.5 seconds, as on an overloaded Mac. The engine must
    /// catch up in the same session, with only the oldest audio left out.
    private static func stall(_ bytes: Data, into service: LocalTranslationEngine,
                              receiver: Task<[CaptionSegment], Error>, mode: TranslationMode) async throws {
        let relay = AudioRelay(service: service)
        await relay.enable()
        let sender = Task.detached { () -> AudioSendStats? in
            let start = ProcessInfo.processInfo.systemUptime
            var last: AudioSendStats?
            for (index, offset) in stride(from: 0, to: bytes.count, by: 2560).enumerated() {
                let due = start + Double(index + 1) * 0.08
                if index == 40 { try await Task.sleep(for: .seconds(3.5)) }
                let wait = due - ProcessInfo.processInfo.systemUptime
                if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
                let packet = AudioPacket(data: bytes.subdata(in: offset..<min(offset + 2560, bytes.count)), queuedAt: due, position: offset)
                if let stats = try await relay.forward(packet) { last = stats }
            }
            return last
        }
        let last = try await sender.value
        let finished = await service.finish()
        let segments = try await receiver.value
        for item in segments { print("\(item.startMS)–\(item.endMS) ms \(item.source) → \(item.translation)") }
        let skipped = Int(last?.skippedMS ?? 0)
        try require(finished && skipped > 0, "stall was not absorbed")
        try require(last?.audioEndMS == Double(bytes.count) / 32, "stall moved the audio clock")
        try require(segments.contains { $0.source.localizedCaseInsensitiveContains("proposal") && $0.translationFinal }, "speech after the stall was lost")
        print("PASS \(mode.label) continued after a stall, \(skipped) ms left out")
    }
}
