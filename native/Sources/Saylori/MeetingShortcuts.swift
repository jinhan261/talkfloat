import AppKit
import Carbon.HIToolbox
import SwiftUI
import SayloriCore

enum MeetingCommand: UInt32, CaseIterable, Identifiable {
    case toggle = 1, pause, visibility
    var id: UInt32 { rawValue }
    var title: String {
        switch self {
        case .toggle: return "开始或结束翻译"
        case .pause: return "暂停或继续"
        case .visibility: return "收起或显示字幕"
        }
    }
    var standard: MeetingShortcut {
        let pair: (Int, String)
        switch self {
        case .toggle: pair = (kVK_ANSI_T, "T")
        case .pause: pair = (kVK_ANSI_P, "P")
        case .visibility: pair = (kVK_ANSI_H, "H")
        }
        return MeetingShortcut(code: UInt32(pair.0), modifiers: UInt32(controlKey | optionKey | cmdKey), key: pair.1)
    }
}

extension MeetingShortcut {
    var label: String {
        [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
            .filter { modifiers & UInt32($0.0) != 0 }.map { $0.1 }.joined() + key
    }
    init?(event: NSEvent) {
        let flags = event.modifierFlags
        guard flags.contains(.control) || flags.contains(.command) || flags.contains(.option),
              let symbol = event.charactersIgnoringModifiers?.uppercased(), symbol.count == 1,
              symbol.range(of: "^[A-Z0-9]$", options: .regularExpression) != nil else { return nil }
        var mask = 0
        if flags.contains(.command) { mask |= cmdKey }
        if flags.contains(.control) { mask |= controlKey }
        if flags.contains(.option) { mask |= optionKey }
        if flags.contains(.shift) { mask |= shiftKey }
        self.init(code: UInt32(event.keyCode), modifiers: UInt32(mask), key: symbol)
    }
}

private let shortcutSignature: UInt32 = 0x54464c54

/// Carbon listens only for registered combinations. Key recording is scoped to
/// the settings window, and never monitors other apps' keyboard events.
@MainActor final class MeetingShortcuts: ObservableObject {
    @Published private(set) var keys: [MeetingCommand: MeetingShortcut] = [:]
    @Published private(set) var recording: MeetingCommand?
    @Published private(set) var message = ""
    private var refs: [MeetingCommand: EventHotKeyRef] = [:]
    private var handler: EventHandlerRef?
    private var monitor: Any?
    private var localKeys: Any?
    private var lastCommand: (command: MeetingCommand, time: TimeInterval)?
    private var invoke: ((MeetingCommand) -> Void)?
    private let defaultsKey = "meetingShortcutsV1"

    init() {
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let saved = try? JSONDecoder().decode([UInt32: MeetingShortcut].self, from: data) {
            for cmd in MeetingCommand.allCases { keys[cmd] = saved[cmd.id] }
        } else {
            for cmd in MeetingCommand.allCases { keys[cmd] = cmd.standard }
        }
    }

