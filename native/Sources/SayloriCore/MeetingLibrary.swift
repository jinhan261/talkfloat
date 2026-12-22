import Foundation

/// Only files written in TalkFloat's own format are eligible. A user-selected
/// recordings directory can also contain arbitrary notes and symbolic links.
public struct MeetingDocument: Identifiable, Equatable, Sendable {
    public let url: URL
    public let started: String
    public let source: String
    public let status: String
    public let markdown: String
    public let lines: [String]
    public var id: URL { url }

    public init?(url: URL, markdown: String) {
        let rows = markdown.components(separatedBy: "\n")
        guard rows.count >= 6, rows[0] == "# TalkFloat · 英中会议记录",
              rows[2].hasPrefix("开始："), rows[3].hasPrefix("音源："), rows[4].hasPrefix("状态："),
              rows.contains(where: { $0.hasPrefix("## 1 · ") || $0 == "## 疑似系统外放回声" }) else { return nil }
        self.url = url
        self.markdown = markdown
        started = String(rows[2].dropFirst(3))
        source = String(rows[3].dropFirst(3).prefix(while: { $0 != "；" }))
        status = String(rows[4].dropFirst(3))
        lines = Array(rows.drop(while: { !$0.hasPrefix("## ") }).filter { !$0.isEmpty })
    }

    public var title: String { "\(started.prefix(16)) · \(source)" }
    public var isClosed: Bool {
        status != "进行中" && status != "已暂停" && markdown.contains("\n结束：")
    }

    public func excerpt(_ query: String) -> String {
        let match = lines.first { query.isEmpty ? $0.hasPrefix("中文") : $0.localizedStandardContains(query) }
        return (match ?? status).replacingOccurrences(of: "中文：", with: "")
    }
}

public enum MeetingLibrary {
    public static func documents(in directory: URL, query: String = "") throws -> [MeetingDocument] {
        let fm = FileManager.default
        if directory == TranscriptStore.defaultDirectory && !fm.fileExists(atPath: directory.path) { return [] }
        let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: .skipsHiddenFiles)
        var results = [MeetingDocument]()
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        for url in files.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
            try Task.checkCancellation()
            guard let doc = try? read(url, in: directory), doc.isClosed,
                  term.isEmpty || doc.markdown.localizedStandardContains(term) else { continue }
            results.append(doc)
        }
        return results
    }

    public static func read(_ url: URL, in directory: URL) throws -> MeetingDocument {
        guard url.lastPathComponent.range(of: #"^[0-9]{8}-[0-9]{6}-[A-Fa-f0-9]{8}\.md$"#, options: .regularExpression) != nil,
              url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path == directory.resolvingSymlinksInPath().standardizedFileURL.path else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink == false,
              let document = try MeetingDocument(url: url, markdown: String(contentsOf: url, encoding: .utf8)) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return document
    }

    public static func moveToTrash(_ document: MeetingDocument, in directory: URL) throws {
        // Re-read from a fresh URL after confirmation, including resource flags.
        let url = URL(fileURLWithPath: document.url.path)
        guard document.isClosed, try read(url, in: directory) == document else {
            throw SayError.message("这份记录已更改，请刷新后重试。")
        }
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }
}

/// One index per open library. Only a new folder or an explicit refresh
/// invalidates the file snapshot. Deletion always re-reads the target.
public actor MeetingIndex {
    private var snapshot: (folder: URL, revision: UUID, documents: [MeetingDocument])?
    public init() {}

    public func search(in folder: URL, revision: UUID, query: String) throws -> [MeetingDocument] {
        try Task.checkCancellation()
        if snapshot?.folder != folder || snapshot?.revision != revision {
            snapshot = nil
            let documents = try MeetingLibrary.documents(in: folder)
            snapshot = (folder, revision, documents)
        }
        guard let snapshot else { return [] }
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return snapshot.documents }
        return try snapshot.documents.filter {
            try Task.checkCancellation()
            return $0.markdown.localizedStandardContains(term)
        }
    }
}
