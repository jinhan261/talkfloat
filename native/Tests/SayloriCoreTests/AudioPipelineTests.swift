import XCTest
@testable import SayloriCore

private actor RecordingSender:AudioSending {
    enum Failure:Error{case disconnected}
    private(set) var packets:[Data]=[]
    private var failNext=false
    func rejectNext(){failNext=true}
    func send(_ audio:Data) async throws {
        if failNext{failNext=false;throw Failure.disconnected}
        packets.append(audio)
    }
}

private final class TestClock:@unchecked Sendable {
    private let lock=NSLock()
    private var value:Double
    init(_ value:Double){self.value=value}
    func read()->Double{lock.withLock{value}}
    func set(_ value:Double){lock.withLock{self.value=value}}
}

final class AudioRelayTests:XCTestCase {
    func testPreauthenticationAudioIsDiscardedRatherThanReplayed() async throws {
        let sender=RecordingSender(),clock=TestClock(10)
        let relay=AudioRelay(service:sender,uptime:{clock.read()})
        let dropped=try await relay.forward(AudioPacket(data:Data(count:2560),queuedAt:1))
        XCTAssertNil(dropped)
        await relay.enable()
        let sent=try await relay.forward(AudioPacket(data:Data(repeating:1,count:2560),queuedAt:9.9))
        let packets=await sender.packets
        XCTAssertEqual(packets.count,1)
        XCTAssertEqual(sent?.audioEndMS,80)
        XCTAssertEqual(try XCTUnwrap(sent).streamStartedUptime,9.82,accuracy:0.001)
    }
    func testPrerollKeepsOnlyTheLastSecondsInOrderAndTheirClock() async throws {
        let sender=RecordingSender(),clock=TestClock(0)
        let relay=AudioRelay(service:sender,preroll:0.24,uptime:{clock.read()})
        for i in 0..<5 {
            let dropped=try await relay.forward(AudioPacket(data:Data(repeating:UInt8(i),count:2560),queuedAt:Double(i)*0.08))
            XCTAssertNil(dropped)
        }
        await relay.enable()
        clock.set(0.4)
        let stats=try await relay.forward(AudioPacket(data:Data(repeating:5,count:2560),queuedAt:0.4))
        let packets=await sender.packets
        XCTAssertEqual(packets.map{$0[0]},[2,3,4,5])
        XCTAssertEqual(stats?.audioEndMS,320)
        XCTAssertEqual(try XCTUnwrap(stats).streamStartedUptime,0.08,accuracy:0.001)
    }
    func testAudioTimelineUsesPCMBytesInsteadOfNetworkJitter() async throws {
        let sender=RecordingSender(),clock=TestClock(2)
        let relay=AudioRelay(service:sender,uptime:{clock.read()})
        await relay.enable()
        let first=try await relay.forward(AudioPacket(data:Data(count:2560),queuedAt:1.9))
        clock.set(2.25)
        let second=try await relay.forward(AudioPacket(data:Data(count:1280),queuedAt:2.1))
        XCTAssertEqual(first?.audioEndMS,80)
        XCTAssertEqual(second?.audioEndMS,120)
        XCTAssertEqual(first?.streamStartedUptime,second?.streamStartedUptime)
        XCTAssertEqual(try XCTUnwrap(second).queueMS,150,accuracy:0.001)
    }
    func testFailedSendDoesNotAdvanceAudioClock() async throws {
        let sender=RecordingSender(),relay=AudioRelay(service:sender,uptime:{10})
        await relay.enable();await sender.rejectNext()
        do{
            _ = try await relay.forward(AudioPacket(data:Data(count:2560),queuedAt:9.8))
            XCTFail("Expected a transport failure")
        }catch{}
        let result=try await relay.forward(AudioPacket(data:Data(count:2560),queuedAt:9.9))
        XCTAssertEqual(result?.audioEndMS,80)
        XCTAssertEqual(try XCTUnwrap(result).streamStartedUptime,9.82,accuracy:0.001)
    }

    // MARK: Stalls on this Mac

