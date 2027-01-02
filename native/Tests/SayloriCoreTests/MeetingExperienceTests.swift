import XCTest
@testable import SayloriCore

final class MeetingExperienceTests: XCTestCase {
    func testAutomaticOnlySelectsLocalEngines() {
        XCTAssertEqual(MeetingEngine.automatic.resolve(nanoReady: false), .local)
        XCTAssertEqual(MeetingEngine.automatic.resolve(nanoReady: true), .cohereNano)
        for engine in TranslationMode.allCases {
            XCTAssertEqual(MeetingEngine(engine).resolve(nanoReady: false), engine)
            XCTAssertEqual(MeetingEngine(engine).resolve(nanoReady: true), engine)
        }
    }

    func testAStoredCloudChoiceIsNoLongerAnEngine() {
        // SessionModel then uses the automatic, on-device choice.
        XCTAssertNil(MeetingEngine(rawValue: "cloud"))
        XCTAssertEqual(MeetingEngine.allCases.map(\.rawValue), ["automatic", "apple", "nano"])
    }

    func testOutputRanksAppsOnlyInExplicitPicker() {
        let remote = AudioSource(id: "com.example.remote", name: "UU 远程")
        let list = MeetingSourceList(apps: [.chrome, remote, remote], outputs: ["com.example.remote.helper", ""])
        XCTAssertEqual(list.applications, [remote, .chrome])
        XCTAssertEqual(MeetingSourceList.primary(selected: .system), [.system])
        XCTAssertEqual(MeetingSourceList.primary(selected: .chrome), [.system, .chrome])
        XCTAssertEqual(MeetingSourceList.primary(selected: remote), [.system, remote])
    }

    func testPickerDoesNotInjectKnownAppsOrHelpers() {
        let meeting = AudioSource(id: "app.video", name: "Call")
        let demo = AudioSource(id: "app.video.demo", name: "Demo")
        let list = MeetingSourceList(apps: [meeting, demo, demo, .system], outputs: ["app.video.demo.helper", "com.google.Chrome"])
        XCTAssertEqual(list.applications, [demo, meeting])
        XCTAssertFalse(AudioSource.chrome.matches("com.google.ChromeBeta"))
        XCTAssertTrue(MeetingSourceList(apps: [], outputs: ["com.google.Chrome"]).applications.isEmpty)
    }

    func testRunningAppSearchHandlesEnglishAndChinese() {
        let lark = AudioSource(id: "test.lark", name: "飞书")
        let list = MeetingSourceList(apps: [lark, .chrome], outputs: [])
        XCTAssertEqual(list.matching("  CHRO "), [.chrome])
        XCTAssertEqual(list.matching("书"), [lark])
        XCTAssertEqual(list.matching("  "), list.applications)
        XCTAssertTrue(list.matching("other").isEmpty)
    }

    func testSourceSelectionNeverWidensWhenApplicationStops() {
        let app = AudioSource(id: "com.example.Meet", name: "Meet")
        let list = MeetingSourceList(apps: [], outputs: [])
        XCTAssertEqual(MeetingSourceList.primary(selected: app), [.system, app])
        XCTAssertTrue(list.applications.isEmpty)
        XCTAssertFalse(app.matches("com.example"))
    }

    func testSilenceAndSpeechAreIndependent() {
        let now = Date()
        func hint(_ signal: Date?, _ speech: Date?, _ translation: Date?) -> ListeningHint {
            ListeningHint.status(now: now, started: now.addingTimeInterval(-30), signal: signal, recognized: speech, translated: translation)
        }
        XCTAssertEqual(hint(nil, nil, nil), .silent)
        XCTAssertEqual(hint(now, nil, nil), .awaitingSpeech)
        XCTAssertEqual(hint(now, now, nil), .translating)
        XCTAssertEqual(hint(now, now, now), .ready)
        XCTAssertEqual(hint(now.addingTimeInterval(-12), now, now), .quiet)
        XCTAssertEqual(hint(now.addingTimeInterval(-61), now, now), .silent)
        XCTAssertEqual(hint(now, now.addingTimeInterval(-15), now.addingTimeInterval(-14)), .awaitingSpeech)
    }

