import XCTest
@testable import SayloriCore

final class TranscriptTests:XCTestCase {
    /// One recognized turn. The caller keeps the value to send later revisions of it.
    private func turn(_ source:String,_ translation:String="",_ start:Int=0,_ end:Int=0,session:String="s",origin:AudioOrigin = .system,final:Bool=true)->CaptionSegment {
        var item=CaptionSegment(sessionID:session,startMS:start)
        item.endMS=end;item.origin=origin;item.source=source;item.translation=translation
        item.sourceFinal=final;item.translationFinal=final && !translation.isEmpty
        return item
    }
    func testRecentWindowSkipsEmptyTurnsAndLeavesFullArchiveIntact() {
        var state=CaptionState()
        for index in 0..<1000 { state.upsertLocal(turn("Sentence \(index).","",index*100,index*100+90)) }
        // Leaves an empty slot behind, exactly like a withdrawn draft in a meeting.
        let noise=turn("Obrigado","",100000,100900,final:false)
        state.upsertLocal(noise)
        XCTAssertTrue(state.withdrawDraft(noise.id,sessionID:"s"))
        let recent=state.recentSegments(limit:64)
        XCTAssertEqual(recent.count,64)
        XCTAssertEqual(recent.first?.source,"Sentence 936.")
        XCTAssertEqual(recent.last?.source,"Sentence 999.")
        XCTAssertEqual(state.segments.count,1000)
        XCTAssertEqual(state.context.map(\.source),["Sentence 996.","Sentence 997.","Sentence 998."])
        XCTAssertTrue(state.recentSegments(limit:0).isEmpty)
        XCTAssertTrue(state.recentSegments(limit:-1).isEmpty)
    }
    func testLateTranslationStaysWithItsOwnSentence() {
        var state=CaptionState()
        var first=turn("First.","",100,500),second=turn("Second","",600,900,final:false)
        state.upsertLocal(first);state.upsertLocal(second)
        first.translation="第一句。";first.translationFinal=true
        state.upsertLocal(first)
        XCTAssertEqual(state.current?.source,"Second");XCTAssertEqual(state.current?.translation,"")
        XCTAssertEqual(state.context.first?.source,"First.");XCTAssertEqual(state.context.first?.translation,"第一句。")
        second.source="Second.";second.sourceFinal=true;second.translation="第二句。";second.translationFinal=true
        state.upsertLocal(second)
        XCTAssertEqual(state.segments.count,2);XCTAssertEqual(state.current?.translation,"第二句。")
        XCTAssertEqual(state.previous,"第一句。")
        XCTAssertEqual(state.recentSegments(limit:10),state.segments)
        XCTAssertEqual(state.recentSegments(limit:1).first?.translation,"第二句。")
    }
    func testResumeKeepsHistoryEvenWhenAudioTimestampsRestart() {
        var state=CaptionState()
        for session in ["a","b"] { state.upsertLocal(turn("Again.","再来。",session:session)) }
        XCTAssertEqual(state.segments.count,2)
        XCTAssertNotEqual(state.segments[0].sessionID,state.segments[1].sessionID)
        XCTAssertEqual(state.segments.map(\.translation),["再来。","再来。"])
    }
    func testFinalCorrectionReplacesPartialWithoutLosingOldSentences() {
        var state=CaptionState()
        for index in 0..<20 {
            var item=turn("Thirteen","一万三",index*100,index*100+90,final:false)
            state.upsertLocal(item)
            item.source="Three thousand.";item.translation="三千。";item.sourceFinal=true;item.translationFinal=true
            state.upsertLocal(item)
        }
        XCTAssertEqual(state.segments.count,20);XCTAssertEqual(state.context.count,3)
        XCTAssertTrue(state.segments.allSatisfy{$0.source=="Three thousand." && $0.translation=="三千。"})
    }
    func testArchiveRoundTripAndInterruptedRecovery() async throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent("saylori-test-\(UUID())")
        defer{try? FileManager.default.removeItem(at:dir)}
        var item=turn("Not thirteen.","不是十三");item.translationFinal=false
        var record=MeetingRecord(sourceName:"Chrome");record.segments=[item]
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        let store=TranscriptStore(directory:dir,recoveryDirectory:dir.appendingPathComponent(".recovery"))
        let result=try await store.save(record);let md=try XCTUnwrap(result)
        XCTAssertTrue(try String(contentsOf:md).contains("中文（未定稿）：不是十三"))
        try await store.recoverInterrupted()
        let recovered=try String(contentsOf:md,encoding:.utf8)
        XCTAssertTrue(recovered.contains("已恢复"))
        XCTAssertTrue(recovered.contains("Not thirteen."))
        XCTAssertFalse(FileManager.default.fileExists(atPath:md.deletingPathExtension().appendingPathExtension("json").path))
    }
    func testLateAutosaveCannotOverwriteFinalArchive() async throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent("saylori-test-\(UUID())")
        defer{try? FileManager.default.removeItem(at:dir)}
        var record=MeetingRecord(sourceName:"系统")
        var s=CaptionSegment(sessionID:"s",startMS:0);s.source="Hello";record.segments=[s]
        let old=record;record.status="已结束";record.endedAt=Date();record.revision=2
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        let store=TranscriptStore(directory:dir,recoveryDirectory:dir.appendingPathComponent(".recovery"));let saved=try await store.save(record);let md=try XCTUnwrap(saved)
        _ = try await store.save(old)
        XCTAssertTrue(try String(contentsOf:md).contains("状态：已结束"))
    }
    func testSimultaneousMicrophoneAndSystemNeverCrossPair() {
        var state=CaptionState()
        var other=turn("Other","",100,900,session:"speaker",final:false)
        var mine=turn("My","",100,900,session:"mic",origin:.microphone,final:false)
        state.upsertLocal(other);state.upsertLocal(mine)
        mine.source="My voice.";mine.sourceFinal=true;mine.translation="我的声音。";mine.translationFinal=true
        other.source="Other voice.";other.sourceFinal=true;other.translation="对方声音。";other.translationFinal=true
        state.upsertLocal(mine);state.upsertLocal(other)
        XCTAssertEqual(state.segments.count,2)
        XCTAssertEqual(state.segments.map(\.translation),["对方声音。","我的声音。"])
        XCTAssertEqual(state.segments.map(\.audioOrigin),[.system,.microphone])
        var record=MeetingRecord(sourceName:"Chrome + mic");record.segments=state.segments
        XCTAssertTrue(record.markdown.contains("麦克风声音"))
    }
    func testOldArchiveWithoutOriginStillDecodes()throws {
        let item=CaptionSegment(sessionID:"old",startMS:1)
        let data=try JSONEncoder().encode(item)
        let decoded=try JSONDecoder().decode(CaptionSegment.self,from:data)
        XCTAssertNil(decoded.origin);XCTAssertEqual(decoded.audioOrigin,.system)
    }
    func testArchiveDisclosesAnUnfinishedInterruption()throws {
        var record=MeetingRecord(sourceName:"Chrome")
        record.interruptions=[MeetingInterruption(origin:.system,reason:"暂时中断")]
        XCTAssertTrue(record.markdown.contains("未恢复"))
        let decoded=try JSONDecoder().decode(MeetingRecord.self,from:JSONEncoder().encode(record))
        XCTAssertEqual(decoded.interruptions?.count,1)
    }
    func testMissingTranslationIsNotShownAsFinishedInTheArchive() {
        var state=CaptionState();state.upsertLocal(turn("A recognized sentence.","",100,1000))
        XCTAssertFalse(state.current?.translationFinal ?? true)
        var record=MeetingRecord(sourceName:"麦克风声音");record.segments=state.segments
        XCTAssertTrue(record.markdown.contains("中文（未定稿）：未收到译文"))
    }
    func testSilentResultsCannotEraseCurrentCaptionOrPolluteArchive() {
        var state=CaptionState();state.upsertLocal(turn("Hello.","你好。"))
        for text in ["","...","。"] { state.upsertLocal(turn(text,"",1000,1900)) }
        XCTAssertEqual(state.current?.source,"Hello.");XCTAssertEqual(state.segments.count,1)
        state.upsertLocal(turn("Next.","下一句。",2000,2900))
        XCTAssertEqual(state.segments.count,2);XCTAssertEqual(state.current?.translation,"下一句。")
    }
    func testEmptyConnectionDoesNotCreateMeetingFile() async throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent("saylori-test-\(UUID())")
        let result=try await TranscriptStore(directory:dir).save(MeetingRecord(sourceName:"系统"))
        XCTAssertNil(result);XCTAssertFalse(FileManager.default.fileExists(atPath:dir.path))
    }
}

