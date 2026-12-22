import Foundation
import SayloriCore

@MainActor final class MicrophoneRoute {
    let audio: any MeetingInputCapture
    private enum Report: Sendable {
        case sent(AudioSendStats)
        case meter(NearSpeechGate.Observation)
        case gate([String:Double])
    }
    let service:any TranslationEngine
    let nearSpeechGate=NearSpeechGate()
    private var sender:Task<Void,Error>?
    private var receiver:Task<Void,Never>?
    private var connection:Task<Void,Never>?
    private var ended=false
    private var connected=false
    private var finishing:Task<Void,Never>?
    var onUpdate:((TranslationUpdate)->Void)?
    var onReady:(()->Void)?
    var onFailure:((String)->Void)?
    var onSent:((AudioSendStats)->Void)?
    var onGate:((NearSpeechGate.Observation)->Void)?
    var onAudio:(@Sendable (Data,AudioSendStats)->Void)?
    private let processAudio:@Sendable (AudioPacket)->AudioPacket
    init(service:any TranslationEngine, audio: any MeetingInputCapture = MicrophoneAudio(), processAudio:@escaping @Sendable (AudioPacket)->AudioPacket = {$0}){
        self.service = service
        self.audio = audio
        self.processAudio = processAudio
    }
    func start(_ credentials:Credentials){
        guard !ended, connection == nil else { return }
        connection=Task{[self] in
            do{
                try await audio.start()
                guard !ended else{await audio.stop();return}
                let relay=AudioRelay(service:service)
                let audioObserver=onAudio
                let processor=processAudio
                let diagnostics = TestDiagnostics.directory != nil && !TestDiagnostics.suspended
                let reports = AudioMonitor<Report> { [weak self] report in
                    guard let self, !self.ended else { return }
                    switch report {
                    case .sent(let stats): self.sent(stats)
                    case .meter(let obs): self.onGate?(obs)
                    case .gate(let values): TestDiagnostics.record("microphone-gate", values)
                    }
                }
                sender=Task.detached{[audio=audio,gate=nearSpeechGate] in
                    defer { reports.finish() }
                    var packets=MicrophonePacketProcessor(gate:gate,transform:processor)
                    var lastDiagnostics=0.0
                    var lastMeter=0.0
                    for try await packet in audio.frames{
                        try Task.checkCancellation()
                        guard let cleaned=packets.append(packet) else{continue}
                        if let stats=try await relay.forward(cleaned){audioObserver?(cleaned.data,stats);reports.publish(.sent(stats))}
                        let now=ProcessInfo.processInfo.systemUptime
                        if now-lastMeter>=0.16{lastMeter=now;reports.publish(.meter(gate.observation))}
                        if diagnostics, now-lastDiagnostics>=1 { lastDiagnostics=now; reports.publish(.gate(gate.diagnostics)) }
                    }
                    for cleaned in packets.finish() {
                        if let stats=try await relay.forward(cleaned){audioObserver?(cleaned.data,stats);reports.publish(.sent(stats))}
                    }
                }
                try await service.start(credentials)
                guard !ended else { return }
                TestDiagnostics.record("connection-ready",["session":service.sessionID,"origin":"microphone"])
                await relay.enable()
                guard !ended else { return }
                connected=true;onReady?()
                receiver=Task{
                    do{for try await update in service.updates{self.onUpdate?(update)}}
                    catch{await self.fail(error)}
                }
                do{try await sender?.value}catch{await fail(error)}
            }catch{await fail(error)}
        }
    }
    private func sent(_ s:AudioSendStats){
        guard !ended else{return};onSent?(s)
        TestDiagnostics.record("audio-send",["origin":"microphone","session":service.sessionID,"queueMS":s.queueMS,"sendMS":s.sendMS,"audioEndMS":s.audioEndMS,"sendUptime":s.sendUptime])
    }
    private func fail(_ error: Error) async {
        guard !ended else { return }
        ended = true
        // Either the sender or receiver may have reported the failure.
        // Never join the reporting task from its own cleanup.
        let task = Task {
            sender?.cancel()
            receiver?.cancel()
            await audio.stop()
            await service.abort()
            releaseResources()
        }
        finishing = task
        onFailure?(error.localizedDescription)
        await task.value
    }

    private func releaseResources() {
        connected = false
        connection?.cancel()
        sender = nil
        receiver = nil
        connection = nil
        onAudio = nil
    }

    func stop() async {
        if let finishing { await finishing.value; return }
        ended = true
        let task = Task {
            defer { releaseResources() }
            await audio.stop()
            guard connected else {
                sender?.cancel()
                await service.abort()
                return
            }
            let deadline = Task { () -> Bool in
                do { try await Task.sleep(for: .seconds(2)) } catch { return false }
                await self.service.abort()
                return true
            }
            _ = try? await sender?.value
            deadline.cancel()
            let aborted = await deadline.value
            let complete = aborted ? false : await service.finish()
            await receiver?.value
            if !complete { onFailure?("麦克风声音最后一句可能尚未定稿，已收到内容已保留。") }
        }
        finishing = task
        await task.value
    }
}
