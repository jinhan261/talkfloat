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

    // Retain source spans for a lossless marker round trip. A following
    // measure remains in the translation input so the sentence stays natural.
    private struct Fact: Sendable {
        let range: NSRange
        let value: String
        var identifier = false
        var measure = ""
        var excluded = false
        var minuteOfDay: Int?
    }

    private static let fact = try! NSRegularExpression(pattern: #"""
        (?ix)(?<![A-Za-z0-9])
        (?:
            (January|February|March|April|May|June|July|August|September|October|November|December)
            \s+([0-9]{1,2})(?:st|nd|rd|th)?\b(?:,\s*([0-9]{4}))?
          | (?:Monday|Tuesday|Wednesday|Thursday|Friday|Saturday|Sunday)\b
          | (?:(?:minus|negative|plus|positive)\h+)?
            (?:[-+−]?(?:USD|MYR|SGD|CNY|EUR|GBP|RM|US\$|S\$|[$€£¥]))?\h*[-+−]?
            [0-9]+(?:[.,:/\-][0-9]+)*(?:\h+(?:thousand|million|billion)\b)?
            (?:%|\h*[ap]\.?m|\h+(?:percentage\h+points?|basis\h+points?|percent|
                (?:(?:US|Singapore)\h+)?dollars?|ringgit|yuan|euros?|USD|MYR|SGD|GBP|EUR|CNY)\b)?
        )(?![0-9A-Za-z])
        """#)
    private static let measure = try! NSRegularExpression(
        pattern: #"(?i)\h+((?:business\h+|working\h+)?days?|hours?|minutes?|seconds?|weeks?|months?|people|persons?)\b"#)
    private static let exclusion = try! NSRegularExpression(pattern: #"(?i)\b(?:not|instead of|rather than)\h*$"#)
    private static let introduction = try! NSRegularExpression(
        pattern: #"(?i:\b(?:my name is|please call|please contact|please ask|please email|introducing))\h+(\p{Lu}[\p{Ll}’'\-]+(?:\h+\p{Lu}[\p{Ll}’'\-]+){1,2})(?!\p{Latin})"#)
    private static let leadingTitle = try! NSRegularExpression(
        pattern: #"(?:\#(MeetingTranslationInput.title)|Miss|Mister|Madam|Doctor|Professor|Senator)\b\.?\h*"#)
    private static let acronym = try! NSRegularExpression(
        pattern: #"(?<![\p{Latin}0-9])(?:[A-Z]{3,7}|[A-Z]{1,4}[0-9]{1,4}[A-Z]?|[A-Z]&[A-Z])(?:s)?(?![\p{Latin}0-9])"#)
    private static let months = ["january","february","march","april","may","june","july","august","september","october","november","december"]
    private static let weekdays = ["monday":"周一","tuesday":"周二","wednesday":"周三","thursday":"周四","friday":"周五","saturday":"周六","sunday":"周日"]
    private static let markers = try! NSRegularExpression(
        pattern: #"(?i)(?<![A-Za-z0-9_])T\h*F\h*Q\h*([0-9]+)\h*Q\h*Z(?![A-Za-z0-9_])"#)
    private let replacements: [Fact]
    public let input: String
    public var hasFacts: Bool { !replacements.isEmpty }
    /// Names, acronyms and glossary terms with the text they must have in Chinese.
    public let terms: [Term]
    public struct Term: Equatable, Sendable {
        public let source: String
        public let target: String
    }

    public init(_ text: String, detectNames: Bool = true, glossary: MeetingGlossary = MeetingGlossary()) {
        let ns = text as NSString
        guard text.range(of: #"(?i)T\h*F\h*Q"#, options: .regularExpression) == nil else {
            input = text
            replacements = []
            terms = []
            return
        }
        var facts = glossary.matches(in: text).map { Fact(range: $0.0, value: $0.1, identifier: true) }
        for match in Self.fact.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let raw = ns.substring(with: match.range)
            let value = raw.trimmingCharacters(in: .whitespaces)
            let local = (raw as NSString).range(of: value)
            let range = NSRange(location: match.range.location + local.location, length: local.length)
            // A full term such as "Project 42" takes precedence. A partial
            // match such as "USD" inside "USD 50" must not hide the amount.
            guard !facts.contains(where: { $0.identifier && NSIntersectionRange($0.range, range) == range }) else { continue }
            facts.removeAll { $0.identifier && NSIntersectionRange($0.range, range).length > 0 }
            if match.range(at: 1).location != NSNotFound,
               let month = Self.months.firstIndex(of: ns.substring(with: match.range(at: 1)).lowercased()) {
                let year = match.range(at: 3).location == NSNotFound ? "" : ns.substring(with: match.range(at: 3)) + "年"
                facts.append(Fact(range: range, value: "\(year)\(month + 1)月\(ns.substring(with: match.range(at: 2)))日"))
            } else {
                let translated = Self.weekdays[value.lowercased()] ?? value
                    .replacingOccurrences(of: #"(?i)^(?:minus|negative)\h+"#, with: "-", options: .regularExpression)
                    .replacingOccurrences(of: #"(?i)^(?:plus|positive)\h+"#, with: "+", options: .regularExpression)
                    .replacingOccurrences(of: #"(?i)\h+percentage\h+points?$"#, with: "个百分点", options: .regularExpression)
                    .replacingOccurrences(of: #"(?i)\h+basis\h+points?$"#, with: "个基点", options: .regularExpression)
                    .replacingOccurrences(of: #"(?i)\h+percent$"#, with: "%", options: .regularExpression)
                    .replacingOccurrences(of: " yuan", with: "元", options: .caseInsensitive)
                    .replacingOccurrences(of: " euros", with: "欧元", options: .caseInsensitive)
                    .replacingOccurrences(of: " ringgit", with: "令吉", options: .caseInsensitive)
                var item = Fact(range: range, value: translated)
                if value.lowercased().hasSuffix("m") {
                    item.minuteOfDay = Self.times(in: value).first(where: { $0.range.length == range.length })?.minutes
                }
                let end = NSMaxRange(range)
                if let match = Self.measure.firstMatch(in: text, options: .anchored,
                                                        range: NSRange(location: end, length: ns.length - end)) {
                    item.measure = ns.substring(with: match.range(at: 1)).lowercased()
                }
                item.excluded = Self.exclusion.firstMatch(in: text, range: NSRange(location: 0, length: range.location)) != nil
                facts.append(item)
            }
        }
        func addIdentifier(_ range: NSRange) {
            guard !facts.contains(where: { NSIntersectionRange($0.range, range).length > 0 }) else { return }
            facts.append(Fact(range: range, value: ns.substring(with: range), identifier: true))
        }
        // Translate the title. Only the name itself must stay as it is.
        func addName(_ range: NSRange) {
            let title = Self.leadingTitle.firstMatch(in: text, options: .anchored, range: range)?.range.length ?? 0
            if range.length > title {
                addIdentifier(NSRange(location: range.location + title, length: range.length - title))
            }
        }
        let full = NSRange(location: 0, length: ns.length)
        // Do not treat shouted sentences or emphasized negations as acronyms.
        if text.contains(where: \.isLowercase) {
            for match in Self.acronym.matches(in: text, range: full) {
                let word = ns.substring(with: match.range)
                if !["THE","AND","NOT","FOR","ARE","ALL","YES","BUT","OUR","YOU","THIS","THAT","MUST","NEVER"].contains(word) {
                    addIdentifier(match.range)
                }
            }
        }
        if detectNames && text.contains(where: \.isUppercase) {
            for match in Self.introduction.matches(in: text, range: full) {
                addName(match.range(at: 1))
            }
            let tagger = NLTagger(tagSchemes: [.nameType])
            tagger.string = text
            let all = text.startIndex..<text.endIndex
            tagger.setLanguage(.english, range: all)
            tagger.enumerateTags(in: all, unit: .word, scheme: .nameType, options: [.omitWhitespace, .omitPunctuation, .joinNames]) { tag, span in
                if tag == .personalName { addName(NSRange(span, in: text)) }
                return true
            }
        }
        facts.sort { $0.range.location < $1.range.location }
        terms = facts.filter(\.identifier).map { Term(source: ns.substring(with: $0.range), target: $0.value) }
        let result = NSMutableString(string: text)
        for (i, fact) in facts.enumerated().reversed() {
            result.replaceCharacters(in: fact.range, with: "TFQ\(i)QZ")
        }
        input = result as String
        replacements = facts
    }

    /// Give natural word order and normal date/time inflection priority.
    /// Only retry a sentence if its final English facts cannot be reconciled.
    public func preservesFacts(in translation: String, checkIdentifiers: Bool = true) -> Bool {
        guard hasFacts else { return true }
        let folded = translation.folding(options: .widthInsensitive, locale: nil).lowercased()
            .replacingOccurrences(of: "星期", with: "周")
            .replacingOccurrences(of: "礼拜", with: "周")
            .replacingOccurrences(of: "周天", with: "周日")
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: #"百分之\h*([负正+\-−]?[零〇一二两三四五六七八九十百千点0-9.]+)"#,
                                  with: "$1%", options: .regularExpression)
        // Check explicit AM/PM as one fact. A meeting time must not also
        // provide a missing number elsewhere in the same translation.
        var remainder = folded
        if replacements.contains(where: { $0.minuteOfDay != nil }) {
            var times = Self.times(in: folded)
            let text = NSMutableString(string: folded)
            var consumed = [NSRange]()
            for item in replacements {
                guard let minutes = item.minuteOfDay else { continue }
                guard let index = times.firstIndex(where: {
                    $0.minutes == minutes && $0.excluded == item.excluded
                }) else { return false }
                consumed.append(times.remove(at: index).range)
            }
            for span in consumed.sorted(by: { $0.location > $1.location }) {
                text.replaceCharacters(in: span, with: " ")
            }
            remainder = text as String
        }
        let normalized = Self.normalizeDates(Self.expandCounts(remainder))
        var found = Self.numbers(in: normalized)
        var identifiers = folded
        for replacement in replacements {
            if replacement.minuteOfDay != nil { continue }
            let fact = Self.normalizeDates(replacement.value.lowercased())
            if replacement.identifier {
                guard checkIdentifiers else { continue }
                // "Ann" must not match "annual". Preserve Chinese text on
                // either side, but consume a name or acronym only once.
                let word = fact.replacingOccurrences(of: "’", with: "'")
                let escaped = word.split(whereSeparator: \.isWhitespace).map {
                    NSRegularExpression.escapedPattern(for: String($0))
                }.joined(separator: #"\h+"#)
                if let span = identifiers.range(of: #"(?<![\p{Latin}0-9_])\#(escaped)(?![\p{Latin}0-9_])"#,
                                                options: .regularExpression) {
                    identifiers.replaceSubrange(span, with: " ")
                } else if let quarter = ["q1":"一", "q2":"二", "q3":"三", "q4":"四"][word],
                          let span = identifiers.range(of: "第?\(quarter)季度", options: .regularExpression) {
                    identifiers.replaceSubrange(span, with: " ")
                } else { return false }
                continue
            }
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
            for number in Self.numbers(in: fact + " " + replacement.measure) {
                guard let index = found.firstIndex(where: {
                    $0.key == number.key && $0.excluded == replacement.excluded
                }) else { return false }
                found.remove(at: index)
            }
        }
        return true
    }

    // Someone says "two point six" and "point" gets lost. The translator then
    // writes 26. Which one was meant is unknown, so this only asks the reader
    // to check. A list or a phone number is longer and stays out of it.
    private static let spokenDigits: NSRegularExpression = {
        let digit = "(?:\(MeetingTranslationInput.digit)|[0-9])"
        return try! NSRegularExpression(
            pattern: #"(?i)(?<![\w.,:/-])\#(digit)(?:\h+\#(digit))+(?![\w]|[.,:/-][0-9])"#)
    }()
    public static func joinsSpokenDigits(of source: String, in translation: String) -> Bool {
        let text = source as NSString
        return spokenDigits.matches(in: source, range: NSRange(location: 0, length: text.length)).contains { match in
            let words = text.substring(with: match.range).split(whereSeparator: \.isWhitespace).map(String.init)
            let prefix = NSRange(location: 0, length: match.range.location)
            guard words.count <= 3,
                  MeetingTranslationInput.compoundPrefix.firstMatch(in: source, range: prefix) == nil else { return false }
            let number = words.compactMap(MeetingTranslationInput.digitValue).joined()
            func written(in text: String) -> Bool {
                text.range(of: #"(?<![0-9.,])\#(number)(?![0-9]|[.,][0-9])"#, options: .regularExpression) != nil
            }
            let folded = translation.folding(options: .widthInsensitive, locale: nil)
            return !number.hasPrefix("0") && written(in: expandCounts(folded)) && !written(in: source)
        }
    }

    private static let clock = try! NSRegularExpression(pattern: #"""
        (?ix)(?<![0-9a-z])(?<![0-9]:)
        (凌晨|午夜|上午|早上|清晨|中午|下午|傍晚|晚上)?\h*
        ([0-9]{1,2}|[零〇一二两三四五六七八九十]{1,3})\h*
        (?: :\h*([0-5][0-9]) | [点时](?:钟|半|\h*([0-9]{1,2}|[零〇一二两三四五六七八九十]{1,3})分?)?
          | (?=[ap]\.?m(?![a-z])) )
        (?:\h*([ap])\.?m(?![a-z]))?(?![0-9:])
        """#)

    private static func times(in text: String) -> [(range: NSRange, minutes: Int, excluded: Bool)] {
        let ns = text as NSString
        return clock.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            func part(_ index: Int) -> String {
                let span = match.range(at: index)
                return span.location == NSNotFound ? "" : ns.substring(with: span)
            }
            let period = part(1) + part(5).lowercased()
            let rawMinute = part(3) + part(4)
            let minute = rawMinute.isEmpty ? (part(0).contains("半") ? 30 : 0)
                : (Int(rawMinute) ?? chineseCount(rawMinute) ?? -1)
            guard var hour = Int(part(2)) ?? chineseCount(part(2)),
                  (0...23).contains(hour), (0...59).contains(minute) else { return nil }
            if !part(5).isEmpty && !(1...12).contains(hour) { return nil }
            switch period {
            case "上午", "早上", "清晨", "凌晨", "午夜", "a":
                guard hour <= 12 else { return nil }
                hour %= 12
            case "中午":
                if hour == 1 { hour = 13 }
                guard (11...13).contains(hour) else { return nil }
            case "晚上" where hour == 12: hour = 0
            case "下午", "傍晚", "晚上", "p":
                guard hour > 0 else { return nil }
                if hour < 12 { hour += 12 }
            case "": break
            default: return nil
            }
            let excluded = denied.firstMatch(in: text, range: NSRange(location: 0, length: match.range.location)) != nil
            return (match.range, hour * 60 + minute, excluded)
        }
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

    // Parse only measured Chinese counts, never words such as 周三 or 张三.
    // Keep unsupported colloquial forms (e.g. 一百二) out of the match.
    private static let count = try! NSRegularExpression(
        pattern: #"(?<![周0-9零〇一二两三四五六七八九十百千万亿])(?:([零〇一二两三四五六七八九十百千]{1,9})万)?([零〇一二两三四五六七八九十百千]{1,9})(?:点([零〇一二三四五六七八九]{1,9}))?(?=天|工作日|日|号|月|年|周|个|人|位|名|家|次|小时|分钟|秒|点(?![零〇一二两三四五六七八九])|美元|欧元|元|令吉|新加坡元|英镑|万|亿|%|基点)"#)
    private static func chineseCount(_ text: String) -> Int? {
        var total = 0, lastUnit = 10_000
        var digit: Int?
        var zero = false
        for character in text {
            if let unit = ["千": 1000, "百": 100, "十": 10][String(character)] {
                guard unit < lastUnit, digit != nil || (total == 0 && unit == 10) else { return nil }
                total += (digit ?? 1) * unit
                digit = nil
                zero = false
                lastUnit = unit
            } else {
                guard digit == nil, let value = character == "两" ? 2 : character.wholeNumberValue else { return nil }
                if value == 0 { zero = true } else { digit = value }
            }
        }
        guard total == 0 || digit == nil || lastUnit == 10 || zero else { return nil }
        return total + (digit ?? 0)
    }

    private static func expandCounts(_ text: String) -> String {
        let result = NSMutableString(string: text)
        for match in count.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            let units = result.substring(with: match.range(at: 2))
            guard var integer = chineseCount(units) else { continue }
            if match.range(at: 1).location != NSNotFound {
                guard integer >= 1000 || units.hasPrefix("零"),
                      let high = chineseCount(result.substring(with: match.range(at: 1))) else { continue }
                integer += high * 10_000
            }
            var value = String(integer)
            if match.range(at: 3).location != NSNotFound {
                let fraction = result.substring(with: match.range(at: 3))
                value += "." + fraction.compactMap(\.wholeNumberValue).map(String.init).joined()
            }
            result.replaceCharacters(in: match.range, with: value)
        }
        return result as String
    }

    // Keep signs, amounts and units together so a different dollar amount in
    // the same sentence cannot supply a missing currency or percentage.
    private static let unit = #"us\$|usd|us dollars?|dollars?|美元|美金|\$|myr|rm|ringgit|令吉|马币|sgd|s\$|singapore dollars?|新加坡元|新元|新币|cny|yuan|人民币|元|¥|eur|euros?|欧元|€|gbp|英镑|£|%"#
    private static let counter = #"business days?|working days?|days?|个?工作日|天|日|hours?|个?小时|minutes?|分钟|seconds?|秒钟?|weeks?|个?周|months?|个月|people|persons?|个?人|名|位|个百分点|个?基点"#
    private static let numeric = try! NSRegularExpression(
        pattern: #"(?<![a-z0-9])([-+−负正]?)(?:(\#(unit))\h*([-+−负正]?))?([0-9]+(?:\.[0-9]+)?)(?:\h*(thousand|million|billion|百万|千万|十亿|万|亿|千|百))?(?:\h*(\#(unit)|\#(counter)))?"#)
    private static let powers: [String: Int16] = [
        "thousand": 3, "million": 6, "billion": 9, "万": 4, "百万": 6, "千万": 7, "亿": 8, "十亿": 9, "千": 3, "百": 2
    ]
    private static let denied = try! NSRegularExpression(pattern: #"(?:不是|而非|并非|不为|不要|并不是说|而不是说)\h*$"#)
    private static func unitKey(_ value: String) -> String {
        switch value {
        case "us$", "usd", "$", "dollar", "dollars", "us dollar", "us dollars", "美金": return "美元"
        case "rm", "ringgit", "myr", "马币": return "令吉"
        case "s$", "sgd", "singapore dollar", "singapore dollars", "新元", "新币": return "新加坡元"
        case "yuan", "人民币", "cny", "¥": return "元"
        case "eur", "euro", "euros", "€": return "欧元"
        case "gbp", "£": return "英镑"
        case "business day", "business days", "working day", "working days", "个工作日": return "工作日"
        case "day", "days", "日": return "天"
        case "hour", "hours", "个小时": return "小时"
        case "minute", "minutes": return "分钟"
        case "second", "seconds", "秒钟": return "秒"
        case "week", "weeks", "个周": return "周"
        case "month", "months": return "个月"
        case "people", "person", "persons", "位", "名", "个人": return "人"
        case "基点": return "个基点"
        default: return value
        }
    }

    private struct NumberFact {
        let key: String
        let excluded: Bool
        let display: String?
        var unit = ""
    }

    private static func numbers(in text: String) -> [NumberFact] {
        let text = text.replacingOccurrences(of: #"(?<=\d)[,，](?=\d{3}(?:\D|$))"#, with: "", options: .regularExpression)
        let ns = text as NSString
        return numeric.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { match in
            func part(_ index: Int) -> String {
                let range = match.range(at: index)
                return range.location == NSNotFound ? "" : ns.substring(with: range)
            }
            let excluded = denied.firstMatch(in: text, range: NSRange(location: 0, length: match.range.location)) != nil
            let sign = (part(1) + part(3)).replacingOccurrences(of: "−", with: "-")
                .replacingOccurrences(of: "负", with: "-").replacingOccurrences(of: "正", with: "+")
            let prefix = unitKey(part(2)), suffix = unitKey(part(6))
            let unit = prefix == suffix ? prefix : prefix + suffix
            let token = part(4), power = powers[part(5)] ?? 0
            // Decimal avoids floating-point rounding. Retain leading zeros on
            // identifiers and compare unusually long literals exactly.
            var scaled = Decimal()
            guard token.utf8.count <= 36, !token.hasPrefix("0") || token.count == 1 || token.hasPrefix("0."),
                  var value = Decimal(string: token, locale: Locale(identifier: "en_US_POSIX")),
                  NSDecimalMultiplyByPowerOf10(&scaled, &value, power, .plain) == .noError else {
                return NumberFact(key: "\(unit)\(sign)\(token)e\(power)", excluded: excluded, display: nil)
            }
            var display: String?
            if match.range.length == ns.length, !unit.isEmpty || power > 0 {
                let amount = scaled >= 100_000_000 ? "\(scaled / 100_000_000)亿"
                    : scaled >= 10_000 ? "\(scaled / 10_000)万" : "\(scaled)"
                display = sign + amount + unit
            }
            return NumberFact(key: "\(unit)\(sign)\(scaled)", excluded: excluded, display: display, unit: unit)
        }
    }

    /// Never display guessed or mangled markers. A failed round trip is
    /// retried as an ordinary full sentence, with the source alongside it.
    public func restoring(_ translated: String) -> String? {
        restore(translated, localize: false)
    }

    /// Only use this for a retry when the original translation failed validation.
    public func restoringChinese(_ translated: String) -> String? {
        guard hasFacts else { return translated }
        let masked = Self.markers.stringByReplacingMatches(in: input, range: NSRange(input.startIndex..., in: input), withTemplate: "")
        if masked.contains(where: \.isLetter),
           translated.range(of: #"\p{Han}"#, options: .regularExpression) == nil { return nil }
        guard let restored = restore(translated, localize: true),
              preservesFacts(in: restored) else { return nil }
        return restored
    }

    private static let extraUnit = try! NSRegularExpression(
        pattern: #"(?i)\h*(\#(unit)|个百分点|个?基点|[万亿千])"#)

    private func restore(_ translated: String, localize: Bool) -> String? {
        guard hasFacts else { return translated }
        let result = NSMutableString(string: translated)
        let matches = Self.markers.matches(in: translated, range: NSRange(location: 0, length: result.length))
        var used = Set<Int>()
        for match in matches.reversed() {
            let digits = result.substring(with: match.range(at: 1))
            guard let i = Int(digits), String(i) == digits,
                  replacements.indices.contains(i), used.insert(i).inserted else { return nil }
            let fact = replacements[i]
            var value = fact.value
            var range = match.range
            if localize, let minutes = fact.minuteOfDay {
                value = String(format: "%02d:%02d", minutes / 60, minutes % 60)
            } else if localize, !fact.identifier,
               let number = Self.numbers(in: value.lowercased()).first, let localized = number.display {
                value = localized
                // Translators sometimes repeat a unit directly after a
                // marker. Collapse an exact duplicate, reject a contradiction.
                let end = NSMaxRange(range)
                if !number.unit.isEmpty,
                   let extra = Self.extraUnit.firstMatch(in: result as String, options: .anchored,
                                                         range: NSRange(location: end, length: result.length - end)) {
                    let suffix = result.substring(with: extra.range(at: 1)).lowercased()
                    guard Self.unitKey(suffix) == number.unit else { return nil }
                    range.length += extra.range.length
                }
            }
            result.replaceCharacters(in: range, with: value)
        }
        let restored = result as String
        guard used.count == replacements.count,
              restored.range(of: #"(?i)T\h*F\h*Q|[0-9]\h*Q\h*Z"#, options: .regularExpression) == nil else { return nil }
        return restored
    }

    /// Full English clauses retain punctuation, currency and dates. Chinese
    /// spans and their punctuation are left verbatim.
    public static func englishRanges(in text: String, glossary: MeetingGlossary = MeetingGlossary()) -> [NSRange] {
        let range = NSRange(text.startIndex..., in: text)
        return clauses.matches(in: text, range: range).compactMap {
            let words = (text as NSString).substring(with: $0.range)
            let phrase = words.trimmingCharacters(in: .whitespacesAndNewlines)
            guard phrase.range(of: #"\p{Latin}"#, options: .regularExpression) != nil else { return nil }
            // A standalone identifier in a Mandarin sentence should remain
            // intact. Still translate English clauses containing the same code.
            if Self.codes.firstMatch(in: phrase, range: NSRange(phrase.startIndex..., in: phrase)) != nil,
               glossary.matches(in: phrase).isEmpty {
                return nil
            }
            let local = (words as NSString).range(of: phrase)
            return NSRange(location: $0.range.location + local.location, length: local.length)
        }
    }
    private static let codes = try! NSRegularExpression(
        pattern: #"^(?:[A-Z][A-Z0-9]{1,6}|[A-Z]&[A-Z])(?:\h*[,/&]\h*(?:[A-Z][A-Z0-9]{1,6}|[A-Z]&[A-Z]))*[.,!?;:]?$"#)
    private static let clauses = try! NSRegularExpression(pattern: #"[\p{Latin}\p{M}0-9’'.,:;!?%$€£¥()/+&−–\-\h]+"#)
}
