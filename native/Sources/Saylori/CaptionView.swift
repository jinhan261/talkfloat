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
    private var inMeeting: Bool { model.phase == .live || model.phase == .paused }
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
        if model.phase == .paused { return model.pauseNote.isEmpty ? "已暂停" : "已自动暂停" }
        if model.recovering { return "正在恢复" }
        if model.phase != .live { return model.phase.rawValue }
        if model.captionDelay > 0 { return "字幕延迟约 \(model.captionDelay) 秒" }
        if (model.hint == .silent || model.hint == .blocked) && current != nil { return "暂无声音" }
        if (model.hint == .quiet || model.hint == .awaitingSpeech) && current != nil { return "等待发言" }
        if model.hint == .translating && current?.hasReadableTranslation != true { return "正在翻译" }
        if current?.translationFinal == false { return "生成中" }
        return ""
    }
    private var quiet: Bool { (!hovering || model.clickThrough) && !model.previewing && !reviewing }
    // The chosen size applies to the whole window, with a floor for legibility.
    private var scale: CGFloat { CGFloat(model.fontSize) / 30 }
    private var currentSize: CGFloat { CGFloat(model.fontSize) * (compact ? 0.86 : 1) }
    private var sourceSize: CGFloat { max(12, (compact ? 13 : 15) * scale) }
    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 4 : 10) {
            if model.justEnded { ended } else { toolbar }
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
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

    @ViewBuilder private var content: some View {
        if compact {
            // Give up the English line first. A longer sentence then follows its
            // newest words instead of staying at the first line.
            ViewThatFits(in: .vertical) {
                currentTurn(withSource: true)
                currentTurn(withSource: false)
                ScrollView(.vertical) { currentTurn(withSource: false) }
                    .defaultScrollAnchor(.bottom).id(current?.id)
                    // An earlier line leaves softly instead of being cut in half.
                    .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.32)], startPoint: .top, endPoint: .bottom))
            }
        } else {
            ViewThatFits(in: .vertical) {
                VStack(alignment: .leading, spacing: 12) {
                    currentTurn(withSource: true)
                    heading
                    ScrollView(.vertical) { rows }.frame(minHeight: 52)
                }
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 12) {
                        currentTurn(withSource: true)
                        heading
                        rows
                    }
                }.id(current?.id)
            }
        }
    }

    private var ended: some View {
        HStack(spacing: 14) {
            Label("会议已保存", systemImage: "checkmark.circle").font(.system(size: 14, weight: .medium)).foregroundStyle(ink).lineLimit(1)
            Spacer(minLength: 0)
            Button("查看记录") {
                model.dismissEnded()
                model.onLibrary?()
            }
            if model.canContinueMeeting { Button("继续本场") { model.continueMeeting() } }
            CaptionTool(icon: "xmark", label: "关闭", ink: ink) { model.dismissEnded() }
        }.buttonStyle(.plain).font(.system(size: 13, weight: .medium)).foregroundStyle(ink)
            // Buttons live in the strip which the panel does not use for dragging.
            .frame(height: 29)
    }

    private var returnTitle: String {
        let place = model.phase == .paused ? "返回最新" : "回到实时"
        return model.unreadTurns > 0 ? "\(place) · \(model.unreadTurns) 条新发言" : place
    }

    private var toolbar: some View {
        HStack(spacing: 3) {
            if reviewing {
                Button { model.backToLive() } label: {
                    Label(returnTitle, systemImage: "arrow.up.to.line")
                        .font(.system(size: 12, weight: .semibold)).monospacedDigit()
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
                if model.clickThrough {
                    Text("点击穿透 · 在菜单栏关闭").font(.system(size: 11)).foregroundStyle(ink.opacity(0.72)).lineLimit(1).padding(.leading, 3)
                }
            }
            Spacer(minLength: 0)
            CaptionTool(icon: copied ? "checkmark" : "doc.on.doc", label: copied ? "已复制" : "复制当前句", ink: ink, quiet: quiet) {
                copy([currentText, model.showSource && source != currentText ? source : ""].filter { !$0.isEmpty }.joined(separator: "\n"))
            }.disabled(!model.previewing && current == nil)
            more
            // Pause and hide stay visible. They are needed quickly and without a search.
            if inMeeting && !model.setupInProgress {
                CaptionTool(icon: "stop.fill", label: "结束翻译并停止收听", ink: ink, quiet: quiet) { model.command(.toggle) }
                CaptionTool(icon: model.phase == .live ? "pause.fill" : "play.fill", label: model.phase == .live ? "暂停翻译" : "继续翻译", ink: ink) { model.command(.pause) }
            }
            CaptionTool(icon: model.previewing ? "xmark" : "chevron.down", label: model.previewing ? "关闭预览" : "收起字幕，保留当前翻译状态", ink: ink) { model.toggleCaption() }
        }.foregroundStyle(ink).frame(height: 29)
    }

    /// Named entries for the less frequent actions, whose symbols alone are ambiguous.
    private var more: some View {
        Menu {
            if inMeeting && !compact && !reviewing && current != nil {
                Button("回看本次会议") { model.reviewHistory() }
                Divider()
            }
            Button(compact ? "展开字幕" : "精简字幕") {
                model.backToLive()
                model.compact.toggle()
            }
            Button(model.locked ? "解锁位置" : "锁定位置") { model.toggleLock() }
            if inMeeting { Button("允许点击穿透") { model.setClickThrough(true) } }
            Divider()
            Button("字幕设置…") { model.openSettings() }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 11, weight: .medium)).frame(width: 28, height: 28)
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .opacity(quiet ? 0 : 0.75).help("更多").accessibilityLabel("更多字幕操作")
    }

    /// Words which may still change are lighter, so the eye knows where to read.
    private var styledText: AttributedString {
        var text = AttributedString(currentText)
        text.foregroundColor = ink
        guard !model.previewing, !reviewing, let current, current.hasReadableTranslation, !current.translationFinal,
              let stable = model.captionWindow.stableCharacters, stable < currentText.count else { return text }
        let start = text.index(text.startIndex, offsetByCharacters: stable)
        text[start...].foregroundColor = ink.opacity(0.72)
        return text
    }

    private func currentTurn(withSource: Bool) -> some View {
        VStack(alignment: .leading, spacing: compact ? 5 : 8) {
            Text(styledText).font(.system(size: currentSize, weight: .medium)).lineSpacing(compact ? 2 : 4)
            if withSource && model.showSource && !source.isEmpty && source != currentText && (model.previewing || current?.hasReadableTranslation == true) {
                Text(source).font(.system(size: sourceSize)).lineSpacing(3).foregroundStyle(ink.opacity(0.76))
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
            Text(chinese.isEmpty ? english : chinese).font(.system(size: max(14, 16 * scale))).lineSpacing(3).foregroundStyle(ink.opacity(0.9))
            if model.showSource && !english.isEmpty && !chinese.isEmpty && english != chinese {
                Text(english).font(.system(size: max(12, 13 * scale))).lineSpacing(2).foregroundStyle(ink.opacity(0.72))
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
