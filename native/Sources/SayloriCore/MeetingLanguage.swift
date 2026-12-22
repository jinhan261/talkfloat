import Foundation
import NaturalLanguage

/// Keep exact source facts through the local English-to-Chinese translation.
/// The recognizer's unmodified input remains available for comparison.
public struct MeetingLanguage: Sendable {
    public static let speechContext = [
        "meeting", "deadline", "budget", "invoice", "amount", "percent", "percentage points",
        "thousand", "million", "billion", "US dollars", "ringgit", "Singapore dollars", "yuan",
        "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday",
        "January", "February", "March", "April", "May", "June", "July", "August",
        "September", "October", "November", "December"
    ]

    private static let fact = try! NSRegularExpression(
        pattern: #"(?ix)(?<![A-Za-z0-9])(?:(January|February|March|April|May|June|July|August|September|October|November|December)\s+([0-9]{1,2})(?:st|nd|rd|th)?\b(?:,\s*([0-9]{4}))?|(?:Monday|Tuesday|Wednesday|Thursday|Friday|Saturday|Sunday)\b|(?:[-+−]?(?:USD|MYR|SGD|CNY|EUR|GBP|RM|US\$|[$€£¥]))?\h*[-+−]?[0-9]+(?:[.,:/\-][0-9]+)*(?:\h+(?:thousand|million|billion)\b)?(?:%|\h+(?:a\.?m\.?|p\.?m\.?|percent|dollars?|ringgit|yuan|euros?|USD|MYR|SGD)\b)?)(?![0-9A-Za-z])"#)
    private static let months = ["january","february","march","april","may","june","july","august","september","october","november","december"]
    private static let weekdays = ["monday":"周一","tuesday":"周二","wednesday":"周三","thursday":"周四","friday":"周五","saturday":"周六","sunday":"周日"]
    private static let markers = try! NSRegularExpression(pattern: #"(?i)TFQ\s*([0-9]+)\s*QZ"#)
    private let replacements: [String]
    public let input: String
    public var hasFacts: Bool { !replacements.isEmpty }

    public init(_ text: String, detectNames: Bool = true) {
        let ns = text as NSString
        guard !text.localizedCaseInsensitiveContains("TFQ") else {
            input = text
            replacements = []
            return
        }
        var facts: [(NSRange, String)] = []
        for match in Self.fact.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let raw = ns.substring(with: match.range)
            let value = raw.trimmingCharacters(in: .whitespaces)
            let local = (raw as NSString).range(of: value)
            let range = NSRange(location: match.range.location + local.location, length: local.length)
            if match.range(at: 1).location != NSNotFound,
               let month = Self.months.firstIndex(of: ns.substring(with: match.range(at: 1)).lowercased()) {
                let year = match.range(at: 3).location == NSNotFound ? "" : ns.substring(with: match.range(at: 3)) + "年"
                facts.append((range, "\(year)\(month + 1)月\(ns.substring(with: match.range(at: 2)))日"))
            } else {
                let translated = Self.weekdays[value.lowercased()] ?? value
                    .replacingOccurrences(of: " percent", with: "%", options: .caseInsensitive)
                    .replacingOccurrences(of: " yuan", with: "元", options: .caseInsensitive)
                    .replacingOccurrences(of: " euros", with: "欧元", options: .caseInsensitive)
                    .replacingOccurrences(of: " ringgit", with: "令吉", options: .caseInsensitive)
                facts.append((range, translated))
            }
        }
        if detectNames && text.contains(where: \.isUppercase) {
            let tagger = NLTagger(tagSchemes: [.nameType])
            tagger.string = text
            let all = text.startIndex..<text.endIndex
            tagger.setLanguage(.english, range: all)
            tagger.enumerateTags(in: all, unit: .word, scheme: .nameType, options: [.omitWhitespace, .omitPunctuation, .joinNames]) { tag, span in
                let range = NSRange(span, in: text)
                if tag == .personalName, !facts.contains(where: { NSIntersectionRange($0.0, range).length > 0 }) {
                    facts.append((range, String(text[span])))
                }
                return true
            }
        }
        facts.sort { $0.0.location < $1.0.location }
        let result = NSMutableString(string: text)
        for (i, fact) in facts.enumerated().reversed() {
            result.replaceCharacters(in: fact.0, with: "TFQ\(i)QZ")
        }
        input = result as String
        replacements = facts.map { $0.1 }
    }

    /// Give natural word order and normal date/time inflection priority.
    /// Only retry a sentence if its final English facts cannot be reconciled.
    public func preservesFacts(in translation: String) -> Bool {
        guard hasFacts else { return true }
        let normalized = Self.normalizeDates(Self.expandCounts(translation.lowercased()
            .replacingOccurrences(of: "星期", with: "周")
            .replacingOccurrences(of: "礼拜", with: "周")
            .replacingOccurrences(of: "周天", with: "周日")
            .replacingOccurrences(of: "％", with: "%")))
        var found = Self.numbers(in: normalized)
        for replacement in replacements {
            let fact = Self.normalizeDates(replacement.lowercased())
            if !fact.contains(where: { $0.isASCII && $0.isNumber }) || fact.contains("月") {
                guard normalized.contains(fact) else { return false }
            }
            let full = NSRange(fact.startIndex..., in: fact)
            if Self.interval.firstMatch(in: fact, range: full)?.range == full {
                let ranges = Self.interval.matches(in: normalized, range: NSRange(normalized.startIndex..., in: normalized))
                let text = normalized as NSString
                guard ranges.contains(where: {
                    text.substring(with: $0.range(at: 1)) + "-" + text.substring(with: $0.range(at: 2)) == fact
                }) else { return false }
            }
            for number in Self.numbers(in: fact) {
                guard let index = found.firstIndex(of: number) else { return false }
                found.remove(at: index)
            }
        }
        return true
    }

    // Reordering complete facts is fine, but keep a simple range together
    // and in order, even when a hyphen becomes “至” or “到”.
    private static let interval = try! NSRegularExpression(
        pattern: #"(?<![0-9.])([0-9]+(?:\.[0-9]+)?)\h*[-–—~～至到]\h*([0-9]+(?:\.[0-9]+)?)(?![0-9]|\.[0-9])"#)

    // A date must still be a date with the same year, month and day. Comparing
    // just the three numbers would also accept a swapped month and day.
    private static let date = try! NSRegularExpression(
        pattern: #"(?<![0-9])([0-9]{4})\h*[-/年]\h*0?([1-9]|1[0-2])\h*[-/月]\h*0?([1-9]|[12][0-9]|3[01])(?![0-9])[日号]?"#)
    private static func normalizeDates(_ text: String) -> String {
        date.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "$1年$2月$3日")
    }

    // Only read small Chinese numerals next to a measure or a time unit. A
    // weekday, name or the tail of a longer number must not supply a missing 3.
    private static let count = try! NSRegularExpression(
        pattern: #"(?<![周0-9零〇一二两三四五六七八九十百千万亿])(?:[一二三四五六七八九]?十[一二三四五六七八九]?|[零〇一二两三四五六七八九])(?=天|日|号|月|年|周|个|人|位|名|家|次|小时|分钟|秒|点(?![零〇一二两三四五六七八九])|美元|欧元|元|令吉|万|亿|%)"#)
    private static func expandCounts(_ text: String) -> String {
        let result = NSMutableString(string: text)
        for match in count.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            let word = result.substring(with: match.range)
            if let ten = word.firstIndex(of: "十") {
                let tens = word[..<ten].first?.wholeNumberValue ?? 1
                let ones = word[word.index(after: ten)...].first?.wholeNumberValue ?? 0
                result.replaceCharacters(in: match.range, with: String(10 * tens + ones))
            } else if let value = word == "两" ? 2 : word.first?.wholeNumberValue {
                result.replaceCharacters(in: match.range, with: String(value))
            }
        }
        return result as String
    }

    // Keep signs, amounts and units together so a different dollar amount in
    // the same sentence cannot supply a missing currency or percentage.
    private static let unit = #"us\$|usd|dollars?|美元|美金|\$|myr|rm|ringgit|令吉|sgd|新加坡元|新元|cny|yuan|人民币|元|¥|eur|euros?|欧元|€|gbp|英镑|£|百分之|%"#
    private static let numeric = try! NSRegularExpression(
        pattern: #"(?<![0-9])([-+−负正]?)(?:(\#(unit))\h*([-+−负正]?))?([0-9]+(?:\.[0-9]+)?)(?:\h*(thousand|million|billion|百万|千万|十亿|万|亿))?(?:\h*(\#(unit)))?"#)
    private static let powers: [String: Int16] = [
        "thousand": 3, "million": 6, "billion": 9, "万": 4, "百万": 6, "千万": 7, "亿": 8, "十亿": 9
    ]
    private static func unitKey(_ value: String) -> String {
        switch value {
        case "us$", "usd", "dollar", "dollars", "美元", "美金": return "$"
        case "rm", "ringgit", "令吉": return "myr"
        case "新加坡元", "新元": return "sgd"
        case "yuan", "人民币", "元", "¥": return "cny"
        case "eur", "euro", "euros", "欧元": return "€"
        case "gbp", "英镑": return "£"
        case "百分之": return "%"
        default: return value
        }
    }

    private static func numbers(in text: String) -> [String] {
        let text = text.replacingOccurrences(of: #"(?<=\d)[,，](?=\d{3}(?:\D|$))"#, with: "", options: .regularExpression)
        let ns = text as NSString
        return numeric.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { match in
            func part(_ index: Int) -> String {
                let range = match.range(at: index)
                return range.location == NSNotFound ? "" : ns.substring(with: range)
            }
            let sign = (part(1) + part(3)).replacingOccurrences(of: "−", with: "-")
                .replacingOccurrences(of: "负", with: "-").replacingOccurrences(of: "正", with: "+")
            let prefix = unitKey(part(2)), suffix = unitKey(part(6))
            let unit = prefix == suffix ? prefix : prefix + suffix
            let token = part(4), power = powers[part(5)] ?? 0
            // Decimal avoids floating-point rounding. Retain leading zeros on
            // identifiers and compare unusually long literals exactly.
            guard token.utf8.count <= 36, !token.hasPrefix("0") || token.count == 1 || token.hasPrefix("0."),
                  var value = Decimal(string: token, locale: Locale(identifier: "en_US_POSIX")) else {
                return "\(unit)\(sign)\(token)e\(power)"
            }
            var scaled = Decimal()
            guard NSDecimalMultiplyByPowerOf10(&scaled, &value, power, .plain) == .noError else {
                return "\(unit)\(sign)\(token)e\(power)"
            }
            return "\(unit)\(sign)\(scaled)"
        }
    }

    /// Never display guessed or mangled markers. A failed round trip is
    /// retried as an ordinary full sentence, with the source alongside it.
    public func restoring(_ translated: String) -> String? {
        guard hasFacts else { return translated }
        let result = NSMutableString(string: translated)
        let matches = Self.markers.matches(in: translated, range: NSRange(location: 0, length: result.length))
        var used = Set<Int>()
        for match in matches.reversed() {
            guard let i = Int(result.substring(with: match.range(at: 1))),
                  replacements.indices.contains(i), used.insert(i).inserted else { return nil }
            result.replaceCharacters(in: match.range, with: replacements[i])
        }
        guard used.count == replacements.count, !(result as String).localizedCaseInsensitiveContains("TFQ") else { return nil }
        return result as String
    }

    /// Full English clauses retain punctuation, currency and dates. Chinese
    /// spans and their punctuation are left verbatim.
    public static func englishRanges(in text: String) -> [NSRange] {
        let range = NSRange(text.startIndex..., in: text)
        return clauses.matches(in: text, range: range).compactMap {
            let words = (text as NSString).substring(with: $0.range)
            let phrase = words.trimmingCharacters(in: .whitespacesAndNewlines)
            guard phrase.range(of: "[A-Za-z]", options: .regularExpression) != nil else { return nil }
            let local = (words as NSString).range(of: phrase)
            return NSRange(location: $0.range.location + local.location, length: local.length)
        }
    }
    private static let clauses = try! NSRegularExpression(pattern: #"[A-Za-z0-9’'.,:;!?%$€£¥()/+−–\-\h]+"#)
}
