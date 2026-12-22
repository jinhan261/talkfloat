import Foundation

public protocol AudioSending:Sendable {
    func send(_ audio:Data) async throws
}

public struct AudioSendStats:Sendable {
    public let queueMS:Double
    public let sendMS:Double
    public let audioEndMS:Double
    public let sendUptime:Double
    public let streamStartedUptime:Double
}

/// One serial caller per audio stream. Rejects stale audio instead of building
/// an ever-growing translation delay. Audio captured before the engine is ready
/// is discarded, unless an on-device engine asked for a short, bounded preroll.
public actor AudioRelay {
    private let service:any AudioSending
    private let uptime:@Sendable ()->TimeInterval
    private var enabled=false
    private var sentBytes=0
    private var streamStartedUptime:Double?
    private let prerollBytes:Int
    private var preroll:[AudioPacket]=[]

    public init(service:any AudioSending,preroll seconds:Double=0,uptime:@escaping @Sendable ()->TimeInterval={ProcessInfo.processInfo.systemUptime}){
        self.service=service;self.uptime=uptime
        prerollBytes=Int(max(0,seconds)*32_000)
    }
    public func enable(){enabled=true}
    public func forward(_ packet:AudioPacket) async throws->AudioSendStats? {
        guard enabled else {
            guard prerollBytes > 0 else { return nil }
            preroll.append(packet)
            var held = preroll.reduce(0) { $0 + $1.data.count }
            while held > prerollBytes, !preroll.isEmpty { held -= preroll.removeFirst().data.count }
            return nil
        }
        let now=uptime(),age=now-packet.queuedAt
        guard age<0.4 else{throw SayError.message("音频处理已落后，已停止收听并保留文字。请重新开始，并检查网络或输入设备。")}
        if !preroll.isEmpty {
            // The first retained packet starts the stream clock, so captions for
            // these words keep their real speaking time.
            let waiting = preroll
            preroll = []
            for early in waiting {
                try await service.send(early.data)
                if streamStartedUptime == nil { streamStartedUptime = early.queuedAt - Double(early.data.count) / 32000 }
                sentBytes += early.data.count
            }
        }
        try await service.send(packet.data)
        if streamStartedUptime==nil{streamStartedUptime=packet.queuedAt-Double(packet.data.count)/32000}
        sentBytes += packet.data.count
        return AudioSendStats(queueMS:age*1000,sendMS:(uptime()-now)*1000,audioEndMS:Double(sentBytes)/32,sendUptime:now,streamStartedUptime:streamStartedUptime!)
    }
}