    func install(_ action: @escaping (MeetingCommand) -> Void) {
        guard handler == nil else { return }
        invoke = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let context, let event else { return OSStatus(eventNotHandledErr) }
            var key = EventHotKeyID(signature: 0, id: 0)
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &key)
            guard status == noErr, key.signature == shortcutSignature, let cmd = MeetingCommand(rawValue: key.id) else {
                return OSStatus(eventNotHandledErr)
            }
            MainActor.assumeIsolated {
                let owner = Unmanaged<MeetingShortcuts>.fromOpaque(context).takeUnretainedValue()
                if owner.recording == nil { owner.perform(cmd) }
                else { owner.message = "这个组合已用于「\(cmd.title)」。" }
            }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard status == noErr else { message = "全局快捷键暂不可用，请重新打开 TalkFloat。"; return }
        for cmd in MeetingCommand.allCases {
            if let key = keys[cmd] { assign(key, to: cmd, persist: false) }
        }
        // Some focused controls receive an ordinary keyDown instead of the
        // hot-key event. Only handle shortcuts successfully registered above.
        localKeys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.recording == nil, let key = MeetingShortcut(event: event),
                  let command = self.keys.first(where: { key.conflicts(with: $0.value) })?.key,
                  self.refs[command] != nil else { return event }
            if !event.isARepeat { self.perform(command) }
            return nil
        }
    }

    private func perform(_ command: MeetingCommand) {
        let now = ProcessInfo.processInfo.systemUptime
        if let previous = lastCommand, previous.command == command, now - previous.time < 0.18 { return }
        lastCommand = (command, now)
        invoke?(command)
    }

    func stop() {
        cancel()
        if let localKeys { NSEvent.removeMonitor(localKeys) }
        localKeys = nil
        for ref in refs.values { UnregisterEventHotKey(ref) }
        refs.removeAll()
        if let handler { RemoveEventHandler(handler) }
        handler = nil
        invoke = nil
    }

    func assign(_ key: MeetingShortcut?, to command: MeetingCommand, persist: Bool = true) {
        if let key, let taken = keys.first(where: { $0.key != command && key.conflicts(with: $0.value) }) {
            message = "与「\(taken.key.title)」冲突，请换一个组合。"
            return
        }
        if persist { message = "" }
        if let key, let old = keys[command], key.conflicts(with: old), refs[command] != nil { cancel(); return }
        var newRef: EventHotKeyRef?
        if let key {
            guard handler != nil,
                  RegisterEventHotKey(key.code, key.modifiers, EventHotKeyID(signature: shortcutSignature, id: command.id),
                                      GetApplicationEventTarget(), 0, &newRef) == noErr else {
                message = "\(key.label) 已被占用，「\(command.title)」请改用其他组合。"
                if !persist { keys[command] = nil }
                return
            }
        }
        if let old = refs[command] { UnregisterEventHotKey(old) }
        refs[command] = newRef
        keys[command] = key
        if persist {
            let values = Dictionary(uniqueKeysWithValues: keys.map { ($0.key.id, $0.value) })
            if let data = try? JSONEncoder().encode(values) { UserDefaults.standard.set(data, forKey: defaultsKey) }
        }
        cancel()
    }

    func record(_ cmd: MeetingCommand) {
        let wasRecording = recording == cmd
        cancel()
        guard !wasRecording, let window = NSApp.keyWindow else { return }
        recording = cmd
        message = ""
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
            guard let self, let window, event.window === window, self.recording == cmd else { return event }
            if event.keyCode == kVK_Escape { self.cancel() }
            else if event.keyCode == kVK_Delete { self.assign(nil, to: cmd) }
            else if let key = MeetingShortcut(event: event) { self.assign(key, to: cmd) }
            else { self.message = "请按住 ⌘、⌥ 或 ⌃，再按一个字母或数字。" }
            return nil
        }
    }

    func cancel() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = nil
    }
}

struct ShortcutSettings: View {
    @ObservedObject var shortcuts: MeetingShortcuts
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(spacing: 0) {
                ForEach(MeetingCommand.allCases) { cmd in
                    if cmd != .toggle { Divider().padding(.horizontal, 12) }
                    HStack {
                        Text(cmd.title)
                        Spacer()
                        Button { shortcuts.record(cmd) } label: {
                            Text(shortcuts.recording == cmd ? "按下组合键…" : shortcuts.keys[cmd]?.label ?? "设置快捷键")
                                .monospaced().frame(width: 108, height: 28)
                                .background(Brand.rowFill, in: RoundedRectangle(cornerRadius: 7))
                        }.buttonStyle(QuietButtonStyle()).foregroundStyle(shortcuts.recording == cmd ? Brand.accent : .primary)
                        PanelIcon(icon: "xmark.circle", label: "清除" + cmd.title) { shortcuts.assign(nil, to: cmd) }
                    }.padding(12)
                }
            }.font(.system(size: 13)).modifier(CardSurface())
            Text("点按右侧按钮，再按下组合键。按 Esc 取消，按删除键清除。")
                .font(.system(size: 12)).foregroundStyle(.secondary)
            if !shortcuts.message.isEmpty {
                Label(shortcuts.message, systemImage: "exclamationmark.circle").font(.callout)
            }
            Button("恢复默认快捷键") {
                for cmd in MeetingCommand.allCases { shortcuts.assign(nil, to: cmd) }
                for cmd in MeetingCommand.allCases { shortcuts.assign(cmd.standard, to: cmd) }
            }
        }.onDisappear { shortcuts.cancel() }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in shortcuts.cancel() }
    }
}
