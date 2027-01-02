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
    /// Total audio replaced with silence so far. A running total, so a reader
    /// which misses some reports still learns the full amount.
    public var skippedMS:Double = 0
}

/// One serial caller per audio stream. Never builds an ever-growing translation
/// delay. Audio captured before the engine is ready is discarded, except for a
/// short, bounded preroll.
public actor AudioRelay {
    /// What a stall may cost before the stream has to be restarted.
    public struct Tolerance: Sendable {
        /// Seconds a packet may wait and still be sent.
        let wait: Double
        /// Seconds of lost audio which silence may replace.
        let gap: Double
        /// Recognition on this Mac runs faster than speech, so it can catch up.
        /// Two channels of this length still fit the worker's 64-packet queue.
        public static let onDevice = Tolerance(wait: 2, gap: 10)
    }
    private let service:any AudioSending
    private let uptime:@Sendable ()->TimeInterval
    private let tolerance:Tolerance
    private var enabled=false
    private var sentBytes=0
    private var skippedBytes=0
    // End of the last packet received and of the last one sent, in capture bytes.
    private var received=0
    private var delivered:Int?
    // Start of the packets left out since the last one which was sent.
    private var refused:Int?
    private var streamStartedUptime:Double?
    private let prerollBytes:Int
    private var preroll:[AudioPacket]=[]

    public init(service:any AudioSending,preroll seconds:Double=0,tolerance:Tolerance = .onDevice,uptime:@escaping @Sendable ()->TimeInterval={ProcessInfo.processInfo.systemUptime}){
        self.service=service;self.uptime=uptime;self.tolerance=tolerance
        prerollBytes=Int(max(0,seconds)*32_000)
    }
    public func enable(){enabled=true}
    public func forward(_ incoming:AudioPacket) async throws->AudioSendStats? {
        let start=incoming.position ?? received
        let packet=AudioPacket(data:incoming.data,queuedAt:incoming.queuedAt,position:start)
        received=start+packet.data.count
        guard enabled else {
            guard prerollBytes > 0 else { return nil }
            preroll.append(packet)
            var held = preroll.reduce(0) { $0 + $1.data.count }
            while held > prerollBytes, !preroll.isEmpty { held -= preroll.removeFirst().data.count }
            return nil
        }
        let now=uptime(),age=now-packet.queuedAt
        if age>=tolerance.wait {
            // Leave the packet out. The next one which is sent accounts for it.
            let first=refused ?? start
            refused=first
            guard seconds(received-first) < tolerance.gap else { throw Self.behind }
            return nil
        }
        // The first retained packet starts the stream clock, so captions for
        // these words keep their real speaking time.
        let waiting = preroll
        preroll = []
        refused = nil
        for early in waiting { try await deliver(early) }
        try await deliver(packet)
        return AudioSendStats(queueMS:age*1000,sendMS:(uptime()-now)*1000,audioEndMS:Double(sentBytes)/32,sendUptime:now,streamStartedUptime:streamStartedUptime!,skippedMS:Double(skippedBytes)/32)
    }

    private func deliver(_ packet:AudioPacket) async throws {
        let start=packet.position ?? received
        let missing=start-(delivered ?? start)
        if missing > 0 {
            guard seconds(missing) <= tolerance.gap else { throw Self.behind }
            // The recognizer counts samples. Silence of the same length keeps the
            // time of every later caption and of the echo reference correct.
            try await service.send(Data(count:missing))
            sentBytes += missing;skippedBytes += missing
            delivered=start
        }
        try await service.send(packet.data)
        if streamStartedUptime==nil{streamStartedUptime=packet.queuedAt-Double(packet.data.count)/32000}
        sentBytes += packet.data.count
        delivered=start+packet.data.count
    }
    private func seconds(_ bytes:Int)->Double{Double(bytes)/32_000}
    private static var behind:SayError{.message("音频处理已落后，已停止收听并保留文字。请重新开始，并检查输入设备。")}
}
