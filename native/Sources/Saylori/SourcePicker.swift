import SwiftUI
import AppKit
import SayloriCore

struct SourcePicker: View {
    @ObservedObject var model: SessionModel
    @State private var expanded = false
    @State private var choosingApp = false
    @State private var highlighted: String?
    @State private var query = ""
    @State private var list: MeetingSourceList?

    var body: some View {
        VStack(spacing: 0) {
            Button {
                if expanded { close() }
                else {
                    highlighted = model.source.id
                    expanded = true
                }
            } label: {
                HStack(spacing: 10) {
                    InputGlyph(symbol: model.source.id == AudioSource.system.id ? "speaker.wave.2" : "macwindow")
                    VStack(alignment: .leading, spacing: 4) {
                        Text("收听来源").font(.system(size: 12, weight: .medium))
                        Text(model.source.name).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
                }.padding(12).contentShape(Rectangle())
            }
            .buttonStyle(QuietButtonStyle())
            .accessibilityLabel("收听：\(model.source.name)")
            .accessibilityValue(expanded ? "已展开" : "已收起")
            if expanded {
                if choosingApp {
                    applicationList(list).task {
                        // Only inspect running apps after an explicit request.
                        // Keep the order stable while the user navigates.
                        let outputs = await Task.detached(priority: .utility) {
                            CoreAudioTap.activeOutputBundles()
                        }.value
                        guard !Task.isCancelled, choosingApp else { return }
                        let options = MeetingSourceList(apps: runningApps(), outputs: outputs)
                        list = options
                        highlighted = options.matching(query).first?.id
                    }
                } else {
                    primaryList
                }
            }
        }.onDisappear { close() }
    }

    private func runningApps() -> [AudioSource] {
        NSWorkspace.shared.runningApplications.compactMap { app in
            guard app.activationPolicy == .regular, let id = app.bundleIdentifier,
                  id != Bundle.main.bundleIdentifier, let name = app.localizedName else { return nil }
            return AudioSource(id: id, name: name)
        }
    }

    var primaryList: some View {
        let primary = MeetingSourceList.primary(selected: model.source)
        let ids = primary.map { Optional($0.id) } + [nil]
        return VStack(spacing: 3) {
            ForEach(primary) { source in
                row(source.name, id: source.id) { select(source) }
            }
            row("选择应用…", id: nil) { openApplications() }
        }
        .padding(.horizontal, 8).padding(.bottom, 8)
        .frame(width: Brand.width - Brand.inset * 2)
        .background(SourceKeyboardBridge { key in
            let index = ids.firstIndex(of: highlighted) ?? 0
            switch key {
            case 125: highlighted = ids[min(ids.count - 1, index + 1)]
            case 126: highlighted = ids[max(0, index - 1)]
            case 36, 76:
                if let target = primary.first(where: { $0.id == highlighted }) { select(target) }
                else { openApplications() }
            case 124 where highlighted == nil: openApplications()
            case 53: close()
            default: return false
            }
            return true
        })
    }

    func applicationList(_ options: MeetingSourceList?) -> some View {
        let matches = options?.matching(query) ?? []
        return VStack(spacing: 6) {
            HStack(spacing: 6) {
                Button { back() } label: {
                    Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold))
                        .frame(width: 26, height: 26).contentShape(Rectangle())
                }
                .buttonStyle(QuietButtonStyle()).accessibilityLabel("返回音源选择").help("返回")
                AppSearchField(query: $query, move: { offset in
                    guard !matches.isEmpty else { return }
                    let index = matches.firstIndex { $0.id == highlighted } ?? 0
                    highlighted = matches[max(0, min(matches.count - 1, index + offset))].id
                }, accept: {
                    if let source = matches.first(where: { $0.id == highlighted }) ?? matches.first {
                        select(source)
                    }
                }, cancel: back)
                .frame(height: 26)
            }.padding(.trailing, 6)
            if matches.isEmpty {
                Text(options == nil ? "正在查找应用…" : "未找到匹配的应用，请先打开它。")
                    .font(.system(size: 12)).foregroundStyle(.secondary).frame(height: 32)
            } else {
                ScrollViewReader { scroll in
                    ScrollView {
                        VStack(spacing: 3) {
                            ForEach(matches) { item in
                                row(item.name, id: item.id) { select(item) }.id(item.id)
                            }
                        }
                    }
                    .frame(height: CGFloat(min(4, matches.count) * 35))
                    .onChange(of: highlighted) { _, key in if let key { scroll.scrollTo(key) } }
                }
            }
        }
        .onChange(of: query) { _, value in highlighted = options?.matching(value).first?.id }
        .padding(.horizontal, 8).padding(.bottom, 8)
        .frame(width: Brand.width - Brand.inset * 2)
    }

    private func row(_ title: String, id: String?, action: @escaping () -> Void) -> some View {
        let selected = id == model.source.id
        let focused = id == highlighted
        return Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: "checkmark").frame(width: 16)
                    .font(.system(size: 11, weight: .semibold)).opacity(selected ? 1 : 0)
                Text(title).font(.system(size: 12, weight: selected ? .medium : .regular)).lineLimit(1)
                Spacer(minLength: 3)
                if id == nil { Image(systemName: "chevron.right").font(.system(size: 10, weight: .medium)) }
            }
            .foregroundStyle(focused || selected ? Brand.accent : Color.primary)
            .padding(.horizontal, 10).frame(height: 32)
            .background(focused ? Brand.accent.opacity(0.08) : Color.clear, in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(focused ? Brand.accent.opacity(0.3) : Color.clear, lineWidth: 0.5))
            .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .onHover { inside in if inside { highlighted = id } }
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func openApplications() {
        highlighted = nil
        choosingApp = true
    }

    private func back() {
        choosingApp = false
        query = ""
        list = nil
        highlighted = nil
    }

    private func select(_ item: AudioSource) {
        guard !model.active, !model.hasMeeting else { return }
        model.source = item
        close()
    }

    private func close() {
        expanded = false
        back()
    }
}

