import SwiftUI
import AppKit
import SayloriCore

enum SettingsSection:String,CaseIterable,Identifiable {
    case general, appearance, glossary, shortcuts, archive, connection, about
    var id: String { rawValue }
    var title: String {
        switch self {
        case .general: return "会议与声音"
        case .appearance: return "字幕外观"
        case .glossary: return "会议术语"
        case .shortcuts: return "快捷键"
        case .archive: return "会议记录"
        case .connection: return "高级设置"
        case .about: return "关于与更新"
        }
    }
    var icon: String {
        switch self {
        case .general: return "waveform"
        case .appearance: return "captions.bubble"
        case .glossary: return "character.book.closed"
        case .shortcuts: return "keyboard"
        case .archive: return "folder"
        case .connection: return "slider.horizontal.3"
        case .about: return "info.circle"
        }
    }
    var detail: String {
        switch self {
        case .general: return "检查声音来源，调节麦克风，管理共享屏幕时的显示。"
        case .appearance: return "调整字幕的布局、大小和背景。"
        case .glossary: return "为产品名、项目名和缩写指定常用译法。"
        case .shortcuts: return "切换到会议软件后仍可以使用。"
        case .archive: return "选择是否保留会议文字和保存位置。"
        case .connection: return "选择在这台 Mac 上使用的翻译引擎。"
        case .about: return "版本、更新与问题反馈。"
        }
    }
}

