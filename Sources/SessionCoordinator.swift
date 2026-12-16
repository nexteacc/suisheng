import Foundation
import Combine
import AppKit
import Carbon
import CoreGraphics

/// 应用实时状态
enum SuiShengState: Equatable {
    case standby                    // 待命：已在随声输入法中，一直在听
    case writing                    // 书写中：正在往输入框写字
    case paused                     // 已暂停：手动暂停，已关麦
    case inactiveInputSource        // 未切到随声输入法：已自动关麦（橙灯灭）
    case sleeping                   // 锁屏/休眠/屏保：已自动关麦
    case missingCredentials         // 豆包 API Key 未配置
    case missingMicPermission       // 麦克风未授权
    case error(String)              // 识别或连接异常

    var statusText: String {
        switch self {
        case .standby: return "待命中"
        case .writing: return "正在书写"
        case .paused: return "已暂停"
        case .inactiveInputSource: return "未切到随声"
        case .sleeping: return "已休眠"
        case .missingCredentials: return "未填写 API Key"
        case .missingMicPermission: return "需要麦克风权限"
        case .error(let msg): return "异常：\(msg)"
        }
    }
}

/// 核心调度器：把 麦克风 + VAD + 自动切换输入法 + 豆包流式识别 + 手动优先 串成一个闭环
final class SessionCoordinator: ObservableObject {
    static let shared = SessionCoordinator()

    @Published private(set) var state: SuiShengState = .standby
    @Published private(set) var isPaused: Bool = false
    @Published private(set) var noCursorFlashCount: Int = 0

    private let config = AppConfig.shared
    private let mic = MicCapture()
    private let vad = VoiceActivityDetector()
    private let doubao = DoubaoClient()
    private let inputSource = InputSourceManager.shared

    private enum WriteEngine {
        case imk
        case directUnicode
    }

    private weak var activeController: SuiShengInputController?
    private var activeControllerBundleID: String = ""
    private var deactivateDebounceTimer: DispatchWorkItem?
    private var sessionHasWrittenText = false
    private let audioLock = NSLock()
    private var isStreamingAudio = false
    private var sessionActive = false
    private var isFinishingSession = false
    private var waitingForActivation = false
    private var isSystemSleeping = false
    private var isInternalRebinding = false
    private var currentWriteEngine: WriteEngine = .imk
    private var hasPromptedMissingAX = false
    private var lastNoControllerLogTime: Date = .distantPast
    private var lastRebindAttemptTime: Date = .distantPast
    private var activationTimer: DispatchWorkItem?
    private var idleTimer: DispatchWorkItem?
    private var finishFallbackTimer: DispatchWorkItem?
    private var inputSourceDebounceTimer: DispatchWorkItem?
    private var globalKeyMonitor: Any?
    private var audioSendBuffer = Data()
    private var streamedAudioBytes: Int = 0
    private var cancellables = Set<AnyCancellable>()
    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []

    // 单句延迟埋点（仅记录毫秒数，绝不记录语音文本）
    private var perfSpeechStart: Date?
    private var perfWsConnectedAt: Date?
    private var perfWsConnectMs: Int = 0
    private var perfPrewarmHit = false
    private var perfFirstCharLogged = false
    private var perfAppBundleID: String = "unknown"

    /// 开口前 600ms 用 60ms 小包（1920B）急送首字，之后无缝切回 200ms 标准包（6400B）兼顾精度与稳定
    private let fastStartChunkBytes = 1920
    private let fastStartThresholdBytes = 19200
    private let steadyChunkBytes = 6400

    private init() {
        bindCallbacks()
        observeConfig()
    }

    func start() {
        config.ensureEnvFileExists()
        HotKeyManager.shared.onTogglePause = { [weak self] in
            self?.handleToggleHotKey()
        }
        HotKeyManager.shared.registerDefaultHotKey()
        observeSystemAndInputSource()
        installGlobalKeyMonitor()

        AppLog.shared.info("Core", "start v0.3.12 micAuth=\(MicCapture.authorizationStatus().rawValue) imeEnabled=\(inputSource.isSuiShengEnabled()) imeSelected=\(inputSource.isSuiShengSelected()) axGranted=\(AutoFocusManager.shared.isAccessibilityGranted()) hasKey=\(config.hasCredentials)")
        refreshListeningState()
        prewarmIfReady(reason: "launch")
    }

    func stop() {
        if let monitor = globalKeyMonitor {
            NSEvent.removeMonitor(monitor)
            globalKeyMonitor = nil
        }
        removeSystemObservers()
        endVoiceSession(refreshAfter: false)
        doubao.shutdown()
        mic.stop(resetGraph: true)
        HotKeyManager.shared.unregister()
    }

