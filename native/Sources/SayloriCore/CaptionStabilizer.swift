import Foundation

/// Each draft retranslates the whole sentence, so words already on screen keep
/// changing. Extensions and finals appear at once. A draft that would rewrite
/// visible words waits until the current wording has been up for `interval`.
/// Two hypotheses are never spliced together: that could invent a sentence.
public struct CaptionStabilizer: Sendable {
    public static let interval: TimeInterval = 2
    private var shown: CaptionSegment?
    private var latest = ""
    private var previous = ""
    private var latestUpdate: Date?
    private var changedAt = Date.distantPast
    public init() {}

    public struct Frame: Equatable, Sendable {
        public let segment: CaptionSegment
        /// Leading characters on which the two newest hypotheses agree.
        public let stableCharacters: Int
        public let refresh: Date?
    }

    public mutating func reset() { self = CaptionStabilizer() }

    public mutating func present(_ item: CaptionSegment, now: Date = Date()) -> Frame {
        guard item.hasReadableTranslation else {
            reset()
            return Frame(segment: item, stableCharacters: 0, refresh: nil)
        }
        guard let old = shown, old.id == item.id else {
            shown = item
            latest = item.translation
            previous = ""
            latestUpdate = item.previewUpdatedAt
            changedAt = now
            return frame(item, refresh: nil)
        }
        // Two translations can agree verbatim. Count the second result,
        // but never mistake a timer refresh or another speaker for a vote.
        if item.translation != latest || (item.previewUpdatedAt != nil && item.previewUpdatedAt != latestUpdate) {
            previous = latest
            latest = item.translation
            latestUpdate = item.previewUpdatedAt
        }
        let extends = item.translation.hasPrefix(Self.withoutTrailingMark(old.translation))
        // Task.sleep and Date use different clocks. Accept a refresh which
        // lands a few milliseconds before its nominal deadline.
        if item.translationFinal || extends || now.timeIntervalSince(changedAt) >= Self.interval - 0.02 {
            if !extends { changedAt = now }
            shown = item
            return frame(item, refresh: nil)
        }
        var held = item
        held.source = old.source
        held.sourceFinal = old.sourceFinal
        held.translation = old.translation
        return frame(held, refresh: changedAt.addingTimeInterval(Self.interval))
    }

    private func frame(_ item: CaptionSegment, refresh: Date?) -> Frame {
        if item.translationFinal {
            return Frame(segment: item, stableCharacters: item.translation.count, refresh: refresh)
        }
        let other = latest == item.translation ? previous : latest
        return Frame(segment: item, stableCharacters: item.translation.commonPrefix(with: other).count, refresh: refresh)
    }

    /// A draft often ends with a full stop which becomes a comma as it grows.
    private static func withoutTrailingMark(_ text: String) -> String {
        var value = Substring(text)
        while let last = value.last, last.isPunctuation || last.isWhitespace { value.removeLast() }
        return String(value)
    }
}
