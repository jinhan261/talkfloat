import Foundation

/// Resolve once per meeting. The archive still records the concrete engine.
public enum MeetingEngine: String, CaseIterable, Sendable {
    case automatic, apple, nano, cloud

    public func resolve(nanoReady: Bool) -> TranslationMode {
        switch self {
        case .automatic: return nanoReady ? .cohereNano : .local
        case .apple: return .local
        case .nano: return .cohereNano
        case .cloud: return .doubao
        }
    }

    public init(_ mode: TranslationMode) {
        switch mode {
        case .local: self = .apple
        case .cohereNano: self = .nano
        case .doubao: self = .cloud
        }
    }
}

public enum ListeningHint: Equatable, Sendable {
    /// `quiet` is an ordinary lull. `silent` needs attention: nothing was ever
    /// heard, or the meeting has been silent for a minute. `blocked` means that
    /// the source is playing while only zeros arrive.
    case starting, quiet, silent, blocked, awaitingSpeech, translating, ready

    public static func status(now: Date, started: Date, signal: Date?, recognized: Date?, translated: Date?,
                              microphone: Date? = nil) -> Self {
        guard now.timeIntervalSince(started) >= 4 else { return .starting }
        // The user is speaking. Meeting silence is expected, not a fault.
        let speaking = microphone.map { now.timeIntervalSince($0) < 9 } == true
        guard let signal else { return speaking ? .ready : .silent }
        let silence = now.timeIntervalSince(signal)
        guard silence < 6 else { return speaking ? .ready : (silence < 60 ? .quiet : .silent) }
        if speaking && recognized.map({ now.timeIntervalSince($0) < 9 }) != true { return .ready }
        guard let recognized, now.timeIntervalSince(recognized) < 9 else { return .awaitingSpeech }
        if let translated, translated >= recognized || now.timeIntervalSince(translated) < 4 { return .ready }
        return .translating
    }
}

public struct MeetingSourceList: Equatable, Sendable {
    public let applications: [AudioSource]

    // An output stream can be active even when its app is silent. Only
    // explicit user choices belong on the first page.
    public static func primary(selected: AudioSource) -> [AudioSource] {
        selected.id.isEmpty || selected.id == AudioSource.system.id ? [.system] : [.system, selected]
    }

    public init(apps: [AudioSource], outputs: Set<String>) {
        var running = [String: AudioSource]()
        for app in apps where !app.id.isEmpty && app.id != AudioSource.system.id {
            running[app.id] = app
        }
        // Prefer a matching parent for each helper, without a list of vendors.
        let active = Set(outputs.compactMap { bundle in
            running.values.filter { $0.matches(bundle) }.max { $0.id.count < $1.id.count }?.id
        })
        applications = running.values.sorted {
            if active.contains($0.id) != active.contains($1.id) { return active.contains($0.id) }
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    public func matching(_ query: String) -> [AudioSource] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty ? applications : applications.filter { $0.name.localizedStandardContains(term) }
    }
}

extension AudioSource {
    public func matches(_ bundle: String) -> Bool {
        !id.isEmpty && (bundle == id || bundle.hasPrefix(id + "."))
    }
}

public struct MeetingShortcut: Codable, Hashable, Sendable {
    public let code: UInt32
    public let modifiers: UInt32
    public let key: String

    public init(code: UInt32, modifiers: UInt32, key: String) {
        self.code = code
        self.modifiers = modifiers
        self.key = key
    }

    public func conflicts(with other: Self) -> Bool {
        code == other.code && modifiers == other.modifiers
    }
}