struct SettingsView:View {
    @ObservedObject var model:SessionModel
    @ObservedObject var setup:SetupCoordinator
    @ObservedObject var updates:AppUpdater
    @State private var copied=false
    var body:some View {
        HStack(spacing:0){
            VStack(alignment:.leading,spacing:5){
                HStack(spacing:8){TalkFloatMark().fill(.primary).frame(width:21,height:18);Text("TalkFloat").font(.system(size:13,weight:.semibold))}
                    .padding(.horizontal,10).padding(.top,12).padding(.bottom,20)
                ForEach(SettingsSection.allCases){section in
                    Button{model.settingsSection=section}label:{
                        Label(section.title,systemImage:section.icon).font(.system(size:12.5,weight:model.settingsSection==section ? .medium:.regular))
                            .frame(maxWidth:.infinity,alignment:.leading).padding(.horizontal,10).padding(.vertical,10)
                            .foregroundStyle(model.settingsSection==section ? Brand.accent:Color.primary)
                            .background(model.settingsSection==section ? Brand.accent.opacity(0.10):.clear,in:RoundedRectangle(cornerRadius:8))
                    }.buttonStyle(QuietButtonStyle()).accessibilityValue(model.settingsSection==section ? "已选择":"")
                }
                Spacer()
            }.padding(10).frame(width:152).background(.regularMaterial)
            Divider()
            VStack(alignment:.leading,spacing:0){
                VStack(alignment:.leading,spacing:7){
                    Text(model.settingsSection.title).font(.system(size:20,weight:.semibold))
                    Text(model.settingsSection.detail).font(.system(size:12)).foregroundStyle(.secondary)
                }.padding(.bottom,24)
                ScrollView{
                    VStack(alignment:.leading,spacing:20){
                        switch model.settingsSection{
                        case .general:general
                        case .appearance:AppearanceSettings(model:model)
                        case .glossary:GlossarySettings(model:model)
                        case .connection:advanced
                        case .shortcuts:ShortcutSettings(shortcuts:model.shortcuts)
                        case .archive:ArchiveSettings(model:model)
                        case .about:about
                        }
                    }.frame(maxWidth:.infinity,alignment:.leading).padding(2)
                }.scrollIndicators(.automatic).id(model.settingsSection)
            }.padding(26).frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading).background(Brand.surface)
        }.frame(minWidth:620,minHeight:520).tint(Brand.accent)
    }
    private var general: some View {
        VStack(alignment: .leading, spacing: 17) {
            ReadinessRow(icon: "speaker.wave.2", title: model.source.name,
                         detail: model.phase == .live ? model.inputMessage : "从菜单栏选择会议应用或所有系统声音。", ready: model.systemSignalObserved,
                         state: model.systemSignalObserved ? "已收到声音" : "尚未检测")
            ReadinessRow(icon: "mic", title: "我的麦克风", detail: setup.microphoneAuthorized ? model.microphoneDevice : setup.microphoneDenied ? "权限已被拒绝。请点下方「麦克风权限」，在系统设置中允许 TalkFloat。" : "首次打开麦克风时会请求权限。",
                         ready: setup.microphoneAuthorized, state: setup.microphoneAuthorized ? "已允许" : setup.microphoneDenied ? "已拒绝" : "未请求")
            ReadinessRow(icon: "desktopcomputer", title: "本机翻译",
                         detail: model.localModelsReady ? "已就绪，声音留在这台 Mac 上。" : "在声音测试中准备语言资源。",
                         ready: model.localModelsReady)
            HStack {
                Button("声音测试…") { model.onSetup?() }.disabled(model.active || model.hasMeeting || model.shield || updates.installing)
                Spacer()
                Button("系统录音权限") { PermissionLinks.systemAudio() }.buttonStyle(.link)
                Button("麦克风权限") { PermissionLinks.microphone() }.buttonStyle(.link)
            }.font(.system(size: 12))
            MicrophoneSection(model: model, showFilter: true).modifier(CardSurface())
            Text("麦克风跟随系统输入设备。背景声过滤可减少杂音，无法分辨说话人的身份。")
                .font(.system(size: 12)).foregroundStyle(.secondary).lineSpacing(3)
            Divider()
            Toggle("共享屏幕保护", isOn: Binding(get: { model.shield }, set: model.setShield))
                .toggleStyle(.switch).controlSize(.small).disabled(model.setupInProgress)
            Text("平时可以正常截图。共享整个屏幕前开启保护，字幕和会议记录窗口会在本机隐藏，翻译继续。关闭保护后点「显示字幕」恢复。")
                .font(.system(size: 12)).foregroundStyle(.secondary).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
        }.onAppear { setup.refreshMicrophone() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in setup.refreshMicrophone() }
    }

    private var advanced: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("翻译引擎").font(.system(size: 13, weight: .medium))
            ChoiceStrip(title: "翻译引擎", options: [(MeetingEngine.automatic, "自动"), (.apple, "Apple"), (.nano, "Cohere Nano")],
                        selection: Binding(get: { model.engineChoice }, set: { model.selectEngine($0) }))
                .disabled(!model.canChangeMode)
            Text(model.hasMeeting ? "会议结束后可更改引擎。" : model.engineChoice == .automatic ? "根据这台 Mac 上的语言资源自动选择，全程在本机翻译。" : model.mode.detail)
                .font(.system(size: 12)).foregroundStyle(.secondary).lineSpacing(3)
            ReadinessRow(icon: "desktopcomputer", title: model.mode.label,
                         detail: model.localModelsReady ? "已就绪" : "请先准备语言资源。", ready: model.localModelsReady)
            if !model.cohereInstalled && model.engineChoice != .apple {
                Text("缺少" + model.missingNanoResources.joined(separator: "、") + "。请检查 Nano 资源目录和 MLX 环境。")
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("打开资源目录") {
                        try? FileManager.default.createDirectory(at: CohereWorker.root, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(CohereWorker.root)
                    }
                    Button("重新检查") { Task { await model.refreshLocalModels() } }
                }.disabled(!model.canChangeMode)
            }
            if !model.localModelsReady {
                Button("准备语言资源…") { model.onSetup?() }.disabled(!model.canChangeMode || model.shield)
            }
            Divider()
            Toggle("更准确的整句翻译", isOn: Binding(get: { model.refinesSentences }, set: model.setRefinesSentences))
                .toggleStyle(.switch).controlSize(.small).disabled(!model.canChangeMode)
            Text("说完一句后，用本机的 Hy-MT3 模型重译并替换。数字、人名对不上，或意思明显相反时，保留系统翻译。会议期间约多占 1.5 GB 内存。")
                .font(.system(size: 12)).foregroundStyle(.secondary).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            if model.refinesSentences && !model.missingSentenceResources.isEmpty {
                Text("缺少" + model.missingSentenceResources.joined(separator: "、") + "。放入资源目录前，继续使用系统翻译。")
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("打开资源目录") {
                        try? FileManager.default.createDirectory(at: SentenceModel.root, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(SentenceModel.root)
                    }
                    Button("重新检查") { model.checkSentenceResources() }
                    Link("模型下载页 ↗", destination: URL(string: "https://huggingface.co/tencent/Hy-MT3-1.8B-GGUF")!).font(.system(size: 12))
                }
            }
        }
    }
    private var about:some View {
        VStack(alignment:.leading,spacing:18){
            HStack(spacing:14){
                Image(nsImage:NSApp.applicationIconImage).resizable().frame(width:56,height:56)
                VStack(alignment:.leading,spacing:5){
                    Text("TalkFloat").font(.system(size:17,weight:.semibold))
                    Text("版本 \(Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "—") · 开源预览版")
                        .font(.system(size:12)).foregroundStyle(.secondary)
                }
            }
            Divider()
            Toggle("自动检查更新",isOn:$updates.automaticallyChecks).toggleStyle(.switch).controlSize(.small).font(.system(size:13))
            Text("只检查新版本；安装由你确认。翻译、暂停会话和未保存的记录都会阻止更新重启。")
                .font(.system(size:12)).foregroundStyle(.secondary).lineSpacing(4)
            HStack{
                Button(updates.checking ? "正在检查…":"检查更新…"){updates.check()}.disabled(!updates.mayCheck)
                Link("下载 DMG ↗",destination:URL(string:"https://github.com/jinhan261/talkfloat/releases")!).font(.system(size:12))
            }
            Text(model.safeToUpdate ? updates.message:"结束并保存当前会话后即可检查更新。")
                .font(.system(size:12)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            Divider()
            HStack{
                Link("反馈问题 ↗",destination:URL(string:"https://github.com/jinhan261/talkfloat/issues")!)
                Spacer()
                Button(copied ? "已复制":"复制诊断信息"){
                    SupportInfo.copy(model:model);copied=true
                    Task{try? await Task.sleep(for:.seconds(2));copied=false}
                }
            }.font(.system(size:12))
            Text("诊断信息只含版本、运行状态与权限状态，不含音频、会议文字、密钥或文件路径。")
                .font(.system(size:11.5)).foregroundStyle(.secondary).lineSpacing(3)
            HStack{
                Link("隐私说明",destination:URL(string:"https://github.com/jinhan261/talkfloat/blob/main/PRIVACY.md")!)
                Link("MIT 许可证",destination:URL(string:"https://github.com/jinhan261/talkfloat/blob/main/LICENSE")!)
            }.font(.system(size:12))
        }
    }
}
