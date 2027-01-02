import XCTest
@testable import SayloriCore

final class MeetingSpeechTests: XCTestCase {
    func testMeetingContentAndNames() {
        for text in ["请在周五下午五点之前确认。", "預算已確認。",
                     "请在 Friday 发给 José García，预算是 USD 3,000。",
                     "请 review 一下 Q3 KPI，API 也要 update。",
                     "This is José Álvarez from Zürich.", "Please call José in São Paulo.",
                     "Thank you, Mr. Chairman. Um, Steve Leesman, CNBC.",
                     "The meeting starts on Tuesday at 10 in the morning.",
                     "The budget is $3,000, not $13,000.", "Yes.", "OK", "No", "Jin Han",
                     "MacBook Pro", "3.50%", "RM 2,000", "GPU", "Kuala Lumpur"] {
            XCTAssertTrue(MeetingSpeech.accepts(text), text)
        }
    }

    func testOtherScriptsAndDirectionalControls() {
        for text in ["لا", "لا, até amanhã.", "¿Hola? こんにちは", "안녕하세요",
                     "Ευχαριστώ", "مرحبا", "Hello\u{202E}world", "hello\u{200F}", "〇，مرحبا", "..."] {
            XCTAssertFalse(MeetingSpeech.accepts(text), text)
        }
    }

    func testOtherLanguagesSharingLatinScript() {
        for text in ["Não vamos fazer isso hoje.", "muito obrigado", "bonjour tout le monde",
                     "Gracias por su ayuda", "Guten Morgen", "请确认。Merci beaucoup."] {
            XCTAssertFalse(MeetingSpeech.accepts(text), text)
        }
    }

    func testWithdrawOnlyTheRejectedDraftAndIgnoreLateTranslations() {
        var state = CaptionState()
        var system = CaptionSegment(sessionID: "system", startMS: 0)
        system.source = "Approved."
        system.sourceFinal = true
        state.upsertLocal(system)
        var mic = CaptionSegment(sessionID: "mic", startMS: 0)
        mic.source = "A draft"
        state.upsertLocal(mic)
        XCTAssertFalse(state.withdrawDraft(system.id, sessionID: "system"))
        XCTAssertFalse(state.withdrawDraft(mic.id, sessionID: "system"))
        XCTAssertTrue(state.withdrawDraft(mic.id, sessionID: "mic"))
        mic.translation = "迟到的译文"
        state.upsertLocal(mic)
        XCTAssertEqual(state.segments, [system])
        XCTAssertEqual(state.current, system)
    }

    func testWithdrawalClearsAStillOpenAutosave() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("TalkFloat-Test-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let recovery = dir.appendingPathComponent("Recovery")
        let store = TranscriptStore(directory: dir, recoveryDirectory: recovery)
        var record = MeetingRecord(sourceName: "test")
        var mic = CaptionSegment(sessionID: "mic", startMS: 0)
        mic.source = "Old preview"
        record.segments = [mic]
        let saved = try await store.save(record)
        let url = try XCTUnwrap(saved)
        record.revision += 1
        record.segments = []
        record.endedAt = Date()
        _ = try await store.save(record)
        XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains(mic.source))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: recovery.path).isEmpty)
    }
}