    func testOwnMicrophoneSpeechIsNotReportedAsSilence() {
        let now = Date()
        func hint(_ signal: Date?, _ speech: Date?, mic: Date?) -> ListeningHint {
            ListeningHint.status(now: now, started: now.addingTimeInterval(-90), signal: signal, recognized: speech, translated: speech, microphone: mic)
        }
        XCTAssertEqual(hint(nil, nil, mic: now), .ready)
        XCTAssertEqual(hint(now.addingTimeInterval(-30), nil, mic: now), .ready)
        XCTAssertEqual(hint(now, nil, mic: now), .ready)
        XCTAssertEqual(hint(now.addingTimeInterval(-30), nil, mic: now.addingTimeInterval(-20)), .quiet)
    }

    func testRenameKeepsTranscriptAndRejectsChangedFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("TalkFloat-Rename-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptStore(directory: root, recoveryDirectory: root.appendingPathComponent("Recovery"))
        var record = MeetingRecord(sourceName: "Zoom")
        record.engine = .local
        var item = CaptionSegment(sessionID: "fixture", startMS: 0)
        item.source = "Budget approved."
        item.translation = "标题：预算已通过。"
        record.segments = [item]
        record.status = "已结束"
        record.endedAt = record.startedAt.addingTimeInterval(1500)
        _ = try await store.save(record)
        let original = try XCTUnwrap(MeetingLibrary.documents(in: root).first)
        XCTAssertNil(original.name)
        XCTAssertEqual(original.displayName, "Zoom")
        XCTAssertEqual(try XCTUnwrap(original.duration), 1500, accuracy: 1)
        let named = try MeetingLibrary.rename(original, to: "  预算\n评审 ", in: root)
        XCTAssertEqual(named.name, "预算 评审")
        XCTAssertEqual(named.lines, original.lines)
        XCTAssertEqual(try MeetingLibrary.documents(in: root, query: "评审").count, 1)
        XCTAssertThrowsError(try MeetingLibrary.rename(original, to: "Stale", in: root))
        let again = try MeetingLibrary.rename(named, to: "周会", in: root)
        XCTAssertEqual(again.markdown.components(separatedBy: "\n标题：周会").count, 2)
        XCTAssertEqual(try MeetingLibrary.rename(again, to: " ", in: root).markdown, original.markdown)
        // A continued meeting writes the chosen title back into the same file.
        record.title = "周会"
        XCTAssertEqual(MeetingDocument(url: named.url, markdown: record.markdown)?.name, "周会")
    }

    func testReopenedMeetingContinuesInTheSameFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("TalkFloat-Reopen-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptStore(directory: root, recoveryDirectory: root.appendingPathComponent("Recovery"))
        var record = MeetingRecord(sourceName: "Zoom")
        var item = CaptionSegment(sessionID: "fixture", startMS: 0)
        item.source = "First part."
        record.segments = [item]
        record.endedAt = Date()
        record.status = "已结束"
        let first = try await store.save(record)
        record.revision += 1
        let ignored = try await store.save(record)
        XCTAssertNil(ignored)
        await store.reopen(record.id)
        item.id = UUID()
        item.startMS = 90_000
        item.source = "Second part."
        record.segments.append(item)
        record.revision += 1
        let second = try await store.save(record)
        XCTAssertEqual(first, second)
        let text = try String(contentsOf: XCTUnwrap(second), encoding: .utf8)
        XCTAssertTrue(text.contains("First part.") && text.contains("Second part."))
    }

    func testShortcutConflictsUsePhysicalKeyNotPrintedLabel() {
        let key = MeetingShortcut(code: 31, modifiers: 256, key: "O")
        XCTAssertTrue(key.conflicts(with: .init(code: 31, modifiers: 256, key: "o")))
        XCTAssertFalse(key.conflicts(with: .init(code: 31, modifiers: 512, key: "O")))
    }

    func testMeetingNumbersAmountsAndDatesSurviveReordering() {
        let plan = MeetingLanguage("Budget USD 3,000.25 by Friday, March 12, 2027 at 10:30 AM.", detectNames: false)
        XCTAssertEqual(plan.input, "Budget TFQ0QZ by TFQ1QZ, TFQ2QZ at TFQ3QZ.")
        XCTAssertEqual(plan.restoring("TFQ2QZ（TFQ1QZ）TFQ3QZ 前预算为 TFQ0QZ。"), "2027年3月12日（周五）10:30 AM 前预算为 USD 3,000.25。")
    }

