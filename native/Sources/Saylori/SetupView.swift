import SwiftUI
import SayloriCore

struct SetupView: View {
    @ObservedObject var setup: SetupCoordinator
    @ObservedObject var model: SessionModel
    @State private var playAfterPreparation = false
    private var local: Bool { model.mode.isLocal }
    private var ready: Bool { local ? model.localModelsReady : model.configured }
    private var unsupported: Bool {
        if #available(macOS 26.4, *) { return false }
        return local
    }
    private var missingRuntime: Bool { model.mode.isCohere && !model.cohereInstalled }
    private var checking: Bool { !model.checkedModels && local }
    private var needsSettings: Bool { unsupported || missingRuntime || (!local && !ready) }
    private var languageDetail: String {
        if checking { return "正在检查这台 Mac 上的语言资源…" }
        if unsupported { return "本机翻译需要 macOS 26.4 或更高版本。" }
        if missingRuntime { return "所选语音资源不可用。请在高级设置选择「自动」。" }
        if !local { return "云端测试会上传系统声音，按用量计费。" }
        if !model.localModelNotice.isEmpty && !ready { return model.localModelNotice }
        if ready { return model.mode.isCohere ? "英文翻译成中文，中文发言保留原文。" : "已准备好在这台 Mac 上将英语翻译成中文。" }
        return "需要下载语言资源。下载由 macOS 管理。"
    }
    private var action: String {
        if needsSettings { return "打开高级设置" }
        if !ready { return "准备语言资源并试播" }
        return setup.samplePassed ? "再试一次" : "播放英语并试用字幕"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 13) {
                TalkFloatMark().fill(Brand.mark).frame(width: 34, height: 29)
                VStack(alignment: .leading, spacing: 5) {
                    Text("试一下会议字幕").font(.system(size: 21, weight: .semibold))
                    Text("开始后，从菜单栏的飞艇图标管理翻译。").font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 17) {
                    if setup.runningFromReadOnlyVolume {
                        Label("请先将 TalkFloat 拖到「应用程序」再打开。", systemImage: "externaldrive")
                    }
                    ReadinessRow(icon: local ? "desktopcomputer" : "cloud", title: local ? "本机翻译" : "云端翻译",
                                 detail: languageDetail, ready: ready, state: checking ? "检查中" : nil)
                    Divider()
                    ReadinessRow(icon: "speaker.wave.2", title: "会议声音",
                                 detail: "试播时请允许「仅系统录音」。不需要录屏权限，也不会使用麦克风或保存示例文字。",
                                 ready: model.systemSignalObserved, state: model.systemSignalObserved ? "已收到声音" : "尚未检测")
                    VStack(alignment: .leading, spacing: 8) {
                        Text("The meeting starts on Tuesday at ten in the morning.").font(.system(size: 14, weight: .medium))
                        Text("将播放约 11 秒英语，中文字幕会出现在浮窗中。")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                    }.padding(15).frame(maxWidth: .infinity, alignment: .leading).modifier(CardSurface())
                    if !setup.result.isEmpty {
                        Label(setup.result, systemImage: setup.samplePassed ? "checkmark.circle" : "info.circle")
                            .font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                    }
                    Button("检查系统录音权限…") { PermissionLinks.systemAudio() }.buttonStyle(.link).font(.system(size: 12))
                }.padding(2).frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                if setup.working {
                    ProgressView().controlSize(.small)
                    Spacer()
                    Button("停止试播") { setup.cancel() }
                } else if model.preparingLocalModels {
                    ProgressView().controlSize(.small)
                    Text("正在准备语言资源…")
                    Spacer()
                    Button("稍后继续") { setup.cancelPreparation() }
                } else {
                    Button(setup.samplePassed ? "再试一次" : "稍后设置") {
                        if setup.samplePassed { setup.runSample() } else { setup.finish() }
                    }.buttonStyle(.plain).foregroundStyle(.secondary)
                    Spacer()
                    Button(setup.samplePassed ? "开始使用" : action) {
                        if setup.samplePassed { setup.finish() }
                        else if needsSettings { model.openSettings(section: .connection) }
                        else if !ready { playAfterPreparation = true; setup.prepareModels() }
                        else { setup.runSample() }
                    }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                        .disabled(setup.runningFromReadOnlyVolume || checking || model.active || model.hasMeeting || model.shield)
                }
            }
        }.padding(28).frame(width: 500, height: 510).background(Brand.surface).tint(Brand.accent)
            .modifier(LocalModelPreparation(model: model))
            .onChange(of: model.preparingLocalModels) { _, preparing in
                guard !preparing, playAfterPreparation else { return }
                playAfterPreparation = false
                if ready { setup.runSample() }
            }
    }
}

struct ReadinessRow:View {
    let icon:String
    let title:String
    let detail:String
    var ready=false
    /// Shown in words, so the state never depends on color alone.
    var state:String?=nil
    var body:some View{
        HStack(alignment:.top,spacing:12){
            Image(systemName:icon).font(.system(size:17)).foregroundStyle(ready ? Brand.accent:Color.secondary).frame(width:24,height:24)
            VStack(alignment:.leading,spacing:5){
                Text(title).font(.system(size:13,weight:.medium))
                Text(detail).font(.system(size:12)).foregroundStyle(.secondary).lineSpacing(3).fixedSize(horizontal:false,vertical:true)
            }
            Spacer(minLength:8)
            HStack(spacing:4){
                Image(systemName:ready ? "checkmark.circle.fill":"circle.dashed").accessibilityHidden(true)
                Text(state ?? (ready ? "已就绪":"未就绪"))
            }.font(.system(size:11,weight:.medium)).foregroundStyle(ready ? Brand.accent:Color.secondary).fixedSize().frame(height:24)
        }.accessibilityElement(children:.combine)
    }
}
