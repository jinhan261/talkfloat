import XCTest
@testable import SayloriCore

final class MeetingLanguageTests: XCTestCase {
    /// Correct and deliberately incorrect readings of the same sentence.
    /// This measures the guard, independently of the installed translation model.
    func testMeetingFactContrastPairs() {
        let pairs = [
            ("Pay USD 50.","支付50美元。","支付50欧元。"),
            ("Budget is $1.2 million.","预算为120万美元。","预算为1200万美元。"),
            ("Move it to 3 PM.","改到15:00。","改到上午3点。"),
            ("Meet at 10:30 AM.","上午十点半见。","晚上10:30见。"),
            ("We need 3 business days.","我们需要三个工作日。","我们需要3天。"),
            ("We need 15 people.","我们需要十五人。","我们需要15小时。"),
            ("Growth was 3 percentage points.","增长3个百分点。","增长3%。"),
            ("Growth was 15 percent.","增长百分之十五。","增长15个百分点。"),
            ("Pay $5, not $50.","付5美元，不是50美元。","付50美元，不是5美元。"),
            ("Send it by Friday.","周五之前发出。","周四之前发出。"),
            ("Meet on June 12, 2026.","2026年6月12日见。","2026年12月6日见。"),
            ("Please send the PRD to the CTO.","请把PRD发给CTO。","请发给CTO。")
        ]
        for (source, good, bad) in pairs {
            let plan = MeetingLanguage(source, detectNames: false)
            XCTAssertTrue(plan.preservesFacts(in: good), source + " / " + good)
            XCTAssertFalse(plan.preservesFacts(in: bad), source + " / " + bad)
        }
    }

    func testGlossaryCannotMaskAnAmountByMatchingJustItsCurrency() throws {
        let terms = MeetingGlossary([
            try XCTUnwrap(.init(english: "USD", translation: "美元")),
            try XCTUnwrap(.init(english: "Project 42", translation: "蓝图计划"))
        ])
        let plan = MeetingLanguage("Pay USD 50.", detectNames: false, glossary: terms)
        XCTAssertEqual(plan.input, "Pay TFQ0QZ.")
        XCTAssertTrue(plan.preservesFacts(in: "支付50美元。"))
        XCTAssertFalse(plan.preservesFacts(in: "支付美元 500。"))
        XCTAssertFalse(plan.preservesFacts(in: "支付50欧元。"))
        XCTAssertEqual(plan.restoringChinese("支付TFQ0QZ。"), "支付50美元。")
        let combined = MeetingLanguage("Pay 50 USD for Project 42.", detectNames: false, glossary: terms)
        XCTAssertEqual(combined.input, "Pay TFQ0QZ for TFQ1QZ.")
        XCTAssertEqual(combined.restoringChinese("为TFQ1QZ支付TFQ0QZ。"), "为蓝图计划支付50美元。")
    }

    func testExplicitMeridiemMatchesOnlyTheSameTimeOfDay() {
        let meeting = MeetingLanguage("Meet at 3 PM.", detectNames: false)
        XCTAssertTrue(meeting.preservesFacts(in: "下午三点见。"))
        XCTAssertTrue(meeting.preservesFacts(in: "15:00见。"))
        XCTAssertTrue(meeting.preservesFacts(in: "时间：１５：００。"))
        XCTAssertFalse(meeting.preservesFacts(in: "上午3点见。"))
        XCTAssertFalse(meeting.preservesFacts(in: "15:05见。"))
        XCTAssertEqual(meeting.restoringChinese("TFQ0QZ见。"), "15:00见。")
        let noon = MeetingLanguage("Lunch at 12pm.", detectNames: false)
        XCTAssertTrue(noon.preservesFacts(in: "中午十二点吃饭。"))
        XCTAssertFalse(noon.preservesFacts(in: "00:00吃饭。"))
        let midnight = MeetingLanguage("Due at 12:05 a.m.", detectNames: false)
        XCTAssertTrue(midnight.preservesFacts(in: "凌晨十二点零五分截止。"))
        XCTAssertFalse(midnight.preservesFacts(in: "中午12:05截止。"))
        XCTAssertEqual(midnight.restoringChinese("在TFQ0QZ截止。"), "在00:05截止。")
    }