final class SentencePresentationTests:XCTestCase {
    func segment(_ text:String,_ cn:String,_ start:Int,_ end:Int,_ session:String="mic")->CaptionSegment{
        var s=CaptionSegment(sessionID:session,startMS:start);s.endMS=end;s.source=text;s.translation=cn;s.sourceFinal=true;s.translationFinal=true;s.origin = .microphone;return s
    }
    func testActualSplitQuestionRemainsOneSentence(){
        let a=segment("Do you think ","你认为",106112,106752)
        let b=segment("tomorrow will be raining? ","明天会下雨吗？",107552,108992)
        let grouped=CaptionPresentation.sentences([a,b])
        XCTAssertEqual(grouped.count,1);XCTAssertEqual(grouped[0].source,"Do you think tomorrow will be raining?")
        XCTAssertEqual(grouped[0].translation,"你认为明天会下雨吗？")
        var record=MeetingRecord(sourceName:"麦克风");record.segments=[a,b]
        XCTAssertEqual(record.segments.count,2);XCTAssertTrue(record.markdown.contains("Do you think tomorrow will be raining?"))
    }
    func testPausesStopsAndOtherChannelsDoNotMerge(){
        let a=segment("Do you think","你认为",0,640)
        XCTAssertEqual(CaptionPresentation.sentences([a,segment("Next?","下一句？",3000,5000)]).count,2)
        XCTAssertEqual(CaptionPresentation.sentences([a,segment("Next?","下一句？",800,1200,"system")]).count,2)
        XCTAssertEqual(CaptionPresentation.sentences([segment("Done.","完。",0,640),segment("Next?","下一句？",800,1200)]).count,2)
    }
    func testDraftIsShownUntilItsFinalReplacesIt(){
        var state=CaptionState();state.upsertLocal(segment("Hello.","你好。",0,1000))
        var item=segment("We will discuss","我们将讨论",1100,2500);item.sourceFinal=false;item.translationFinal=false;item.provisional=true
        state.upsertLocal(item)
        XCTAssertEqual(CaptionPresentation.live(state.segments).last?.translation,"我们将讨论")
        item.source="We will discuss the budget.";item.translation="我们将讨论预算。";item.endMS=4000
        item.sourceFinal=true;item.translationFinal=true;item.provisional=nil
        state.upsertLocal(item)
        let result=CaptionPresentation.live(state.segments)
        XCTAssertEqual(result.count,2);XCTAssertNil(result.last?.provisional)
        XCTAssertEqual(result.last?.translation,"我们将讨论预算。")
    }
}

final class PreviewSafetyTests:XCTestCase {
    func testVolatileSubwordAndDanglingConjunctionAreNotTranslated(){
        XCTAssertEqual(PreviewText.translationInput("In support of a strong econ",stable:false),"In support of a strong")
        XCTAssertEqual(PreviewText.translationInput("The labor market with continued strong job gains and"),"The labor market with continued strong job gains")
        XCTAssertEqual(PreviewText.translationInput("Do you think tomorrow will be raining?",stable:false),"Do you think tomorrow will be raining?")
    }
    func testMicrophoneEchoDraftIsHiddenWithoutAClockButAFinalStays(){
        var sys=CaptionSegment(sessionID:"sys",startMS:100);sys.source="Our economy has made considerable progress";sys.endMS=4000;sys.origin = .system
        var mic=sys;mic.id=UUID();mic.sessionID="mic";mic.origin = .microphone;mic.provisional=true;mic.translation="经济已经取得进展";mic.previewUpdatedAt=Date()
        XCTAssertEqual(CaptionPresentation.live([sys,mic]).count,1)
        mic.provisional=nil;mic.translationFinal=true
        XCTAssertEqual(CaptionPresentation.live([sys,mic]).count,2)
    }
}
