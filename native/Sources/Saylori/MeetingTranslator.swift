import Foundation
import Translation
import SayloriCore

@MainActor protocol EnglishTranslationService {
    func chinese(_ input: String) async throws -> String
    func cancel()
}

extension TranslationSession: EnglishTranslationService {
    func chinese(_ input: String) async throws -> String {
        try await translate(input).targetText
    }
}

/// One translation session per channel. Keep the draft cache separate from the
/// final fact check, including when a draft becomes final without changing text.
@MainActor final class MeetingTranslator {
    let glossary: MeetingGlossary
    private let session: any EnglishTranslationService
    private var natural: (input: String, output: String)?

    init(glossary: MeetingGlossary, session: (any EnglishTranslationService)? = nil) {
        self.glossary = glossary
        self.session = session ?? TranslationSession(installedSource: Locale.Language(identifier: "en"),
            target: Locale.Language(identifier: "zh-Hans"), preferredStrategy: .lowLatency)
    }

    /// The first request after a quiet period also loads the system's language
    /// model. Spend that time before anyone speaks. The outcome does not matter:
    /// the first real sentence reports its own errors.
    func warm() async {
        _ = try? await session.chinese("Hello.")
    }

    func cancel() {
        natural = nil
        session.cancel()
    }

    struct Result: Equatable {
        let text: String
        let checkSource: Bool

        init(_ text: String, checkSource: Bool = false) {
            self.text = text
            self.checkSource = checkSource
        }
    }

    /// The system translator leaves a space after each Chinese full stop, and
    /// two marks where the English had an aside.
    static func tidy(_ text: String) -> String {
        text.replacingOccurrences(of: #"(?<=[，。！？；：])\h+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"[，；]+(?=[。！？])|(?<=。)。+"#, with: "", options: .regularExpression)
    }

    func translate(_ text: String, mixed: Bool, final: Bool) async throws -> Result {
        let result = try await spoken(text, mixed: mixed, final: final)
        return Result(Self.tidy(result.text), checkSource: result.checkSource)
    }

    /// A better version of a finished sentence, or nil to keep the current one.
    func refine(_ text: String, current: Result, with service: any SentenceTranslationService) async -> Result? {
        let input = MeetingTranslationInput.prepare(text, glossary: glossary)
        guard let review = await Task.detached(priority: .userInitiated, operation: { [glossary] in
            SentenceReview(input, system: current.text, glossary: glossary)
        }).value, !Task.isCancelled,
              let answer = try? await service.answer(review.prompt, limit: review.limit) else { return nil }
        let better = Result(Self.tidy(answer))
        let accepted = await Task.detached(priority: .userInitiated) { review.accepts(better.text) }.value
        TestDiagnostics.record("sentence-review", ["source": input, "system": current.text, "text": better.text, "accepted": accepted])
        return accepted && better != current ? better : nil
    }

    private func spoken(_ text: String, mixed: Bool, final: Bool) async throws -> Result {
        guard mixed, text.range(of: #"\p{Han}"#, options: .regularExpression) != nil else {
            return try await english(text, final: final)
        }
        let source = text as NSString
        let result = NSMutableString(string: text)
        var checkSource = false
        for range in MeetingLanguage.englishRanges(in: text, glossary: glossary).reversed() {
            try Task.checkCancellation()
            let translated = try await english(source.substring(with: range), final: final)
            result.replaceCharacters(in: range, with: translated.text)
            checkSource = checkSource || translated.checkSource
        }
        return Result(result as String, checkSource: checkSource)
    }

    private func english(_ text: String, final: Bool) async throws -> Result {
        let input = MeetingTranslationInput.prepare(text, glossary: glossary)
        if let exact = glossary.preferredTranslation(for: input) { return Result(exact) }
        let output: String
        if let cached = natural, cached.input == input {
            output = cached.output
        } else {
            output = try await session.chinese(input)
            natural = (input, output)
        }
        guard final else { return Result(output) }
        func checked(_ text: String, unresolved: Bool = false) -> Result {
            Result(text, checkSource: unresolved || MeetingLanguage.joinsSpokenDigits(of: input, in: text))
        }
        try Task.checkCancellation()
        let retry = await Task.detached(priority: .userInitiated) { [glossary] () -> MeetingLanguage? in
            let plan = MeetingLanguage(input, glossary: glossary)
            return plan.preservesFacts(in: output) ? nil : plan
        }.value
        guard let retry else { return checked(output) }
        try Task.checkCancellation()
        do {
            let marked = try await session.chinese(retry.input)
            let restored = await Task.detached(priority: .userInitiated) {
                retry.restoringChinese(marked)
            }.value
            if let restored { return checked(restored) }
        } catch is CancellationError { throw CancellationError() }
        catch { /* Keep the unmarked translation and flag unresolved values below. */ }
        try Task.checkCancellation()
        // A translated name alone is not a reason to interrupt reading.
        let unresolved = await Task.detached(priority: .userInitiated) {
            !retry.preservesFacts(in: output, checkIdentifiers: false)
        }.value
        return checked(output, unresolved: unresolved)
    }
}
