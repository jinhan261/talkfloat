import Foundation

/// Restart policy for an engine or capture failure after a meeting has gone live.
/// Three attempts in a row, spaced further apart each time. A stable stretch
/// earns the budget back, so a long meeting is not limited by its first hour.
public struct RecoveryBudget: Equatable, Sendable {
    public static let delays: [TimeInterval] = [1, 3, 8]
    public static let stableAfter: TimeInterval = 120
    public private(set) var attempts = 0
    private let delays: [TimeInterval]
    public init(delays: [TimeInterval] = RecoveryBudget.delays) { self.delays = delays }

    /// Seconds to wait before the next attempt, or nil once the budget is spent.
    public mutating func nextDelay(ranFor: TimeInterval) -> TimeInterval? {
        if ranFor >= Self.stableAfter { attempts = 0 }
        guard attempts < delays.count else { return nil }
        defer { attempts += 1 }
        return delays[attempts]
    }
}

/// Stops an unattended meeting from listening forever.
public enum IdlePolicy {
    public enum Reason: Equatable, Sendable { case silence, sourceClosed }
    public static let silenceLimit: TimeInterval = 600
    public static let sourceGrace: TimeInterval = 15

    /// `lastSpeech` is recognized speech on either channel. Background music
    /// produces a signal, but it does not keep a finished meeting open.
    public static func pauseReason(now: Date, started: Date, lastSpeech: Date?, sourceGoneSince: Date?) -> Reason? {
        if let sourceGoneSince, now.timeIntervalSince(sourceGoneSince) >= sourceGrace { return .sourceClosed }
        if now.timeIntervalSince(max(started, lastSpeech ?? started)) >= silenceLimit { return .silence }
        return nil
    }
}

/// Accumulates only the time spent listening. Pauses and reconnects do not count.
public struct ListeningClock: Equatable, Sendable {
    private var accumulated: TimeInterval = 0
    private var since: Date?
    public init() {}
    public mutating func start(_ now: Date = Date()) { if since == nil { since = now } }
    public mutating func stop(_ now: Date = Date()) {
        if let since { accumulated += max(0, now.timeIntervalSince(since)) }
        since = nil
    }
    public func elapsed(at now: Date = Date()) -> TimeInterval {
        accumulated + (since.map { max(0, now.timeIntervalSince($0)) } ?? 0)
    }
    public static func label(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let hours = total / 3600, minutes = total / 60 % 60, rest = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
    }
}
