import Foundation

public struct MeetingInterruption:Codable,Sendable {
    public var startedAt=Date()
    public var endedAt:Date?
    public var origin:AudioOrigin
    public var reason:String
    /// Set for a brief gap during which listening went on. Seconds of lost audio.
    public var missingSeconds:Double?
    public init(origin:AudioOrigin,reason:String){self.origin=origin;self.reason=reason}
    var detail:String {
        guard let missingSeconds else{return reason}
        return reason+"（约 \(max(1,Int(missingSeconds.rounded()))) 秒）"
    }
}

public struct MeetingRecord: Codable, Sendable {
    public var schemaVersion = 2
    public var revision = 0
    public var id = UUID()
    public var startedAt = Date()
    public var endedAt: Date?
    public var status = "进行中"
    // Archives retain the actual recognizer, even after its mode is retired.
    public enum Engine: String, Codable, Sendable {
        case local, cohereNano = "cohere-nano", doubao, legacyCohere = "cohere"
        public init(_ mode: TranslationMode) {
            switch mode {
            case .local: self = .local
            case .cohereNano: self = .cohereNano
            }
        }
        var title: String {
            switch self {
            case .local: return TranslationMode.local.title
            case .cohereNano: return TranslationMode.cohereNano.title
            case .doubao: return "豆包云端"
            case .legacyCohere: return "本地模型（Cohere Transcribe 2，Nano 预览、完整版定稿）"
            }
        }
    }
    public var engine: Engine?
    public var sourceName: String
    /// Chosen by the user. Older records have none.
    public var title: String?
    public var segments: [CaptionSegment] = []
    public var pauses: [Date] = []
    public var interruptions:[MeetingInterruption]?
    public init(sourceName: String) { self.sourceName=sourceName }

    /// Several attempts can belong to one interruption. Keep its original start.
    public mutating func openInterruption(_ origin:AudioOrigin,reason:String,at start:Date=Date()) {
        var list=interruptions ?? []
        guard !list.contains(where:{$0.origin==origin && $0.endedAt==nil}) else{return}
        var item=MeetingInterruption(origin:origin,reason:reason)
        item.startedAt=start
        list.append(item);interruptions=list
    }
    /// True if this channel had an interruption to close.
    @discardableResult public mutating func closeInterruption(_ origin:AudioOrigin,at end:Date=Date())->Bool {
        guard var list=interruptions else{return false}
        var closed=false
        for i in list.indices where list[i].origin==origin && list[i].endedAt==nil {
            list[i].endedAt=max(list[i].startedAt,end);closed=true
        }
        interruptions=list
        return closed
    }
    /// Gaps shortly after one another share an entry, so a busy Mac cannot fill
    /// the record with them.
    public mutating func addMissingAudio(_ origin:AudioOrigin,seconds:Double,until end:Date) {
        guard seconds>0 else{return}
        let start=end.addingTimeInterval(-seconds)
        var list=interruptions ?? []
        if let i=list.lastIndex(where:{$0.origin==origin}),let known=list[i].missingSeconds,
           let last=list[i].endedAt,start.timeIntervalSince(last)<30 {
            list[i].missingSeconds=known+seconds
            list[i].endedAt=max(last,end)
        } else {
            var item=MeetingInterruption(origin:origin,reason:"电脑繁忙，部分声音未识别")
            item.startedAt=start;item.endedAt=end;item.missingSeconds=seconds
            list.append(item)
        }
        interruptions=list
    }
    public var hasText: Bool { segments.contains{!$0.source.isEmpty || !$0.translation.isEmpty} }
    public var markdown: String {
        let formatter=DateFormatter(); formatter.locale=Locale(identifier:"en_US_POSIX"); formatter.dateFormat="yyyy-MM-dd HH:mm:ss"
        var rows=["# TalkFloat · 英中会议记录", "", "开始：\(formatter.string(from:startedAt))", "音源：\(sourceName)", "状态：\(status)"]
        if let title, !title.isEmpty { rows.append("标题：\(title)") }
        rows.append("")
        if let engine{rows += ["翻译模式：\(engine.title)", ""]}
        if let endedAt { rows += ["结束：\(formatter.string(from:endedAt))", ""] }
        rows += ["仅保存已收到的原文与译文，不保存录音。暂停期间不收听；未定稿内容保留并标注。", ""]
        for (i,s) in CaptionPresentation.sentences(segments.filter{$0.possibleEchoOf==nil && $0.weakPlaybackLeak != true}).enumerated() where !s.source.isEmpty || !s.translation.isEmpty {
            rows += ["## \(i+1) · \(s.audioOrigin.label) · \(formatter.string(from:s.receivedAt))", "", "原文\(s.sourceFinal ? "":"（未定稿）")：\(s.source.isEmpty ? "未收到":s.source)", "", "中文\(s.checkSource == true ? "（请核对原文）" : s.translationFinal ? "":"（未定稿）")：\(s.translation.isEmpty ? "未收到译文":s.translation)", ""]
        }
        let echoes=segments.filter{$0.possibleEchoOf != nil || $0.weakPlaybackLeak == true}
        if !echoes.isEmpty {
            rows += ["## 疑似系统外放回声", "", "以下内容由麦克风收录，与同时段系统声音高度重复，或仅有极弱外放残留，未作为独立发言显示；保留原文与译文供核对。", ""]
            for s in echoes{rows += ["### 麦克风原始收录 · \(formatter.string(from:s.receivedAt))", "", "原文：\(s.source)", "", "中文：\(s.translation)", ""]}
        }
        if let interruptions,!interruptions.isEmpty {
            rows += ["## 连接中断", "", "中断期间及此前未定稿的内容可能不完整；不会用旧音频追赶当前讲话。", ""]
            rows += interruptions.map{"\($0.origin.label) · \(formatter.string(from:$0.startedAt)) → \($0.endedAt.map{formatter.string(from:$0)} ?? "未恢复") · \($0.detail)"}
        }
        if !pauses.isEmpty { rows += ["## 暂停时间", ""] + pauses.map{formatter.string(from:$0)} }
        return rows.joined(separator:"\n")
    }
}