    func testTimeDoesNotConsumeDateOrSupplyAMissingQuantity() {
        let plan = MeetingLanguage("Pay USD 3,000.25 on March 12, 2027 at 10:30 AM.", detectNames: false)
        XCTAssertTrue(plan.preservesFacts(in: "2027年3月12日上午十点半支付3000.25美元。"))
        XCTAssertTrue(plan.preservesFacts(in: "2027年3月12日10:30支付3000.25美元。"))
        XCTAssertFalse(plan.preservesFacts(in: "2027年3月12日22:30支付3000.25美元。"))
        XCTAssertFalse(plan.preservesFacts(in: "2027年3月21日10:30支付3000.25美元。"))
        XCTAssertEqual(plan.restoringChinese("在TFQ1QZ TFQ2QZ支付TFQ0QZ。"), "在2027年3月12日 10:30支付3000.25美元。")
        let count = MeetingLanguage("Send 3 files at 3 PM.", detectNames: false)
        XCTAssertFalse(count.preservesFacts(in: "下午3点发送文件。"))
        XCTAssertTrue(count.preservesFacts(in: "下午3点发送3份文件。"))
    }

    func testNaturalChineseAmountsAndCountersAreNotRewritten() {
        let plan = MeetingLanguage("Allow USD 1.5 million for 120 people over 3 days.", detectNames: false)
        XCTAssertTrue(plan.preservesFacts(in: "三天内为一百二十人安排一百五十万美元。"))
        XCTAssertTrue(plan.preservesFacts(in: "为１２０人安排１５０万美元，为期３天。"))
        XCTAssertFalse(plan.preservesFacts(in: "为三人安排一百五十万美元，为期一百二十天。"))
        XCTAssertFalse(plan.preservesFacts(in: "为一百二十人安排一百五十万元，为期三小时。"))
        let amount = MeetingLanguage("Cost $13,000.", detectNames: false)
        XCTAssertTrue(amount.preservesFacts(in: "成本为一万三千美元。"))
        XCTAssertFalse(amount.preservesFacts(in: "成本为一万三千欧元。"))
        let hours = MeetingLanguage("3 hours", detectNames: false)
        XCTAssertTrue(hours.preservesFacts(in: "三小时"))
        XCTAssertTrue(hours.preservesFacts(in: "三个小时"))
        XCTAssertFalse(hours.preservesFacts(in: "三天"))
    }

    func testPercentagePointsAndSignsRemainDistinct() {
        let plan = MeetingLanguage("Move from negative 3.5 percent by 2 percentage points.", detectNames: false)
        XCTAssertTrue(plan.preservesFacts(in: "从负百分之三点五变动两个百分点。"))
        XCTAssertFalse(plan.preservesFacts(in: "从百分之三点五变动两个百分点。"))
        XCTAssertFalse(plan.preservesFacts(in: "从负3.5%变动2%。"))
        let rate = MeetingLanguage("Raise it by 25 basis points.", detectNames: false)
        XCTAssertTrue(rate.preservesFacts(in: "上调二十五个基点。"))
        XCTAssertFalse(rate.preservesFacts(in: "上调二十五个百分点。"))
    }

