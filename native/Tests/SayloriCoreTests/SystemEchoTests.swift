import XCTest
@testable import SayloriCore

final class SystemEchoTests:XCTestCase {
    private let epoch=Date(timeIntervalSince1970:1000)
    private func segment(_ origin:AudioOrigin,_ text:String,_ start:Int,_ end:Int,_ offset:Double=0)->CaptionSegment {
        var item=CaptionSegment(sessionID:origin.rawValue,startMS:start)
        item.origin=origin;item.source=text;item.translation="测试译文";item.endMS=end
        item.sourceFinal=true;item.translationFinal=true;item.audioEpoch=epoch.timeIntervalSince1970+offset
        return item
    }
    /// Original exhaustive scan, kept as a small-data oracle for the index.
    private func scannedCandidates(_ items: [CaptionSegment], for mic: CaptionSegment) -> [Int] {
        items.indices.filter { index in
            let system = items[index]
            guard system.audioOrigin == .system, !system.source.isEmpty else { return false }
            guard let m = mic.audioEpoch, let s = system.audioEpoch else {
                let receipt = mic.previewUpdatedAt ?? mic.receivedAt
                return mic.provisional == true &&
                    abs(receipt.timeIntervalSince(system.previewUpdatedAt ?? system.receivedAt)) < 3
            }
            let m0 = m + Double(mic.startMS) / 1000
            let m1 = m + Double(max(mic.startMS + 80, mic.endMS)) / 1000
            let s0 = s + Double(system.startMS) / 1000
            let s1 = s + Double(max(system.startMS + 80, system.endMS)) / 1000
            return m0 < s1 + 0.6 && s0 < m1 + 0.6
        }
    }

    func testIndexedCandidatesMatchUnorderedLegacyAndClockedScan() {
        let items = (0..<257).map { ordinal -> CaptionSegment in
            let i = ordinal * 73 % 257
            let start = (i % 61) * 700
            let origin: AudioOrigin = i % 3 == 0 ? .microphone : .system
            var value = segment(origin, i % 17 == 0 ? "" : "Budget approval this Friday.",
                                start, start + i % 8 * 215, Double(i % 7) * 0.125)
            value.receivedAt = epoch.addingTimeInterval(Double(i % 80) / 2)
            if i % 4 == 0 { value.audioEpoch = nil }
            if i % 5 == 0 { value.previewUpdatedAt = value.receivedAt.addingTimeInterval(3.5) }
            value.provisional = i % 7 < 4
            return value
        }
        let index = SystemEchoMatcher.ReferenceIndex(items)
        var expected: [UUID: UUID] = [:]
        for mic in items where mic.audioOrigin == .microphone && !mic.source.isEmpty {
            let scanned = scannedCandidates(items, for: mic)
            XCTAssertEqual(index.candidates(for: mic), scanned)
            if let first = scanned.first { expected[mic.id] = items[first].id }
        }
        XCTAssertEqual(SystemEchoMatcher.matches(in: items), expected)
    }

    func testStrictOverlapAndPreviewBoundaries() {
        var mic = segment(.microphone, "Send the final draft today.", 1000, 1400)
        mic.provisional = true
        mic.receivedAt = epoch
        let spoken = [(0, 400), (0, 401), (1999, 2400), (2000, 2400), (350, 350)]
            .map { segment(.system, mic.source, $0.0, $0.1) }
        let receipts = [-3.0, -2.999, 2.999, 3.0].map { seconds -> CaptionSegment in
            var value = segment(.system, mic.source, 0, 5000)
            value.audioEpoch = nil
            value.receivedAt = epoch
            value.previewUpdatedAt = epoch.addingTimeInterval(seconds)
            return value
        }
        let items = spoken + receipts + [mic]
        let index = SystemEchoMatcher.ReferenceIndex(items)
        XCTAssertEqual(index.candidates(for: mic), [1, 2, 4, 6, 7])
        XCTAssertEqual(index.candidates(for: mic), scannedCandidates(items, for: mic))
        mic.provisional = false
        XCTAssertEqual(index.candidates(for: mic), [1, 2, 4])
    }

    func testSingleMatchUsesInputOrderAndSplitMatchUsesSpeechOrder() {
        let first = segment(.system, "Send the revised", 1000, 2000)
        let last = segment(.system, "proposal on Friday", 2000, 3000)
        let mic = segment(.microphone, "Send the revised proposal on Friday", 1050, 2990)
        XCTAssertEqual(SystemEchoMatcher.matches(in: [last, mic, first])[mic.id], first.id)
        let early = segment(.system, mic.source, 900, 3000)
        let late = segment(.system, mic.source, 1200, 2990)
        XCTAssertEqual(SystemEchoMatcher.matches(in: [late, mic, early])[mic.id], late.id)
    }

