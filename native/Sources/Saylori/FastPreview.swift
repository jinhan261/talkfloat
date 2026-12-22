import Foundation
import Speech
import Translation
import AVFoundation
import SayloriCore

/// Shared on-device speech/translation pipeline. Cloud preview keeps the latest
/// hypothesis; complete mode also preserves and drains every recognized final.
@available(macOS 26.4, *)
@MainActor final class FastPreview {
    private let sessionID:String
    private let origin:AudioOrigin
    private let complete:Bool
    private let mode: TranslationMode
    private var cohere: Bool { mode.isCohere }
    private let translator=TranslationSession(installedSource:Locale.Language(identifier:"en"),target:Locale.Language(identifier:"zh-Hans"),preferredStrategy:.lowLatency)
    private var analyzer:SpeechAnalyzer?
    private var inputTask:Task<Void,Never>?
    private var resultTask:Task<Void,Never>?
    private var translationTask:Task<Void,Never>?
    private var pending:CaptionSegment?
    private var queue=LocalTranslationQueue()
    private var identities=LocalSpeechIdentity()
    private var ended=false
    private var hasFailure=false
    private var lastRequest=Date.distantPast
    private var lastResult=""
    private var lastTranslation: (source: String, text: String)?
    private var draining = false
    // One sentence may fail without ending the meeting. Several in a row mean
    // that the translation service itself has stopped working.
    private static let failureLimit = 3
    private var failures = 0
    // Roughly four seconds. Absorbs the preroll and a short stall.
    private static let bufferedPackets = 48
    private let packets:AsyncStream<Data>
    nonisolated private let continuation:AsyncStream<Data>.Continuation
    var onCaption:((CaptionSegment)->Void)?
    var onWithdrawDraft: ((UUID) -> Void)?
    var onFailure:((String)->Void)?
    init(sessionID:String,origin:AudioOrigin,complete:Bool=false,mode:TranslationMode = .local){
        self.mode=mode
        self.sessionID=sessionID;self.origin=origin;self.complete=complete
        let pair=AsyncStream<Data>.makeStream(bufferingPolicy:.bufferingOldest(Self.bufferedPackets))
        packets=pair.stream;continuation=pair.continuation
    }
    static func available() async -> Bool {
        if await speechAndTranslationReady() { return true }
        // AssetInventory may briefly return an unavailable status at cold launch.
        do { try await Task.sleep(for: .milliseconds(280)) } catch { return false }
        return await speechAndTranslationReady()
    }
    private static func speechAndTranslationReady() async -> Bool {
        let speech = SpeechTranscriber(locale:Locale(identifier:"en-US"),preset:.timeIndexedProgressiveTranscription)
        let status = await AssetInventory.status(forModules:[speech])
        if status != .installed {
            // macOS can report "supported" for a shared pack that the transcriber
            // already lists and can use. Require the exact locale, not just English.
            guard status == .supported else { return false }
            let locales = await SpeechTranscriber.installedLocales
            guard locales.contains(where: { $0.identifier(.bcp47) == "en-US" }) else { return false }
        }
        return await translationInstalled()
    }
    static func translationInstalled() async -> Bool {
        await LanguageAvailability(preferredStrategy:.lowLatency).status(from:Locale.Language(identifier:"en"),to:Locale.Language(identifier:"zh-Hans")) == .installed
    }
    @discardableResult nonisolated func feed(_ data:Data)->Bool {
        switch continuation.yield(data){
        case .enqueued:return true
        case .dropped:
            continuation.finish()
            Task{@MainActor [weak self] in self?.fail("本地识别跟不上音频，已停止该路处理。")}
            return false
        case .terminated:return false
        @unknown default:return false
        }
    }
    private func fail(_ message:String){
        guard !hasFailure,!ended else{return};hasFailure=true
        onFailure?(complete ? message:message+"豆包翻译继续。")
    }
    private func recognize(_ text:String, start:Int, end:Int, final:Bool) {
        guard !ended, !PreviewText.normalized(text).isEmpty else { return }
        let key = "\(start):\(text):\(final)"
        guard key != lastResult else { return }
        lastResult = key
        var item = CaptionSegment(sessionID:sessionID, startMS:start)
        item.id = identities.identify(start:start, end:end, final:final)
        item.endMS=end;item.source=text;item.origin=origin
        item.provisional=true;item.sourceFinal=final
        TestDiagnostics.record("local-asr",["session":sessionID,"origin":origin.rawValue,"startMS":start,"endMS":end,"text":text,"final":final,"uptime":ProcessInfo.processInfo.systemUptime])
        if complete { onCaption?(item) }
        if cohere || final || text.split(whereSeparator:{$0.isWhitespace}).count >= 2 { enqueue(item) }
    }

