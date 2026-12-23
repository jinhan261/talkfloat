import XCTest
@testable import SayloriCore

final class MeetingGlossaryTests: XCTestCase {
    func testMatchesOnlyTermsAndPrefersLongerPhrase() throws {
        let terms = MeetingGlossary([
            try XCTUnwrap(.init(english: "Atlas", translation: "图册")),
            try XCTUnwrap(.init(english: "Project Atlas", translation: "地图计划")),
            try XCTUnwrap(.init(english: "C++", translation: "C++")),
            try XCTUnwrap(.init(english: "atlas", translation: "错误"))
        ])
        XCTAssertEqual(terms.entries.count, 3)
        let text = "Use C++ for project atlas, not AtlasX."
        let plan = MeetingLanguage(text, detectNames: false, glossary: terms)
        XCTAssertEqual(plan.input, "Use TFQ0QZ for TFQ1QZ, not AtlasX.")
        XCTAssertEqual(plan.restoringChinese("给TFQ1QZ用TFQ0QZ，不是AtlasX。"), "给地图计划用C++，不是AtlasX。")
        XCTAssertNil(plan.restoringChinese("给TFQ0QZ用TFQ0QZ。"))
        XCTAssertFalse(plan.preservesFacts(in: "给地图项目用C++。"))
    }

    func testMixedGlossaryOverridesOnlyRequestedCodes() throws {
        let glossary = MeetingGlossary([try XCTUnwrap(.init(english: "QBR", translation: "季度回顾"))])
        let text = "先说QBR，再看API。"
        XCTAssertEqual(MeetingLanguage.englishRanges(in: text, glossary: glossary).map { (text as NSString).substring(with: $0) }, ["QBR"])
        XCTAssertEqual(glossary.preferredTranslation(for: "qbr"), "季度回顾")
        XCTAssertNil(MeetingGlossary.Entry(english: "TFQ0QZ", translation: "a"))
        XCTAssertNil(MeetingGlossary.Entry(english: "R&D", translation: ""))
        XCTAssertNil(MeetingGlossary.Entry(english: "API", translation: "abc\u{202E}"))
    }

    func testShortAcronymsDoNotReplacePronouns() throws {
        let terms = MeetingGlossary([
            try XCTUnwrap(.init(english: "IT", translation: "技术部")),
            try XCTUnwrap(.init(english: "US", translation: "美国"))
        ])
        let text = "Can IT send it to us in the US?"
        XCTAssertEqual(terms.matches(in: text).map { $0.1 }, ["技术部", "美国"])
        XCTAssertEqual(terms.preferredTranslation(for: "IT"), "技术部")
        XCTAssertNil(terms.preferredTranslation(for: "it"))
    }

    func testSpokenAmountsGetCheckableDigitsWithoutGuessing() throws {
        XCTAssertEqual(MeetingTranslationInput.prepare("Two point zero six million dollars, not twenty-six million dollars."),
                       "2.06 million dollars, not 26 million dollars.")
        XCTAssertEqual(MeetingTranslationInput.prepare("We need twenty five people for three weeks."), "We need 25 people for 3 weeks.")
        XCTAssertEqual(MeetingTranslationInput.prepare("Up by fifty basis points."), "Up by 50 basis points.")
        XCTAssertEqual(MeetingTranslationInput.prepare("thirty-seven percent"), "37 percent")
        XCTAssertEqual(MeetingTranslationInput.prepare("twenty one point five percent"), "21.5 percent")
        for phrase in ["two six percent", "one hundred and twenty dollars", "a hundred fifty people",
                       "one day", "two six", "one hundred and five point two percent"] {
            XCTAssertEqual(MeetingTranslationInput.prepare(phrase), phrase)
        }
        let glossary = MeetingGlossary([try XCTUnwrap(.init(english: "Two Weeks", translation: "双周刊"))])
        XCTAssertEqual(MeetingTranslationInput.prepare("Read Two Weeks.", glossary: glossary), "Read Two Weeks.")
    }

    func testTitlesLoseOnlyTheDotThatSplitsTheSentence() throws {
        for (spoken, input) in [
            ("Dr. Smith and Ms. Chen will join us.", "Dr Smith and Ms Chen will join us."),
            ("Thanks, Mr. Chairman.", "Thanks, Mr Chairman."),
            ("See Mr. and Mrs. Brown.", "See Mr and Mrs Brown."),
            ("Ask Lt. Gen. Miller.", "Ask Lt Gen Miller."),
            ("Sen. Warren is in St. Louis.", "Senator Warren is in St Louis."),
            ("Um, Prof. Wang needs twenty five people.", "Prof Wang needs 25 people.")
        ] { XCTAssertEqual(MeetingTranslationInput.prepare(spoken), input) }
        for unchanged in ["We met on Main St. Then we left.", "Ask the sales rep. She knows.", "Thank you, Dr.",
                          "Go with plan B. We start today.", "Acme Inc. will sign."] {
            XCTAssertEqual(MeetingTranslationInput.prepare(unchanged), unchanged)
        }
        let glossary = MeetingGlossary([try XCTUnwrap(.init(english: "Dr. Watson", translation: "华生系统")),
                                        try XCTUnwrap(.init(english: "Atlas", translation: "地图"))])
        XCTAssertEqual(MeetingTranslationInput.prepare("Dr. Watson and Dr. Lee use Atlas.", glossary: glossary),
                       "Dr. Watson and Dr Lee use Atlas.")
    }

    func testTranslationOnlyRemovesHesitationsAndSafeRestarts() {
        XCTAssertEqual(MeetingTranslationInput.prepare("Um, I, I think the the budget is $1.2 million."), "I think the budget is $1.2 million.")
        XCTAssertEqual(MeetingTranslationInput.prepare("Uh-huh, no, no, don't do it."), "Uh-huh, no, no, don't do it.")
        XCTAssertEqual(MeetingTranslationInput.prepare("we, uh, need 2, not 3."), "we need 2, not 3.")
        XCTAssertEqual(MeetingTranslationInput.prepare("Uh..."), "Uh...")
    }
}