    /// 全局快捷键响应：
    /// - 若当前不在「随声」输入法（如在拼音/英文里），一键切回「随声」并立刻开麦+预热
    /// - 若已在「随声」中，则在「暂停关麦 / 恢复开麦」之间切换
    func handleToggleHotKey() {
        if !inputSource.isSuiShengSelected() {
            AppLog.shared.info("Core", "hotkey pressed while inactive -> switching to SuiSheng & opening mic")
            activateSuiShengInputSource()
            return
        }
        togglePause()
    }

    func togglePause() {
        isPaused.toggle()
        if isPaused {
            doubao.cancelPrewarm()
            endVoiceSession(refreshAfter: false)
            mic.stop(resetGraph: false)
            updateState(.paused)
        } else {
            refreshListeningState()
            // 按快捷键恢复开麦瞬间与 CoreAudio 并行热备下一条 WebSocket，避免首句冷握手
            prewarmIfReady(reason: "resumeHotKey")
        }
    }

    /// 菜单栏或快捷键一键切到随声输入法并开始聆听
    func activateSuiShengInputSource() {
        isPaused = false
        _ = inputSource.switchToSuiSheng()
        prewarmIfReady(reason: "hotkeyActivate", ignoreSelectedCheck: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            self.refreshListeningState()
        }
    }

    func selectMicrophone(uid: String) {
        config.selectedMicrophoneUID = uid
        if !isPaused && !isSystemSleeping && inputSource.isSuiShengSelected() {
            mic.ensureRunning(preferredDeviceUID: uid, forceRestart: true)
        }
    }

    func refreshListeningState() {
        if isSystemSleeping {
            doubao.cancelPrewarm()
            endVoiceSession(refreshAfter: false)
            mic.stop(resetGraph: true)
            updateState(.sleeping)
            return
        }

        guard !isPaused else {
            mic.stop()
            updateState(.paused)
            return
        }

        guard MicCapture.authorizationStatus() == .authorized else {
            mic.stop()
            updateState(.missingMicPermission)
            return
        }

        // 核心规则：只有在「随声输入法」被选中时才开麦；切到任何其他输入法立即关麦（橙灯熄灭）
        guard inputSource.isSuiShengSelected() else {
            doubao.cancelPrewarm()
            endVoiceSession(refreshAfter: false)
            mic.stop()
            updateState(.inactiveInputSource)
            return
        }

        guard config.hasCredentials else {
            mic.stop()
            updateState(.missingCredentials)
            return
        }

        // 由音频串行队列幂等保证开麦，彻底消除 stop/start 异步交错竞态
        mic.ensureRunning(preferredDeviceUID: config.selectedMicrophoneUID)

        if !sessionActive {
            updateState(.standby)
        }
    }

    // MARK: - 系统休眠/锁屏/屏保 & 输入法切换监听

    private func observeSystemAndInputSource() {
        removeSystemObservers()
        let dnc = DistributedNotificationCenter.default()
        let ws = NSWorkspace.shared.notificationCenter

        // 1. 系统输入法切换（切走即关麦，切回即开麦）
        let tisNote = Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String)
        distributedObservers.append(
            dnc.addObserver(forName: tisNote, object: nil, queue: .main) { [weak self] _ in
                self?.handleInputSourceChanged()
            }
        )

        // 2. 锁屏 / 解锁 & 屏保启动 / 结束
        for lockName in ["com.apple.screenIsLocked", "com.apple.screensaver.didstart"] {
            distributedObservers.append(
                dnc.addObserver(forName: Notification.Name(lockName), object: nil, queue: .main) { [weak self] _ in
                    self?.handleSystemSleep()
                }
            )
        }
        for unlockName in ["com.apple.screenIsUnlocked", "com.apple.screensaver.didstop"] {
            distributedObservers.append(
                dnc.addObserver(forName: Notification.Name(unlockName), object: nil, queue: .main) { [weak self] _ in
                    self?.handleSystemWake()
                }
            )
        }

