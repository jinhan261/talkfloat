import Foundation

public enum AudioOrigin: String, Codable, Sendable {
    case system, microphone
    public var label:String { self == .microphone ? "麦克风声音":"系统声音" }
    public var meetingLabel:String { self == .microphone ? "我的麦克风" : "会议声音" }
    public var icon:String { self == .microphone ? "mic.fill":"speaker.wave.2" }
}

public struct CaptionSegment: Codable, Identifiable, Sendable, Equatable {
    public var id = UUID()
    public var sessionID: String
    public var startMS: Int
    public var endMS = 0
    public var source = ""
    public var translation = ""
    public var sourceFinal = false
    public var translationFinal = false
    /// Final numbers or dates could not be reconciled, even after a limited retry.
    public var checkSource: Bool?
    public var translationStarted = false
    public var receivedAt = Date()
    public var origin: AudioOrigin?
    /// Not final yet. Later recognition may still change the words.
    public var provisional: Bool?
    /// Arrival of translated text, including a revision of a draft.
    public var previewUpdatedAt: Date?
    /// Absolute clock of sample zero in this stream.
    public var audioEpoch:Double?
    /// Original mic text remains in JSON; presentation may identify overlapping echo.
    public var possibleEchoOf:UUID?
    public var weakPlaybackLeak:Bool?
    public var playbackConfidence:Double?
    public var audioOrigin: AudioOrigin { origin ?? .system }
    public var hasReadableTranslation: Bool { translation.rangeOfCharacter(from: .alphanumerics) != nil }
    public init(sessionID: String, startMS: Int) { self.sessionID=sessionID; self.startMS=startMS }
}
