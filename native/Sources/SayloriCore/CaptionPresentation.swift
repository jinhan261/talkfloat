import Foundation

public struct CaptionWindow: Equatable {
    public let current: CaptionSegment?
    /// Chronological, excluding the turn displayed in large type.
    public let history: [CaptionSegment]
    public let nextRefresh: Date?
    /// Nil when the current turn has not been through CaptionStabilizer.
    public let stableCharacters: Int?

    public init(current: CaptionSegment? = nil, history: [CaptionSegment] = [], nextRefresh: Date? = nil, stableCharacters: Int? = nil) {
        self.stableCharacters = stableCharacters
        self.current = current
        self.history = history
        self.nextRefresh = nextRefresh
    }
}

private extension CaptionSegment {
    var spokenRange: ClosedRange<TimeInterval> {
        guard let audioEpoch, startMS > 0 || endMS > 0 else {
            let receipt = receivedAt.timeIntervalSince1970
            return receipt...receipt
        }
        return (audioEpoch + Double(startMS) / 1000)...(audioEpoch + Double(max(startMS, endMS)) / 1000)
    }
}

public enum CaptionPresentation {
    private static func spokenBefore(_ a: CaptionSegment, _ b: CaptionSegment) -> Bool {
        let lhs = a.spokenRange, rhs = b.spokenRange
        if lhs.lowerBound != rhs.lowerBound { return lhs.lowerBound < rhs.lowerBound }
        if lhs.upperBound != rhs.upperBound { return lhs.upperBound < rhs.upperBound }
        return a.receivedAt < b.receivedAt
    }

    /// Keep the last translated pair readable while the next ASR revision is
    /// being translated. The raw archive still retains the latest source state.
    public static func keepingReadableTranslation(_ current:CaptionSegment,previous:CaptionSegment?)->CaptionSegment {
        guard !current.hasReadableTranslation,let previous,previous.id==current.id,previous.hasReadableTranslation else{return current}
        var result=previous
        // The words are still a pair, but the speaker may have continued.
        result.startMS=current.startMS;result.endMS=max(current.endMS,previous.endMS)
        result.audioEpoch=current.audioEpoch ?? previous.audioEpoch;result.receivedAt=current.receivedAt
        result.weakPlaybackLeak=current.weakPlaybackLeak;result.playbackConfidence=current.playbackConfidence
        result.possibleEchoOf=current.possibleEchoOf
        return result
    }

    /// Live, readback and Markdown must agree even if a late callback arrives
    /// after another speaker. Only join confirmed pairs. A draft still needs
    /// its own identity for translation, revision or withdrawal.
    public static func sentences(_ segments:[CaptionSegment]) -> [CaptionSegment] {
        var result:[CaptionSegment]=[]
        for item in segments.sorted(by: spokenBefore) {
            if var last=result.last, last.sessionID==item.sessionID,last.audioOrigin==item.audioOrigin,
               last.sourceFinal, item.sourceFinal, last.translationFinal, item.translationFinal,
               !last.source.isEmpty, !item.source.isEmpty,
               last.endMS>0,item.startMS>=last.endMS-100,item.startMS-last.endMS<=1400,
               item.endMS-last.startMS<=16000,last.source.count+item.source.count<=300,
               !".?!。？！".contains(last.source.trimmingCharacters(in:.whitespacesAndNewlines).suffix(1)) {
                result.removeLast()
                last.source=last.source.trimmingCharacters(in:.whitespacesAndNewlines)+" "+item.source.trimmingCharacters(in:.whitespacesAndNewlines)
                last.translation += item.translation
                if item.checkSource == true { last.checkSource = true }
                last.endMS=max(last.endMS,item.endMS)
                last.previewUpdatedAt = [last.previewUpdatedAt, item.previewUpdatedAt].compactMap { $0 }.max()
                result.append(last)
            }else{result.append(item)}
        }
        return result
    }
    public static func window(_ segments:[CaptionSegment], now:Date = Date()) -> CaptionWindow {
        // The floating window adapts its recent turns to available space. Keep
        // echo matching bounded even when the raw archive grows for hours.
        let recent = segments.suffix(64).filter { $0.weakPlaybackLeak != true &&
            ($0.hasReadableTranslation || $0.source.rangeOfCharacter(from: .alphanumerics) != nil) }
        let echoes = SystemEchoMatcher.matches(in: recent)
        let turns = sentences(recent.filter { echoes[$0.id] == nil })
        guard var focus = turns.last else { return CaptionWindow() }
        // A late mic callback can describe speech that actually overlapped the
        // remote speaker. Let the microphone take over when it continues alone.
        if let system = turns.last(where: { $0.audioOrigin == .system }),
           let mic = turns.last(where: { $0.audioOrigin == .microphone }),
           system.spokenRange.overlaps(mic.spokenRange) {
            focus = mic.spokenRange.upperBound > system.spokenRange.upperBound + 0.5 ? mic : system
        }
        var refresh: Date?
        var deferred: UUID?
        // A translation can arrive just after ASR opens the next English turn.
        // Give this adjacent pair a short reading opportunity; a newer available
        // translation always wins immediately and old backlog never replays.
        if !focus.hasReadableTranslation,
           let index = turns.firstIndex(where: { $0.id == focus.id }),
           let previous = turns[..<index].last(where: { $0.sessionID == focus.sessionID }),
           previous.hasReadableTranslation, let translatedAt = previous.previewUpdatedAt,
           focus.spokenRange.lowerBound - previous.spokenRange.upperBound <= 1.5 {
            // Avoid a one-frame flash when the translation lands just before
            // the next ASR packet. Never extend the existing 1.5 s upper bound.
            let deadline = min(translatedAt, focus.receivedAt).addingTimeInterval(1.5)
            if now < deadline {
                deferred = focus.id
                focus = previous
                refresh = deadline
            }
        }
        return CaptionWindow(current: focus, history: turns.filter { $0.id != focus.id && $0.id != deferred },
                             nextRefresh: refresh)
    }

    public static func live(_ segments: [CaptionSegment]) -> [CaptionSegment] {
        let frame = window(segments)
        return frame.history + [frame.current].compactMap { $0 }
    }
}

public enum PreviewText {
    public static func normalized(_ text:String)->String {
        text.lowercased().components(separatedBy:CharacterSet.alphanumerics.inverted).filter{!$0.isEmpty}.joined(separator:" ")
    }
    public static func translationInput(_ text:String,stable:Bool = true)->String {
        var words=text.split(whereSeparator:{$0.isWhitespace}).map(String.init)
        // Volatile ASR can end in a subword (e.g. "econ"). Keep a one-word
        // lookahead until punctuation or a final result confirms that boundary.
        if !stable,words.count>=3,let last=text.last,!".?!,;:".contains(last){words.removeLast()}
        let unfinished:Set<String>=["and","or","but","with","of","to","a","an","the","that"]
        while words.count>2,let last=words.last,unfinished.contains(last.lowercased()){words.removeLast()}
        return words.joined(separator:" ")
    }
}