    private func startCohere() async throws {
        let worker = CohereWorker.shared
        let id = sessionID
        var replies = try await worker.open(id).makeAsyncIterator()
        let timeout = Task { [weak self] in
            try? await Task.sleep(for:.seconds(60))
            guard !Task.isCancelled, let self, !self.ended else { return }
            await worker.close(id, error:CohereError("Cohere 预热超时。请检查可用内存后重试。"))
        }
        defer { timeout.cancel() }
        let ready = try await replies.next()
        try Task.checkCancellation()
        guard !ended else { throw CancellationError() }
        guard ready?.event == "ready" else { throw CohereError("Cohere 本地识别启动失败。") }
        resultTask = Task { [weak self] in
            do {
                while let reply = try await replies.next() {
                    guard let self, !self.ended else { return }
                    guard let start = reply.start, let end = reply.end, end >= start else {
                        throw CohereError("Cohere 返回的字幕时间无效。")
                    }
                    if reply.event == "withdraw" {
                        self.withdrawNano(start: start, end: end)
                        continue
                    }
                    guard reply.event == "preview" || reply.event == "final", let text = reply.text else {
                        throw CohereError("Cohere 返回的字幕格式无效。")
                    }
                    await self.receiveNano(text, start: start, end: end, final: reply.event == "final")
                }
            } catch {
                if !Task.isCancelled { self?.fail(error.localizedDescription) }
            }
        }
    }

    func receiveNano(_ text: String, start: Int, end: Int, final: Bool) async {
        let accepted = await Task.detached(priority: .userInitiated) { MeetingSpeech.accepts(text) }.value
        guard !ended, !Task.isCancelled else { return }
        if accepted {
            recognize(text, start: start, end: end, final: final)
        } else if final {
            // A short, plausible draft can turn into a clearly unrelated
            // language as more audio arrives. Do not leave that draft behind.
            withdrawNano(start: start, end: end)
        }
    }

    private func withdrawNano(start: Int, end: Int) {
        let id = identities.identify(start: start, end: end, final: true)
        queue.discardDraft(id)
        onWithdrawDraft?(id)
    }

