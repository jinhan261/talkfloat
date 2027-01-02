import Foundation

/// Deduplicate overlapping transcriptions, not speakers. The two capture streams
/// have different sample-zero clocks. A late packet can belong to an earlier turn.
public enum SystemEchoMatcher {
    public static func matches(in segments: [CaptionSegment]) -> [UUID: UUID] {
        guard segments.contains(where: { $0.audioOrigin == .microphone && !$0.source.isEmpty }) else { return [:] }
        let index = ReferenceIndex(segments)
        var result: [UUID: UUID] = [:]
        for mic in segments where mic.audioOrigin == .microphone && !mic.source.isEmpty {
            let nearby = index.candidates(for: mic)
            guard !nearby.isEmpty else { continue }
            let spoken = words(mic.source)
            let confidence = mic.playbackConfidence ?? 0
            if let match = nearby.first(where: { matches(spoken, segments[$0].source, confidence) }) {
                result[mic.id] = segments[match].id
            } else if nearby.count > 1 {
                // ASR may split the same utterance at different boundaries.
                // Join in spoken order, preserving receipt order for ties.
                let ordered = nearby.sorted { start(segments[$0]) < start(segments[$1]) }
                if matches(spoken, ordered.map({ segments[$0].source }).joined(separator: " "), confidence) {
                    result[mic.id] = segments[ordered[0]].id
                }
            }
        }
        return result
    }

    private static func start(_ item: CaptionSegment) -> Double {
        (item.audioEpoch ?? item.receivedAt.timeIntervalSince1970) + Double(item.startMS) / 1000
    }

    /// Index the system track once per snapshot. In the start-sorted array,
    /// each midpoint also stores the latest end in its subtree. This skips
    /// disjoint spans even if ASR delivered a long overlapping turn out of order.
    struct ReferenceIndex {
        private struct Span {
            let index: Int
            let start: Double
            let end: Double
            var latestEnd = -Double.infinity
        }
        private struct Stamp {
            let index: Int
            let time: Date
        }
        private var spans: [Span] = []
        private var clocked: [Stamp] = []
        private var legacy: [Stamp] = []

        private static func bounds(_ item: CaptionSegment) -> (start: Double, end: Double)? {
            guard let epoch = item.audioEpoch, epoch.isFinite else { return nil }
            let end = max(Double(item.startMS) + 80, Double(item.endMS))
            return (epoch + Double(item.startMS) / 1000, epoch + end / 1000 + 0.6)
        }

        init(_ items: [CaptionSegment]) {
            // Only a provisional mic segment without a clock needs the
            // receipt times of *clocked* system segments.
            let needClocked = items.contains {
                $0.audioOrigin == .microphone && $0.provisional == true && $0.audioEpoch == nil
            }
            for (index, item) in items.enumerated() where item.audioOrigin == .system && !item.source.isEmpty {
                if let time = Self.bounds(item) {
                    spans.append(Span(index: index, start: time.start, end: time.end))
                }
                if item.audioEpoch == nil {
                    legacy.append(Stamp(index: index, time: item.previewUpdatedAt ?? item.receivedAt))
                } else if needClocked {
                    clocked.append(Stamp(index: index, time: item.previewUpdatedAt ?? item.receivedAt))
                }
            }
            spans.sort { $0.start < $1.start }
            _ = markLatestEnds(in: spans.indices)
            legacy.sort { $0.time < $1.time }
            clocked.sort { $0.time < $1.time }
        }

        private mutating func markLatestEnds(in range: Range<Int>) -> Double {
            guard !range.isEmpty else { return -.infinity }
            let mid = range.lowerBound + range.count / 2
            let left = markLatestEnds(in: range.lowerBound..<mid)
            let right = markLatestEnds(in: (mid + 1)..<range.upperBound)
            let latest = max(spans[mid].end, left, right)
            spans[mid].latestEnd = latest
            return latest
        }

