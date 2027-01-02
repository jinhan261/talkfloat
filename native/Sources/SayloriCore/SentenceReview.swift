import Foundation

/// Asks a small translation model for a better version of a finished sentence
/// and decides whether to believe it. The system's translation is already on
/// screen, so every doubt is settled in its favour.
public struct SentenceReview: Sendable {
    public let prompt: String
    /// Enough tokens for a long translation, too few for a runaway one.
    public let limit: Int
    private let source: String
    private let system: String
    private let language: MeetingLanguage
    private let kept: [String]

    /// Nil when there is nothing to gain: a word or two, or not English.
    public init?(_ source: String, system: String, glossary: MeetingGlossary = MeetingGlossary()) {
        guard source.count <= 700, source.split(whereSeparator: \.isWhitespace).count >= 3,
              !Self.contains(#"\p{Han}"#, source), Self.contains(#"\p{Han}"#, system),
              glossary.preferredTranslation(for: source) == nil else { return nil }
        self.source = source
        self.system = system
        language = MeetingLanguage(source, glossary: glossary)
        // The two translators must agree on who is speaking. A name which the
        // system left in English stays that way, whether or not it was
        // recognized as one. "PM" and "UX" may be translated.
        var names: [String] = []
        let text = system as NSString
        for match in Self.latin.matches(in: system, range: NSRange(location: 0, length: text.length)) {
            let name = text.substring(with: match.range)
            if source.contains(name), !names.contains(name), name.count > 2,
               !language.terms.contains(where: { $0.source.contains(name) || $0.target.contains(name) }) { names.append(name) }
        }
        kept = names
        var lines: [String] = []
        for (word, target) in language.terms.map({ ($0.source, $0.target) }) + names.map({ ($0, $0) }) {
            let line = "\(word) 翻译成 \(target)"
            if !lines.contains(line) { lines.append(line) }
        }
        // The wording comes from the model's own documentation.
        prompt = (lines.isEmpty ? "" : "参考下面的翻译：\n" + lines.joined(separator: "\n") + "\n")
            + "将以下文本翻译为中文，注意只需要输出翻译后的结果，不要额外解释：\n\n" + source
        limit = min(320, 48 + source.count / 2)
    }

    public func accepts(_ output: String) -> Bool {
        let length = Double(output.count) / Double(max(system.count, 1))
        return Self.contains(#"\p{Han}"#, output) && !output.contains("\n") && !output.contains("翻译成")
            // Dropped or invented clauses show up as a very different length.
            && (output.count <= 12 || (0.45...2.2).contains(length))
            && kept.allSatisfy(output.contains)
            && language.preservesFacts(in: output)
            && !MeetingLanguage.joinsSpokenDigits(of: source, in: output)
            && !addsNumber(output) && !addsWord(output) && !Self.opposes(output, system) && !Self.negates(output, system)
    }

    /// A figure which neither the speaker nor the system's translation has.
    private func addsNumber(_ output: String) -> Bool {
        let known = Set(Self.figures(source) + Self.figures(system))
        let spoken = Set(source.lowercased().split { !$0.isLetter }.compactMap { MeetingTranslationInput.value(of: String($0)) })
        return Self.figures(output).contains { !known.contains($0) && !spoken.contains($0) }
    }

    /// "UX::YAML UX::" came back as "YAML::YAML UX::". Every name was still
    /// there, but an English word may not appear more often than it was said.
    private func addsWord(_ output: String) -> Bool {
        let spoken = Self.words(source), shown = Self.words(system)
        return Self.words(output).contains { $1 > max(spoken[$0] ?? 0, shown[$0] ?? 0) }
    }

    private static func words(_ text: String) -> [String: Int] {
        let text = text.folding(options: [.widthInsensitive, .caseInsensitive], locale: nil), source = text as NSString
        return word.matches(in: text, range: NSRange(location: 0, length: source.length))
            .reduce(into: [:]) { $0[source.substring(with: $1.range), default: 0] += 1 }
    }

    private static func figures(_ text: String) -> [String] {
        let folded = text.folding(options: .widthInsensitive, locale: nil)
        let source = folded as NSString
        return figure.matches(in: folded, range: NSRange(location: 0, length: source.length)).map { source.substring(with: $0.range) }
    }

    // "Too late or too little" came back as "过早或过少" every time. Facts and
    // names were all there. When the two translations point in opposite
    // directions, one of them is wrong and nobody here can tell which.
    private static let opposites = [
        ("过早|太早", "过晚|太晚|过迟|太迟"), ("提前", "推迟|延后|延期|推后"), ("之前|以前", "之后|以后"),
        ("增加|增长|增速|上升|上涨|提高|回升|上调", "减少|下降|下跌|降低|放缓|回落|下调"), ("加息", "降息"),
        ("同意|赞成|支持", "反对"), ("超过|多于|高于", "不到|少于|低于|不足"), ("最多|至多", "最少|至少")
    ]
    static func opposes(_ a: String, _ b: String) -> Bool {
        opposites.contains { first, second in
            let one = (contains(first, a), contains(second, a)), other = (contains(first, b), contains(second, b))
            return (one.0 && !one.1 && other.1 && !other.0) || (one.1 && !one.0 && other.0 && !other.1)
        }
    }

    // Words with 不, 没 or 无 which do not deny anything.
    private static let harmless = "不包括|不包含|不含|不计入|不过|不少|不久|不仅|不但|不断|不错|不同|不管|不论|无论|没问题|没错|没关系|无疑|差不多|要不|是不是|有没有|能不能|会不会|要不要|别人|特别|区别|级别|类别|分别|个别"
    static func negates(_ a: String, _ b: String) -> Bool {
        func denies(_ text: String) -> Bool {
            contains("不|没|无|未|别|勿|并非|绝非|而非", text.replacingOccurrences(of: harmless, with: "", options: .regularExpression))
        }
        return denies(a) != denies(b)
    }

    private static let latin = try! NSRegularExpression(
        pattern: #"(?<![\p{Latin}0-9])\p{Lu}[\p{Latin}\p{M}0-9&'’-]*(?:\h\p{Lu}[\p{Latin}\p{M}0-9&'’-]*)*"#)
    private static let word = try! NSRegularExpression(pattern: #"\p{Latin}[\p{Latin}\p{M}0-9]*"#)
    private static let figure = try! NSRegularExpression(pattern: #"[0-9]+(?:[.,:][0-9]+)*"#)
    private static func contains(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }
}