    func start() async throws {
        if cohere { try await startCohere(); return }
        let transcriber=SpeechTranscriber(locale:Locale(identifier:"en-US"),preset:.timeIndexedProgressiveTranscription)
        let engine=SpeechAnalyzer(modules:[transcriber]);analyzer=engine
        guard let format=await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith:[transcriber]),
              let source=AVAudioFormat(commonFormat:.pcmFormatInt16,sampleRate:16000,channels:1,interleaved:false),
              let converter=AVAudioConverter(from:source,to:format) else{throw SayError.message("本地识别音频格式不可用")}
        let context = AnalysisContext()
        context.contextualStrings[.general] = MeetingLanguage.speechContext
        try? await engine.setContext(context)
        try await engine.prepareToAnalyze(in:format)
        try Task.checkCancellation()
        guard !ended else { throw CancellationError() }
        let pair=AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy:.bufferingOldest(Self.bufferedPackets))
        resultTask=Task{[weak self] in
            do{for try await result in transcriber.results {
                guard let self,!self.ended else{return}
                let text=String(result.text.characters).trimmingCharacters(in:.whitespacesAndNewlines)
                self.recognize(text, start:Int(result.range.start.seconds*1000),
                               end:Int(CMTimeRangeGetEnd(result.range).seconds*1000), final:result.isFinal)
            }}catch{if !Task.isCancelled{self?.fail("本地语音识别已停止："+error.localizedDescription)}}
        }
        let packets=self.packets
        inputTask=Task.detached{[weak self] in
            let analysis=Task{try await engine.start(inputSequence:pair.stream)}
            var samples:Int64=0
            // Only the converter's synchronous input can be reused. The
            // analyzer may still be reading the previous output buffer.
            var reusableInput: AVAudioPCMBuffer?
            do{
                for await bytes in packets {
                    try Task.checkCancellation()
                    guard !bytes.isEmpty, bytes.count.isMultiple(of: 2) else { throw SayError.message("本地音频数据不完整") }
                    let length = AVAudioFrameCount(bytes.count / 2)
                    if (reusableInput?.frameCapacity ?? 0) < length {
                        reusableInput = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: length)
                    }
                    guard let input = reusableInput, let ptr = input.int16ChannelData?[0] else{throw SayError.message("本地音频缓冲分配失败")}
                    input.frameLength=length
                    bytes.withUnsafeBytes{if let base=$0.baseAddress{memcpy(ptr,base,bytes.count)}}
                    let capacity=AVAudioFrameCount(ceil(Double(input.frameLength)*format.sampleRate/16000)+32)
                    guard let output=AVAudioPCMBuffer(pcmFormat:format,frameCapacity:capacity) else{throw SayError.message("本地重采样缓冲分配失败")}
                    var used=false;var error:NSError?
                    converter.convert(to:output,error:&error){_,status in
                        if used{status.pointee = .noDataNow;return nil};used=true;status.pointee = .haveData;return input
                    }
                    if let error{throw error}
                    if output.frameLength>0 {
                        let value=AnalyzerInput(buffer:output,bufferStartTime:CMTime(value:samples,timescale:CMTimeScale(format.sampleRate)))
                        samples += Int64(output.frameLength)
                        if case .dropped = pair.continuation.yield(value){throw SayError.message("本地识别缓冲已满")}
                    }
                }
                pair.continuation.finish();try await analysis.value
                try await engine.finalizeAndFinishThroughEndOfInput()
            }catch{
                pair.continuation.finish();analysis.cancel();await engine.cancelAndFinishNow()
                if !Task.isCancelled{await self?.fail("本地音频处理已停止："+error.localizedDescription)}
            }
        }
    }
    private func enqueue(_ item:CaptionSegment){
        do{if complete{try queue.enqueue(item)}else{pending=item}}
        catch{fail(error.localizedDescription);return}
        guard translationTask==nil else{return}
        translationTask=Task{[weak self] in
            guard let self else{return}
            while !ended, !Task.isCancelled {
                // Deliver the first draft and finals immediately. While speech
                // changes rapidly, translate only the latest pending draft.
                let due = lastRequest.addingTimeInterval(0.16)
                while !draining && !queue.hasFinal && pending?.sourceFinal != true && Date() < due && !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(20))
                }
                guard !Task.isCancelled, !ended else { break }
                let selected:CaptionSegment?
                if complete{selected=queue.next()}else{selected=pending;pending=nil}
                guard let value=selected else{break}
                lastRequest=Date()
                do{
                    let text=cohere || (complete && value.sourceFinal) ? value.source:PreviewText.translationInput(value.source,stable:value.sourceFinal)
                    let target: String
                    if let cached = lastTranslation, cached.source == text && !value.sourceFinal {
                        target = cached.text
                    } else {
                        do { target = try await translatedText(text, final: value.sourceFinal) }
                        catch {
                            // A newer draft replaces a failed one anyway. A final has no successor.
                            guard value.sourceFinal, !(error is CancellationError), !Task.isCancelled, !ended else { throw error }
                            try await Task.sleep(for: .milliseconds(250))
                            target = try await translatedText(text, final: true)
                        }
                        lastTranslation = (text, target)
                    }
                    failures = 0
                    guard !Task.isCancelled,!ended else{break}
                    if !complete,let newer=pending,newer.startMS>value.endMS+800{continue}
                    var translated=value
                    translated.translation=target.applyingTransform(StringTransform("Traditional-Simplified"),reverse:false) ?? target
                    translated.translationStarted=true
                    translated.translationFinal=complete && value.sourceFinal
                    translated.provisional = !translated.translationFinal
                    translated.previewUpdatedAt=Date()
                    TestDiagnostics.record("local-translation",["session":sessionID,"origin":origin.rawValue,"startMS":value.startMS,"endMS":value.endMS,"source":value.source,"text":translated.translation,"final":translated.translationFinal,"uptime":ProcessInfo.processInfo.systemUptime,"translateMS":Date().timeIntervalSince(lastRequest)*1000,"pending":queue.count])
                    onCaption?(translated)
                    if queue.count == 0 && pending == nil { break }
                }catch{
                    guard !Task.isCancelled, !ended else { break }
                    failures += 1
                    TestDiagnostics.record("local-translation-retry", ["origin": origin.rawValue, "failures": failures])
                    // The recognized English is already on screen and in the record.
                    if failures >= Self.failureLimit { fail("本地中文翻译已停止："+error.localizedDescription); break }
                    if queue.count == 0 && pending == nil { break }
                }
            }
            translationTask=nil
        }
    }
    private func translateEnglish(_ text: String, final: Bool) async throws -> String {
        let natural: String
        if let cached = lastTranslation, cached.source == text { natural = cached.text }
        else { natural = try await translator.translate(text).targetText }
        guard final else { return natural }
        try Task.checkCancellation()
        let plan = await Task.detached(priority: .userInitiated) { MeetingLanguage(text) }.value
        guard plan.hasFacts, !plan.preservesFacts(in: natural) else { return natural }
        try Task.checkCancellation()
        do {
            let marked = try await translator.translate(plan.input).targetText
            return plan.restoring(marked) ?? natural
        } catch is CancellationError { throw CancellationError() }
        catch { return natural }
    }

    func translatedText(_ text: String, final: Bool) async throws -> String {
        if cohere, text.range(of: #"[\p{Han}]"#, options: .regularExpression) != nil {
            let source = text as NSString
            let result = NSMutableString(string: text)
            for range in MeetingLanguage.englishRanges(in: text).reversed() {
                try Task.checkCancellation()
                let translated = try await translateEnglish(source.substring(with: range), final: final)
                result.replaceCharacters(in: range, with: translated)
            }
            return result as String
        }
        return try await translateEnglish(text, final: final)
    }

    func finish() async ->Bool {
        draining = true
        continuation.finish()
        if cohere && !ended {
            do { try await CohereWorker.shared.send(sessionID, operation:"finish") }
            catch { fail(error.localizedDescription); await stop(); return false }
        }
        let deadline=Task{[weak self] in
            try? await Task.sleep(for:.seconds(12))
            guard !Task.isCancelled,let self else{return}
            self.fail("本地收尾超时；未定稿的内容已保留并标注。")
            await self.stop()
        }
        await inputTask?.value
        await resultTask?.value
        await translationTask?.value
        deadline.cancel()
        let ok = !hasFailure
        await stop();return ok
    }
    func stop() async {
        ended=true;continuation.finish();pending=nil;queue.removeAll();lastTranslation=nil
        translationTask?.cancel();translator.cancel();inputTask?.cancel();resultTask?.cancel()
        if cohere { await CohereWorker.shared.close(sessionID) }
        await analyzer?.cancelAndFinishNow()
        inputTask=nil;resultTask=nil;translationTask=nil;analyzer=nil
    }
}
