import XCTest
@testable import SayloriCore

final class SentenceReviewTests: XCTestCase {
    private func review(_ source: String, _ system: String, _ terms: [MeetingGlossary.Entry] = []) throws -> SentenceReview {
        try XCTUnwrap(SentenceReview(source, system: system, glossary: MeetingGlossary(terms)))
    }

    func testABetterSentenceIsAccepted() throws {
        for (source, system, better) in [
            ("This is a pilot, as I said.", "正如我所说，这是一个飞行员。", "正如我所说，这是一个试点项目。"),
            ("and then you need electric transport.", "然后你需要电力运输。", "然后你需要电动交通工具。"),
            ("That's not the idea behind this label.", "这不是这个标签背后的想法。", "这并非这个标签的初衷。"),
            ("Core sales, which exclude cars, grew 3.4%.", "不包括汽车的核心销售额增长了3.4%。", "剔除汽车的核心销售额增长3.4%。"),
            ("Growth has slowed but remains solid.", "增长放缓，但仍然稳健。", "增速已回落，但依然稳健。"),
            ("I think that is totally fine.", "我认为这完全可以。", "我觉得这完全没问题。"),
            ("We need one or two more weeks.", "我们还需要一两周。", "我们还需要1到2周。")
        ] { XCTAssertTrue(try review(source, system).accepts(better), better) }
    }

    func testReversedMeaningKeepsTheSystemTranslation() throws {
        for (source, system, wrong) in [
            ("Reducing restraint too late or too little could weaken activity.", "过晚或过少地减少约束可能会削弱活动。", "过早或过少地减少约束可能会削弱活动。"),
            ("It will be a self unfulfilling prophecy.", "这将是一个不自我实现的预言。", "这将是一个自我实现的预言。"),
            ("The launch was pushed back to June.", "发布推迟到6月。", "发布提前到6月。"),
            ("Prices went down again last month.", "上个月价格再次下降。", "上个月价格再次上涨。")
        ] { XCTAssertFalse(try review(source, system).accepts(wrong), wrong) }
    }

    func testWrongFiguresNamesAndShapesAreRefused() throws {
        let budget = try review("The budget is 50 thousand dollars.", "预算是5万美元。")
        XCTAssertTrue(budget.accepts("预算为5万美元。"))
        for wrong in ["预算是50万美元。", "预算是5万美元，共3笔。", "The budget is 50 thousand dollars.", "",
                      "预算是5万美元。\n解释：这里指年度预算。", "预算 翻译成 5万美元。",
                      "预算是5万美元，这笔钱会在今年内分批拨付给各个团队，用于招聘、采购和市场推广等方面的支出。"] {
            XCTAssertFalse(budget.accepts(wrong), wrong)
        }
        let label = try review("maybe we just do UX:: YAML UX::?", "也许我们只做UX::YAML UX::？")
        XCTAssertTrue(label.accepts("或许我们就用 UX:: YAML UX::？"))
        XCTAssertFalse(label.accepts("或许我们就用 YAML::YAML UX::？"))
        XCTAssertFalse(label.accepts("或许我们就用 UX:: YAML UX:: tags？"))
        // The system kept a name which was not recognized as one.
        let name = try review("we discussed it with Vitika on Monday.", "我们周一和Vitika讨论了。")
        XCTAssertTrue(name.prompt.contains("Vitika 翻译成 Vitika\n"))
        XCTAssertTrue(name.accepts("我们周一与Vitika讨论过。"))
        XCTAssertFalse(name.accepts("我们周一与维蒂卡讨论过。"))
    }

    func testGlossaryIsPassedOnAndEnforced() throws {
        let term = try XCTUnwrap(MeetingGlossary.Entry(english: "Atlas", translation: "地图计划"))
        let atlas = try review("The Atlas team ships next week.", "地图计划团队下周发布。", [term])
        XCTAssertTrue(atlas.prompt.contains("Atlas 翻译成 地图计划\n"))
        XCTAssertTrue(atlas.prompt.hasSuffix("\n\nThe Atlas team ships next week."))
        XCTAssertTrue(atlas.accepts("地图计划团队将于下周交付。"))
        XCTAssertFalse(atlas.accepts("阿特拉斯团队将于下周交付。"))
    }

    func testNothingToGainIsNotAsked() throws {
        XCTAssertNil(SentenceReview("Yeah, okay.", system: "是的，好的。"))
        XCTAssertNil(SentenceReview("我们先看 the roadmap for this year", system: "我们先看今年的路线图"))
        XCTAssertNil(SentenceReview("The system answered in English", system: "The system answered in English"))
        XCTAssertNil(SentenceReview(String(repeating: "word ", count: 200), system: "很长。"))
        XCTAssertLessThanOrEqual(try review(String(repeating: "word ", count: 139), "很长。").limit, 320)
    }
}