    func testOnlyRestoreACompleteChineseSentenceWithVerifiedFacts() {
        let plan = MeetingLanguage("Spend $1.5 million, not $3 million.", detectNames: false)
        XCTAssertTrue(plan.preservesFacts(in: "花费150万美元，而不是300万美元。"))
        XCTAssertFalse(plan.preservesFacts(in: "花费300万美元，而不是150万美元。"))
        XCTAssertFalse(plan.preservesFacts(in: "花费150万美元和300万美元。"))
        XCTAssertEqual(plan.restoringChinese("花费t f q 0 q z，而非TFQ1QZ。"), "花费150万美元，而非300万美元。")
        XCTAssertEqual(plan.restoringChinese("花费TFQ0QZ 美元，而非TFQ1QZ美元。"), "花费150万美元，而非300万美元。")
        XCTAssertNil(plan.restoringChinese("花费TFQ0QZ 欧元，而非TFQ1QZ。"))
        XCTAssertNil(plan.restoringChinese("花费TFQ1QZ，而非TFQ0QZ。"))
        XCTAssertNil(plan.restoringChinese("花费TFQ0QZ和TFQ1QZ。"))
        XCTAssertNil(plan.restoringChinese("Spend TFQ0QZ, not TFQ1QZ."))
        XCTAssertNil(plan.restoringChinese("花费XTFQ0QZ，而非TFQ1QZ。"))
        XCTAssertNil(plan.restoringChinese("花费TFQ00QZ，而非TFQ1QZ。"))
        XCTAssertNil(plan.restoringChinese("花费TFQ0QZ，而非TFQ1QZ。T F Q 2"))
    }

    func testNamesAndAcronymsNeedWholeTokensAndMixedEnglishKeepsAccents() {
        let plan = MeetingLanguage("Please call José García about the API in Q3.")
        XCTAssertTrue(plan.preservesFacts(in: "请在第三季度致电 José García 讨论 API。"))
        XCTAssertFalse(plan.preservesFacts(in: "请在第三季度致电 José García 讨论 Rapid。"))
        XCTAssertFalse(plan.preservesFacts(in: "请在第三季度致电 José Garcías 讨论 API。"))
        XCTAssertFalse(plan.preservesFacts(in: "请在第二季度致电 José García 讨论 API。"))
        let mixed = "请先确认，please call José García，周五见。"
        XCTAssertEqual(MeetingLanguage.englishRanges(in: mixed).map { (mixed as NSString).substring(with: $0) },
                       ["please call José García"])
        let codes = "请确认 API 和 R&D 的 Q3、KPI/ROI，please update the API。"
        XCTAssertEqual(MeetingLanguage.englishRanges(in: codes).map { (codes as NSString).substring(with: $0) },
                       ["please update the API"])
    }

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

    func testSingleDigitsJoinedIntoOneNumberAskForACheck() {
        for (source, chinese) in [
            ("Growth was two six percent.", "增长率为26%。"),
            ("Inflation was two six and core was two eight.", "通胀率为２６，核心为2.8。"),
            ("We need two six people.", "我们需要二十六个人。"),
            ("The code is one two three.", "代码是123。"),
            ("It was 2 6 percent.", "是26%。")
        ] { XCTAssertTrue(MeetingLanguage.joinsSpokenDigits(of: source, in: chinese), source) }
        for (source, chinese) in [
            ("Wait two three weeks.", "等两三个星期。"),
            ("Growth was two six percent.", "增长率为2.6%。"),
            ("Growth was two point six percent.", "增长率为2.6%。"),
            ("It was zero point two six.", "是0.26。"),
            ("It moved from 26 to two six.", "从26变为26。"),
            ("Call five five five one two three four.", "请拨打5551234。"),
            ("We need twenty six people.", "我们需要26个人。"),
            ("Two, six, and eight.", "二、六和八。"),
            ("Growth was two six percent.", "增长率为126%，不是2.26%。")
        ] { XCTAssertFalse(MeetingLanguage.joinsSpokenDigits(of: source, in: chinese), source + " / " + chinese) }
    }

    func testTitlesAreTranslatedWhileNamesStayExact() {
        // The marker replaces only the name, so 博士 and 女士 still appear.
        for title in ["Dr", "Miss", "Professor"] {
            let plan = MeetingLanguage("Please ask \(title) Michael Smith about it.")
            XCTAssertEqual(plan.input, "Please ask \(title) TFQ0QZ about it.")
        }
        XCTAssertFalse(MeetingLanguage("Thank you, Mr Chairman.").input.contains("TFQ"))
    }
}
