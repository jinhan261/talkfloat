import AppKit
import SwiftUI
import SayloriCore

/// One continuous text view, so a selection can span several turns. The search
/// field above it decides what is highlighted and which match is in view.
struct TranscriptText: NSViewRepresentable {
    let document: MeetingDocument
    let query: String
    let match: Int
    let onMatches: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.isSelectable = true
            view.drawsBackground = false
            view.textContainerInset = NSSize(width: 0, height: 4)
            view.textContainer?.lineFragmentPadding = 0
            view.setAccessibilityLabel("会议文字")
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView, let storage = view.textStorage else { return }
        let state = context.coordinator
        let newText = state.markdown != document.markdown
        if newText {
            state.markdown = document.markdown
            storage.setAttributedString(Self.text(document))
            view.scroll(.zero)
        }
        if newText || state.query != query {
            state.query = query
            state.match = nil
            state.ranges = Self.ranges(of: query, in: storage.string)
            let count = state.ranges.count
            // SwiftUI state must not change while it is updating this view.
            DispatchQueue.main.async { onMatches(count) }
        }
        guard newText || state.match != match else { return }
        state.match = match
        storage.beginEditing()
        storage.removeAttribute(.backgroundColor, range: NSRange(location: 0, length: storage.length))
        for (index, range) in state.ranges.enumerated() {
            storage.addAttribute(.backgroundColor, value: Brand.accentNS.withAlphaComponent(index == match ? 0.38 : 0.14), range: range)
        }
        storage.endEditing()
        if state.ranges.indices.contains(match) { view.scrollRangeToVisible(state.ranges[match]) }
    }

    final class Coordinator {
        var markdown: String?
        var query = ""
        var match: Int?
        var ranges: [NSRange] = []
    }

    static func ranges(of query: String, in text: String) -> [NSRange] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return [] }
        let body = text as NSString
        var result: [NSRange] = []
        var start = 0
        while start < body.length {
            let found = body.range(of: term, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                                   range: NSRange(location: start, length: body.length - start), locale: .current)
            guard found.location != NSNotFound, found.length > 0 else { break }
            result.append(found)
            start = NSMaxRange(found)
        }
        return result
    }

    static func display(_ line: String) -> String {
        if line.hasPrefix("##") {
            return line.replacingOccurrences(of: "#", with: "").trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: "系统声音", with: "会议声音")
                .replacingOccurrences(of: "麦克风声音", with: "我的麦克风")
        }
        if line.hasPrefix("原文：") || line.hasPrefix("中文：") { return String(line.dropFirst(3)) }
        return line
    }

    private static func text(_ document: MeetingDocument) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for (index, line) in document.lines.enumerated() {
            let header = line.hasPrefix("##"), raw = line.hasPrefix("原文")
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 3
            style.paragraphSpacing = 7
            style.paragraphSpacingBefore = header && index > 0 ? 13 : 0
            let color: NSColor = header && line.contains("麦克风") ? Brand.microphoneNS : header || raw ? .secondaryLabelColor : .labelColor
            result.append(NSAttributedString(string: display(line) + (index + 1 < document.lines.count ? "\n" : ""), attributes: [
                .font: NSFont.systemFont(ofSize: header ? 11 : raw ? 13 : 15, weight: header ? .medium : .regular),
                .foregroundColor: color, .paragraphStyle: style
            ]))
        }
        return result
    }
}
