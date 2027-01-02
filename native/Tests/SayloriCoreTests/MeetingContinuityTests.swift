import XCTest
@testable import SayloriCore

final class MeetingContinuityTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000_000)

    func testRecoveryStopsAfterThreeQuickFailuresAndRefillsWhenStable() {
        var budget = RecoveryBudget()
        XCTAssertEqual(budget.nextDelay(ranFor: 5), 1)
        XCTAssertEqual(budget.nextDelay(ranFor: 0), 3)
        XCTAssertEqual(budget.nextDelay(ranFor: 119), 8)
        XCTAssertNil(budget.nextDelay(ranFor: 0))
        XCTAssertEqual(budget.nextDelay(ranFor: 120), 1)
        XCTAssertEqual(budget.attempts, 1)
    }

    func testInterruptionKeepsItsStartAndClosesOnItsOwnChannel() {
        var record = MeetingRecord(sourceName: "Chrome")
        record.openInterruption(.microphone, reason: "设备断开", at: start)
        record.openInterruption(.microphone, reason: "第二次尝试", at: start.addingTimeInterval(5))
        XCTAssertFalse(record.closeInterruption(.system, at: start.addingTimeInterval(6)))
        XCTAssertTrue(record.markdown.contains("未恢复"))
        XCTAssertTrue(record.closeInterruption(.microphone, at: start.addingTimeInterval(9)))
        XCTAssertEqual(record.interruptions?.map(\.reason), ["设备断开"])
        XCTAssertEqual(record.interruptions?.first?.endedAt, start.addingTimeInterval(9))
        XCTAssertFalse(record.markdown.contains("未恢复"))
    }

    func testMissingAudioIsMarkedAndNearbyGapsShareOneEntry() throws {
        var record = MeetingRecord(sourceName: "Chrome")
        record.addMissingAudio(.system, seconds: 3, until: start)
        record.addMissingAudio(.system, seconds: 2, until: start.addingTimeInterval(20))
        record.addMissingAudio(.microphone, seconds: 1, until: start.addingTimeInterval(20))
        record.addMissingAudio(.system, seconds: 4, until: start.addingTimeInterval(200))
        XCTAssertEqual(record.interruptions?.map(\.missingSeconds), [5, 1, 4])
        XCTAssertTrue(record.markdown.contains("电脑繁忙，部分声音未识别（约 5 秒）"))
        XCTAssertFalse(record.markdown.contains("未恢复"))
        // Records saved by earlier versions have no such value.
        let old = Data(#"{"startedAt":0,"origin":"system","reason":"暂时中断"}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(MeetingInterruption.self, from: old).missingSeconds)
    }

    func testSilencePausesAfterTenMinutesWithoutSpeech() {
        func reason(_ seconds: TimeInterval, speech: TimeInterval? = nil, gone: TimeInterval? = nil) -> IdlePolicy.Reason? {
            IdlePolicy.pauseReason(now: start.addingTimeInterval(seconds), started: start,
                                   lastSpeech: speech.map(start.addingTimeInterval), sourceGoneSince: gone.map(start.addingTimeInterval))
        }
        XCTAssertNil(reason(599))
        XCTAssertEqual(reason(600), .silence)
        XCTAssertNil(reason(900, speech: 400))
        XCTAssertEqual(reason(1000, speech: 400), .silence)
        XCTAssertNil(reason(30, speech: 20, gone: 20))
        XCTAssertEqual(reason(35, speech: 20, gone: 20), .sourceClosed)
    }

    func testClockCountsOnlyListeningTime() {
        var clock = ListeningClock()
        clock.start(start)
        clock.start(start.addingTimeInterval(5))
        clock.stop(start.addingTimeInterval(60))
        clock.stop(start.addingTimeInterval(500))
        XCTAssertEqual(clock.elapsed(at: start.addingTimeInterval(900)), 60)
        clock.start(start.addingTimeInterval(1000))
        XCTAssertEqual(clock.elapsed(at: start.addingTimeInterval(1015)), 75)
        XCTAssertEqual(ListeningClock.label(75), "1:15")
        XCTAssertEqual(ListeningClock.label(3725), "1:02:05")
    }

    private func draft(_ text: String, id: UUID, final: Bool = false) -> CaptionSegment {
        var item = CaptionSegment(sessionID: "s", startMS: 0)
        item.id = id
        item.source = "EN " + text
        item.translation = text
        item.translationFinal = final
        return item
    }

    func testGrowthAndFinalsAreImmediateWhileRewritesWait() {
        var view = CaptionStabilizer()
        let id = UUID()
        XCTAssertEqual(view.present(draft("我们需要。", id: id), now: start).segment.translation, "我们需要。")
        let grown = view.present(draft("我们需要更多数据", id: id), now: start.addingTimeInterval(0.5))
        XCTAssertEqual(grown.segment.translation, "我们需要更多数据")
        XCTAssertNil(grown.refresh)
        let held = view.present(draft("为了提高信心，我们需要", id: id), now: start.addingTimeInterval(1))
        XCTAssertEqual(held.segment.translation, "我们需要更多数据")
        XCTAssertEqual(held.segment.source, "EN 我们需要更多数据")
        XCTAssertEqual(held.refresh, start.addingTimeInterval(2))
        let released = view.present(draft("为了提高信心，我们需要", id: id), now: start.addingTimeInterval(2))
        XCTAssertEqual(released.segment.translation, "为了提高信心，我们需要")
        XCTAssertNil(released.refresh)
        let final = view.present(draft("要提高信心，需要更多数据。", id: id, final: true), now: start.addingTimeInterval(2.1))
        XCTAssertEqual(final.segment.translation, "要提高信心，需要更多数据。")
        XCTAssertEqual(final.stableCharacters, final.segment.translation.count)
    }

    func testStablePartIsTheAgreedPrefixAndNewTurnsNeverWait() {
        var view = CaptionStabilizer()
        let id = UUID()
        XCTAssertEqual(view.present(draft("会议改到周二", id: id), now: start).stableCharacters, 0)
        XCTAssertEqual(view.present(draft("会议改到周五", id: id), now: start.addingTimeInterval(3)).stableCharacters, 5)
        let next = view.present(draft("下一句", id: UUID()), now: start.addingTimeInterval(3.1))
        XCTAssertEqual(next.segment.translation, "下一句")
        XCTAssertNil(next.refresh)
    }

    func testSharedWebKitPlayerIsNeverMatchedByName() {
        XCTAssertTrue(CoreAudioTap.isSharedPlayer("com.apple.WebKit.GPU"))
        XCTAssertFalse(CoreAudioTap.isSharedPlayer("com.apple.Safari"))
        let safari = AudioSource(id: "com.apple.Safari", name: "Safari")
        XCTAssertFalse(safari.matches("com.apple.WebKit.GPU"))
        XCTAssertTrue(safari.matches("com.apple.Safari"))
    }
}
