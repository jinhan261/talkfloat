import XCTest
@testable import SayloriCore

final class CaptionRevisionTests: XCTestCase {
    private let clock = Date(timeIntervalSince1970: 100_000)

    private func phrase(_ source: String, _ translation: String, _ start: Int, _ end: Int,
                        origin: AudioOrigin = .system, final: Bool = true) -> CaptionSegment {
        var item = CaptionSegment(sessionID: origin.rawValue, startMS: start)
        item.origin = origin
        item.audioEpoch = clock.timeIntervalSince1970
        item.endMS = end
        item.receivedAt = clock.addingTimeInterval(Double(end) / 1000)
        item.source = source
        item.translation = translation
        item.sourceFinal = final
        item.translationFinal = final && !translation.isEmpty
        item.provisional = !final
        if !translation.isEmpty { item.previewUpdatedAt = item.receivedAt }
        return item
    }

    func testOverlapWithLongerPreviewDoesNotHideConfirmedTranslation() {
        let confirmed = phrase("Budget approved.", "预算已批准。", 100, 1400)
        let preview = phrase("Approved, next topic", "批准了，下一项", 1100, 2100, final: false)
        let frame = CaptionPresentation.window([confirmed, preview], now: preview.receivedAt)
        XCTAssertEqual(frame.current?.id, preview.id)
        XCTAssertEqual(frame.history, [confirmed])
    }

    func testAdjacentRepetitionAndPartialWordAreIndependentPreviews() {
        let first = phrase("Yes.", "是的。", 100, 1800)
        let second = phrase("Yes.", "是的。", 1800, 2300, final: false)
        XCTAssertEqual(CaptionPresentation.window([first, second], now: second.receivedAt).current?.id,
                       second.id)
        let statement = phrase("Now.", "现在。", 100, 1800)
        let denial = phrase("No.", "不。", 1700, 2400, final: false)
        XCTAssertEqual(CaptionPresentation.window([statement, denial], now: denial.receivedAt).current?.id,
                       denial.id)
    }

    func testDraftRemainsIndividuallyAddressableUntilTranslationIsFinal() {
        let first = phrase("Please confirm", "请确认", 500, 1200)
        var second = phrase("the revised budget.", "调整后的预算。", 1350, 2100, final: false)
        let frame = CaptionPresentation.window([first, second], now: second.receivedAt)
        XCTAssertEqual(frame.current, second)
        XCTAssertEqual(frame.history, [first])
        second.sourceFinal = true
        second.translationFinal = true
        second.provisional = false
        let closed = CaptionPresentation.sentences([first, second])
        XCTAssertEqual(closed.map(\.translation), ["请确认调整后的预算。"])
        XCTAssertTrue(closed[0].translationFinal)
    }

    func testSpokenOrderAgreesAcrossLiveWindowReadbackAndExport() throws {
        var early = phrase("Any questions?", "有什么问题吗？", 100, 1600)
        var late = phrase("Just one.", "只有一个。", 100, 900, origin: .microphone)
        late.audioEpoch = clock.addingTimeInterval(2).timeIntervalSince1970
        early.receivedAt = clock.addingTimeInterval(4)
        late.receivedAt = clock.addingTimeInterval(3)
        let received = [late, early]
        XCTAssertEqual(CaptionPresentation.live(received), [early, late])
        XCTAssertEqual(CaptionPresentation.sentences(received), [early, late])
        var record = MeetingRecord(sourceName: "test")
        record.segments = received
        let markdown = record.markdown
        let question = try XCTUnwrap(markdown.range(of: early.translation))
        let answer = try XCTUnwrap(markdown.range(of: late.translation))
        XCTAssertLessThan(question.lowerBound, answer.lowerBound)
        XCTAssertEqual(record.segments, received)
    }

    func testTranslationJustBeforeNextHypothesisGetsABoundedReadingWindow() {
        var first = phrase("It is Friday.", "是周五。", 100, 1300)
        var second = phrase("What time", "", 1400, 2000, final: false)
        let translated = second.receivedAt.addingTimeInterval(-0.02)
        first.previewUpdatedAt = translated
        let deadline = translated.addingTimeInterval(1.5)
        func window(_ now: Date) -> CaptionWindow {
            CaptionPresentation.window([first, second], now: now)
        }
        XCTAssertEqual(window(second.receivedAt).current?.id, first.id)
        XCTAssertEqual(window(second.receivedAt).nextRefresh, deadline)
        XCTAssertEqual(window(deadline).current?.id, second.id)
        second.translation = "几点"
        XCTAssertEqual(window(second.receivedAt).current?.id, second.id)
    }

    func testSameTimestampTranslationDoesNotUndoASRCorrection() {
        var state = CaptionState()
        let old = phrase("Thirteen", "十三", 100, 1700, final: false)
        var corrected = old
        corrected.source = "Thirty"
        corrected.translation = ""
        corrected.previewUpdatedAt = nil
        state.upsertLocal(corrected)
        state.upsertLocal(old)
        XCTAssertEqual(state.current, corrected)
        corrected.translation = "三十"
        corrected.previewUpdatedAt = clock.addingTimeInterval(2)
        state.upsertLocal(corrected)
        XCTAssertEqual(state.current, corrected)
    }

    func testOnlyNewTranslationEvidenceCanStabilizeIdenticalText() {
        var view = CaptionStabilizer()
        var item = phrase("Next Tuesday", "下周二", 200, 1600, final: false)
        XCTAssertEqual(view.present(item, now: clock).stableCharacters, 0)
        XCTAssertEqual(view.present(item, now: clock.addingTimeInterval(0.1)).stableCharacters, 0)
        item.previewUpdatedAt = clock.addingTimeInterval(2)
        let repeatResult = view.present(item, now: clock.addingTimeInterval(2))
        XCTAssertEqual(repeatResult.stableCharacters, item.translation.count)
        XCTAssertFalse(repeatResult.segment.translationFinal)
    }

    func testDelayedPartialWithExactlyClosedTimeRangeDoesNotCreateDuplicateTurn() {
        var ids = LocalSpeechIdentity()
        var state = CaptionState()
        var final = phrase("Thirty.", "三十。", 100, 1200)
        final.id = ids.identify(start: 100, end: 1200, final: true)
        state.upsertLocal(final)
        var stale = phrase("Thirteen", "十三", 100, 1200, final: false)
        stale.id = ids.identify(start: 100, end: 1200, final: false)
        state.upsertLocal(stale)
        XCTAssertEqual(state.segments, [final])
    }
}
