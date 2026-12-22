import AppKit
import SwiftUI
import SayloriCore
import Combine

@MainActor final class SessionModel: ObservableObject {
    enum Phase: String {case idle="准备好了",checking="正在检测声音",connecting="正在连接",live="正在翻译",paused="已暂停",stopping="正在收尾",failed="翻译已停止"}
    @Published var phase:Phase = .idle {didSet{phaseChanged();TestDiagnostics.update(["phase":phase.rawValue]);TestDiagnostics.record("phase",["value":phase.rawValue])}}
    @Published var mode: TranslationMode = .local
    @Published private(set) var engineChoice: MeetingEngine = .automatic
    @Published var checkedModels = false
    @Published var compact = UserDefaults.standard.bool(forKey: "compactCaptions") {
        didSet { savePreference(compact, forKey: "compactCaptions") }
    }
    @Published private(set) var privacy = false
    @Published private(set) var shield = false
    @Published private(set) var reviewing: [CaptionSegment]?
    @Published var hint: ListeningHint = .starting
    private var listeningTask: Task<Void, Never>?
    private var lastSignal: Date?
    private var lastSpeech: Date?
    private var lastTranslation: Date?
    private var keepRecord = true
    private var lastMicSpeech: Date?
    private var sourceSeen = false
    private var sourceGoneSince: Date?
    /// Why listening stopped without the user asking. Shown until they continue.
    @Published private(set) var pauseNote = ""
    /// Seconds between speech and its recognition, once it is long enough to matter.
    @Published private(set) var captionDelay = 0
    @Published private(set) var clickThrough = false
    /// The caption window briefly offers the record and a way back after End.
    @Published private(set) var justEnded = false
    private var endedTask: Task<Void, Never>?
    private var lastEnded: MeetingRecord?
    private var clock = ListeningClock()
    private var liveSince: Date?
    private var everLive = false
    private var resumingFromPause = false
    private var revealOnLive = false
    private var recoveryBudget = RecoveryBudget()
    private var stabilizer = CaptionStabilizer()
    private var systemActivity: NSObjectProtocol?
    var onClickThrough: ((Bool) -> Void)?
    private(set) var sampleCovered = false
    var offRecord: Bool { hasMeeting ? !keepRecord : privacy || setupInProgress }
    var onLibrary: (() -> Void)?
    var onShield: ((Bool) -> Void)?
    var onShowMenu: (() -> Void)?
    let shortcuts = MeetingShortcuts()
    var canPresent: Bool { !shield && (hasMeeting || previewing || justEnded) }
    var canStartFromMenu: Bool {
        !busy && !setupInProgress && !preparingLocalModels && !updateInstallationInProgress && !archivePickerOpen && (checkedModels || !mode.isLocal)
    }
    var canStart:Bool{!mode.requiresCredentials || configured}
    var canChangeMode: Bool {
        !active && !hasMeeting && !setupInProgress && !preparingLocalModels && !updateInstallationInProgress
    }
    func setMode(_ value: TranslationMode) { selectEngine(MeetingEngine(value)) }

    func selectEngine(_ choice: MeetingEngine) {
        guard canChangeMode, !(privacy && choice == .cloud) else { return }
        engineChoice = choice
        savePreference(choice.rawValue, forKey: "meetingEngine")
        checkNanoResources()
        mode = choice.resolve(nanoReady: cohereInstalled)
        forgetEnded()
        notice = ""
        localModelNotice = ""
        if choice == .cloud && !reviewOnly && !configured { Task { await access.load() } }
    }

    func setPrivacy(_ enabled: Bool) {
        guard canChangeMode, !enabled || mode.isLocal else { return }
        privacy = enabled
        savePreference(enabled, forKey: "meetingPrivacy")
        notice = ""
    }

    func setShield(_ enabled: Bool) {
        guard !setupInProgress else { return }
        shield = enabled
        if enabled {
            visible = false
            previewing = false
            dismissEnded()
            backToLive()
            onVisibility?(false)
        }
        onShield?(enabled)
    }

    func command(_ cmd: MeetingCommand) {
        guard !setupInProgress, !preparingLocalModels, !updateInstallationInProgress else { return }
        switch cmd {
        case .toggle:
            if phase == .connecting && !everLive { cancelStart() }
            else if phase == .live || phase == .paused || phase == .connecting { Task { await stop() } }
            else { requestStart() }
        case .pause:
            if phase == .live { Task { await stop(paused: true) } }
            else if phase == .paused { requestStart() }
        case .visibility:
            if canPresent { toggleCaption() } else { onShowMenu?() }
        }
    }

    func requestStart() {
        guard canStartFromMenu else { onShowMenu?(); return }
        if mode.isLocal && !localModelsReady { onSetup?() }
        else if !canStart { openSettings(section: .connection) }
        else { start(); if phase != .connecting { onShowMenu?() } }
    }

    /// Leaving a resume halfway returns to the paused meeting. Only an explicit
    /// End may close a record which already has text in it.
    func cancelStart() {
        let keep = resumingFromPause || everLive
        Task { await stop(paused: keep) }
    }

    var recovering: Bool { phase == .connecting && everLive }
    func listeningTime(at now: Date = Date()) -> TimeInterval { clock.elapsed(at: now) }

    func setClickThrough(_ enabled: Bool) {
        guard clickThrough != enabled else { return }
        clickThrough = enabled
        onClickThrough?(enabled)
    }