    /// Packets of 80 ms, captured without a break from time zero.
    private func captured(_ index: Int) -> AudioPacket {
        AudioPacket(data: Data(repeating: UInt8(index % 200 + 1), count: 2560), queuedAt: Double(index + 1) * 0.08, position: index * 2560)
    }
    func testCatchesUpAfterAShortStall() async throws {
        let sender=RecordingSender(),clock=TestClock(0.08)
        let relay=AudioRelay(service:sender,uptime:{clock.read()})
        await relay.enable()
        _ = try await relay.forward(captured(0))
        clock.set(1.9)
        var last:AudioSendStats?
        for i in 1..<20 { last=try await relay.forward(captured(i)) }
        let packets=await sender.packets
        XCTAssertEqual(packets.map{$0[0]},(1...20).map{UInt8($0)})
        XCTAssertEqual(last?.skippedMS,0)
        XCTAssertEqual(last?.audioEndMS,1600)
    }
    func testReplacesOldAudioWithSilenceAndKeepsTheClock() async throws {
        let sender=RecordingSender(),clock=TestClock(0.08)
        let relay=AudioRelay(service:sender,uptime:{clock.read()})
        await relay.enable()
        _ = try await relay.forward(captured(0))
        // Nothing ran for five seconds. Packets 1 to 37 are now too old.
        clock.set(5.05)
        var stats:[AudioSendStats]=[]
        for i in 1..<63 { if let sent=try await relay.forward(captured(i)) { stats.append(sent) } }
        let packets=await sender.packets
        XCTAssertEqual(packets[1],Data(count:37*2560))
        XCTAssertEqual(packets[2],captured(38).data)
        XCTAssertEqual(packets.reduce(0){$0+$1.count},63*2560)
        XCTAssertEqual(stats.first?.skippedMS,37*80)
        XCTAssertEqual(stats.last?.skippedMS,37*80)
        // The end of every packet still matches the time when it was captured.
        XCTAssertEqual(try XCTUnwrap(stats.first).audioEndMS,39*80)
        XCTAssertEqual(try XCTUnwrap(stats.last).audioEndMS,63*80)
        XCTAssertEqual(try XCTUnwrap(stats.last).streamStartedUptime,0,accuracy:0.001)
    }
    func testAudioLostBeforeTheRelayIsFilledWithSilence() async throws {
        let sender=RecordingSender(),clock=TestClock(0.08)
        let relay=AudioRelay(service:sender,uptime:{clock.read()})
        await relay.enable()
        _ = try await relay.forward(captured(0))
        clock.set(0.96)
        let stats=try await relay.forward(captured(11))
        XCTAssertEqual(stats?.skippedMS,800)
        XCTAssertEqual(stats?.audioEndMS,960)
    }
    func testRestartsInsteadOfHidingALongGap() async throws {
        let clock=TestClock(0.08)
        let jumped=AudioRelay(service:RecordingSender(),uptime:{clock.read()})
        await jumped.enable()
        _ = try await jumped.forward(captured(0))
        clock.set(12)
        do { _ = try await jumped.forward(captured(149)); XCTFail("Twelve seconds must not become silence") } catch {}
        // Audio which is always too old must not be left out forever either.
        let late=AudioRelay(service:RecordingSender(),uptime:{1000})
        await late.enable()
        var refused=0
        do { for i in 0..<400 { let sent=try await late.forward(captured(i));XCTAssertNil(sent);refused += 1 };XCTFail("Never restarted") } catch {}
        XCTAssertEqual(refused,124)
    }
}

final class MicrophonePacketProcessorTests:XCTestCase {
    private func packet(_ amplitude:Int16,_ time:Double)->AudioPacket{
        let samples=Array(repeating:amplitude,count:1280)
        return AudioPacket(data:samples.withUnsafeBytes{Data($0)},queuedAt:time)
    }
    func testTwoPacketBufferPreservesOrderAndFlushesOnlyOnce(){
        let gate=NearSpeechGate();gate.setEnabled(false)
        var processor=MicrophonePacketProcessor(gate:gate)
        XCTAssertNil(processor.append(packet(100,1)))
        XCTAssertNil(processor.append(packet(200,2)))
        XCTAssertEqual(processor.append(packet(300,3))?.queuedAt,1)
        XCTAssertEqual(processor.append(packet(400,4))?.queuedAt,2)
        XCTAssertEqual(processor.finish().map(\.queuedAt),[3,4])
        XCTAssertTrue(processor.finish().isEmpty)
    }
    func testMutedPacketsKeepLengthAndClockWhileEchoProcessorStillRuns(){
        let gate=NearSpeechGate(),calls=TestClock(0)
        var processor=MicrophonePacketProcessor(gate:gate,transform:{packet in
            calls.set(calls.read()+1)
            return packet
        })
        let input=packet(30,1)
        XCTAssertNil(processor.append(input))
        let output=processor.finish()
        XCTAssertEqual(calls.read(),1)
        XCTAssertEqual(output.first?.data,Data(count:input.data.count))
        XCTAssertEqual(output.first?.queuedAt,input.queuedAt)
    }
    func testPositionSurvivesEchoProcessingAndMuting(){
        let echo=ReferenceEchoCanceller()
        var processor=MicrophonePacketProcessor(gate:NearSpeechGate(),transform:{echo.process($0)})
        _ = processor.append(AudioPacket(data:Data(count:2560),queuedAt:1,position:7680))
        XCTAssertEqual(processor.finish().map(\.position),[7680])
    }
    func testLookaheadKeepsQuietOnsetAndFinalBufferedSpeech(){
        var processor=MicrophonePacketProcessor(gate:NearSpeechGate())
        let onset=packet(30,1),middle=packet(50,2),speech=packet(4000,3)
        XCTAssertNil(processor.append(onset));XCTAssertNil(processor.append(middle))
        XCTAssertEqual(processor.append(speech)?.data,onset.data)
        XCTAssertEqual(processor.finish().map(\.data),[middle.data,speech.data])
    }
    func testShortStreamRetainsAvailableLookaheadAtShutdown(){
        var processor=MicrophonePacketProcessor(gate:NearSpeechGate())
        let onset=packet(30,1),speech=packet(4000,2)
        XCTAssertNil(processor.append(onset));XCTAssertNil(processor.append(speech))
        XCTAssertEqual(processor.finish().map(\.data),[onset.data,speech.data])
    }
}
