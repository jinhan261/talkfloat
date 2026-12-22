import XCTest
@testable import SayloriCore

final class MeetingLanguageTests: XCTestCase {
    func testDateAndRangeSeparatorsAreNotMinusSigns() {
        let plan = MeetingLanguage("Plan 10-20 seats on 2026-03-07.", detectNames: false)
        XCTAssertTrue(plan.preservesFacts(in: "2026年3月7日计划安排10至20个座位。"))
        XCTAssertTrue(plan.preservesFacts(in: "2026-03-07安排10–20个座位。"))
        XCTAssertFalse(plan.preservesFacts(in: "2026年3月7日计划安排20至10个座位。"))
        XCTAssertFalse(plan.preservesFacts(in: "2026年7月3日计划安排10至20个座位。"))
        XCTAssertFalse(plan.preservesFacts(in: "2026年3月7日计划安排10至-20个座位。"))
        XCTAssertEqual(plan.restoring(plan.input), "Plan 10-20 seats on 2026-03-07.")
    }

    func testCountedWordsAreContextualAndCannotBeReused() {
        let days = MeetingLanguage("3 days", detectNames: false)
        XCTAssertTrue(days.preservesFacts(in: "三天"))
        XCTAssertFalse(days.preservesFacts(in: "星期三"))
        XCTAssertFalse(days.preservesFacts(in: "张三"))
        XCTAssertFalse(days.preservesFacts(in: "十三天"))
        XCTAssertFalse(days.preservesFacts(in: "一百零三天"))
        let items = MeetingLanguage("2 people for 23 days and 2 hours", detectNames: false)
        XCTAssertTrue(items.preservesFacts(in: "两人，二十三天又两小时。"))
        XCTAssertFalse(items.preservesFacts(in: "两人，二十三天。"))
    }

    func testAmountsKeepTheirScaleCurrencyAndSign() {
        let cost = MeetingLanguage("Budget $1.5 million.", detectNames: false)
        XCTAssertEqual(cost.input, "Budget TFQ0QZ.")
        XCTAssertEqual(cost.restoring(cost.input), "Budget $1.5 million.")
        XCTAssertTrue(cost.preservesFacts(in: "预算为150万美元。"))
        XCTAssertTrue(cost.preservesFacts(in: "预算为1,500,000美元。"))
        XCTAssertFalse(cost.preservesFacts(in: "预算为150万元。"))
        XCTAssertFalse(cost.preservesFacts(in: "预算为1.5美元。"))
        XCTAssertFalse(cost.preservesFacts(in: "预算为150.01万美元。"))
        XCTAssertFalse(cost.preservesFacts(in: "预算为150万欧元，另加2美元。"))
        let loss = MeetingLanguage("Loss -$0.125 million at -3.4 percent.", detectNames: false)
        XCTAssertTrue(loss.preservesFacts(in: "损失负12.5万美元，变化为−3.4%。"))
        XCTAssertFalse(loss.preservesFacts(in: "损失12.5万美元，变化为-3.4%。"))
        XCTAssertFalse(loss.preservesFacts(in: "损失负12.5万美元，变化为3.4%。"))
    }

    func testMarkerRangesPreserveWhitespaceAndUTF16Offsets() {
        let source = "📋  12   /  3 days\t "
        let plan = MeetingLanguage(source, detectNames: false)
        XCTAssertEqual(plan.input, "📋  TFQ0QZ   /  TFQ1QZ days\t ")
        XCTAssertEqual(plan.restoring(plan.input), source)
        let mixed = "预算变化 −3.5 percent，周五确认。"
        XCTAssertEqual(MeetingLanguage.englishRanges(in: mixed).map { (mixed as NSString).substring(with: $0) },
                       ["−3.5 percent"])
    }
}