        // 3. 系统睡眠 / 息屏 / 唤醒
        for sleepNote in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            workspaceObservers.append(
                ws.addObserver(forName: sleepNote, object: nil, queue: .main) { [weak self] _ in
                    self?.handleSystemSleep()
                }
            )
        }
        for wakeNote in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            workspaceObservers.append(
                ws.addObserver(forName: wakeNote, object: nil, queue: .main) { [weak self] _ in
                    self?.handleSystemWake()
                }
            )
        }
    }

    private func removeSystemObservers() {
        let dnc = DistributedNotificationCenter.default()
        for obs in distributedObservers { dnc.removeObserver(obs) }
        distributedObservers.removeAll()

        let ws = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers { ws.removeObserver(obs) }
        workspaceObservers.removeAll()
    }

    private func handleInputSourceChanged() {
        // 内部 30ms 重绑期间忽略输入法切换通知，保持麦克风不断开
        if isInternalRebinding { return }

        // 延迟 80ms 防抖后再读取 TISCopyCurrentKeyboardInputSource()，
        // 避免系统通知瞬间的旧缓存值以及 50ms 内连发 4 条通知导致的麦克风开关错乱
        inputSourceDebounceTimer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isInternalRebinding else { return }
            if self.inputSource.isSuiShengSelected() {
                AppLog.shared.info("Core", "input source settled -> SuiSheng (mic ON)")
                self.vad.reset()
                self.refreshListeningState()
                self.prewarmIfReady(reason: "inputSource")
            } else {
                let currentID = self.inputSource.currentInputSourceID() ?? "unknown"
                AppLog.shared.info("Core", "input source settled -> \(currentID) (mic OFF)")
                self.inputSource.rememberCurrentIfNotSuiSheng()
                self.doubao.cancelPrewarm()
                self.endVoiceSession(refreshAfter: false)
                self.mic.stop()
                if !self.isPaused && !self.isSystemSleeping {
                    self.updateState(.inactiveInputSource)
                }
            }
        }
        inputSourceDebounceTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
    }

    private func handleSystemSleep() {
        isSystemSleeping = true
        doubao.cancelPrewarm()
        endVoiceSession(refreshAfter: false)
        mic.stop(resetGraph: true)
        updateState(.sleeping)
    }

    private func handleSystemWake() {
        isSystemSleeping = false
        // 唤醒后稍微延迟 0.3s 等音频硬件就绪再恢复
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.refreshListeningState()
            self?.prewarmIfReady(reason: "wake")
        }
    }

    // MARK: - 来自 InputController 的回调

    /// 在 DirectTextWriter 模式下监听用户真实按键（合成按键已通过 tag 100% 排除，不记录按键内容）
    private func installGlobalKeyMonitor() {
        if let monitor = globalKeyMonitor {
            NSEvent.removeMonitor(monitor)
        }
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.sessionActive, self.currentWriteEngine == .directUnicode else { return }
            if event.cgEvent?.getIntegerValueField(.eventSourceUserData) == DirectTextWriter.syntheticEventTag {
                return
            }
            let keyCode = event.keyCode
            if keyCode == 36 || keyCode == 76 {
                DirectTextWriter.shared.commitInPlaceOnUserKey()
                self.userPressedReturn()
                return
            }
            let nonTyping: Set<UInt16> = [48, 51, 53, 115, 116, 117, 119, 121, 123, 124, 125, 126]
            if nonTyping.contains(keyCode) {
                DirectTextWriter.shared.commitInPlaceOnUserKey()
                self.userEditedText()
                return
            }
            let mods = event.modifierFlags.intersection([.command, .control, .option])
            if mods.isEmpty, let chars = event.charactersIgnoringModifiers, !chars.isEmpty,
               chars.unicodeScalars.contains(where: { $0.value >= 0x20 && $0.value != 0x7F }) {
                DirectTextWriter.shared.commitInPlaceOnUserKey()
                self.userStartedManualTyping()
            }
        }
    }

    func controllerDidActivate(_ controller: SuiShengInputController) {
        let handle = {
            let newBundle = controller.currentBundleID()
            AppLog.shared.info("IMK", "controllerDidActivate bundle=\(newBundle) waiting=\(self.waitingForActivation)")
            let hadPendingDeactivate = (self.deactivateDebounceTimer != nil)
            self.deactivateDebounceTimer?.cancel()
            self.deactivateDebounceTimer = nil

            let previous = self.activeController
            let previousBundle = self.activeControllerBundleID
            self.activeController = controller
            self.activeControllerBundleID = newBundle

            // 跨窗口切换时（不同应用）立刻干净切断旧窗口识别流；
            // 同应用（如 Codex/Electron）5~80ms 假失焦抖动且尚未落字时保留当前连接不重连
            if previous != nil && previous !== controller && (self.sessionActive || self.isFinishingSession) {
                if previousBundle != newBundle || self.sessionHasWrittenText {
                    self.abortVoiceSessionImmediately(reason: "switchWindow")
                } else if hadPendingDeactivate {
                    AppLog.shared.info("Session", "ignored same-app IMK flicker in \(newBundle), kept live stream")
                }
            } else if hadPendingDeactivate && (self.sessionActive || self.isFinishingSession) && previousBundle == newBundle && !self.sessionHasWrittenText {
                AppLog.shared.info("Session", "ignored same-app IMK flicker in \(newBundle), kept live stream")
            }

            if self.waitingForActivation {
                self.waitingForActivation = false
                self.activationTimer?.cancel()
                self.activationTimer = nil
                self.beginDoubaoStream(engine: .imk)
            } else if !self.sessionActive {
                self.prewarmIfReady(reason: "windowActivate")
            }
        }
        if Thread.isMainThread { handle() } else { DispatchQueue.main.async { handle() } }
    }

    func controllerDidDeactivate(_ controller: SuiShengInputController) {
        let handle = {
            AppLog.shared.info("IMK", "controllerDidDeactivate sessionActive=\(self.sessionActive)")
            guard self.activeController === controller else { return }

            // 若当前正在建连且尚未落字，给 80ms 防抖避免 Codex/Electron 5~10ms 假失焦把连接掐断
            if (self.sessionActive || self.isFinishingSession || self.waitingForActivation) && !self.sessionHasWrittenText {
                self.deactivateDebounceTimer?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.activeController === controller else { return }
                    self.deactivateDebounceTimer = nil
                    self.activeController = nil
                    self.abortVoiceSessionImmediately(reason: "deactivate")
                }
                self.deactivateDebounceTimer = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
                return
            }

            self.activeController = nil
            if self.sessionActive || self.isFinishingSession || self.waitingForActivation {
                self.abortVoiceSessionImmediately(reason: "deactivate")
            }
        }
        if Thread.isMainThread { handle() } else { DispatchQueue.main.async { handle() } }
    }

    func userPressedReturn() {
        // 回车已把当前句定稿并发送：立即断开当前识别流并清空预录缓冲，
        // 避免豆包二遍定稿延迟 0.4s 到达把刚发出去的句子又重复写一遍；
        // 同时顺手热备下一条连接，保持在随声输入法与待命状态，用户可立刻继续说下一句。
        abortVoiceSessionImmediately(reason: "return")
        prewarmIfReady(reason: "afterReturn")
    }

    func userEditedText() {
        // 退格/删除/方向键等编辑操作：中断当前流防回写冲突，顺手预热下一条连接，不切走输入法
        abortVoiceSessionImmediately(reason: "editKey")
        prewarmIfReady(reason: "afterEdit")
    }

    func userCanceledUtterance() {
        // ESC 取消当前未定稿句：立即断开识别流，不切走输入法
        abortVoiceSessionImmediately(reason: "escape")
    }

    func userStartedManualTyping() {
        // 手动打字（空格/字母/数字/标点）：仅中断当前语音流防文字穿插，顺手预热下一条连接，
        // 绝不自动切走「随声」输入法，避免输入法乱跳。
        abortVoiceSessionImmediately(reason: "manualTyping")
        prewarmIfReady(reason: "afterTyping")
    }

    // MARK: - 内部绑定

    private func observeConfig() {
        config.$vadSensitivity
            .sink { [weak self] val in self?.vad.sensitivity = val }
            .store(in: &cancellables)

        config.$apiKey
            .debounce(for: .milliseconds(200), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshListeningState() }
            .store(in: &cancellables)
    }

    private func bindCallbacks() {
        mic.onPCMFrame = { [weak self] frame in
            self?.handleAudioFrame(frame)
        }
        mic.onError = { [weak self] msg in
            DispatchQueue.main.async {
                self?.updateState(.error(msg))
            }
        }

        doubao.onConnected = { [weak self] prewarmHit, connectMs in
            DispatchQueue.main.async {
                guard let self, self.sessionActive else { return }
                self.perfPrewarmHit = prewarmHit
                self.perfWsConnectMs = connectMs
                self.perfWsConnectedAt = Date()
            }
        }

        doubao.onPrewarmExpired = { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                guard let self else { return }
                // 仅在用户 45 秒内有键鼠活动时自动续期 1 条空闲热备，闲置不浪费连接
                guard self.isUserActiveWithin(seconds: 45.0) else { return }
                self.prewarmIfReady(reason: "refreshActive")
            }
        }

        doubao.onTranscriptUpdate = { [weak self] newlyDefinite, partial in
            DispatchQueue.main.async {
                guard let self, (self.sessionActive || self.isFinishingSession) else { return }
                if !newlyDefinite.isEmpty || !partial.isEmpty {
                    self.sessionHasWrittenText = true
                }
                if !self.perfFirstCharLogged && (!newlyDefinite.isEmpty || !partial.isEmpty) {
                    self.perfFirstCharLogged = true
                    let now = Date()
                    let totalMs = self.perfSpeechStart.map { Int(now.timeIntervalSince($0) * 1000) } ?? 0
                    let serverMs = self.perfWsConnectedAt.map { Int(now.timeIntervalSince($0) * 1000) } ?? 0
                    let eng = self.currentWriteEngine == .imk ? "IMK" : "DirectUnicode"
                    AppLog.shared.info("Perf", "app=\(self.perfAppBundleID) engine=\(eng) prewarm=\(self.perfPrewarmHit ? "hit" : "miss") wsConnect=\(self.perfWsConnectMs)ms serverFirstText=\(serverMs)ms totalToFirstChar=\(totalMs)ms")
                }
                switch self.currentWriteEngine {
                case .imk:
                    guard let ctrl = self.activeController else { return }
                    for sentence in newlyDefinite {
                        ctrl.commitText(sentence)
                    }
                    ctrl.updateMarkedText(partial)
                case .directUnicode:
                    DirectTextWriter.shared.applyTranscript(newlyDefinite: newlyDefinite, partial: partial)
                }
            }
        }

        doubao.onSessionFinished = { [weak self] in
            DispatchQueue.main.async {
                guard let self, (self.sessionActive || self.isFinishingSession) else { return }
                self.finishFallbackTimer?.cancel()
                self.finishFallbackTimer = nil
                if self.currentWriteEngine == .imk {
                    self.activeController?.commitMarkedTextIfNeeded()
                } else {
                    DirectTextWriter.shared.commitInPlaceOnUserKey()
                }
                self.sessionActive = false
                self.isFinishingSession = false
                self.setStreamingAudio(false)
                self.refreshListeningState()
                if self.isUserActiveWithin(seconds: 45.0) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                        self?.prewarmIfReady(reason: "afterFinish")
                    }
                }
            }
        }

        doubao.onError = { [weak self] msg in
            DispatchQueue.main.async {
                guard let self, (self.sessionActive || self.isFinishingSession || self.waitingForActivation) else { return }
                self.finishFallbackTimer?.cancel()
                self.finishFallbackTimer = nil
                if self.currentWriteEngine == .imk {
                    self.activeController?.commitMarkedTextIfNeeded()
                } else {
                    DirectTextWriter.shared.commitInPlaceOnUserKey()
                }
                self.sessionActive = false
                self.isFinishingSession = false
                self.waitingForActivation = false
                self.setStreamingAudio(false)
                self.updateState(.error(msg))
                // 3 秒后自动恢复待命，不卡死在错误态
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                    if case .error = self.state {
                        self.refreshListeningState()
                    }
                }
            }
        }
    }

    // MARK: - 音频帧与会话流转

    private func handleAudioFrame(_ frame: Data) {
        let speaking = vad.process(pcm16: frame)

        var chunkToSend: Data?
        var currentlyStreaming = false
        audioLock.lock()
        currentlyStreaming = isStreamingAudio
        if currentlyStreaming {
            audioSendBuffer.append(frame)
            let targetBytes = (streamedAudioBytes < fastStartThresholdBytes) ? fastStartChunkBytes : steadyChunkBytes
            if audioSendBuffer.count >= targetBytes {
                chunkToSend = audioSendBuffer
                streamedAudioBytes += audioSendBuffer.count
                audioSendBuffer.removeAll(keepingCapacity: true)
            }
        }
        audioLock.unlock()

        if currentlyStreaming {
            if let chunk = chunkToSend {
                doubao.sendAudio(chunk)
            }
            if speaking {
                DispatchQueue.main.async { self.resetIdleTimer() }
            }
            return
        }

        // 未在会话中：检测到人声时尝试启动
        guard speaking else { return }
        DispatchQueue.main.async { [weak self] in
            self?.tryStartSessionOnSpeech()
        }
    }

    private func tryStartSessionOnSpeech() {
        guard !isPaused, !isSystemSleeping, !sessionActive, !waitingForActivation else { return }
        guard inputSource.isSuiShengSelected() else { return }
        guard config.hasCredentials else {
            updateState(.missingCredentials)
            return
        }

        let axOK = AutoFocusManager.shared.isAccessibilityGranted()
        let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil"

        // 情况 A：IMK 输入法通道已连接
        if activeController != nil {
            if recentRealKeyIdle() < 0.35 {
                logThrottled("speech skipped: real keyDown active")
                return
            }

            // 交叉核验：Electron / 浏览器点空白处或侧边栏后，屏幕已无闪烁光标但 IMK 仍假激活；
            // 若 AX 明确确认当前焦点不是输入框（如 AXWebArea/AXGroup/AXStaticText），先走 AutoFocus 找回输入框！
            if axOK {
                switch AutoFocusManager.shared.verifyCurrentFocus() {
                case .editable:
                    AppLog.shared.info("Session", "speech detected -> IMK + AX verified editable focus, begin stream")
                    beginDoubaoStream(engine: .imk)
                    return
                case .securePassword:
                    logThrottled("speech skipped: secure password field")
                    return
                case .unavailable:
                    // 部分自绘软件不暴露 AX 焦点，照常信任 IMK，避免误伤
                    AppLog.shared.info("Session", "speech detected -> IMK controller ready (AX unavailable), begin stream")
                    beginDoubaoStream(engine: .imk)
                    return
                case .nonEditable(let role):
                    // 浏览器/Chromium 在未开启深层 AX 树时常把网页内输入框的焦点报成 AXWindow；
                    // 唤醒一次 AXEnhancedUserInterface 后直接信任已激活的 IMK，绝不误拦正常浏览器输入！
                    if role == "AXWindow" || role == "AXApplication" {
                        if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier {
                            AutoFocusManager.shared.ensureEnhancedAccessibility(for: pid)
                        }
                        AppLog.shared.info("Session", "IMK active in \(frontBundle) (AX reported \(role)) -> trusting active IMK")
                        beginDoubaoStream(engine: .imk)
                        return
                    }
                    logThrottled("IMK active in \(frontBundle) but AX focus is non-editable (\(role)) -> running AutoFocus")
                    // 落入下方 B2 自动找回输入框
                }
            } else {
                AppLog.shared.info("Session", "speech detected -> IMK controller ready, begin stream")
                beginDoubaoStream(engine: .imk)
                return
            }
        }

        // 情况 B：IMK 尚未连接，或 IMK 假激活（鼠标点在空白处/侧边栏导致屏幕无闪烁光标），且辅助功能已开启
        if axOK {
            // B1. 光标其实已经在可编辑输入框里 -> 0 等待，直接用 DirectUnicode 引擎开始实时书写！
            if activeController == nil && AutoFocusManager.shared.isFocusedElementEditable() {
                if recentRealKeyIdle() < 0.35 { return }
                AppLog.shared.info("Session", "speech detected -> AX confirmed editable focus in \(frontBundle), begin DirectUnicode stream")
                beginDoubaoStream(engine: .directUnicode)
                return
            }

            // B2. 当前没光标 -> 若开启了「自动进入输入框」，优先用活 AXUIElement 记忆找回，再 24 层深搜
            guard config.autoFocusInputBox else {
                noCursorFlashCount += 1
                return
            }
            if isUserRecentlyOperatingHardware(within: 0.20) {
                logThrottled("speech skipped (no cursor): recent mouse/key activity")
                return
            }
            let now = Date()
            guard now.timeIntervalSince(lastRebindAttemptTime) >= 0.8 else { return }
            lastRebindAttemptTime = now

            let focused = AutoFocusManager.shared.focusBestInputInFrontmostWindow()
            AppLog.shared.info("Session", "speech (no cursor) frontApp=\(frontBundle) autoFocused=\(focused)")
            guard focused else {
                // 若 IMK 其实已处于激活状态且 AutoFocus 未找到更优输入框，不锁死用户，降级走 IMK
                if activeController != nil {
                    AppLog.shared.info("Session", "AutoFocus found no alternative in \(frontBundle) -> fallback to active IMK")
                    beginDoubaoStream(engine: .imk)
                    return
                }
                noCursorFlashCount += 1
                return
            }

            // 快速检查焦点落定（45ms 首检，若 Electron 切换稍慢再补检一次 +55ms，消除 1.5s 干等）
            waitingForActivation = true
            let evaluateFocus: (Bool) -> Void = { [weak self] allowRetry in
                guard let self, self.waitingForActivation else { return }
                let focusCheck = AutoFocusManager.shared.verifyCurrentFocus()
                let landedOnEditable: Bool
                switch focusCheck {
                case .editable:
                    landedOnEditable = true
                case .unavailable:
                    landedOnEditable = (self.activeController != nil || AutoFocusManager.shared.didClickKnownChatComposer)
                case .nonEditable, .securePassword:
                    landedOnEditable = AutoFocusManager.shared.didClickKnownChatComposer
                }

                if landedOnEditable {
                    self.waitingForActivation = false
                    if self.activeController != nil {
                        self.beginDoubaoStream(engine: .imk)
                    } else {
                        AppLog.shared.info("Session", "focus settled -> begin DirectUnicode stream in \(frontBundle)")
                        self.beginDoubaoStream(engine: .directUnicode)
                    }
                    return
                }

                if allowRetry {
                    let retryWork = DispatchWorkItem { [weak self] in
                        guard let self, self.waitingForActivation else { return }
                        self.waitingForActivation = false
                        let check2 = AutoFocusManager.shared.verifyCurrentFocus()
                        let ok2: Bool
                        switch check2 {
                        case .editable: ok2 = true
                        case .unavailable: ok2 = (self.activeController != nil || AutoFocusManager.shared.didClickKnownChatComposer)
                        case .nonEditable, .securePassword: ok2 = AutoFocusManager.shared.didClickKnownChatComposer
                        }
                        if ok2 {
                            self.beginDoubaoStream(engine: self.activeController != nil ? .imk : .directUnicode)
                        } else {
                            AppLog.shared.warn("Session", "auto-focus did not land on editable input -> skip writing")
                            self.noCursorFlashCount += 1
                        }
                    }
                    self.activationTimer = retryWork
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.055, execute: retryWork)
                } else {
                    self.waitingForActivation = false
                    AppLog.shared.warn("Session", "auto-focus did not land on editable input -> skip writing")
                    self.noCursorFlashCount += 1
                }
            }

            let work = DispatchWorkItem { evaluateFocus(true) }
            activationTimer = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.045, execute: work)
            return
        }

        // 情况 C：辅助功能尚未开启（axOK == false）且 IMK 尚未绑定
        if isUserRecentlyOperatingHardware(within: 0.45) { return }
        let now = Date()
        guard now.timeIntervalSince(lastRebindAttemptTime) >= 2.0 else { return }
        lastRebindAttemptTime = now

        AppLog.shared.warn("Session", "speech in \(frontBundle) with activeController=nil & axGranted=false -> trying IMK rebind")
        waitingForActivation = true
        isInternalRebinding = true
        inputSource.bounceToForceActivation { [weak self] in
            self?.isInternalRebinding = false
        }

        let work = DispatchWorkItem { [weak self] in
            guard let self, self.waitingForActivation else { return }
            self.waitingForActivation = false
            self.noCursorFlashCount += 1
            // 本次运行只主动弹一次「权限」页提醒用户把辅助功能勾上，避免静默失败不知原因
            if !self.hasPromptedMissingAX {
                self.hasPromptedMissingAX = true
                AppLog.shared.warn("Session", "IMK rebind did not activate without AX -> opening Permissions tab once")
                AppDelegate.shared?.showSettings(tab: .permissions)
            }
        }
        activationTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.24, execute: work)
    }

    private func logThrottled(_ message: String) {
        let now = Date()
        if now.timeIntervalSince(lastNoControllerLogTime) >= 1.5 {
            lastNoControllerLogTime = now
            AppLog.shared.info("Session", message)
        }
    }

    private func prewarmIfReady(reason: String, ignoreSelectedCheck: Bool = false) {
        let run = {
            guard !self.isPaused, !self.isSystemSleeping, !self.sessionActive, !self.isFinishingSession else { return }
            guard (ignoreSelectedCheck || self.inputSource.isSuiShengSelected()), self.config.hasCredentials else { return }
            self.doubao.prewarm(using: self.config, reason: reason)
        }
        if Thread.isMainThread { run() } else { DispatchQueue.main.async { run() } }
    }

    private func beginDoubaoStream(engine: WriteEngine) {
        guard !sessionActive else { return }
        currentWriteEngine = engine
        if engine == .directUnicode {
            DirectTextWriter.shared.resetSession()
        }
        perfSpeechStart = Date()
        perfWsConnectedAt = nil
        perfWsConnectMs = 0
        perfPrewarmHit = false
        perfFirstCharLogged = false
        sessionHasWrittenText = false
        if engine == .imk, let ctrl = activeController {
            perfAppBundleID = ctrl.currentBundleID()
        } else {
            perfAppBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "unknown"
        }
        AutoFocusManager.shared.rememberCurrentEditableFocusIfAny()
        AppLog.shared.info("Session", "beginDoubaoStream app=\(perfAppBundleID) engine=\(engine == .imk ? "IMK" : "DirectUnicode")")
        finishFallbackTimer?.cancel()
        finishFallbackTimer = nil
        sessionActive = true
        isFinishingSession = false
        setStreamingAudio(true, clearBuffer: true)
        updateState(.writing)

        doubao.connect(using: config)
        let preRoll = mic.consumePreRoll()
        if !preRoll.isEmpty {
            doubao.sendAudio(preRoll)
        }
        resetIdleTimer()
    }

    private func abortVoiceSessionImmediately(reason: String) {
        let run = {
            guard self.sessionActive || self.isFinishingSession || self.waitingForActivation else { return }
            AppLog.shared.info("Session", "abort voice session immediately reason=\(reason)")
            self.waitingForActivation = false
            self.activationTimer?.cancel()
            self.activationTimer = nil
            self.idleTimer?.cancel()
            self.idleTimer = nil
            self.finishFallbackTimer?.cancel()
            self.finishFallbackTimer = nil
            self.deactivateDebounceTimer?.cancel()
            self.deactivateDebounceTimer = nil
            self.sessionActive = false
            self.isFinishingSession = false
            self.sessionHasWrittenText = false
            self.setStreamingAudio(false, clearBuffer: true)
            self.doubao.disconnect()
            DirectTextWriter.shared.resetSession()
            _ = self.mic.consumePreRoll()
            self.vad.reset()
            self.refreshListeningState()
        }
        if Thread.isMainThread {
            run()
        } else {
            DispatchQueue.main.async { run() }
        }
    }

    private func endVoiceSession(refreshAfter: Bool = true) {
        waitingForActivation = false
        activationTimer?.cancel()
        activationTimer = nil
        idleTimer?.cancel()
        idleTimer = nil

        if sessionActive {
            let remaining = drainAudioBufferAndStopStreaming()
            if !remaining.isEmpty {
                doubao.sendAudio(remaining)
            }
            sessionActive = false
            isFinishingSession = true
            doubao.finishAudio()

            // 等待服务端返回最后一包定稿（最多 1.2 秒），超时则兜底定稿
            let fallback = DispatchWorkItem { [weak self] in
                guard let self, self.isFinishingSession else { return }
                self.isFinishingSession = false
                if self.currentWriteEngine == .imk {
                    self.activeController?.commitMarkedTextIfNeeded()
                } else {
                    DirectTextWriter.shared.commitInPlaceOnUserKey()
                }
                self.doubao.disconnect()
                if refreshAfter {
                    self.refreshListeningState()
                }
            }
            finishFallbackTimer = fallback
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: fallback)
            return
        }

        if refreshAfter {
            refreshListeningState()
        }
    }

    private func setStreamingAudio(_ streaming: Bool, clearBuffer: Bool = false) {
        audioLock.lock()
        isStreamingAudio = streaming
        if clearBuffer {
            audioSendBuffer.removeAll(keepingCapacity: true)
            streamedAudioBytes = 0
        }
        audioLock.unlock()
    }

    private func drainAudioBufferAndStopStreaming() -> Data {
        audioLock.lock()
        isStreamingAudio = false
        let remaining = audioSendBuffer
        audioSendBuffer.removeAll(keepingCapacity: true)
        audioLock.unlock()
        return remaining
    }

    private func resetIdleTimer() {
        idleTimer?.cancel()
        let timeout = max(2.0, config.idleReturnSeconds)
        let work = DispatchWorkItem { [weak self] in
            // 安静超时：断开豆包连接省钱，不切走输入法避免来回跳动
            self?.endVoiceSession()
        }
        idleTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)
    }

    /// 距离用户本人真实按键的空闲秒数（已排除 DirectTextWriter 的合成按键）
    private func recentRealKeyIdle() -> Double {
        if Date().timeIntervalSince(DirectTextWriter.shared.lastSyntheticKeyTime) < 0.35 {
            return 999.0
        }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
    }

    /// 判断用户是否在最近指定秒数内有真实键鼠活动（用于决定是否自动续期热备连接）
    private func isUserActiveWithin(seconds: Double) -> Bool {
        let keyIdle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
        let mouseMoveIdle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .mouseMoved)
        let mouseDownIdle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown)
        return min(keyIdle, min(mouseMoveIdle, mouseDownIdle)) < seconds
    }

    private func isUserRecentlyOperatingHardware(within seconds: Double) -> Bool {
        let keyIdle = recentRealKeyIdle()
        // 如果刚刚是程序自己发出的自动点框操作，不要把那次鼠标事件当成用户手动操作
        let syntheticAge = Date().timeIntervalSince(AutoFocusManager.shared.lastSyntheticActionTime)
        if syntheticAge < 0.4 {
            return keyIdle < seconds
        }
        let mouseMoveIdle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .mouseMoved)
        let mouseDownIdle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown)
        return min(keyIdle, min(mouseMoveIdle, mouseDownIdle)) < seconds
    }

    private func updateState(_ newState: SuiShengState) {
        let apply = {
            if self.state != newState {
                AppLog.shared.info("State", "\(self.state.statusText) -> \(newState.statusText)")
                self.state = newState
            }
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async { apply() }
        }
    }
}