    func testNaturalDatesAndTimesAvoidUnnecessaryRewrites() {
        let time = MeetingLanguage("The meeting starts on Tuesday at 10 in the morning.", detectNames: false)
        XCTAssertTrue(time.preservesFacts(in: "会议将于星期二上午十点开始。"))
        XCTAssertFalse(time.preservesFacts(in: "会议将于周三上午10点开始。"))
        let money = MeetingLanguage("The budget is $3,000, not $13,000.", detectNames: false)
        XCTAssertTrue(money.preservesFacts(in: "预算是3000美元，而非13000美元。"))
        XCTAssertFalse(money.preservesFacts(in: "预算是13000美元。"))
        XCTAssertFalse(money.preservesFacts(in: "预算是$13,000，不是$13,000。"))
    }

    func testNeverGuessDamagedAmounts() {
        let plan = MeetingLanguage("Use $3,000, not $13,000.", detectNames: false)
        XCTAssertNil(plan.restoring("使用 TFQ0QZ。"))
        XCTAssertNil(plan.restoring("使用 TFQ1QZ，不是 TFQ1QZ。"))
        XCTAssertNil(plan.restoring("TFQ1QZ TFQ7QZ"))
        XCTAssertEqual(plan.restoring("使用 tfq0qz，不是 TFQ 1 QZ。"), "使用 $3,000，不是 $13,000。")
        let original = MeetingLanguage("Project TFQ0QZ")
        XCTAssertFalse(original.hasFacts)
    }

    func testMixedSpeechPreservesCurrencyAndChinese() {
        let mixed = "预算是 USD 3,000 by Friday，下一步 please call Alice Chen. 好的。"
        XCTAssertEqual(MeetingLanguage.englishRanges(in: mixed).map { (mixed as NSString).substring(with: $0) },
                       ["USD 3,000 by Friday", "please call Alice Chen."])
        XCTAssertTrue(MeetingLanguage.englishRanges(in: "下周五，下午两点。").isEmpty)
        let names = MeetingLanguage("Please call Alice Chen on Monday.")
        XCTAssertEqual(names.restoring(names.input), "Please call Alice Chen on 周一.")
    }

    func testDecimalsAndLeadingSignsRoundTrip() {
        let plan = MeetingLanguage("Change -3.4 percent to 2.8% in 2026.", detectNames: false)
        XCTAssertEqual(plan.restoring(plan.input), "Change -3.4% to 2.8% in 2026.")
    }

    func testLibrarySearchOnlyFindsFinishedAppDocuments() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("TalkFloat-Library-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptStore(directory: root, recoveryDirectory: root.appendingPathComponent("Recovery"))
        var record = MeetingRecord(sourceName: "Teams；麦克风按片段标注")
        var item = CaptionSegment(sessionID: "fixture", startMS: 0)
        item.translation = "预算已通过。"
        item.source = "Budget approved."
        item.sourceFinal = true
        item.translationFinal = true
        record.segments = [item]
        _ = try await store.save(record)
        XCTAssertTrue(try MeetingLibrary.documents(in: root).isEmpty)
        record.status = "已结束"
        record.endedAt = Date()
        record.revision += 1
        let written = try await store.save(record)
        let url = try XCTUnwrap(written)
        let decoy = root.appendingPathComponent("20261215-093000-ABCD1234.md")
        try Data("# Private notes".utf8).write(to: decoy)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("20261215-083000-ABCD1234.md"), withDestinationURL: url)
        try Data(record.markdown.utf8).write(to: root.appendingPathComponent("personal.md"))
        let docs = try MeetingLibrary.documents(in: root)
        XCTAssertEqual(docs.count, 1)
        XCTAssertEqual(docs.first?.source, "Teams")
        XCTAssertEqual(docs.first?.excerpt(""), "预算已通过。")
        XCTAssertEqual(try MeetingLibrary.documents(in: root, query: "budget"), docs)
        XCTAssertEqual(try MeetingLibrary.documents(in: root, query: "预算"), docs)
        XCTAssertTrue(try MeetingLibrary.documents(in: root, query: "absent").isEmpty)
        XCTAssertThrowsError(try MeetingLibrary.read(url, in: root.deletingLastPathComponent()))
        let original = try XCTUnwrap(docs.first)
        try Data((record.markdown + "\nupdated").utf8).write(to: url)
        XCTAssertThrowsError(try MeetingLibrary.moveToTrash(original, in: root))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }
}