        private func search(_ range: Range<Int>, start: Double, end: Double, into hits: inout [Int]) {
            guard !range.isEmpty, spans[range.lowerBound].start < end else { return }
            let mid = range.lowerBound + range.count / 2
            let span = spans[mid]
            guard span.latestEnd > start else { return }
            search(range.lowerBound..<mid, start: start, end: end, into: &hits)
            guard span.start < end else { return }
            if start < span.end { hits.append(span.index) }
            search((mid + 1)..<range.upperBound, start: start, end: end, into: &hits)
        }

        private func arrivals(_ stamps: [Stamp], near time: Date, into hits: inout [Int]) {
            var lo = 0, hi = stamps.count
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                if time.timeIntervalSince(stamps[mid].time) >= 3 { lo = mid + 1 } else { hi = mid }
            }
            while lo < stamps.count, stamps[lo].time.timeIntervalSince(time) < 3 {
                hits.append(stamps[lo].index)
                lo += 1
            }
        }

        func candidates(for mic: CaptionSegment) -> [Int] {
            var hits: [Int] = []
            if let time = Self.bounds(mic) {
                search(spans.indices, start: time.start, end: time.end, into: &hits)
            }
            // Use receipt time only if at least one clock is missing. Never
            // hide finalized legacy mic text based on proximity alone.
            if mic.provisional == true {
                let time = mic.previewUpdatedAt ?? mic.receivedAt
                arrivals(legacy, near: time, into: &hits)
                if mic.audioEpoch == nil { arrivals(clocked, near: time, into: &hits) }
            }
            // A single exact match wins by input order, not by clock order.
            hits.sort()
            return hits
        }
    }

    private static let negations: Set<String> = ["no", "not", "never", "neither", "nor"]
    private static let numbers: Set<String> = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
        "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen",
        "eighteen", "nineteen", "twenty", "thirty", "forty", "fifty", "hundred", "thousand",
        "million", "billion"
    ]

    private static func words(_ text: String) -> [String] {
        var value = text.lowercased().replacingOccurrences(of: "’", with: "'")
        for (a, b) in [("won't", "will not"), ("can't", "can not"), ("n't", " not")] {
            value = value.replacingOccurrences(of: a, with: b)
        }
        return PreviewText.normalized(value).split(separator: " ").map(String.init)
    }

    public static func sameUtterance(_ microphone: String, _ system: String, acousticConfidence: Double = 0) -> Bool {
        matches(words(microphone), system, acousticConfidence)
    }

    private static func matches(_ a: [String], _ system: String, _ acousticConfidence: Double) -> Bool {
        guard a.count >= 3, a.joined().count >= 12 else { return false }
        let b = words(system)
        let required = acousticConfidence >= 0.86 ? 0.64 : (acousticConfidence >= 0.72 ? 0.76 : 0.88)
        guard b.count >= 3, Double(b.count) / Double(a.count) >= required else { return false }
        // Compare an exact excerpt with its local context. A negation elsewhere
        // in a long system segment must not turn an identical excerpt into a
        // supposedly independent microphone utterance.
        if b.count >= a.count {
            for start in 0...(b.count-a.count) where b[start..<start+a.count].elementsEqual(a) {
                let preceding = b[max(0,start-2)..<start]
                if !a.contains(where: negations.contains) && preceding.contains(where: negations.contains) { continue }
                return true
            }
        }
        if acousticConfidence < 0.86, Set(a).intersection(negations) != Set(b).intersection(negations) { return false }
        func numeric(_ words: [String]) -> Set<String> {
            Set(words.filter { numbers.contains($0) || $0.contains(where: \.isNumber) })
        }
        if acousticConfidence < 0.86, !numeric(a).isSubset(of: numeric(b)) { return false }
        // Ordered coverage preserves an independent response with similar vocabulary.
        var row = Array(repeating: 0, count: b.count + 1)
        for word in a {
            var previous = 0
            for j in b.indices {
                let old = row[j+1]
                row[j+1] = word == b[j] ? previous+1 : max(row[j],row[j+1])
                previous = old
            }
        }
        return Double(row[b.count]) / Double(a.count) >= required
    }
}