/// Route navigation through the field editor, leaving text input and IME
/// candidate selection to AppKit.
private struct AppSearchField: NSViewRepresentable {
    @Binding var query: String
    let move: (Int) -> Void
    let accept: () -> Void
    let cancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = "搜索正在运行的应用"
        field.setAccessibilityLabel("搜索应用")
        field.font = .systemFont(ofSize: 12)
        field.delegate = context.coordinator
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        DispatchQueue.main.async { [weak field] in
            if let field { field.window?.makeFirstResponder(field) }
        }
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != query, field.currentEditor() == nil { field.stringValue = query }
    }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: AppSearchField
        init(_ parent: AppSearchField) { self.parent = parent }
        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSSearchField { parent.query = field.stringValue }
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch selector {
            case #selector(NSResponder.moveUp(_:)): parent.move(-1)
            case #selector(NSResponder.moveDown(_:)): parent.move(1)
            case #selector(NSResponder.insertNewline(_:)): parent.accept()
            case #selector(NSResponder.cancelOperation(_:)): parent.cancel()
            default: return false
            }
            return true
        }
    }
}

// Avoid SwiftUI KeyViewProxy retaining an expired focus target when a nested popover reopens.
private struct SourceKeyboardBridge:NSViewRepresentable {
    let handle:(UInt16)->Bool
    func makeNSView(context:Context)->KeyView{let view=KeyView();view.handle=handle;return view}
    func updateNSView(_ view:KeyView,context:Context){view.handle=handle}
    static func dismantleNSView(_ view:KeyView,coordinator:Void){
        if view.window?.firstResponder === view{view.window?.makeFirstResponder(nil)}
        view.handle=nil
    }
    final class KeyView:NSView {
        var handle:((UInt16)->Bool)?
        override var acceptsFirstResponder:Bool{true}
        override func hitTest(_ point:NSPoint)->NSView?{nil}
        override func viewDidMoveToWindow(){
            super.viewDidMoveToWindow()
            DispatchQueue.main.async{[weak self] in guard let self,let window=self.window else{return};window.makeFirstResponder(self)}
        }
        override func keyDown(with event:NSEvent){if handle?(event.keyCode) != true{super.keyDown(with:event)}}
    }
}

