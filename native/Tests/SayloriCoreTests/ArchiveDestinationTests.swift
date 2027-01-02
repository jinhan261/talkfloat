import XCTest
@testable import SayloriCore

final class ArchiveDestinationTests:XCTestCase {
    func testFreshBrandStorageDoesNotRestoreRetiredCheckpoints()async throws{
        XCTAssertEqual(TranscriptStore.defaultDirectory.deletingLastPathComponent().lastPathComponent,"TalkFloat")
        XCTAssertEqual(TranscriptStore.defaultRecoveryDirectory.deletingLastPathComponent(),TranscriptStore.defaultDirectory.deletingLastPathComponent())
        let (root,_,_)=try folders()
        let old=root.appendingPathComponent("Saylori"),fresh=root.appendingPathComponent("TalkFloat")
        let oldRecords=old.appendingPathComponent("Recordings"),newRecords=fresh.appendingPathComponent("Recordings")
        for url in [oldRecords,newRecords]{try FileManager.default.createDirectory(at:url,withIntermediateDirectories:true)}
        let oldRecovery=old.appendingPathComponent("Recovery")
        _ = try await TranscriptStore(directory:oldRecords,recoveryDirectory:oldRecovery).save(record())
        let store=TranscriptStore(directory:newRecords,recoveryDirectory:fresh.appendingPathComponent("Recovery"))
        try await store.recoverInterrupted(legacyDirectory:newRecords)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath:newRecords.path).isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:oldRecovery.path).count,1)
        let saved=try await store.save(record(ended:true))
        XCTAssertEqual(try XCTUnwrap(saved).deletingLastPathComponent().path,newRecords.path)
    }
    private func record(ended:Bool=false)->MeetingRecord {
        var r=MeetingRecord(sourceName:"System + mic")
        var s=CaptionSegment(sessionID:"s",startMS:0)
        s.source="We meet on Friday.";s.translation="我们周五见。";s.sourceFinal=true;s.translationFinal=true
        var m=s;m.id=UUID();m.sessionID="m";m.origin = .microphone;m.source="I will join.";m.translation="我会参加。"
        r.segments=[s,m];r.revision=2
        if ended{r.endedAt=Date();r.status="已结束"}
        return r
    }
    private func folders()throws->(URL,URL,URL) {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("talkfloat-archive-test-\(UUID())")
        let records=root.appendingPathComponent("Records")
        try FileManager.default.createDirectory(at:records,withIntermediateDirectories:true)
        addTeardownBlock{try? FileManager.default.removeItem(at:root)}
        return(root,records,root.appendingPathComponent("Recovery"))
    }
    func testRerouteRecoveryRequiresExplicitChoiceAndPreservesConflicts() async throws {
        let (root, old, recovery) = try folders()
        let first = TranscriptStore(directory: old, recoveryDirectory: recovery)
        let original = try await first.save(record())
        let name = try XCTUnwrap(original).lastPathComponent
        let other = root.appendingPathComponent("Other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: old, to: root.appendingPathComponent("Detached"))
        let restarted = TranscriptStore(directory: other, recoveryDirectory: recovery)
        do { try await restarted.recoverInterrupted(); XCTFail("Missing volume") } catch {}
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: other.path).isEmpty)
        let target = other.appendingPathComponent(name)
        try Data("unrelated".utf8).write(to: target)
        do { try await restarted.recoverInterrupted(useCurrentDirectory: true); XCTFail("Conflict") } catch {}
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "unrelated")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: recovery.path).count, 1)
        try FileManager.default.moveItem(at: target, to: root.appendingPathComponent("Unrelated"))
        try await restarted.recoverInterrupted(useCurrentDirectory: true)
        let markdown = try String(contentsOf: target, encoding: .utf8)
        XCTAssertTrue(markdown.contains("我们周五见。") && markdown.contains("已恢复"))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: recovery.path).isEmpty)
    }

    func testAutosaveDefersMarkdownButRecoversLatestRevisionAndFlushesOnPause() async throws {
        for restart in [true, false] {
            let (_, folder, recovery) = try folders()
            let store = TranscriptStore(directory: folder, recoveryDirectory: recovery)
            var value = record()
            let first = try await store.save(value, autosaving: true)
            let url = try XCTUnwrap(first)
            value.revision += 1
            value.segments[0].translation = "新的文字"
            let deferred = try await store.save(value, autosaving: true)
            XCTAssertNil(deferred)
            XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains("新的文字"))
            if restart {
                try await TranscriptStore(directory: folder, recoveryDirectory: recovery).recoverInterrupted()
            } else {
                value.revision += 1
                value.status = "已暂停"
                _ = try await store.save(value)
            }
            let markdown = try String(contentsOf: url, encoding: .utf8)
            XCTAssertTrue(markdown.contains("新的文字") && markdown.contains(restart ? "已恢复" : "已暂停"))
        }
    }

    func testRecoveryKeepsReplacedOriginalAndRetainsPrivateCheckpoint() async throws {
        let (root, folder, recovery) = try folders()
        let value = record()
        let saved = try await TranscriptStore(directory: folder, recoveryDirectory: recovery).save(value)
        let target = try XCTUnwrap(saved)
        let checkpoint = recovery.appendingPathComponent(value.id.uuidString + ".plist")
        let snapshot = try Data(contentsOf: checkpoint)
        let restarted = TranscriptStore(directory: folder, recoveryDirectory: recovery)
        var other = value
        other.sourceName = "Different audio source"
        for replacement in ["Unrelated note", other.markdown] {
            try Data(replacement.utf8).write(to: target, options: .atomic)
            do { try await restarted.recoverInterrupted(); XCTFail("Replaced original must survive recovery") }
            catch { XCTAssertEqual((error as? CocoaError)?.code, .fileWriteFileExists) }
            XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), replacement)
            XCTAssertEqual(try Data(contentsOf: checkpoint), snapshot)
        }
        let document = root.appendingPathComponent("Copy.md")
        try Data(value.markdown.utf8).write(to: document)
        try FileManager.default.removeItem(at: target)
        try FileManager.default.createSymbolicLink(at: target, withDestinationURL: document)
        do { try await restarted.recoverInterrupted(); XCTFail("Must not follow symlink") }
        catch { XCTAssertEqual((error as? CocoaError)?.code, .fileWriteFileExists) }
        XCTAssertTrue(try target.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true)
        XCTAssertEqual(try Data(contentsOf: checkpoint), snapshot)
        try FileManager.default.removeItem(at: target)
        try await restarted.recoverInterrupted()
        XCTAssertTrue(try String(contentsOf: target, encoding: .utf8).contains("已恢复"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkpoint.path))
    }

    func testSearchReusesSnapshotUntilRefreshOrFolderChange() async throws {
        let (root, folder, recovery) = try folders()
        let store = TranscriptStore(directory: folder, recoveryDirectory: recovery)
        let saved = try await store.save(record(ended: true))
        let index = MeetingIndex(), revision = UUID()
        let initial = try await index.search(in: folder, revision: revision, query: "")
        XCTAssertEqual(initial.count, 1)
        let file = try XCTUnwrap(saved)
        try FileManager.default.moveItem(at: file, to: root.appendingPathComponent(file.lastPathComponent))
        let cached = try await index.search(in: folder, revision: revision, query: " 周五 ")
        let missing = try await index.search(in: folder, revision: revision, query: "周四")
        XCTAssertEqual(cached, initial)
        XCTAssertTrue(missing.isEmpty)
        let refreshed = try await index.search(in: folder, revision: UUID(), query: "")
        XCTAssertTrue(refreshed.isEmpty)
        let elsewhere = try await index.search(in: root, revision: revision, query: "FRIDAY")
        XCTAssertEqual(elsewhere.count, 1)
        let changed = try await index.search(in: folder, revision: revision, query: "")
        XCTAssertTrue(changed.isEmpty)
    }

    func testOnlyMarkdownInSelectedFolderAndCheckpointRemovedAfterEnd()async throws{
        let (_,folder,recovery)=try folders();let store=TranscriptStore(directory:folder,recoveryDirectory:recovery)
        var r=record();let saved=try await store.save(r);let url=try XCTUnwrap(saved)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:folder.path),[url.lastPathComponent])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:recovery.path).count,1)
        r.revision += 1;r.endedAt=Date();r.status="已结束";_ = try await store.save(r)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath:recovery.path).isEmpty)
        let md=try String(contentsOf:url,encoding:.utf8)
        for text in ["We meet on Friday.","我们周五见。","I will join.","我会参加。","麦克风声音"]{XCTAssertTrue(md.contains(text))}
    }
    func testRestartRecoversIntoOriginalFolderEvenAfterPreferenceChanges()async throws{
        let (root,folder,recovery)=try folders();let r=record()
        let saved=try await TranscriptStore(directory:folder,recoveryDirectory:recovery).save(r);let url=try XCTUnwrap(saved)
        let other=root.appendingPathComponent("Other");try FileManager.default.createDirectory(at:other,withIntermediateDirectories:true)
        try await TranscriptStore(directory:other,recoveryDirectory:recovery).recoverInterrupted()
        XCTAssertTrue(try String(contentsOf:url,encoding:.utf8).contains("已恢复"))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath:other.path).isEmpty)
    }
    func testFailedFinalRetainsNewerCheckpointAndCanRetryAnotherFolder()async throws{
        let (root,folder,recovery)=try folders();let store=TranscriptStore(directory:folder,recoveryDirectory:recovery)
        let old=record();_ = try await store.save(old)
        try FileManager.default.removeItem(at:folder)
        var final=old;final.revision=3;final.endedAt=Date();final.status="已结束";final.segments[0].translation="我们星期五见。"
        do{_ = try await store.save(final);XCTFail("Missing folder must not be recreated")}catch{}
        _ = try await store.save(old)
        let cp=try PropertyListDecoder().decode(TranscriptStore.Checkpoint.self,from:Data(contentsOf:recovery.appendingPathComponent(final.id.uuidString+".plist")))
        XCTAssertEqual(cp.record.revision,3);XCTAssertNotNil(cp.record.endedAt)
        let other=root.appendingPathComponent("Other");try FileManager.default.createDirectory(at:other,withIntermediateDirectories:true)
        try await store.changeDirectory(to:other)
        let saved=try await store.save(final);let url=try XCTUnwrap(saved)
        XCTAssertEqual(url.deletingLastPathComponent().path,other.path)
        XCTAssertTrue(try String(contentsOf:url,encoding:.utf8).contains("我们星期五见。"))
        _ = try await store.save(old)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath:recovery.path).isEmpty)
    }
    func testLegacyOwnedJSONIsBackedUpAndUnrelatedJSONUntouched()async throws{
        let (_,folder,recovery)=try folders();let r=record(ended:true)
        let formatter=DateFormatter();formatter.dateFormat="yyyyMMdd-HHmmss"
        let base=folder.appendingPathComponent("\(formatter.string(from:r.startedAt))-\(r.id.uuidString.prefix(8))")
        let encoder=JSONEncoder();encoder.dateEncodingStrategy = .iso8601
        let json=try encoder.encode(r);try json.write(to:base.appendingPathExtension("json"))
        try Data(r.markdown.utf8).write(to:base.appendingPathExtension("md"))
        let unrelated=folder.appendingPathComponent("unrelated.json");try json.write(to:unrelated)
        try await TranscriptStore(directory:folder,recoveryDirectory:recovery).recoverInterrupted(legacyDirectory:folder)
        XCTAssertTrue(FileManager.default.fileExists(atPath:unrelated.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath:base.appendingPathExtension("json").path))
        XCTAssertEqual(try Data(contentsOf:recovery.appendingPathComponent("Legacy").appendingPathComponent(base.lastPathComponent+".json")),json)
        XCTAssertEqual(try String(contentsOf:base.appendingPathExtension("md"),encoding:.utf8),r.markdown)
    }
}
