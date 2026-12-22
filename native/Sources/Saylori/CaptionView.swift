import SwiftUI
import AppKit
import SayloriCore

struct CaptionView: View {
    @ObservedObject var model: SessionModel
    @State private var copied = false
    @State private var hovering = false
    private var ink: Color { model.captionStyle.foreground }
    private var reviewing: Bool { model.reviewing != nil }
    private var compact: Bool { model.compact }
    private var current: CaptionSegment? { model.reviewing?.first ?? model.displayCurrent }
    private var live: Bool { model.phase == .live || model.phase == .paused }
    private var origin: AudioOrigin { current?.audioOrigin ?? .system }
    private var currentText: String {
        if model.previewing { return "会议将于周二上午十点开始。" }
        if let current, current.hasReadableTranslation { return current.translation }
        if let current, !current.source.isEmpty { return current.source }
        return model.phase == .live ? model.inputMessage : model.phase.rawValue
    }
    private var source: String {
        model.previewing ? "The meeting starts on Tuesday at ten in the morning." : current?.source ?? ""
    }
    private var status: String {
        if model.previewing { return "样式预览" }
        if model.phase == .paused { return "已暂停" }
        if model.phase != .live { return model.phase.rawValue }
        if model.hint == .silent && current != nil { return "暂无声音" }
        if model.hint == .awaitingSpeech && current != nil { return "等待发言" }
        if model.hint == .translating && current?.hasReadableTranslation != true { return "正在翻译" }
        if current?.translationFinal == false { return "生成中" }
        return ""
    }
    private var quiet: Bool { !hovering && !model.previewing && !reviewing }
    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 4 : 10) {
            toolbar
            ViewThatFits(in: .vertical) {
                VStack(alignment: .leading, spacing: 12) {
                    currentTurn
                    if !compact {
                        heading
                        ScrollView(.vertical) { rows }.frame(minHeight: 52)
                    }
                }
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 12) {
                        currentTurn
                        if !compact { heading; rows }
                    }
                }.id(current?.id)
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            if !model.archiveError.isEmpty && !model.offRecord {
                Text("文字未保存，请从菜单栏重试。").font(.caption).foregroundStyle(ink)
            }
        }
        .padding(.horizontal, compact ? 16 : 20).padding(.top, compact ? 7 : 10).padding(.bottom, compact ? 10 : 18)
        .onHover { hovering = $0 }
        .background(CaptionBackground(style: model.captionStyle, opacity: model.backgroundOpacity))
        .clipShape(RoundedRectangle(cornerRadius: compact ? 15 : 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: compact ? 15 : 20, style: .continuous).stroke(ink.opacity(0.10), lineWidth: 0.5))
        .overlay(CaptionResizeCursors(locked: model.locked))
        .overlay(alignment: .bottomTrailing) {
            if !model.locked && hovering {
                Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 9, weight: .medium))
                    .foregroundStyle(ink.opacity(0.55)).frame(width: 20, height: 20).allowsHitTesting(false)
            }
        }.tint(ink)
    }

    private var toolbar: some View {
        HStack(spacing: 3) {
            if reviewing {
                Button { model.backToLive() } label: {
                    Label(model.phase == .paused ? "返回最新" : "回到实时", systemImage: "arrow.up.to.line")
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 8).frame(height: 26)
                        .background(ink.opacity(0.12), in: Capsule())
                }.buttonStyle(.plain).fixedSize()
            } else {
                Image(systemName: model.previewing ? "waveform" : origin.icon)
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(tint(origin)).frame(width: 16)
                if !model.previewing {
                    Text(origin.meetingLabel).font(.system(size: 11, weight: .medium)).foregroundStyle(tint(origin)).fixedSize()
                }
                if !status.isEmpty {
                    Text(status).font(.system(size: 11)).foregroundStyle(ink.opacity(0.72)).lineLimit(1).padding(.leading, 3)
                }
                if !model.previewing && model.microphoneReady && origin != .microphone {
                    Image(systemName: "mic.fill").foregroundStyle(tint(.microphone)).font(.system(size: 11))
                        .help("正在同时收听麦克风").accessibilityLabel("正在同时收听麦克风")
                }
            }
            Spacer(minLength: 0)
            if live && !compact && !reviewing && current != nil {
                CaptionTool(icon: "clock.arrow.circlepath", label: "回看本次会议", ink: ink, quiet: quiet) { model.reviewHistory() }
            }
            CaptionTool(icon: copied ? "checkmark" : "doc.on.doc", label: copied ? "已复制" : "复制当前句", ink: ink, quiet: quiet) {
                copy([currentText, model.showSource && source != currentText ? source : ""].filter { !$0.isEmpty }.joined(separator: "\n"))
            }.disabled(!model.previewing && current == nil)
            CaptionTool(icon: compact ? "arrow.up.and.down" : "rectangle",
                        label: compact ? "展开字幕" : "精简字幕", ink: ink, quiet: quiet) {
                model.backToLive()
                model.compact.toggle()
            }
            CaptionTool(icon: model.locked ? "lock.fill" : "lock.open", label: model.locked ? "解锁位置" : "锁定位置", active: model.locked, ink: ink, quiet: quiet) { model.toggleLock() }
            CaptionTool(icon: "slider.horizontal.3", label: "字幕设置", ink: ink, quiet: quiet) { model.openSettings() }
            if live && !model.setupInProgress {
                CaptionTool(icon: model.phase == .live ? "pause.fill" : "play.fill", label: model.phase == .live ? "暂停翻译" : "继续翻译", ink: ink, quiet: quiet) { model.command(.pause) }
                CaptionTool(icon: "stop.fill", label: "结束翻译并停止收听", ink: ink, quiet: quiet) { model.command(.toggle) }
            }
            CaptionTool(icon: model.previewing ? "xmark" : "chevron.down", label: model.previewing ? "关闭预览" : "收起字幕，保留当前翻译状态", ink: ink, quiet: quiet) { model.toggleCaption() }
        }.foregroundStyle(ink).frame(height: 29)
    }

    private var currentTurn: some View {
        VStack(alignment: .leading, spacing: compact ? 5 : 8) {
            Text(currentText).font(.system(size: compact ? model.fontSize * 0.86 : model.fontSize, weight: .medium))
                .lineSpacing(compact ? 2 : 4).foregroundStyle(ink)
            if model.showSource && !source.isEmpty && source != currentText && (model.previewing || current?.hasReadableTranslation == true) {
                Text(source).font(.system(size: compact ? 13 : 15)).lineSpacing(3).foregroundStyle(ink.opacity(0.76))
            }
        }.lineLimit(nil).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }

    private var heading: some View {
        VStack(spacing: 10) {
            Rectangle().fill(ink.opacity(0.13)).frame(height: 0.5)
            HStack {
                Text(reviewing ? (model.phase == .paused ? "回看中 · 已暂停" : "回看中 · 新发言仍在接收") : "最近发言")
                Spacer()
                Text(model.previewing ? "示例内容" : model.offRecord ? "不保存文字" : "自动保存文字")
            }.font(.system(size: 11, weight: .medium)).foregroundStyle(ink.opacity(0.68))
        }.fixedSize(horizontal: false, vertical: true)
    }

    private var rows: some View {
        let history = model.reviewing?.dropFirst() ?? Array(model.captionWindow.history.reversed())[...]
        let dual = model.microphoneEnabled || history.contains { $0.audioOrigin == .microphone }
        return LazyVStack(alignment: .leading, spacing: 15) {
            if model.previewing {
                contextRow("Let's review the plan for next week.", "我们来过一下下周的计划。", .system, dual)
            } else if history.isEmpty {
                Text("之前的发言会显示在这里。").font(.system(size: 13)).foregroundStyle(ink.opacity(0.65))
            } else {
                ForEach(history) { item in
                    contextRow(item.source, item.translation, item.audioOrigin, dual)
                        .contextMenu {
                            Button("复制译文") { copy(item.translation) }.disabled(item.translation.isEmpty)
                            Button("复制原文") { copy(item.source) }.disabled(item.source.isEmpty)
                        }
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func contextRow(_ english: String, _ chinese: String, _ origin: AudioOrigin, _ dual: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if dual { Label(origin.meetingLabel, systemImage: origin.icon).font(.system(size: 11, weight: .medium)).foregroundStyle(tint(origin)) }
            Text(chinese.isEmpty ? english : chinese).font(.system(size: 16)).lineSpacing(3).foregroundStyle(ink.opacity(0.9))
            if model.showSource && !english.isEmpty && !chinese.isEmpty && english != chinese {
                Text(english).font(.system(size: 13)).lineSpacing(2).foregroundStyle(ink.opacity(0.72))
            }
        }.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func tint(_ origin: AudioOrigin) -> Color {
        if origin == .system { return ink.opacity(0.78) }
        return model.captionStyle == .light ? Color(red: 0.55, green: 0.36, blue: 0.17) : Color(red: 0.90, green: 0.73, blue: 0.49)
    }
    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = true
        Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
    }
}