    private func phaseChanged() {
        // Listening is user-visible work even while the captions are hidden.
        let working = phase == .connecting || phase == .live || phase == .stopping
        if working, systemActivity == nil {
            systemActivity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "Live meeting captions")
        } else if !working, let systemActivity {
            ProcessInfo.processInfo.endActivity(systemActivity)
            self.systemActivity = nil
        }
        if phase == .live { clock.start() } else { clock.stop() }
        if phase != .live { captionDelay = 0 }
        if phase == .idle || phase == .failed { setClickThrough(false) }
    }

    // MARK: After a meeting

    var canContinueMeeting: Bool {
        lastEnded != nil && archiveURL != nil && !active && meeting == nil && archiveError.isEmpty &&
            !setupInProgress && !preparingLocalModels && !updateInstallationInProgress
    }

    /// Reopens the record which was just ended, instead of starting a second one.
    func continueMeeting() {
        guard canContinueMeeting, var record = lastEnded, let url = archiveURL else { return }
        // The user may have renamed the file in the library meanwhile.
        if let saved = try? MeetingLibrary.read(url, in: archiveDirectory) { record.title = saved.name }
        if let ended = record.endedAt { record.pauses.append(ended) }
        record.endedAt = nil
        record.status = "已暂停"
        forgetEnded()
        meeting = record
        hasMeeting = true
        keepRecord = true
        Task {
            await archiveStore.reopen(record.id)
            guard meeting?.id == record.id, !active else { return }
            start(continuing: true)
            // A refused start keeps the meeting available as a paused one.
            if phase != .connecting { phase = .paused }
        }
    }

    func dismissEnded() {
        endedTask?.cancel()
        endedTask = nil
        guard justEnded else { return }
        justEnded = false
        visible = false
        onVisibility?(false)
    }

    private func forgetEnded() {
        dismissEnded()
        lastEnded = nil
    }

    private func finishDisplay() {
        backToLive()
        guard visible, !shield, lastEnded != nil, archiveURL != nil, saveError.isEmpty,
              !reviewOnly, TestDiagnostics.directory == nil else {
            visible = false
            onVisibility?(false)
            return
        }
        justEnded = true
        endedTask?.cancel()
        endedTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            self?.dismissEnded()
        }
    }

    private var historyTask: Task<Void, Never>?
    /// Turns which arrived while the user was reading back.
    var unreadTurns: Int {
        guard let pin = reviewing?.first else { return 0 }
        let turns = captionWindow.history + [captionWindow.current].compactMap { $0 }
        guard let index = turns.firstIndex(where: { $0.id == pin.id }) else { return turns.count }
        return turns.count - 1 - index
    }
    func reviewHistory() {
        guard reviewing == nil, !shield, hasMeeting, !compact, let current = displayCurrent else { return }
        // Pin the visible window immediately. Extend it from an immutable snapshot.
        reviewing = [current] + captionWindow.history.reversed().filter { $0.id != current.id }
        let snapshot = captions
        let worker = Task.detached(priority: .userInitiated) {
            let all = snapshot.segments
            let echoes = SystemEchoMatcher.matches(in: all)
            let turns = CaptionPresentation.sentences(all.filter { $0.weakPlaybackLeak != true && echoes[$0.id] == nil })
            return [current] + turns.reversed().filter { $0.id != current.id }
        }
        historyTask = Task { [weak self] in
            let turns = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled, let self, !self.shield, self.hasMeeting,
                  self.reviewing?.first?.id == current.id else { return }
            self.reviewing = turns
            self.historyTask = nil
        }
    }
    func backToLive() {
        historyTask?.cancel()
        historyTask = nil
        reviewing = nil
    }

    private func monitorInput() {
        listeningTask?.cancel()
        lastSignal = nil
        lastSpeech = nil
        lastTranslation = nil
        lastMicSpeech = nil
        sourceSeen = false
        sourceGoneSince = nil
        hint = .starting
        let start = Date()
        var checks = 0
        listeningTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, self.phase == .live else { return }
                let now = Date()
                var status = ListeningHint.status(now: now, started: start, signal: self.lastSignal,
                    recognized: self.lastSpeech, translated: self.lastTranslation, microphone: self.lastMicSpeech)
                if status == .silent && self.lastSignal == nil {
                    // Asking the audio system is comparatively slow. Keep the
                    // last answer between checks.
                    if checks % 5 == 0 {
                        let source = self.source
                        let playing = await Task.detached(priority: .utility) { CoreAudioTap.isPlaying(source) }.value
                        guard !Task.isCancelled, self.phase == .live else { return }
                        status = playing ? .blocked : .silent
                    } else if self.hint == .blocked { status = .blocked }
                    checks += 1
                }
                if status != self.hint { self.hint = status }
                self.watchSource(now)
                if let reason = IdlePolicy.pauseReason(now: now, started: start,
                    lastSpeech: [self.lastSpeech, self.lastMicSpeech].compactMap { $0 }.max(), sourceGoneSince: self.sourceGoneSince) {
                    self.pauseUnattended(reason)
                    return
                }
            }
        }
    }

    /// Quitting the chosen meeting app ends its sound. An app which was never
    /// open may still be launched, so its absence alone means nothing.
    private func watchSource(_ now: Date) {
        guard source.id != AudioSource.system.id else { return }
        let running = NSWorkspace.shared.runningApplications.contains { app in
            app.bundleIdentifier.map(source.matches) == true
        }
        if running {
            sourceSeen = true
            sourceGoneSince = nil
        } else if sourceSeen && sourceGoneSince == nil { sourceGoneSince = now }
    }

    private func pauseUnattended(_ reason: IdlePolicy.Reason) {
        let note = reason == .silence ? "10 分钟没有人发言，已自动暂停。" : "\(source.name) 已退出，已自动暂停。"
        Task {
            guard phase == .live else { return }
            await stop(paused: true)
            if phase == .paused { pauseNote = note }
        }
    }

    /// Permission help is only useful when this session has never heard anything.
    var neverHeard: Bool { hint == .blocked || lastSignal == nil }

    var inputMessage: String {
        switch hint {
        case .starting: return "正在等待发言"
        case .quiet: return "等待发言"
        case .silent: return lastSignal == nil ? "还没听到声音，请检查播放和音源" : "一分钟没听到声音，请确认会议仍在播放"
        case .blocked: return "\(source.id == AudioSource.system.id ? "有应用" : source.name)正在播放，但没有收到声音。很可能是录音权限未开启。"
        case .awaitingSpeech: return mode.isCohere ? "已收到声音，等待清晰发言" : "已收到声音，等待英语发言"
        case .translating: return "已听到发言，正在翻译"
        case .ready: return "正在翻译"
        }
    }

    @Published var source=AudioSource.system {didSet{if !setupInProgress { savePreference(source.id,forKey:"sourceID");savePreference(source.name,forKey:"sourceName") }}}
    private(set) var captions=CaptionState()
    private var previewDrafts:[CaptionSegment]=[]
    @Published private(set) var captionWindow = CaptionWindow()
    private var captionRefreshTask: Task<Void, Never>?
    @Published var appleModelsReady = false
    @Published var translationReady = false
    @Published var cohereInstalled = false
    @Published private(set) var missingNanoResources: [String] = []
    private func checkNanoResources() {
        guard !reviewOnly else { return }
        missingNanoResources = CohereWorker.missingResources
        cohereInstalled = missingNanoResources.isEmpty
    }
    var localModelsReady: Bool {
        mode.isCohere ? cohereInstalled && translationReady : appleModelsReady
    }
    @available(macOS 26.4, *)
    func refreshLocalModels() async {
        checkNanoResources()
        translationReady = await FastPreview.translationInstalled()
        appleModelsReady = await FastPreview.available()
        if !hasMeeting && !active { mode = engineChoice.resolve(nanoReady: cohereInstalled) }
        checkedModels = true
    }
    @Published var preparingLocalModels=false
    var modelPreparationID=UUID()
    @Published var localModelNotice=""
    private var previewGate=PreviewAudioGate()
    private var echoCanceller=ReferenceEchoCanceller()
    private var streamClocks:[String:Date]=[:]
    private var fastSystem:AnyObject?
    private var fastMicrophone:AnyObject?
    private var localTranslations:[UUID:CaptionSegment]=[:]
    private func refreshCaptionWindow() {
        let recent=captions.recentSegments(limit:64)
        let readable=mode.isLocal ? recent.map{CaptionPresentation.keepingReadableTranslation($0,previous:localTranslations[$0.id])}:recent
        var next = CaptionPresentation.window(cloud: readable, drafts: previewDrafts)
        if let current = next.current {
            // Display only. The archive and the readable-pair cache keep every revision.
            let frame = stabilizer.present(current)
            next = CaptionWindow(current: frame.segment, history: next.history,
                                 nextRefresh: [next.nextRefresh, frame.refresh].compactMap { $0 }.min(),
                                 stableCharacters: frame.stableCharacters)
        } else { stabilizer.reset() }
        if next.current?.translation != captionWindow.current?.translation, let current = next.current, current.hasReadableTranslation {
            TestDiagnostics.record("caption-display", ["id":current.id.uuidString,"origin":current.audioOrigin.rawValue,"text":current.translation,"uptime":ProcessInfo.processInfo.systemUptime])
        }
        let oldDeadline = captionWindow.nextRefresh
        if next != captionWindow { captionWindow = next }
        guard next.nextRefresh != oldDeadline else { return }
        captionRefreshTask?.cancel()
        captionRefreshTask = nil
        if let deadline = next.nextRefresh {
            captionRefreshTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) }
                catch { return }
                self?.refreshCaptionWindow()
            }
        }
    }
    var displayCurrent:CaptionSegment?{captionWindow.current}
    @Published var notice=""
    // Diagnostics only. No view shows it, so it must not redraw any.
    var level:Float=0
    let access=CredentialSession()
    var configured:Bool{access.credentials.isValid}
    @Published var connectionChecking=false
    @Published var connectionResult=""
    private var shortcutSubscription: AnyCancellable?
    private var credentialSubscription:AnyCancellable?
    @Published var previewing=false
    @Published var visible=false
    @Published var locked=false
    @Published var showingSettings=false
    @Published var settingsSection:SettingsSection = .general
    @Published var setupInProgress=false
    @Published var updateInstallationInProgress=false
    @Published var updateAvailable=false
    @Published var archivePickerOpen=false
    @Published var audioProbe:AudioProbeResult?
    @Published var systemSignalObserved=false
    var systemAudioSummary:String{systemSignalObserved ? "最近一次采音已收到声音。每次开始翻译时仍会检查输入。":(audioProbe?.message ?? "在首次设置中检测实际声音输入，无需录屏权限。")}
    var safeToUpdate:Bool{UpdateSafety.canInstall(active:active,hasMeeting:hasMeeting,preparingModels:preparingLocalModels,setupBusy:setupInProgress,hasSaveError:!archiveError.isEmpty,editingSettings:archivePickerOpen || changingArchiveDirectory || connectionChecking || access.working)}
    var onSetup:(()->Void)?
    var onCheckUpdates:(()->Void)?
    @Published var captionStyle=CaptionStyle(rawValue:UserDefaults.standard.string(forKey:"captionStyle") ?? "glass") ?? .glass {
        didSet{savePreference(captionStyle.rawValue,forKey:"captionStyle");TestDiagnostics.update(["captionStyle":captionStyle.rawValue])}
    }
    @Published var backgroundOpacity=UserDefaults.standard.object(forKey:"backgroundOpacity") == nil ? 0.80:max(0.40,min(1,UserDefaults.standard.double(forKey:"backgroundOpacity"))) {
        didSet{savePreference(backgroundOpacity,forKey:"backgroundOpacity");TestDiagnostics.update(["backgroundOpacity":backgroundOpacity])}
    }
    @Published var showSource=UserDefaults.standard.object(forKey:"showSource") == nil ? true:UserDefaults.standard.bool(forKey:"showSource") {didSet{savePreference(showSource,forKey:"showSource")}}
    @Published var fontSize=UserDefaults.standard.double(forKey:"fontSize")==0 ? 30:UserDefaults.standard.double(forKey:"fontSize") {didSet{savePreference(fontSize,forKey:"fontSize")}}
    var onPreview:(()->Void)?;var onSettings:(()->Void)?;var onFailure:(()->Void)?; var onResetCaption:(()->Void)?; var onLive:(()->Void)?; var onVisibility:((Bool)->Void)?;var onLock:((Bool)->Void)?
    var credentials:Credentials{access.credentials}
    @Published var microphoneEnabled=UserDefaults.standard.bool(forKey:"microphoneEnabled") {
        didSet{if !setupInProgress { savePreference(microphoneEnabled,forKey:"microphoneEnabled") }}
    }
    @Published var microphoneReady=false
    @Published var microphoneNearField=UserDefaults.standard.object(forKey:"microphoneNearField") == nil ? true:UserDefaults.standard.bool(forKey:"microphoneNearField") {
        didSet{savePreference(microphoneNearField,forKey:"microphoneNearField");microphone?.nearSpeechGate.setEnabled(microphoneNearField)}
    }
    @Published var microphoneBusy=false
    @Published var microphoneThresholdDB=NearSpeechGate.boundedThreshold(UserDefaults.standard.object(forKey:"microphoneThresholdDB") as? Double ?? NearSpeechGate.defaultThresholdDB) {
        didSet{savePreference(microphoneThresholdDB,forKey:"microphoneThresholdDB");microphone?.nearSpeechGate.setThresholdDB(microphoneThresholdDB)}
    }
    let meter = MicrophoneMeter()
    var microphoneRMSDB: Double { get { meter.rmsDB } set { meter.update(rmsDB: newValue) } }
    var microphonePassing: Bool { get { meter.passing } set { meter.update(passing: newValue) } }
    var microphoneGateLabel:String {
        guard microphoneReady else{return "开始后显示实时音量"}
        if !microphoneNearField{return "过滤已关闭"}
        if microphonePassing{return microphoneRMSDB>=microphoneThresholdDB ? "正在通过":"保留起止"}
        return microphoneRMSDB>=microphoneThresholdDB ? "已过滤短促声":"低于门限 · 已过滤"
    }
    var microphoneLevel:Float=0
    @Published var microphoneDevice=MicrophoneAudio.deviceName
    @Published var microphoneNotice=""
    @Published var microphoneProcessingMode:Int?
    var microphoneIsolationActive:Bool{microphoneReady && microphoneProcessingMode==2}
    var microphoneProcessingLabel:String {
        guard microphoneReady else{return "开始后可开启语音突显"}
        return microphoneProcessingMode==2 ? "语音突显已生效":(microphoneProcessingMode==1 ? "宽谱模式 · 会收录环境声":"语音突显未开启")
    }
    func showMicrophoneModes(){guard microphoneReady else{return};MicrophoneAudio.showMicrophoneModes()}
    private var microphone:MicrophoneRoute?
    private var microphoneGeneration=UUID()
    private var capture: (any MeetingOutputCapture)?
    private let systemInput: () -> any MeetingOutputCapture
    private let micInput: () -> any MeetingInputCapture
    private let engineFactory: ((AudioOrigin) -> any TranslationEngine)?
    private var micStop: Task<Void, Never>?
    private var client:(any TranslationEngine)?
    private var sender:Task<Void,Error>?
    private var receiver:Task<Void,Never>?
    private var operation:Task<Void,Never>?
    private var generation=UUID()
    private var stoppingOperation:(id:UUID,task:Task<Void,Never>)?
    @Published var archiveURL:URL?
    @Published private var saveError = ""
    @Published private(set) var recoveryError = ""
    var archiveError: String { saveError.isEmpty ? recoveryError : saveError }
    var canRedirectRecovery: Bool {
        !recoveryError.isEmpty && archiveLocationError.isEmpty && !hasMeeting && !busy && !archivePickerOpen
    }
    private var flushMarkdown = false
    @Published private(set) var hasMeeting=false
    let archiveStore: TranscriptStore
    @Published private(set) var archiveDirectory=TranscriptStore.defaultDirectory
    @Published private(set) var archiveLocationError=""
    @Published private(set) var changingArchiveDirectory=false
    private var archiveScopedURL:URL?
    var canChangeArchiveDirectory:Bool{!active && (meeting==nil || meeting?.endedAt != nil)}
    private var meeting:MeetingRecord?
    private var saveTask:Task<Void,Never>?
    private var recovery:Task<Void,Never>?
    private var sleepObserver:NSObjectProtocol?
    private(set) var sentFrames=0
    private(set) var receivedEvents=0
    var resourcesReleased:Bool{capture==nil && client==nil && sender==nil && receiver==nil && microphone==nil && fastSystem == nil && fastMicrophone == nil && micStop == nil}
    let reviewOnly:Bool
    init(reviewOnly: Bool = false, archiveStore: TranscriptStore = TranscriptStore(),
         systemInput: @escaping () -> any MeetingOutputCapture = { SystemAudio() },
         micInput: @escaping () -> any MeetingInputCapture = { MicrophoneAudio() },
         engineFactory: ((AudioOrigin) -> any TranslationEngine)? = nil) {
        self.systemInput = systemInput
        self.micInput = micInput
        self.engineFactory = engineFactory
        self.archiveStore = archiveStore
        self.reviewOnly=reviewOnly
        if reviewOnly { checkedModels = true; return }
        let defaults = UserDefaults.standard
        privacy = defaults.bool(forKey: "meetingPrivacy")
        let choice = defaults.string(forKey: "meetingEngine").flatMap(MeetingEngine.init(rawValue:)) ?? .automatic
        engineChoice = privacy && choice == .cloud ? .automatic : choice
        checkNanoResources()
        mode = engineChoice.resolve(nanoReady: cohereInstalled)
        if #unavailable(macOS 26.4) { checkedModels = true }
        if let data=UserDefaults.standard.data(forKey:"archiveDirectoryBookmark") {
            do {
                var stale=false
                let url=try URL(resolvingBookmarkData:data,options:[.withSecurityScope,.withoutUI],relativeTo:nil,bookmarkDataIsStale:&stale)
                if url.startAccessingSecurityScopedResource(){archiveScopedURL=url}
                archiveDirectory=url
                if stale{savePreference(try url.bookmarkData(options:.withSecurityScope,includingResourceValuesForKeys:nil,relativeTo:nil),forKey:"archiveDirectoryBookmark")}
            }catch{archiveLocationError="存储位置不可用，请在设置 → 会议记录中重新选择文件夹。"}
        }
        if #available(macOS 26.4,*){Task{await refreshLocalModels()}}
        shortcutSubscription = shortcuts.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
        credentialSubscription=access.objectWillChange.sink{[weak self] in self?.objectWillChange.send()}
        if mode == .doubao && !CommandLine.arguments.contains("--ui-review"){Task{await access.load()}}
        if !UserDefaults.standard.bool(forKey:"continuityLayoutV1") {
            fontSize=30;showSource=true;savePreference(true,forKey:"continuityLayoutV1")
            UserDefaults.standard.removeObject(forKey:"captionSize")
        }
        if let id = defaults.string(forKey: "sourceID"), !id.isEmpty, id != "system" {
            let savedName = defaults.string(forKey: "sourceName")
            let legacyName = id == AudioSource.chrome.id ? AudioSource.chrome.name : id
            source = AudioSource(id: id, name: savedName ?? legacyName)
        }
        recovery=Task{[weak self] in
            guard let self else{return}
            if archiveDirectory != TranscriptStore.defaultDirectory {
                do{try await archiveStore.changeDirectory(to:archiveDirectory)}
                catch{archiveLocationError="无法写入记录文件夹，请重新选择位置。"}
            }
            await recoverArchive(legacy: TranscriptStore.defaultDirectory)
        }
        sleepObserver=NSWorkspace.shared.notificationCenter.addObserver(forName:NSWorkspace.willSleepNotification,object:nil,queue:.main){[weak self]_ in Task{@MainActor in
            guard let self, self.phase == .live else { await self?.stop(paused:true); return }
            await self.stop(paused:true)
            if self.phase == .paused { self.pauseNote = "电脑进入睡眠，已自动暂停。" }
        }}
    }
    private func savePreference(_ value:Any?,forKey key:String){
        if !reviewOnly && TestDiagnostics.directory == nil {UserDefaults.standard.set(value,forKey:key)}
    }
    var busy:Bool{phase == .checking || phase == .connecting || phase == .stopping || connectionChecking || changingArchiveDirectory}
    var active:Bool{phase == .live || busy}
    func refreshMicrophoneDevice() {
        if !microphoneReady && !microphoneBusy { microphoneDevice = MicrophoneAudio.deviceName }
    }
    func applyCredentials(remember:Bool)async{
        guard !active else{return}
        let value=access.draft.trimmed
        guard value.isValid else{return}
        connectionChecking=true;connectionResult="正在检查连接…"
        defer{connectionChecking=false}
        access.useForSession(value)
        if remember{await access.persist(value)}
        connectionResult=await testConnection()
    }
    func start(continuing: Bool = false){
        guard !active,!updateInstallationInProgress,!preparingLocalModels else{return}
        guard meeting?.endedAt == nil else{notice="请先重试保存上一次记录";return}
        guard archiveLocationError.isEmpty || offRecord else{notice=archiveLocationError;return}
        guard !privacy || mode.isLocal else { notice = "隐私模式仅允许本机翻译"; return }
        if meeting == nil && engineChoice == .automatic && !reviewOnly {
            checkNanoResources()
            mode = engineChoice.resolve(nanoReady: cohereInstalled)
        }
        guard canStart else{notice="请在设置中连接豆包同传";return}
        if mode.isLocal {
            guard #available(macOS 26.4,*) else{notice="本地模型模式需要 macOS 26.4 或更新版本；可手动切换豆包。";return}
            if mode.isCohere {
                checkNanoResources()
                guard cohereInstalled else { notice = CohereWorker.missing; return }
            }
            if !localModelsReady{notice="请先准备本地英语与中文模型";return}
        }
        previewing=false
        dismissEnded()
        pauseNote = ""
        resumingFromPause = continuing || phase == .paused
        revealOnLive = continuing
        everLive = false
        recoveryBudget = RecoveryBudget()
        if meeting == nil { beginMeeting() }
        let token=UUID();generation=token;notice="";phase = .connecting;level=0;sentFrames=0;receivedEvents=0
        operation=Task{[weak self] in await self?.connect(token)}
    }
    func beginMeeting() {
        guard meeting == nil else { return }
        sampleCovered = false
        keepRecord = !privacy && !setupInProgress
        TestDiagnostics.suspended = !keepRecord
        forgetEnded()
        clock = ListeningClock()
        flushMarkdown = false
        previewGate = PreviewAudioGate()
        echoCanceller = ReferenceEchoCanceller(diagnostics: TestDiagnostics.directory != nil && keepRecord)
        microphoneNotice = ""
        clearTranscript()
        meeting = MeetingRecord(sourceName: source.name + "；麦克风按片段标注")
        meeting?.engine = MeetingRecord.Engine(mode)
        hasMeeting = true
        if !setupInProgress { archiveURL = nil }
    }
    private func clearTranscript() {
        streamClocks = [:]
        captions = CaptionState()
        previewDrafts = []
        localTranslations = [:]
        stabilizer.reset()
        backToLive()
        refreshCaptionWindow()
    }
    private func makeEngine(origin:AudioOrigin)throws->any TranslationEngine {
        if let engineFactory { return engineFactory(origin) }
        if mode == .doubao{return DoubaoEngine()}
        if #available(macOS 26.4,*){return LocalTranslationEngine(origin:origin,mode:mode)}
        throw SayError.message("本地模型模式需要 macOS 26.4 或更新版本；可手动切换豆包。")
    }
    private func connect(_ token:UUID) async {
        let audio=systemInput();capture=audio
        do{
            await recovery?.value
            guard token==generation,!Task.isCancelled else{return}
            guard archiveLocationError.isEmpty || !keepRecord else{throw SayError.message(archiveLocationError)}
            let service=try makeEngine(origin:.system);client=service;captions.beginStream(service.sessionID)
            let preview=await makeFastPreview(sessionID:service.sessionID,origin:.system)
            guard token==generation,!Task.isCancelled else{if #available(macOS 26.4,*),let preview=preview as? FastPreview{await preview.stop()};return}
            fastSystem=preview
            systemSignalObserved=false
            audio.onLevel={[weak self] value in Task{@MainActor in guard let self,self.generation==token else{return};self.level=value;if value>0.001 {self.lastSignal=Date();if !self.systemSignalObserved{self.systemSignalObserved=true}}}}
            TestDiagnostics.record("capture-start",["source":source.id,"credentialMode":credentials.legacy ? "App ID / Token":"API Key","configured":configured])
            let selectedSource=source
            try await audio.start(source:selectedSource)
            TestDiagnostics.record("capture-started")
            guard token==generation,!Task.isCancelled else{audio.stop();return}
            // One stream throughout. A cloud engine never receives audio from before
            // it was ready. On this Mac the last few seconds are kept, so the first
            // words after Start, Continue or a recovery are translated too.
            let relay=AudioRelay(service:service,preroll:mode.isLocal ? 3 : 0)
            let previewGate=self.previewGate
            let echoCanceller=self.echoCanceller
            let reports = AudioMonitor<AudioSendStats> { [weak self] in self?.frameSent($0, token: token) }
            sender=Task.detached{
                defer { reports.finish() }
                for try await frame in audio.frames {
                    try Task.checkCancellation()
                    if let stats=try await relay.forward(frame) {
                        previewGate.observeSystem(frame.data,now:stats.streamStartedUptime+stats.audioEndMS/1000)
                        echoCanceller.observeSystem(frame.data,end:stats.streamStartedUptime+stats.audioEndMS/1000)
                        if #available(macOS 26.4,*),let preview=preview as? FastPreview{preview.feed(frame.data)}
                        reports.publish(stats)
                    }
                }
            }
            TestDiagnostics.record("connection-start")
            try await service.start(credentials)
            TestDiagnostics.record("connection-ready",["session":service.sessionID,"origin":"system","engine":mode.rawValue])
            guard token==generation,!Task.isCancelled else { return }
            await relay.enable()
            guard token==generation,!Task.isCancelled else { return }
            if var interruptions=meeting?.interruptions,let i=interruptions.lastIndex(where:{$0.origin == .system && $0.endedAt==nil}){
                interruptions[i].endedAt=Date();meeting?.interruptions=interruptions
                notice="已恢复翻译；连接中断已标在会议记录中。"
            }
            let shouldShow = !shield && (visible || revealOnLive || (!everLive && meeting?.pauses.isEmpty == true))
            revealOnLive = false
            let firstTime = !everLive
            everLive = true
            resumingFromPause = false
            liveSince = Date()
            phase = .live
            if mode.isCohere { Task { await CohereWorker.shared.keepWarm(false) } }
            monitorInput()
            visible = shouldShow
            onVisibility?(visible)
            if firstTime { onLive?() }
            if microphoneEnabled { beginMicrophone(token) }
            receiver=Task{[weak self] in
                do{for try await update in service.updates{
                    guard let self,self.generation==token else{return}
                    self.consume(update,sessionID:service.sessionID,origin:.system)
                }}catch{await self?.failed(error,token:token)}
            }
            let currentSender=sender
            do{try await currentSender?.value}catch{await failed(error,token:token)}
        }catch{await failed(error,token:token)}
    }
    private func failed(_ error:Error,token:UUID) async {
        guard generation==token,phase != .stopping, stoppingOperation == nil else{return}
        listeningTask?.cancel()
        let fallback = engineChoice == .automatic && mode.isCohere && appleModelsReady &&
            phase == .connecting && meeting?.pauses.isEmpty == true && captions.segments.isEmpty &&
            error is CohereError
        // Permission or resource problems on a first start need the user. Once a
        // meeting is running, restart it instead of ending it.
        let restartable = mode.isLocal ? everLive : SayError.canRetry(error)
        let ran = phase == .live ? liveSince.map { Date().timeIntervalSince($0) } ?? 0 : 0
        let retryAfter = fallback || !restartable ? nil : recoveryBudget.nextDelay(ranFor: ran)
        let resuming = resumingFromPause
        // Own the transition before the first suspension. Stop, Pause and Quit
        // join this task instead of finishing an engine which is being aborted.
        let id = UUID()
        phase = .stopping
        generation = id
        let service = client, preview = fastSystem
        client = nil
        fastSystem = nil
        capture?.stop()
        capture = nil
        sender?.cancel()
        receiver?.cancel()
        sender = nil
        receiver = nil
        let task = Task {
            if #available(macOS 26.4,*), let preview = preview as? FastPreview { await preview.stop() }
            await service?.abort()
            self.previewDrafts.removeAll { $0.audioOrigin == .system }
            self.refreshCaptionWindow()
            self.level = 0
            await self.afterFailure(error, fallback: fallback, retryAfter: retryAfter, resuming: resuming, cleanupToken: id)
        }
        stoppingOperation = (id, task)
        await task.value
        if stoppingOperation?.id == id { stoppingOperation = nil }
    }

    private func afterFailure(_ error: Error, fallback: Bool, retryAfter: TimeInterval?, resuming: Bool, cleanupToken: UUID) async {
        if fallback {
            stoppingOperation = nil
            phase = .connecting
            mode = .local
            meeting?.engine = .local
            notice = "本次会议仅识别英语，中文发言暂时无法显示。"
            let next = UUID()
            generation = next
            operation = Task { [weak self] in await self?.connect(next) }
            return
        }
        var interruptions=meeting?.interruptions ?? []
        // Several attempts can belong to one gap. Keep its original start.
        if !interruptions.contains(where: { $0.origin == .system && $0.endedAt == nil }) {
            interruptions.append(MeetingInterruption(origin:.system,reason:error.localizedDescription));meeting?.interruptions=interruptions
        }
        TestDiagnostics.record("failure",["message":error.localizedDescription,"recoverable":retryAfter != nil])
        if let retryAfter {
            phase = .connecting
            notice="翻译中断，正在自动恢复（第 \(recoveryBudget.attempts) 次）。中断会标在记录中。"
            await saveRecord()
            guard generation == cleanupToken, phase == .connecting else { return }
            let next=UUID();generation=next
            operation=Task{[weak self] in
                do{try await Task.sleep(for:.seconds(retryAfter))}catch{return}
                guard let self,self.generation==next else{return}
                await self.connect(next)
            }
        }else if resuming {
            // The earlier part of this meeting is intact. Let the user try again.
            phase = .stopping
            await stopMicrophone()
            notice = error.localizedDescription
            await saveRecord(paused: true)
            phase = .paused
            onFailure?()
        }else{
            phase = .stopping
            await stopMicrophone()
            notice=error.localizedDescription
            visible = false
            onVisibility?(false)
            await saveRecord(ending:"连接中断")
            phase = .failed
            TestDiagnostics.update(["error":notice]);onFailure?()
        }
    }
    func stop(paused:Bool=false) async {
        // Quit or End during a pending Pause must wait for its server tail and archive.
        if let pending=stoppingOperation {
            await pending.task.value
            if stoppingOperation?.id==pending.id{stoppingOperation=nil}
            if phase == .connecting || phase == .live || (!paused && phase == .paused) { await stop(paused: paused) }
            return
        }
        let id=UUID()
        let task=Task{await self.performStop(paused:paused)}
        stoppingOperation=(id,task)
        await task.value
        if stoppingOperation?.id==id{stoppingOperation=nil}
    }
    private func performStop(paused:Bool) async {
        // A paused meeting often continues soon. Reloading Nano each time would
        // lose the first sentences, so its worker outlives a short pause.
        if mode.isCohere { await CohereWorker.shared.keepWarm(paused) }
        if phase == .paused {
            if !paused {
                pauseNote = ""
                phase = .stopping
                await saveRecord(ending: "已结束")
                phase = .idle
                finishDisplay()
            }
            return
        }
        guard phase == .live || phase == .connecting || phase == .checking else{return}
        listeningTask?.cancel()
        let wasConnecting=phase == .connecting
        let microphoneStop=Task{await self.stopMicrophone()}
        phase = .stopping;operation?.cancel();capture?.stop();capture=nil
        let service = client
        if wasConnecting {
            generation = UUID()
            sender?.cancel()
            await service?.abort()
        } else {
            let timeout = Task { () -> Bool in
                do { try await Task.sleep(for: .seconds(2)) } catch { return false }
                await service?.abort()
                return true
            }
            _ = try? await sender?.value
            timeout.cancel()
            let aborted = await timeout.value
            if let service {
                let ok = aborted ? false : await service.finish()
                if !ok { notice="已停止收听，最后一句可能尚未定稿。" }
            }
        }
        await receiver?.value
        if #available(macOS 26.4,*),let preview=fastSystem as? FastPreview{await preview.stop()};fastSystem=nil
        await microphoneStop.value
        previewDrafts=[]
        refreshCaptionWindow()
        generation=UUID();receiver?.cancel();sender=nil;receiver=nil;client=nil
        if paused && !(wasConnecting && resumingFromPause) {meeting?.pauses.append(Date())}
        resumingFromPause = false
        await saveRecord(ending:paused ? nil:"已结束",paused:paused)
        phase=paused ? .paused:.idle;level=0
        if !paused{finishDisplay()}
    }
    private func frameSent(_ stats:AudioSendStats,token:UUID){
        guard generation==token else{return};sentFrames += 1
        if let id=client?.sessionID{registerClock(stats,sessionID:id)}
        guard TestDiagnostics.directory != nil else { return }
        if sentFrames%125==0{TestDiagnostics.record("preview-gate",["suppressedPackets":previewGate.suppressedPackets,"playbackCorrelation":previewGate.latestCorrelation,"echoReductionDB":echoCanceller.reductionDB,"echoAlignment":echoCanceller.alignment])}
        TestDiagnostics.record("audio-send",["origin":"system","session":client?.sessionID ?? "","queueMS":stats.queueMS,"sendMS":stats.sendMS,"audioEndMS":stats.audioEndMS,"sendUptime":stats.sendUptime])
    }
    private func registerClock(_ stats:AudioSendStats,sessionID:String){
        guard streamClocks[sessionID]==nil else{return}
        let date=Date().addingTimeInterval(stats.streamStartedUptime-ProcessInfo.processInfo.systemUptime)
        streamClocks[sessionID]=date;captions.setStreamClock(sessionID,startedAt:date)
        for index in previewDrafts.indices where previewDrafts[index].sessionID == sessionID {
            previewDrafts[index].audioEpoch = date.timeIntervalSince1970
        }
        refreshCaptionWindow()
        TestDiagnostics.record("stream-clock",["session":sessionID,"epoch":date.timeIntervalSince1970])
    }
    private func weakPlaybackLeak(_ item:CaptionSegment)->Bool {
        guard item.audioOrigin == .microphone,let epoch=item.audioEpoch else{return false}
        let offset=ProcessInfo.processInfo.systemUptime-Date().timeIntervalSince1970
        let start=epoch+Double(item.startMS)/1000+offset
        let end=epoch+Double(max(item.startMS+240,item.endMS))/1000+offset
        return previewGate.isWeakPlaybackLeak(start:start,end:end)
    }
    private func playbackConfidence(_ item:CaptionSegment)->Double {
        guard item.audioOrigin == .microphone,let epoch=item.audioEpoch else{return 0}
        let offset=ProcessInfo.processInfo.systemUptime-Date().timeIntervalSince1970
        return previewGate.playbackConfidence(start:epoch+Double(item.startMS)/1000+offset,end:epoch+Double(item.endMS)/1000+offset)
    }
    func setMicrophone(_ enabled:Bool){
        guard !microphoneBusy else{return}
        microphoneEnabled=enabled;microphoneNotice=""
        if phase == .live {
            if enabled{beginMicrophone(generation)}else{Task{await self.stopMicrophone()}}
        }
    }
    private func beginMicrophone(_ token:UUID){
        guard generation == token, microphone == nil, micStop == nil else { return }
        let micToken=UUID();microphoneGeneration=micToken
        let echoCanceller=self.echoCanceller
        let service:any TranslationEngine
        do{service=try makeEngine(origin:.microphone)}catch{microphoneNotice=error.localizedDescription;return}
        let route=MicrophoneRoute(service:service, audio:micInput(), processAudio:{echoCanceller.process($0)})
        microphone=route;microphoneBusy=true;microphoneProcessingMode=nil
        route.nearSpeechGate.setEnabled(microphoneNearField)
        route.nearSpeechGate.setThresholdDB(microphoneThresholdDB)
        microphoneRMSDB = -120;microphonePassing=false
        route.onGate={[weak self] observation in
            guard let self,self.microphoneGeneration==micToken else{return}
            self.meter.update(rmsDB: observation.rmsDB, passing: observation.isPassing)
            TestDiagnostics.update(["microphoneRMSDB":observation.rmsDB,"microphoneThresholdDB":observation.thresholdDB,"microphonePassing":observation.isPassing])
        }
        captions.beginStream(route.service.sessionID,origin:.microphone)
        route.audio.onDiagnostics={values in Task{@MainActor in TestDiagnostics.record("microphone-format",values)}}
        route.audio.onProcessingMode={[weak self] mode in Task{@MainActor in
            guard let self,self.microphoneGeneration==micToken else{return}
            guard self.microphoneProcessingMode != mode else{return}
            self.microphoneProcessingMode=mode
            TestDiagnostics.record("microphone-processing",["mode":mode,"voiceIsolation":mode==2,"automaticGain":false])
            TestDiagnostics.update(["microphoneMode":mode,"voiceIsolation":mode==2])
        }}
        route.audio.onDevice={[weak self] name in Task{@MainActor in
            guard let self,self.microphoneGeneration==micToken else{return};self.microphoneDevice=name
            TestDiagnostics.record("microphone-device",["name":name])
        }}
        route.audio.onLevel={[weak self] value in Task{@MainActor in if self?.microphoneGeneration==micToken{self?.microphoneLevel=value}}}
        route.onReady={[weak self] in guard let self,self.microphoneGeneration==micToken else{return};self.microphoneBusy=false;self.microphoneReady=true}
        let microphoneSession=route.service.sessionID
        route.onSent = { [weak self] stats in
            guard let self, self.microphoneGeneration == micToken else { return }
            self.registerClock(stats, sessionID: microphoneSession)
        }
        route.onUpdate={[weak self] update in
            guard let self,self.microphoneGeneration==micToken else{return}
            self.consume(update,sessionID:microphoneSession,origin:.microphone)
        }
        route.onFailure={[weak self] message in
            guard let self,self.microphoneGeneration==micToken else{return}
            var gaps=self.meeting?.interruptions ?? []
            gaps.append(MeetingInterruption(origin:.microphone,reason:message));self.meeting?.interruptions=gaps;self.scheduleSave()
            self.microphoneNotice = message
            self.microphoneReady = false
            self.microphoneBusy = true
            if self.micStop == nil {
                Task { [weak self] in
                    guard let self, self.microphoneGeneration == micToken else { return }
                    await self.stopMicrophone()
                    if self.generation != token, self.phase == .live, self.microphoneEnabled {
                        self.beginMicrophone(self.generation)
                    }
                }
            }
            TestDiagnostics.record("microphone-failure",["message":message])
        }
        Task{
            let preview=await makeFastPreview(sessionID:microphoneSession,origin:.microphone)
            guard microphoneGeneration==micToken, micStop == nil else{if #available(macOS 26.4,*),let preview=preview as? FastPreview{await preview.stop()};return}
            fastMicrophone=preview
            let gate=self.previewGate
            route.onAudio={data,stats in
                let filtered=gate.microphonePreview(data,now:stats.streamStartedUptime+stats.audioEndMS/1000)
                if #available(macOS 26.4,*),let preview=preview as? FastPreview{preview.feed(filtered)}
            }
            route.start(credentials)
        }
    }
    private func stopMicrophone() async {
        if let micStop { await micStop.value; return }
        microphoneBusy = true
        let task = Task { await self.releaseMicrophone() }
        micStop = task
        await task.value
    }
    private func releaseMicrophone() async {
        await microphone?.stop()
        if #available(macOS 26.4,*), let preview = fastMicrophone as? FastPreview { await preview.stop() }
        fastMicrophone = nil
        microphoneRMSDB = -120
        microphonePassing = false
        microphoneProcessingMode = nil
        micStop = nil
        previewDrafts.removeAll{$0.audioOrigin == .microphone}
        refreshCaptionWindow()
        microphoneGeneration=UUID();microphone=nil;microphoneReady=false;microphoneLevel=0;microphoneBusy=false
    }
    func consume(_ update:TranslationUpdate,sessionID:String,origin:AudioOrigin){
        receivedEvents += 1
        switch update {
        case .withdrawDraft(let id):
            guard captions.withdrawDraft(id, sessionID: sessionID) else { return }
            localTranslations[id] = nil
            historyTask?.cancel()
            reviewing?.removeAll { $0.id == id }
            if reviewing?.isEmpty == true { backToLive() }
            refreshCaptionWindow()
            flushMarkdown = true
            scheduleSave()
            return
        case .cloud(let event):
            TestDiagnostics.record("event",["origin":origin.rawValue,"session":sessionID,"type":event.type,"text":event.text,"status":event.status,"message":event.message,"startMS":event.start,"endMS":event.end,"receivedUptime":event.receivedAt,"displayLagMS":(ProcessInfo.processInfo.systemUptime-event.receivedAt)*1000])
            if origin == .system,event.type==250{level=0}
            guard (650...655).contains(event.type) else { return }
            captions.apply(event,streamID:sessionID)
        case .local(var item):
            item.audioEpoch=streamClocks[sessionID]?.timeIntervalSince1970 ?? item.audioEpoch
            if origin == .system && item.translation.isEmpty { measureDelay(item) }
            item.weakPlaybackLeak=weakPlaybackLeak(item);item.playbackConfidence=playbackConfidence(item)
            captions.upsertLocal(item)
            if !item.translation.isEmpty,localTranslations[item.id]?.translationFinal != true || item.translationFinal {
                localTranslations[item.id]=item
                let visibleIDs=Set(captions.recentSegments(limit:64).map(\.id))
                localTranslations=localTranslations.filter{visibleIDs.contains($0.key)}
            }
            TestDiagnostics.record("caption-update",["id":item.id.uuidString,"session":sessionID,"origin":origin.rawValue,"startMS":item.startMS,"endMS":item.endMS,"source":item.source,"text":item.translation,"sourceFinal":item.sourceFinal,"translationFinal":item.translationFinal,"uptime":ProcessInfo.processInfo.systemUptime])
        }
        if origin == .system {
            lastSpeech = Date()
            switch update {
            case .local(let item) where item.hasReadableTranslation: lastTranslation = Date()
            case .cloud(let event) where event.type >= 653 && !event.text.isEmpty: lastTranslation = Date()
            default: break
            }
        }
        if origin == .microphone {
            lastMicSpeech = Date()
            captions.classifyMicrophone(sessionID,using:weakPlaybackLeak)
            captions.measurePlayback(sessionID,using:playbackConfidence)
        }
        refreshCaptionWindow();tracePresentation();scheduleSave()
    }
    /// Nano reports the end of the audio it has just decoded, so its lag can be
    /// measured. Apple may finalize a range long after the last word.
    private func measureDelay(_ item: CaptionSegment) {
        guard mode.isCohere, phase == .live, let epoch = item.audioEpoch else { return }
        let delay = Date().timeIntervalSince1970 - epoch - Double(item.endMS) / 1000
        let value = delay >= 2.5 ? Int(delay.rounded()) : 0
        if value != captionDelay { captionDelay = value }
    }
    private func tracePresentation(){
        guard TestDiagnostics.directory != nil else{return}
        let visible=Array(captionWindow.history.suffix(24)) + [captionWindow.current].compactMap { $0 }
        let mic=visible.filter{$0.audioOrigin == .microphone}.map{["source":$0.source,"preview":$0.provisional == true,"confidence":$0.playbackConfidence ?? 0] as [String:Any]}
        let current = captionWindow.current
        TestDiagnostics.record("presentation",["micCandidates":mic,"count":visible.count,
            "currentOrigin":current?.audioOrigin.rawValue ?? "none","currentID":current?.id.uuidString ?? "",
            "currentHasTranslation":current?.hasReadableTranslation ?? false])
    }
    private func makeFastPreview(sessionID:String,origin:AudioOrigin) async -> AnyObject? {
        guard mode == .doubao,!CommandLine.arguments.contains("--no-cloud-preview") else{return nil}
        if #available(macOS 26.4,*){
            if !appleModelsReady{appleModelsReady=await FastPreview.available()}
            guard appleModelsReady else{return nil}
            let preview=FastPreview(sessionID:sessionID,origin:origin)
            preview.onCaption={[weak self] item in
                guard let self else{return}
                var value=item
                value.audioEpoch=self.streamClocks[sessionID]?.timeIntervalSince1970
                value.weakPlaybackLeak=self.weakPlaybackLeak(value)
                value.playbackConfidence=self.playbackConfidence(value)
                if let i=self.previewDrafts.firstIndex(where:{$0.id==item.id}){
                    value.id=self.previewDrafts[i].id;value.receivedAt=self.previewDrafts[i].receivedAt;self.previewDrafts[i]=value
                }else{self.previewDrafts.append(value)}
                self.previewDrafts=CaptionPresentation.latestDrafts(self.previewDrafts)
                self.refreshCaptionWindow()
                self.tracePresentation()
                if self.displayCurrent?.id==value.id {
                    TestDiagnostics.record("preview-display",["session":sessionID,"origin":origin.rawValue,"startMS":value.startMS,"endMS":value.endMS,"source":value.source,"text":value.translation,"uptime":ProcessInfo.processInfo.systemUptime])
                }
            }
            preview.onFailure={[weak self] message in self?.localModelNotice=message;TestDiagnostics.record("local-failure",["message":message,"origin":origin.rawValue])}
            do{try await preview.start();return preview}catch{localModelNotice="本机预览暂不可用；豆包翻译继续。";await preview.stop()}
        }
        return nil
    }
    func injectTransientFailureForTest() async {
        guard TestDiagnostics.directory != nil,CommandLine.arguments.contains("--recovery-test"),phase == .live else{return}
        TestDiagnostics.record("injected-transient-failure")
        await failed(SayError.service(55000001,"diagnostic recovery probe"),token:generation)
    }
    func retrySave() async {
        if let meeting { await saveRecord(ending: meeting.endedAt != nil ? "已结束" : nil, paused: phase == .paused); return }
        await recoverArchive()
    }
    func restoreInSelectedFolder(_ folder: URL) async {
        guard canRedirectRecovery, folder == archiveDirectory else { return }
        changingArchiveDirectory = true
        defer { changingArchiveDirectory = false }
        await recoverArchive(useCurrentDirectory: true)
    }
    private func recoverArchive(legacy: URL? = nil, useCurrentDirectory: Bool = false) async {
        do {
            try await archiveStore.recoverInterrupted(legacyDirectory: legacy, useCurrentDirectory: useCurrentDirectory)
            recoveryError = ""
        } catch {
            recoveryError = "恢复记录失败，原始文字仍在本机保留。" + error.localizedDescription
        }
    }
    private func scheduleSave(){
        guard keepRecord,saveTask==nil,meeting != nil else{return}
        saveTask=Task{[weak self] in
            do{try await Task.sleep(for:.seconds(1))}catch{return}
            guard let self else{return};self.saveTask=nil
            await self.saveRecord(autosaving: true)
        }
    }
    private func saveRecord(ending:String?=nil,paused:Bool=false,autosaving:Bool=false) async {
        saveTask?.cancel();saveTask=nil
        guard var record=meeting else{return}
        if !keepRecord {
            if ending != nil {
                sampleCovered = setupInProgress && SampleCoverage.isComplete(captions.segments)
                meeting = nil
                hasMeeting = false
                clearTranscript()
                TestDiagnostics.suspended = false
            }
            return
        }
        record.revision += 1
        record.segments=captions.segments
        record.status=ending ?? (paused ? "已暂停":"进行中")
        if ending != nil { record.endedAt = record.endedAt ?? Date() }
        meeting = record
        let mayDeferExport = autosaving && !flushMarkdown && saveError.isEmpty
        flushMarkdown = false
        await recovery?.value
        do{
            let written = try await archiveStore.save(record, autosaving: mayDeferExport)
            guard meeting?.id == record.id, meeting?.revision == record.revision else { return }
            if let url = written { archiveURL = url }
            if ending != nil {
                meeting = nil
                hasMeeting = false
                lastEnded = record.hasText ? record : nil
            }
            saveError=""
            if record.hasText {
                TestDiagnostics.archive(record)
                TestDiagnostics.update(["archivePath":archiveURL?.path ?? "","archiveSegments":record.segments.count,"archiveStatus":record.status])
            }
        }catch{
            // Keep the complete in-memory record so a subsequent End/Quit can retry.
            guard meeting?.id == record.id, meeting?.revision == record.revision else { return }
            saveError="文字尚未保存："+error.localizedDescription
        }
    }
    func finishForQuit() async -> Bool {await stop();if meeting != nil{await saveRecord(ending:"退出 App")};return meeting==nil}
    func openArchiveFolder(){
        do{
            if archiveDirectory == TranscriptStore.defaultDirectory{try FileManager.default.createDirectory(at:archiveDirectory,withIntermediateDirectories:true)}
            guard FileManager.default.fileExists(atPath:archiveDirectory.path) else{throw CocoaError(.fileNoSuchFile)}
            if !NSWorkspace.shared.open(archiveDirectory){throw CocoaError(.fileReadUnknown)}
        }catch{archiveLocationError="文件夹不可用，请在设置 → 会议记录中重新选择。";notice=archiveLocationError}
    }
    func setArchiveDirectory(_ url:URL) async {
        guard canChangeArchiveDirectory else{return}
        changingArchiveDirectory=true
        forgetEnded()
        defer{changingArchiveDirectory=false}
        await recovery?.value
        let scoped=url.startAccessingSecurityScopedResource()
        do {
            let bookmark:Data?=url == TranscriptStore.defaultDirectory ? nil:try url.bookmarkData(options:.withSecurityScope,includingResourceValuesForKeys:nil,relativeTo:nil)
            if url == TranscriptStore.defaultDirectory{try FileManager.default.createDirectory(at:url,withIntermediateDirectories:true)}
            try await archiveStore.changeDirectory(to:url)
            archiveScopedURL?.stopAccessingSecurityScopedResource()
            archiveScopedURL=scoped ? url:nil
            archiveDirectory=url;archiveLocationError="";notice=""
            savePreference(bookmark,forKey:"archiveDirectoryBookmark")
            // A failed ended record may be retried into a newly selected folder.
            if meeting?.endedAt != nil{await retrySave()}
        }catch{
            if scoped{url.stopAccessingSecurityScopedResource()}
            archiveLocationError="无法使用所选文件夹："+error.localizedDescription
        }
    }
    func revealLatestArchive(){if let archiveURL{NSWorkspace.shared.activateFileViewerSelecting([archiveURL])}}
    func resetCaption(){guard canPresent else{return};visible=true;onResetCaption?()}
    func openSettings(section:SettingsSection = .appearance){settingsSection=section;showingSettings=true;onSettings?()}
    func previewCaption(){guard !shield,!hasMeeting else{return};dismissEnded();previewing=true;visible=true;onVisibility?(true);onPreview?()}
    func toggleCaption() {
        guard canPresent else { return }
        if justEnded { dismissEnded(); return }
        visible.toggle()
        onVisibility?(visible)
        if !visible && previewing { previewing = false }
    }
    func toggleLock(){locked.toggle();onLock?(locked)}
    func testAudio(duration:TimeInterval=6) async -> String {
        guard !active && !hasMeeting else { return "请先结束当前会话" }
        let token=UUID(); generation=token; phase = .checking; level=0;audioProbe=nil;systemSignalObserved=false
        let audio=systemInput();capture=audio
        audio.onLevel={[weak self] value in Task{@MainActor in if let self,self.generation==token{self.level=value;if value>0.001 {self.lastSignal=Date();if !self.systemSignalObserved{self.systemSignalObserved=true}}}}}
        var bytes=0;var peak:Float=0
        do{
            let selectedSource=source
            try await Task.detached { try await audio.start(source:selectedSource) }.value
            guard token==generation else{audio.stop();return "检测已结束"}
            let deadline=Task{try? await Task.sleep(for:.seconds(duration));audio.stop()}
            defer{deadline.cancel()}
            for try await frame in audio.frames{
                bytes+=frame.data.count
                frame.data.withUnsafeBytes{raw in
                    for i in stride(from:0,to:raw.count-1,by:2){
                        let sample=Int16(bitPattern:UInt16(raw[i]) | UInt16(raw[i+1])<<8)
                        peak=max(peak,abs(Float(sample)/32768))
                    }
                }
            }
            audio.stop();guard generation==token else{return "检测已结束"};capture=nil;phase = .idle;level=0
            let probe=AudioProbeResult(bytes:bytes,peak:peak);audioProbe=probe
            let result=probe.message
            if CommandLine.arguments.contains("--audio-check") {
                let report:[String:Any]=["bytes":bytes,"peak":peak,"seconds":Double(bytes)/32000,"result":result]
                if let data=try? JSONSerialization.data(withJSONObject:report,options:.prettyPrinted){try? data.write(to:URL(fileURLWithPath:NSTemporaryDirectory()).appendingPathComponent("saylori-audio-check.json"))}
            }
            return result
        }catch{audio.stop();guard generation==token else{return "检测已结束"};capture=nil;phase = .failed;notice=error.localizedDescription;return error.localizedDescription}
    }
    func testConnection() async ->String {
        let service=ASTClient()
        do{try await service.connect(credentials);_ = await service.finish();return "连接成功，可以开始翻译"}
        catch{return error.localizedDescription}
    }
}