    func testTwoHoursOfShortTurnsAndOneLongOverlappingReference() {
        var items = [segment(.system, "Long caption", 0, 7_200_000)]
        for i in 0..<3600 {
            let start = i * 2000
            items.append(segment(.system, "Please confirm the project budget.", start, start + 1000))
            items.append(segment(.microphone, "Please confirm the project budget.", start, start + 1000))
        }
        let index = SystemEchoMatcher.ReferenceIndex(items)
        for i in stride(from: 2, to: items.count, by: 2) {
            XCTAssertEqual(index.candidates(for: items[i]), [0, i - 1])
        }
    }
    func testFinalEchoUsesAudioClocksNotArrivalOrder(){
        let sys=segment(.system,"Our economy has made considerable progress.",5000,9000)
        var mic=segment(.microphone,sys.source,2000,6000,3);mic.receivedAt=Date().addingTimeInterval(15)
        XCTAssertEqual(SystemEchoMatcher.matches(in:[sys,mic])[mic.id],sys.id)
        XCTAssertEqual(CaptionPresentation.live([sys,mic]).map(\.audioOrigin),[.system])
    }
    func testIndependentDoubleTalkIsPreserved(){
        let sys=segment(.system,"We will send the final proposal tomorrow morning.",1000,5000)
        let mic=segment(.microphone,"I disagree because we need more time to finish it.",1000,5000)
        XCTAssertTrue(SystemEchoMatcher.matches(in:[sys,mic]).isEmpty)
        XCTAssertEqual(CaptionPresentation.live([sys,mic]).count,2)
    }
    func testRepeatingAfterPlaybackIsNotEcho(){
        let sys=segment(.system,"Do you think tomorrow will be raining?",1000,4000)
        let mic=segment(.microphone,sys.source,6000,9000)
        XCTAssertTrue(SystemEchoMatcher.matches(in:[sys,mic]).isEmpty)
    }
    func testNegationAndChangedNumbersRemainIndependent(){
        XCTAssertFalse(SystemEchoMatcher.sameUtterance("I do not agree with the final proposal.","I do agree with the final proposal."))
        XCTAssertFalse(SystemEchoMatcher.sameUtterance("The budget is thirteen thousand dollars.","The budget is three thousand dollars."))
    }
    func testDifferentSegmentationAndPartialMicEcho(){
        let a=segment(.system,"Our economy has made",0,2000)
        let b=segment(.system,"considerable progress over the past year.",2000,5000)
        var mic=segment(.microphone,"Our economy has made considerable progress",100,4300)
        mic.provisional=true;mic.translationFinal=false;mic.previewUpdatedAt=Date()
        XCTAssertNotNil(SystemEchoMatcher.matches(in:[a,b,mic])[mic.id])
        XCTAssertFalse(CaptionPresentation.live([a,b, mic]).contains{$0.audioOrigin == .microphone})
    }
    func testSimilarUnorderedVocabularyNotEnough(){
        XCTAssertFalse(SystemEchoMatcher.sameUtterance("Tomorrow I will send the proposal, not today.","I will not send the proposal tomorrow, but today."))
    }
    func testLegacyFinalMicIsNotRemoved(){
        var sys=segment(.system,"The meeting starts on Tuesday morning.",0,3000)
        var mic=segment(.microphone,sys.source,0,3000);mic.audioEpoch=nil;sys.audioEpoch=nil
        XCTAssertTrue(SystemEchoMatcher.matches(in:[sys,mic]).isEmpty)
    }
    func testArchiveRetainsOriginalMicAndMarksEcho()async throws{
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer{try? FileManager.default.removeItem(at:dir)}
        let sys=segment(.system,"Our economy has made considerable progress.",1000,4000)
        let mic=segment(.microphone,sys.source,1100,4100)
        var record=MeetingRecord(sourceName:"Chrome");record.segments=[sys,mic]
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        let recovery=dir.appendingPathComponent(".recovery")
        let store=TranscriptStore(directory:dir,recoveryDirectory:recovery)
        let md=try await store.save(record)!
        let archived=try PropertyListDecoder().decode(TranscriptStore.Checkpoint.self,from:Data(contentsOf:recovery.appendingPathComponent(record.id.uuidString+".plist"))).record
        XCTAssertEqual(archived.segments.count,2)
        XCTAssertEqual(archived.segments[1].source,mic.source)
        XCTAssertEqual(archived.segments[1].possibleEchoOf,sys.id)
        XCTAssertTrue(try String(contentsOf:md,encoding:.utf8).contains("疑似系统外放回声"))
    }
    func testWeakLeakNeedsSustainedPlaybackEvidenceAndNoNearSpeech(){
        let gate=PlaybackEvidence()
        func pcm(_ amplitude:Int16)->Data{Data(repeating:0,count:0)+[Int16](repeating:amplitude,count:1280).withUnsafeBytes{Data($0)}}
        for i in 0..<10{let time=1+Double(i)*0.08;gate.observeSystem(pcm(2000),now:time);gate.observeMicrophone(pcm(20),now:time)}
        XCTAssertTrue(gate.isWeakPlaybackLeak(start:1,end:1.6))
        gate.observeMicrophone(pcm(2000),now:1.7)
        XCTAssertFalse(gate.isWeakPlaybackLeak(start:1,end:1.75))
        XCTAssertFalse(gate.isWeakPlaybackLeak(start:4,end:5))
    }
    func testLowLevelAloneDoesNotHideIndependentSpeech(){
        let gate=PlaybackEvidence()
        var sample=Int16(20);let data=Data(bytes:&sample,count:2)
        gate.observeMicrophone(data,now:1)
        XCTAssertFalse(gate.isWeakPlaybackLeak(start:0.5,end:1.1))
    }
    func testWeakPlaybackHallucinationNotShownButRawRecordKept(){
        let sys=segment(.system,"Our economy has made considerable progress.",1000,4000)
        var mic=segment(.microphone,"Storing gods creation opens the underworld.",1000,4000);mic.weakPlaybackLeak=true
        XCTAssertEqual(CaptionPresentation.live([sys,mic]).count,1)
        var record=MeetingRecord(sourceName:"Chrome");record.segments=[sys,mic]
        XCTAssertEqual(record.segments.count,2)
        XCTAssertTrue(record.markdown.contains(mic.source))
        XCTAssertTrue(record.markdown.contains("疑似系统外放回声"))
    }
}
