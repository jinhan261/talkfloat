import XCTest
import SayloriCore
@testable import TalkFloat

@MainActor private final class ScriptedTranslation: EnglishTranslationService {
    var inputs: [String] = []
    var responses: [String]
    init(_ responses: [String]) { self.responses = responses }
    func chinese(_ input: String) async throws -> String {
        inputs.append(input)
        guard !responses.isEmpty else { throw CocoaError(.fileReadUnknown) }
        return responses.removeFirst()
    }
    func cancel() {}
}

@MainActor final class MeetingTranslatorTests: XCTestCase {
    func testFinalAlwaysValidatesIdenticalDraftAndUsesOnlyOneRetry() async throws {
        let service = ScriptedTranslation(["预算是1200万美元。", "预算是TFQ0QZ。"])
        let translator = MeetingTranslator(glossary: .init(), session: service)
        let source = "Um, the budget is $1.2 million."
        let draft = try await translator.translate(source, mixed: false, final: false)
        let final = try await translator.translate(source, mixed: false, final: true)
        XCTAssertEqual(draft.text, "预算是1200万美元。")
        XCTAssertFalse(final.checkSource)
        XCTAssertEqual(final.text, "预算是120万美元。")
        XCTAssertEqual(service.inputs, ["the budget is $1.2 million.", "the budget is TFQ0QZ."])
    }

    func testWarmingUpNeverFailsOrAnswersARealSentence() async throws {
        let offline = MeetingTranslator(glossary: .init(), session: ScriptedTranslation([]))
        await offline.warm()
        let service = ScriptedTranslation(["你好。", "您好。"])
        let translator = MeetingTranslator(glossary: .init(), session: service)
        await translator.warm()
        let first = try await translator.translate("Hello.", mixed: false, final: false)
        XCTAssertEqual(first.text, "您好。")
        XCTAssertEqual(service.inputs, ["Hello.", "Hello."])
    }

    func testDigitsJoinedByTheTranslatorAskTheReaderToCheck() async throws {
        let service = ScriptedTranslation(["增长率为26%。", "等两三个星期。"])
        let translator = MeetingTranslator(glossary: .init(), session: service)
        let draft = try await translator.translate("Growth was two six percent.", mixed: false, final: false)
        XCTAssertFalse(draft.checkSource)
        let final = try await translator.translate("Growth was two six percent.", mixed: false, final: true)
        XCTAssertEqual(final, .init("增长率为26%。", checkSource: true))
        let weeks = try await translator.translate("Wait two three weeks.", mixed: false, final: true)
        XCTAssertFalse(weeks.checkSource)
    }

    func testTitlesReachTheTranslatorWithoutTheirDot() async throws {
        let service = ScriptedTranslation(["谢谢，主席先生。"])
        let translator = MeetingTranslator(glossary: .init(), session: service)
        let output = try await translator.translate("Thank you, Mr. Chairman.", mixed: true, final: true)
        XCTAssertEqual(output, .init("谢谢，主席先生。"))
        XCTAssertEqual(service.inputs, ["Thank you, Mr Chairman."])
    }

    func testOutputIsTidiedWithoutTouchingOtherSpaces() async throws {
        let service = ScriptedTranslation(["好的。 谢谢，Nadia。。", "用 API v2，。 价格是 1.5 美元。"])
        let translator = MeetingTranslator(glossary: .init(), session: service)
        let first = try await translator.translate("Okay. Thanks, Nadia.", mixed: true, final: false)
        XCTAssertEqual(first.text, "好的。谢谢，Nadia。")
        let second = try await translator.translate("Use it.", mixed: true, final: false)
        XCTAssertEqual(second.text, "用 API v2。价格是 1.5 美元。")
    }

    func testCorruptOrMissingRetryDoesNotLeakPlaceholders() async throws {
        for replies in [["定在周二。", "定在TFQ3QZ。"], ["定在周二。"]] {
            let translator = MeetingTranslator(glossary: .init(), session: ScriptedTranslation(replies))
            let output = try await translator.translate("Schedule it for Friday.", mixed: false, final: true)
            XCTAssertTrue(output.checkSource)
            XCTAssertEqual(output.text, "定在周二。")
        }
    }

    func testMixedConversationPreservesChineseAndExactTerms() async throws {
        let term = try XCTUnwrap(MeetingGlossary.Entry(english: "QBR", translation: "季度回顾"))
        let service = ScriptedTranslation(["周五见"])
        let translator = MeetingTranslator(glossary: .init([term]), session: service)
        let result = try await translator.translate("先看QBR，see you Friday，再看API。", mixed: true, final: true)
        XCTAssertEqual(result.text, "先看季度回顾，周五见，再看API。")
        XCTAssertEqual(service.inputs, ["see you Friday"])
    }

    func testLocalizedNameAloneDoesNotWarnAndUnresolvedAmountIsArchived() async throws {
        let service = ScriptedTranslation(["联系张三。", "占位符丢失。"])
        let translator = MeetingTranslator(glossary: .init(), session: service)
        let output = try await translator.translate("Please contact San Zhang.", mixed: false, final: true)
        XCTAssertFalse(output.checkSource)
        var record = MeetingRecord(sourceName: "Test")
        var item = CaptionSegment(sessionID: "s", startMS: 0)
        item.source = "Meet at 3 PM."
        item.translation = "上午三点见。"
        item.translationFinal = true
        item.checkSource = true
        record.segments = [item]
        XCTAssertTrue(record.markdown.contains("中文（请核对原文）：上午三点见。"))
    }

    func testOnlyEditGlossaryBetweenMeetings() throws {
        let model = SessionModel(reviewOnly: true)
        let term = try XCTUnwrap(MeetingGlossary.Entry(english: "Atlas", translation: "地图"))
        model.updateTerms([term])
        model.phase = .live
        model.updateTerms([])
        XCTAssertEqual(model.terms, [term])
    }
}
