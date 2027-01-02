import Foundation
import os
import SayloriCore

enum TranslationUpdate:Sendable {
    case local(CaptionSegment)
    case withdrawDraft(UUID)
}

protocol TranslationEngine:AudioSending {
    var sessionID:String{get}
    var updates:AsyncThrowingStream<TranslationUpdate,Error>{get}
    func start() async throws
    func finish() async ->Bool
    func abort() async
}

@MainActor final class LocalTranslationEngine:TranslationEngine {
    // Only publish a destination once startup succeeds. AudioRelay can take
    // a snapshot without blocking on caption rendering or other UI work.
    private enum AudioInput: Sendable {
        case closed, nano, apple(FastPreview), failed(String)
    }
    private nonisolated let input = OSAllocatedUnfairLock(initialState: AudioInput.closed)
    nonisolated let sessionID=UUID().uuidString
    nonisolated let updates:AsyncThrowingStream<TranslationUpdate,Error>
    private let continuation:AsyncThrowingStream<TranslationUpdate,Error>.Continuation
    private let origin:AudioOrigin
    private var pipeline:FastPreview?
    private var failure:String?
    private var stopped = false
    private let mode: TranslationMode
    private let glossary: MeetingGlossary
    private let sentences: (any SentenceTranslationService)?
    init(origin:AudioOrigin,mode:TranslationMode,glossary: MeetingGlossary = MeetingGlossary(),
         sentences: (any SentenceTranslationService)? = nil){
        self.sentences = sentences
        self.glossary = glossary
        self.mode=mode
        self.origin=origin
        let pair=AsyncThrowingStream<TranslationUpdate,Error>.makeStream(bufferingPolicy:.bufferingOldest(200))
        updates=pair.stream;continuation=pair.continuation
    }
    func start() async throws {
        if mode.isCohere {
            guard CohereWorker.installed else { throw CohereError(CohereWorker.missing) }
            guard await FastPreview.translationInstalled() else { throw SayError.message("请先准备 Apple 中文翻译语言资源。") }
        } else {
            guard await FastPreview.available() else { throw SayError.message("请先准备本地英语与中文模型。") }
        }
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        let pipeline=FastPreview(sessionID:sessionID,origin:origin,mode:mode,glossary:glossary,sentences:sentences)
        self.pipeline=pipeline
        pipeline.onWithdrawDraft = { [weak self] id in
            guard let self else { return }
            if case .dropped = self.continuation.yield(.withdrawDraft(id)) {
                self.fail("本地字幕接收积压，已停止该路收听。")
            }
        }
        pipeline.onCaption={[weak self] item in
            guard let self else{return}
            if case .dropped=self.continuation.yield(.local(item)){self.fail("本地字幕接收积压，已停止该路收听。")}
        }
        pipeline.onFailure={[weak self] message in self?.fail(message)}
        do {
            try await pipeline.start()
            try Task.checkCancellation()
            guard !stopped, self.pipeline === pipeline else { throw CancellationError() }
            if let failure { throw SayError.message(failure) }
            let destination: AudioInput = mode.isCohere ? .nano : .apple(pipeline)
            input.withLock { $0 = destination }
        }
        catch { await pipeline.stop(); self.pipeline=nil; throw error }
        TestDiagnostics.record("local-engine-ready",["engine":mode.rawValue,"session":sessionID,"origin":origin.rawValue])
    }
    private func fail(_ message:String){
        guard failure==nil else{return};failure=message
        input.withLock { $0 = .failed(message) }
        continuation.finish(throwing:SayError.message(message))
    }
    nonisolated func send(_ audio:Data) async throws {
        switch input.withLock({ $0 }) {
        case .closed: throw SayError.message("本地翻译尚未准备好")
        case .failed(let message): throw SayError.message(message)
        case .nano: try await CohereWorker.shared.send(sessionID, operation: "pcm", audio: audio)
        case .apple(let pipeline):
            guard pipeline.feed(audio) else{throw SayError.message("本地识别音频积压，已停止该路收听。")}
        }
    }
    func finish() async ->Bool {
        stopped = true
        input.withLock { $0 = .closed }
        let ok=await pipeline?.finish() ?? false
        pipeline=nil;continuation.finish();return ok && failure==nil
    }
    func abort() async {
        stopped = true
        input.withLock { $0 = .closed }
        let current = pipeline
        pipeline = nil
        await current?.stop()
        continuation.finish()
    }
}
