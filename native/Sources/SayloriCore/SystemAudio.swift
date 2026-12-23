import Foundation

public struct AudioPacket: Sendable {
    public let data: Data
    public let queuedAt: TimeInterval
    /// Byte offset of this packet in everything captured, including audio which
    /// was lost on the way. Nil means that it directly follows the last packet.
    public let position: Int?
    public init(data: Data, queuedAt: TimeInterval, position: Int? = nil) {
        self.data = data
        self.queuedAt = queuedAt
        self.position = position
    }
    /// About 2.5 seconds. A stalled reader loses the oldest audio, not the meeting.
    static let buffered = 32
}

// Audio-only production path. No screen enumeration or ScreenCaptureKit fallback.
public typealias SystemAudio = CoreAudioTap
