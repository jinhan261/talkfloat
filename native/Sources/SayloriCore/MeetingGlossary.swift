import Foundation

/// User-authored local translations. Compile one literal matcher per meeting.
/// Match longer terms first and never feed a replacement back into the matcher.
public struct MeetingGlossary: Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public let english: String
        public let translation: String

        public init?(english: String, translation: String) {
            let key = english.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let value = translation.trimmingCharacters(in: .whitespacesAndNewlines)
            guard key.count <= 64, value.count <= 64, !value.isEmpty,
                  key.range(of: #"\p{Latin}"#, options: .regularExpression) != nil,
                  key.range(of: #"[^\p{Latin}\p{M}0-9&.+#’'() /-]"#, options: .regularExpression) == nil,
                  value.range(of: #"[^\p{Han}\p{Latin}\p{M}0-9&.+#’'()（） /·-]"#, options: .regularExpression) == nil,
                  value.rangeOfCharacter(from: .alphanumerics) != nil,
                  !key.localizedCaseInsensitiveContains("TFQ"),
                  !value.localizedCaseInsensitiveContains("TFQ") else { return nil }
            self.english = key
            self.translation = value
        }
    }

    public static let limit = 100
    public let entries: [Entry]
    private let pattern: NSRegularExpression?
    private let targets: [String: String]
    // Common two-letter English words are ambiguous. In particular, a
    // department named IT must not replace every occurrence of "it".
    private static let ambiguous: Set<String> = [
        "AM", "AN", "AS", "AT", "BE", "BY", "DO", "GO", "HE", "HI", "IF",
        "IN", "IS", "IT", "ME", "MY", "NO", "OF", "ON", "OR", "SO", "TO", "UP", "US", "WE"
    ]

    public init(_ input: [Entry] = []) {
        var words: [String: String] = [:]
        var valid: [Entry] = []
        for item in input.prefix(Self.limit) {
            guard let entry = Entry(english: item.english, translation: item.translation),
                  words[entry.english.lowercased()] == nil else { continue }
            valid.append(entry)
            words[entry.english.lowercased()] = entry.translation
        }
        entries = valid
        targets = words
        let alternatives = valid.map(\.english).sorted { $0.count > $1.count }
            .map { word in
                let escaped = NSRegularExpression.escapedPattern(for: word)
                return Self.ambiguous.contains(word) ? "(?-i:\(escaped))" : escaped
            }.joined(separator: "|")
        pattern = alternatives.isEmpty ? nil : try? NSRegularExpression(
            pattern: #"(?i)(?<![\p{Latin}\p{M}0-9_])(?:\#(alternatives))(?![\p{Latin}\p{M}0-9_])"#)
    }

    func matches(in text: String) -> [(NSRange, String)] {
        guard let pattern else { return [] }
        return pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            let word = (text as NSString).substring(with: match.range).lowercased()
            guard let target = targets[word] else { return nil }
            return (match.range, target)
        }
    }

    public func preferredTranslation(for text: String) -> String? {
        guard let translation = targets[text.lowercased()] else { return nil }
        return matches(in: text).first?.0.length == text.utf16.count ? translation : nil
    }
}

/// Clean speech hesitations only on the path to translation, never in the record.
public enum MeetingTranslationInput {
    private static let aside = try! NSRegularExpression(
        pattern: #"(?i),\h*(?:u+h+m*|u+m+|erm+),\h*"#)
    private static let pauses = try! NSRegularExpression(
        pattern: #"(?i)(?:^|(?<=\s))(?:(?:u+h+m*|u+m+|erm+)\b(?![-’'])[,\h]*)+"#)
    private static let restart = try! NSRegularExpression(
        pattern: #"(?i)\b(I|we|the|a|an|our|your|they|you|it|to|and|but)(?:,?\h+\1\b)+(?!['’\-])"#)

    // The translator takes the dot of "Dr. Smith" for the end of a sentence and
    // translates the title and the name apart. Case matters: "a sales rep." ends
    // one. A street name before "St." does too.
    static let title = "Mr|Mrs|Ms|Dr|Prof|Gov|Gen|Capt|Lt|Sgt|Rev|Rep"
    private static let dottedTitle = try! NSRegularExpression(
        pattern: #"\b(?:(\#(title))|(?<!\p{Lu}\p{Ll}{1,20}\h)(St))\.(?=\h+(?:\p{Lu}|and\h+(?:\#(title))\b))"#)
    private static let senator = try! NSRegularExpression(pattern: #"\bSen\.(?=\h+\p{Lu})"#)

    private static func plainTitles(_ text: String, glossary: MeetingGlossary) -> String {
        let terms = glossary.matches(in: text).map(\.0)
        let result = NSMutableString(string: text)
        let range = NSRange(text.startIndex..., in: text)
        let edits = dottedTitle.matches(in: text, range: range).map { (NSRange(location: NSMaxRange($0.range) - 1, length: 1), "") }
            + senator.matches(in: text, range: range).map { ($0.range, "Senator") }
        for (range, replacement) in edits.sorted(by: { $0.0.location > $1.0.location })
        where !terms.contains(where: { NSIntersectionRange($0, range).length > 0 }) {
            result.replaceCharacters(in: range, with: replacement)
        }
        return result as String
    }

    // ASR sometimes spells out the whole amount, especially after "point".
    // Limit normalization to explicit units. Never infer decimals from "two six"
    // or take the tail of a larger number such as "a hundred and twenty".
    private static let small = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight",
                                "nine", "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen",
                                "sixteen", "seventeen", "eighteen", "nineteen"]
    private static let tens = ["twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety"]
    static let digit = small.prefix(10).joined(separator: "|")
    private static let spokenAmount = try! NSRegularExpression(pattern: #"""
        (?ix)\b(\#(small.joined(separator: "|"))|\#(tens.joined(separator: "|")))
        (?:[\h-](\#(digit)))?
        (?:\h+point\h+((?:\#(digit))(?:\h+(?:\#(digit))){0,5}))?
        (?=\h+(?:(?:thousand|million|billion)\h+)?(?:percent|percentage\h+points?|basis\h+points?|
            (?:US\h+|Singapore\h+)?dollars?|ringgit|yuan|euros?|business\h+days?|working\h+days?|
            hours|minutes|seconds|weeks|months|people)\b)
        """#)
    static let compoundPrefix = try! NSRegularExpression(
        pattern: #"(?i)\b(?:\#(small.joined(separator: "|"))|\#(tens.joined(separator: "|"))|[0-9]+|point|(?:hundred|thousand|million|billion)(?:\h+and)?)[ -]+$"#)

    static func digitValue(_ word: String) -> String? {
        word.count == 1 && word.allSatisfy(\.isNumber) ? word : small.prefix(10).firstIndex(of: word.lowercased()).map(String.init)
    }

    private static func amounts(_ text: String) -> String {
        let source = text as NSString
        let matches = spokenAmount.matches(in: text, range: NSRange(location: 0, length: source.length))
        guard !matches.isEmpty else { return text }
        let result = NSMutableString(string: text)
        for match in matches.reversed() {
            let prefix = NSRange(location: 0, length: match.range.location)
            guard compoundPrefix.firstMatch(in: text, range: prefix) == nil else { continue }
            func part(_ i: Int) -> String {
                match.range(at: i).location == NSNotFound ? "" : source.substring(with: match.range(at: i)).lowercased()
            }
            var value: String
            if let units = small.firstIndex(of: part(1)), part(2).isEmpty {
                value = String(units)
            } else if let multiple = tens.firstIndex(of: part(1)), part(2) != "zero" {
                value = String((multiple + 2) * 10 + (small.firstIndex(of: part(2)) ?? 0))
            } else { continue }
            if !part(3).isEmpty {
                let digits = part(3).split(whereSeparator: \.isWhitespace)
                    .compactMap { small.firstIndex(of: String($0)) }.map(String.init)
                value += "." + digits.joined()
            }
            result.replaceCharacters(in: match.range, with: value)
        }
        return result as String
    }

    public static func prepare(_ spoken: String, glossary: MeetingGlossary = MeetingGlossary()) -> String {
        let source = plainTitles(spoken, glossary: glossary)
        // A user-defined phrase may itself contain a pause word or quantity.
        guard glossary.matches(in: source).isEmpty else { return source }
        var text = aside.stringByReplacingMatches(in: source, range: NSRange(source.startIndex..., in: source),
                                                  withTemplate: " ")
        text = pauses.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                             withTemplate: "")
        text = restart.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                                withTemplate: "$1")
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.rangeOfCharacter(from: .alphanumerics) == nil ? source : amounts(cleaned)
    }
}
