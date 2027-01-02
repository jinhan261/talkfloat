import Foundation
import NaturalLanguage

/// Nano's language parameter is a hint. Validate each hypothesis before it
/// can become a visible caption, a translation request, or an archive entry.
public enum MeetingSpeech {
    // Keep Latin accents in names, Han, numbers and ordinary punctuation.
    // Explicitly exclude bidirectional formatting controls and broken bytes.
    private static let unexpected = try! NSRegularExpression(
        pattern: #"[\p{Cf}\uFFFD]|[^\p{Latin}\p{Han}\p{Common}\u0300-\u036F]"#)
    private static let passages = try! NSRegularExpression(
        pattern: #"[^\p{Han}。！？!?；;.\n]+"#)

    public static func accepts(_ text: String) -> Bool {
        let value = text.precomposedStringWithCanonicalMapping
        let range = NSRange(value.startIndex..., in: value)
        guard unexpected.firstMatch(in: value, range: range) == nil,
              value.rangeOfCharacter(from: .alphanumerics) != nil else { return false }
        // Detect Latin-script languages separately from adjacent Mandarin.
        for match in passages.matches(in: value, range: range) {
            let phrase = (value as NSString).substring(with: match.range)
            let words = phrase.split(whereSeparator: { !$0.isLetter })
            guard !words.isEmpty else { continue }
            if words.count <= 3 && words.allSatisfy({ $0.count <= 5 && $0.allSatisfy(\.isUppercase) }) { continue }
            if words.count == 1 && words[0].count <= 2 { continue }
            // A hesitation before a speaker's introduction (e.g. "Um, ...")
            // can look like a Portuguese article. Judge the words that follow.
            let content = words.drop(while: { ["um", "uh", "uhm"].contains($0.lowercased()) })
            guard !content.isEmpty else { continue }
            let detector = NLLanguageRecognizer()
            detector.processString(content.count == words.count ? phrase : content.joined(separator: " "))
            let scores = detector.languageHypotheses(withMaximum: 5)
            guard let best = scores.max(by: { $0.value < $1.value }), best.key != .english else { continue }
            // Short names, acronyms and products are ambiguous. Avoid dropping
            // them on a weak guess, especially inside a bilingual sentence.
            let nameLike = content.count <= 4 && content.allSatisfy { $0.first?.isUppercase == true }
            let threshold = content.count == 1 || nameLike ? 0.94 : 0.75
            if best.value >= threshold && (scores[.english] ?? 0) < 0.10 { return false }
        }
        return true
    }
}
