import SwiftUI
import AppKit
import SayloriCore

/// The popover follows content changes, but remains usable on short displays.
/// A measured, unconstrained child avoids compressing away the footer when a
/// source menu, microphone controls or an error explanation is expanded.
struct MenuPopoverContent:View {
    @ObservedObject var model:SessionModel
    let maximumHeight:CGFloat
    @State private var contentHeight:CGFloat=450
    var body:some View {
        ScrollView(.vertical){
            PanelView(model:model).fixedSize(horizontal:false,vertical:true)
                .background(GeometryReader{geometry in
                    Color.clear.preference(key:MenuHeightPreference.self,value:geometry.size.height)
                })
        }.scrollIndicators(.automatic)
            .frame(width:Brand.width,height:min(maximumHeight,contentHeight))
            .background(Brand.surface)
            .onPreferenceChange(MenuHeightPreference.self){height in
                guard height>0,abs(contentHeight-height)>0.5 else{return}
                contentHeight=height
            }
    }
}
private struct MenuHeightPreference:PreferenceKey {
    static let defaultValue:CGFloat=0
    static func reduce(value:inout CGFloat,nextValue:()->CGFloat){value=max(value,nextValue())}
}

struct PanelView: View {
    @ObservedObject var model: SessionModel

    private var session: Bool { model.phase == .live || model.phase == .paused }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 8) {
                TalkFloatMark().fill(Brand.mark).frame(width: 23, height: 19).accessibilityHidden(true)
                Text("TalkFloat").font(.system(size: 14, weight: .semibold))
                Spacer()
                if model.phase != .idle {
                    Label(model.phase.rawValue, systemImage: model.phase == .live ? "waveform" : "circle.fill")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(model.phase == .live ? Brand.accent : Color.secondary)
                } else {
                    Text("英语 → 中文")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
                PanelIcon(icon: "gearshape", label: "设置") { model.openSettings(section: .general) }
                    .overlay(alignment: .topTrailing) {
                        if model.updateAvailable { Circle().fill(Brand.accent).frame(width: 5, height: 5).allowsHitTesting(false) }
                    }
            }.frame(height: 26)

            VStack(spacing: 0) {
                if session || model.busy {
                    HStack(spacing: 10) {
                        InputGlyph(symbol: "speaker.wave.2")
                        VStack(alignment: .leading, spacing: 4) {
                            Text(model.source.name).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                            Text(model.phase == .live ? model.inputMessage : model.phase == .paused ? "已停止收听" : model.phase.rawValue)
                                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                        if session { ListeningTimer(model: model) }
                    }.padding(12)
                    if model.phase == .live && (model.hint == .silent || model.hint == .blocked) {
                        HStack {
                            if model.neverHeard { Button("检查录音权限") { PermissionLinks.systemAudio() } }
                            Spacer()
                            Button("结束并重选音源") { Task { await model.stop(); model.refreshMicrophoneDevice() } }
                        }.buttonStyle(.link).font(.system(size: 11)).padding(.leading, 46).padding(.trailing, 12).padding(.bottom, 10)
                    }
                } else {
                    SourcePicker(model: model).disabled(model.hasMeeting || model.setupInProgress)
                }
                Divider().padding(.leading, 46).padding(.trailing, 12)
                MicrophoneSection(model: model)
                    .disabled(model.setupInProgress || model.updateInstallationInProgress)
            }.modifier(CardSurface())

            if model.phase == .paused && !model.pauseNote.isEmpty {
                Label(model.pauseNote, systemImage: "moon.zzz")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if !model.notice.isEmpty {
                if model.phase == .failed || !model.active { RecoveryNotice(model: model, text: model.notice) }
                else { Text(model.notice).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            if model.microphoneTrouble == .recovering {
                Text("麦克风中断，正在自动恢复。会议声音仍在翻译。")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if !model.microphoneNotice.isEmpty {
                RecoveryNotice(model: model, text: model.microphoneNotice, microphone: true)
            }
            if !model.archiveError.isEmpty { RecoveryNotice(model: model, text: model.archiveError) }
            actions
            if session {
                HStack {
                    Button { model.toggleCaption() } label: {
                        Label(model.visible ? "收起字幕" : "显示字幕", systemImage: model.visible ? "eye.slash" : "eye")
                    }.disabled(model.shield)
                    Spacer()
                    Button("字幕归位") { model.resetCaption() }.disabled(model.shield)
                }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(Brand.accent)
                HStack {
                    Label("共享保护", systemImage: "shield")
                    Spacer()
                    Text("隐藏字幕与记录窗口").foregroundStyle(.secondary)
                    Toggle("共享保护", isOn: Binding(get: { model.shield }, set: model.setShield))
                        .labelsHidden().toggleStyle(.switch).controlSize(.mini).disabled(model.setupInProgress)
                }.font(.system(size: 12))
                HStack {
                    Label("点击穿透", systemImage: "cursorarrow.rays")
                    Spacer()
                    Text("可点到字幕下方的窗口").foregroundStyle(.secondary)
                    Toggle("点击穿透", isOn: Binding(get: { model.clickThrough }, set: model.setClickThrough))
                        .labelsHidden().toggleStyle(.switch).controlSize(.mini).disabled(model.shield)
                }.font(.system(size: 12))
            }
            if model.shield || session && !model.visible {
                Label(hiddenMessage, systemImage: model.shield ? "shield.fill" : "eye.slash")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if !session { Button("关闭共享保护") { model.setShield(false) }.buttonStyle(.link) }
            }
            HStack {
                Label(model.offRecord ? "本机处理 · 不保存文字" : "本机处理 · 只保存文字",
                      systemImage: model.offRecord ? "lock.fill" : "doc.text")
                    .foregroundStyle(.secondary)
                Spacer()
                if !session {
                    Toggle("隐私模式", isOn: Binding(get: { model.privacy }, set: model.setPrivacy))
                        .toggleStyle(.switch).controlSize(.mini).disabled(!model.canChangeMode)
                        .help("在本机翻译，不保存文字。此选择会一直保留到你关闭它。")
                }
            }.font(.system(size: 11.5))
            Divider()
            footer
        }.padding(Brand.inset).frame(width: Brand.width).background(Brand.surface).tint(Brand.accent)
    }

    private var hiddenMessage: String {
        let reason = model.shield ? "共享保护已开启" : "字幕已收起"
        if model.phase == .live {
            return reason + (model.microphoneReady ? "，仍在收听会议和麦克风。" : "，仍在翻译会议声音。")
        }
        return reason + "。"
    }

    @ViewBuilder private var actions: some View {
        if session {
            HStack(spacing: 8) {
                Button { model.command(.pause) } label: {
                    Label(model.phase == .live ? "暂停" : "继续翻译", systemImage: model.phase == .live ? "pause.fill" : "play.fill")
                        .frame(maxWidth: .infinity)
                }.buttonStyle(PanelActionStyle(primary: model.phase == .paused))
                Button { model.command(.toggle) } label: {
                    Text("结束翻译").frame(maxWidth: .infinity)
                }.buttonStyle(PanelActionStyle())
            }.disabled(model.setupInProgress)
        } else if model.busy || !model.checkedModels {
            HStack {
                ProgressView().controlSize(.small)
                Text(model.phase == .stopping ? "正在完成最后一句…" : model.recovering ? "正在恢复翻译…" : "正在准备声音与字幕…")
                Spacer()
                if model.phase == .connecting && !model.setupInProgress {
                    Button(model.recovering ? "暂停" : "取消") { model.cancelStart() }
                }
            }.font(.system(size: 12)).frame(height: 38)
        } else {
            Button { model.requestStart() } label: {
                HStack {
                    Spacer()
                    Label(startTitle, systemImage: "play.fill")
                    Spacer()
                }.overlay(alignment: .trailing) {
                    if let key = model.shortcuts.keys[.toggle], startTitle == "开始会议翻译" {
                        Text(key.label).font(.system(size: 11)).opacity(0.72).padding(.trailing, 12)
                    }
                }
            }.buttonStyle(PanelActionStyle(primary: true)).disabled(!model.canStartFromMenu || model.hasMeeting)
            if model.canContinueMeeting {
                Button("继续刚才的会议，写入同一份记录") { model.continueMeeting() }
                    .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(Brand.accent)
            }
        }
    }

    private var startTitle: String {
        if !model.localModelsReady { return "准备语言资源" }
        return model.phase == .failed ? "重新开始翻译" : "开始会议翻译"
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button { model.onLibrary?() } label: {
                HStack(spacing: 9) {
                    Image(systemName: "clock.arrow.circlepath").foregroundStyle(.secondary).frame(width: 20)
                    Text("会议记录").font(.system(size: 12.5, weight: .medium))
                    if model.archiveURL != nil && !model.hasMeeting && model.archiveError.isEmpty {
                        Text("已保存 · 查看本次").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.right").font(.system(size: 9)).foregroundStyle(.secondary)
                }.padding(.vertical, 4)
            }.buttonStyle(QuietButtonStyle()).disabled(model.shield)
            Spacer()
            Menu {
                Button("声音测试…") { model.onSetup?() }.disabled(model.active || model.hasMeeting || model.shield)
                Button("快捷键…") { model.openSettings(section: .shortcuts) }
                Button(model.updateAvailable ? "安装可用更新…" : "检查更新…") { model.onCheckUpdates?() }.disabled(!model.safeToUpdate)
                Button("关于 TalkFloat") { model.openSettings(section: .about) }
                Divider()
                Button("退出 TalkFloat") { NSApp.terminate(nil) }
            } label: { Image(systemName: "ellipsis").font(.system(size: 14, weight: .medium)).frame(width: 26, height: 28) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().foregroundStyle(.secondary).help("更多").accessibilityLabel("更多")
        }
    }
}

/// Its own clock. The rest of the panel does not redraw every second.
private struct ListeningTimer: View {
    let model: SessionModel
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            Text(ListeningClock.label(model.listeningTime(at: context.date)))
                .font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                .accessibilityLabel("本场收听时长").accessibilityValue(ListeningClock.label(model.listeningTime(at: context.date)))
        }.fixedSize()
    }
}

struct RecoveryNotice: View {
    @ObservedObject var model: SessionModel
    let text: String
    var microphone = false
    @State private var expanded = false
    @State private var recoveryFolder: URL?
    private var advice: RecoveryAdvice { .forMessage(text) }
    // The meeting is still open, so there is nothing to start again.
    private var paused: Bool { model.phase == .paused }
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Label(microphone ? "麦克风暂不可用" : advice.title, systemImage: "exclamationmark.circle").font(.system(size: 12, weight: .medium))
            Text(microphone ? "检查输入设备和麦克风权限，再重新打开麦克风。" : paused ? advice.detail.replacingOccurrences(of: "重新开始", with: "继续") : advice.detail)
                .font(.system(size: 11.5)).foregroundStyle(.secondary).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            HStack {
                if microphone {
                    if model.microphoneTrouble == .lost { Button("重新打开") { model.setMicrophone(true) } }
                    Button("麦克风权限") { PermissionLinks.microphone() }
                }
                else {
                    switch advice.action {
                    case .setup: if !paused { Button("检查声音和语言") { model.onSetup?() }.disabled(model.active || model.hasMeeting) }
                    case .connection: Button(text.contains("Cohere") ? "高级设置" : "检查连接") { model.openSettings(section: .connection) }
                    case .archive:
                        Button("存储位置") { model.openSettings(section: .archive) }
                        if model.canRedirectRecovery && text == model.recoveryError {
                            Button("重试原位置") { Task { await model.retrySave() } }
                            Button("恢复到当前文件夹…") { recoveryFolder = model.archiveDirectory }
                        } else if !model.archiveError.isEmpty {
                            Button("重试保存") { Task { await model.retrySave() } }.disabled(model.busy || text == model.recoveryError)
                        }
                    case .retry: EmptyView()
                    }
                }
                Spacer()
                Button(expanded ? "收起详情" : "详细原因") { expanded.toggle() }
            }.buttonStyle(.plain).font(.system(size: 11.5)).foregroundStyle(Brand.accent)
            if expanded { Text(text).font(.system(size: 11)).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
        }.padding(12).frame(maxWidth: .infinity, alignment: .leading).background(Brand.rowFill, in: RoundedRectangle(cornerRadius: 10))
        .alert("恢复未保存的会议记录？", isPresented: Binding(get: { recoveryFolder != nil }, set: { if !$0 { recoveryFolder = nil } }), presenting: recoveryFolder) { folder in
            Button("恢复") { Task { await model.restoreInSelectedFolder(folder) } }
            Button("取消", role: .cancel) {}
        } message: { folder in
            Text("所有待恢复的会议文字将写入 \(folder.path)。请确认文件夹的共享范围。")
        }
    }
}
