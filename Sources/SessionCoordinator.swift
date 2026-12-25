import Foundation
import Combine
import AppKit
import Carbon
import CoreGraphics

/// 应用实时状态
enum SuiShengState: Equatable {
    case startingMic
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
        case .startingMic: return "正在打开麦克风"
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

    @Published private(set) var state: SuiShengState = .inactiveInputSource
    @Published private(set) var isPaused: Bool = false

    private let config = AppConfig.shared
    private let mic = MicCapture()
    private let aec = AcousticEchoCanceller()
    private let systemAudioTap = SystemAudioTap()
    private let vad = VoiceActivityDetector()
    private let doubao = DoubaoClient()
    private let inputSource = InputSourceManager.shared

    private enum WriteEngine {
        case imk
        case directUnicode
        case preview
    }

    private weak var activeController: SuiShengInputController?
    private var activeControllerBundleID: String = ""
    private let preview = VoicePreview()
    private var draft = VoiceDraft()
    private var targetPID: pid_t?
    private var targetField: AXUIElement?

    private var routing = false
    private var manualCopy = false
    private var gateTimer: Timer?
    private var voiceConfirmed = false
    private var lastVoice: DispatchTime?

    private func revealIfNeeded() {
        guard !preview.showing, !isSystemSleeping, sessionActive || isFinishingSession,
              !draft.text.isEmpty || audioLock.withLock({ voiceConfirmed }) else { return }
        gateTimer?.invalidate()
        gateTimer = nil
        let id = streamID
        preview.onCopy = { [weak self] in
            guard let self, self.streamID == id, self.currentWriteEngine == .preview,
                  !self.draft.text.isEmpty, self.sessionActive || self.isFinishingSession else { return }
            self.manualCopy = true
            self.preview.completing()
            self.endVoiceSession()
            self.resetCapture()
        }
        preview.begin { [weak self] in
            guard let self else { return 0 }
            let rms = self.audioLock.withLock { self.isStreamingAudio && self.vad.isSpeaking ? self.vad.frameRMS : 0 }
            return CGFloat(sqrt(rms * 10))
        }
        AppLog.shared.info("Perf", "id=\(id) previewShown reason=\(draft.text.isEmpty ? "voice" : "text")")
    }

    private func stopPreview(_ notice: String? = nil) {
        gateTimer?.invalidate()
        gateTimer = nil
        preview.finish(notice)
        manualCopy = false
    }
    private var writingToken: UUID?
    private var uncertain = false
    private var checkedMarkedRange = false

    private func detachTarget() {
        guard sessionActive || isFinishingSession else { return }
        guard currentWriteEngine != .preview else { return }
        if writingToken != nil { uncertain = true }
        writingToken = nil
        draft.detach()
        currentWriteEngine = .preview
        targetField = nil
        targetPID = nil
        DirectTextWriter.shared.resetSession()
        preview.update(draft.text)
        AppLog.shared.info("Route", "id=\(streamID) preview")
    }

    static func acceptsNativeFocus(role: String?, hadField: Bool, caret: @autoclosure () -> Bool) -> Bool {
        switch role {
        case nil, "AXWindow", "AXApplication": return !hadField || caret()
        case "AXGroup", "AXWebArea": return caret()
        default: return false
        }
    }

    private func routeDraft() {
        guard sessionActive || isFinishingSession, !routing, !isSystemSleeping else { return }
        routing = true
        defer { routing = false }
        guard !IsSecureEventInputEnabled(),
              currentWriteEngine != .preview || !AutoFocusManager.shared.hasSecureFocus() else {
            abortVoiceSessionImmediately(reason: "secure")
            return
        }
        if manualCopy { return }
        if draft.boundaryChanged && !uncertain {
            uncertain = true
            AppLog.shared.warn("Route", "id=\(streamID) revisedDeliveredPrefix")
        }
        guard currentWriteEngine != .preview else { return }
        guard let pid = targetPID, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            detachTarget()
            return
        }
        let field = targetField
        switch AutoFocusManager.shared.verifyCurrentFocus() {
        case .securePassword:
            abortVoiceSessionImmediately(reason: "secure")
            return
        case .editable(let current):
            if let field, !CFEqual(field, current) { detachTarget(); return }
            targetField = current
        case .nonEditable(let role):
            // 写字途中不再每包重复同步查 IMK 插入点（防宿主忙时 1.5s IPC 阻塞主线程）；
            // 仍拦明确非输入控件，并要求原锁定控件或容器角色保持一致。
            guard currentWriteEngine == .imk,
                  Self.acceptsNativeFocus(role: role, hadField: field != nil, caret: field == nil) else {
                AppLog.shared.info("Route", "id=\(streamID) focusLost role=\(role)")
                detachTarget()
                return
            }
        case .unavailable:
            guard currentWriteEngine == .imk else { detachTarget(); return }
        }
        guard currentWriteEngine != .preview, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              currentWriteEngine != .imk || activeController?.hasTextClient == true else { detachTarget(); return }
        guard writingToken == nil else { return }
        var sent = draft
        guard let delta = sent.deliver() else {
            draft.acceptProgress(from: sent)
            preview.update("")
            return
        }
        let token = UUID()
        writingToken = token
        let id = streamID
        let started = DispatchTime.now()
        let finish: (Bool) -> Void = { [weak self] ok in
            guard let self, self.streamID == id, self.writingToken == token else { return }
            self.writingToken = nil
            let elapsed = (DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000
            guard ok, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                self.uncertain = true
                self.detachTarget()
                self.preview.update(self.draft.text)
                AppLog.shared.warn("Route", "id=\(id) writeUncertain")
                return
            }
            self.draft.acceptProgress(from: sent)
            self.preview.update("")
            AppLog.shared.info("Route", "id=\(id) dispatched pid=\(pid) ms=\(elapsed) final=\(delta.final.count) partial=\(delta.partial.count)")
        }
        switch currentWriteEngine {
        case .imk:
            guard let ctrl = activeController else { finish(false); return }
            if !delta.final.isEmpty && !ctrl.commitText(delta.final) { finish(false); return }
            guard currentWriteEngine == .imk, activeController === ctrl else { finish(false); return }
            let accepted = ctrl.updateMarkedText(delta.partial)
            finish(accepted)
            if accepted && !delta.partial.isEmpty && !checkedMarkedRange {
                checkedMarkedRange = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self, weak ctrl] in
                    guard let self, let ctrl, self.streamID == id, self.activeController === ctrl,
                          self.currentWriteEngine == .imk, self.sessionActive,
                          NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                          let marked = ctrl.hasMarkedRange() else { return }
                    AppLog.shared.info("Route", "id=\(id) markedRangeObserved=\(marked)")
                }
            }
        case .directUnicode:
            guard let field else { finish(false); return }
            DirectTextWriter.shared.applyTranscript(newlyDefinite: [delta.final], partial: delta.partial, targetPID: pid, field: field) { [weak self] ok in
                guard let self, self.writingToken == token, self.streamID == id else { return }
                finish(ok)
                if ok { self.config.recordWrittenCharacters(delta.final) }
                if self.sessionActive || self.isFinishingSession { self.routeDraft() }
            }
        case .preview: finish(false)
        }
    }

    private func finishAfterWrites(id: Int, retries: Int) {
        guard streamID == id, sessionActive || isFinishingSession else { return }
        finishFallbackTimer?.cancel()
        finishFallbackTimer = nil
        idleTimer?.cancel()
        idleTimer = nil
        sessionActive = false
        isFinishingSession = true
        setStreamingAudio(false)
        if writingToken != nil && retries > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self] in
                self?.finishAfterWrites(id: id, retries: retries - 1)
            }
            return
        }
        completeDraft()
        isFinishingSession = false
        refreshListeningState()
        AppLog.shared.info("Perf", "id=\(id) finished text=\(perfFirstCharLogged)")
        prewarmIfReady(reason: "afterFinish")
    }

    private func completeDraft(interrupted: Bool = false) {
        routeDraft()
        guard sessionActive || isFinishingSession else { return }
        if currentWriteEngine == .imk {
            activeController?.commitMarkedTextIfNeeded()
        } else if currentWriteEngine == .directUnicode {
            DirectTextWriter.shared.commitInPlaceOnUserKey()
        }
        var notice: String? = interrupted ? "转写中断" : nil
        if writingToken != nil {
            DirectTextWriter.shared.resetSession()
            writingToken = nil
            uncertain = true
        }
        switch CopyPlan.choose(draft, manual: manualCopy, uncertain: uncertain, sleeping: isSystemSleeping) {
        case .none: break
        case .copy(let value):
            let verified = VerifiedCopy.write(value)
            AppLog.shared.info("Route", "id=\(streamID) clipboardVerified=\(verified) count=\(value.count) manual=\(manualCopy)")
            notice = verified ? "已复制，可粘贴" : "复制失败"
        }
        stopPreview(notice)
        targetField = nil
        draft = VoiceDraft()
    }
    private let audioLock = NSLock()
    // audioLock protects VAD, pre-roll and the transition to live audio.
    private var preRoll = PCMByteRingBuffer(capacity: 16000)
    private var detectedAt: DispatchTime?
    private var lastSpeechFrame: DispatchTime?
    private var warmup = WarmupTiming()
    private var resumeUntil = DispatchTime.now()
    private var isStreamingAudio = false
    private var sessionActive = false
    private var isFinishingSession = false
    private var isSystemSleeping = false
    private var currentWriteEngine: WriteEngine = .imk
    private var lastAppSwitch: TimeInterval = 0
    private var rapidSwitchUntil: TimeInterval = 0
    private let speechCheck = DispatchSemaphore(value: 1)
    private var streamID = 0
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

        AppLog.shared.info("Core", "start v0.3.12-aec micAuth=\(MicCapture.authorizationStatus().rawValue) imeEnabled=\(inputSource.isSuiShengEnabled()) imeSelected=\(inputSource.isSuiShengSelected()) axGranted=\(AutoFocusManager.shared.isAccessibilityGranted()) hasKey=\(config.hasCredentials) aecEnabled=\(config.echoCancellationEnabled)")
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
        systemAudioTap.stop()
        aec.reset()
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
            systemAudioTap.stop()
            aec.reset()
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
            systemAudioTap.stop()
            aec.reset()
            mic.stop(resetGraph: true)
            updateState(.sleeping)
            return
        }

        guard !isPaused else {
            systemAudioTap.stop()
            aec.reset()
            mic.stop()
            updateState(.paused)
            return
        }

        guard MicCapture.authorizationStatus() == .authorized else {
            systemAudioTap.stop()
            mic.stop()
            updateState(.missingMicPermission)
            return
        }

        // 核心规则：只有在「随声输入法」被选中时才开麦；切到任何其他输入法立即关麦（橙灯熄灭）
        guard inputSource.isSuiShengSelected() else {
            doubao.cancelPrewarm()
            endVoiceSession(refreshAfter: false)
            systemAudioTap.stop()
            aec.reset()
            mic.stop()
            updateState(.inactiveInputSource)
            return
        }

        guard config.hasCredentials else {
            systemAudioTap.stop()
            mic.stop()
            updateState(.missingCredentials)
            return
        }

        // 由音频串行队列幂等保证开麦，彻底消除 stop/start 异步交错竞态
        mic.ensureRunning(preferredDeviceUID: config.selectedMicrophoneUID)
        if config.echoCancellationEnabled {
            systemAudioTap.start()
        } else {
            systemAudioTap.stop()
            aec.reset()
        }
    }

    // MARK: - 系统休眠/锁屏/屏保 & 输入法切换监听

    private func observeSystemAndInputSource() {
        removeSystemObservers()
        let dnc = DistributedNotificationCenter.default()
        let ws = NSWorkspace.shared.notificationCenter

        workspaceObservers.append(ws.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let self, self.sessionActive || self.isFinishingSession else { return }
            if (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier != self.targetPID {
                self.detachTarget()
            }
        })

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
        // 延迟 80ms 防抖后再读取 TISCopyCurrentKeyboardInputSource()，
        // 避免系统通知瞬间的旧缓存值以及 50ms 内连发 4 条通知导致的麦克风开关错乱
        inputSourceDebounceTimer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.inputSource.isSuiShengSelected() {
                AppLog.shared.info("Core", "input source settled -> SuiSheng (mic ON)")
                self.resetCapture()
                self.refreshListeningState()
                self.prewarmIfReady(reason: "inputSource")
            } else {
                let currentID = self.inputSource.currentInputSourceID() ?? "unknown"
                AppLog.shared.info("Core", "input source settled -> \(currentID) (mic OFF)")
                self.inputSource.rememberCurrentIfNotSuiSheng()
                self.doubao.cancelPrewarm()
                self.endVoiceSession(refreshAfter: false)
                self.systemAudioTap.stop()
                self.aec.reset()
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
        systemAudioTap.stop()
        aec.reset()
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
            guard let self, self.sessionActive else { return }
            if self.currentWriteEngine == .preview && event.keyCode == 53 {
                self.userCanceledUtterance()
                return
            }
            guard self.currentWriteEngine == .directUnicode else { return }
            let keyCode = event.keyCode
            if event.cgEvent?.getIntegerValueField(.eventSourceUserData) == DirectTextWriter.syntheticEventTag {
                _ = DirectTextWriter.shared.consumeSyntheticKeyDown(keyCode: keyCode)
                return
            }
            if DirectTextWriter.shared.consumeSyntheticKeyDown(keyCode: keyCode) {
                return
            }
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
            if self.activeController !== controller || self.activeControllerBundleID != newBundle {
                self.detachTarget()
            }
            let previousBundle = self.activeControllerBundleID
            if !previousBundle.isEmpty, previousBundle != newBundle {
                let now = ProcessInfo.processInfo.systemUptime
                // Only debounce repeated app switches. Preserve the first switch and
                // use the 500 ms microphone pre-roll once the destination settles.
                if now - self.lastAppSwitch < 0.6 {
                    self.rapidSwitchUntil = now + 0.40
                }
                self.lastAppSwitch = now
            }
            self.activeController = controller
            self.activeControllerBundleID = newBundle

            if !self.sessionActive, ProcessInfo.processInfo.systemUptime >= self.rapidSwitchUntil {
                self.prewarmIfReady(reason: "windowActivate")
            }
        }
        if Thread.isMainThread { handle() } else { DispatchQueue.main.async { handle() } }
    }

    func controllerDidDeactivate(_ controller: SuiShengInputController) {
        let handle = {
            guard self.activeController === controller else { return }

            self.detachTarget()
            self.activeController = nil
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
            .sink { [weak self] val in
                guard let self else { return }
                self.audioLock.withLock { self.vad.sensitivity = val }
            }
            .store(in: &cancellables)

        config.$apiKey
            .debounce(for: .milliseconds(200), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshListeningState() }
            .store(in: &cancellables)

        config.$echoCancellationEnabled
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in
                guard let self else { return }
                AppLog.shared.info("AEC", "setting changed echoCancellationEnabled=\(enabled)")
                self.aec.reset()
                self.refreshListeningState()
            }
            .store(in: &cancellables)
    }

    private func bindCallbacks() {
        systemAudioTap.onReferenceSamples = { [weak self] samples in
            self?.aec.feedPlaybackReference(samples)
        }
        mic.framePreprocessor = { [weak self] frame in
            guard let self, self.config.echoCancellationEnabled else { return frame }
            return self.aec.processMicFrame(frame)
        }
        mic.onCaptureReset = { [weak self] in self?.resetCapture() }
        mic.onPCMFrame = { [weak self] frame in
            self?.handleAudioFrame(frame)
        }
        mic.onStarting = { [weak self] in
            self?.updateMicrophoneState(.startingMic)
        }
        mic.onReady = { [weak self] in
            self?.updateMicrophoneState(.standby)
        }
        mic.onError = { [weak self] message in
            self?.updateMicrophoneState(.error(message))
        }

        doubao.onHandshake = { [weak self] ms in
            DispatchQueue.main.async {
                self?.warmup.record(milliseconds: ms)
            }
        }
        doubao.onConnected = { [weak self] prewarmHit, connectMs in
            let callbackID = self?.doubao.streamID
            DispatchQueue.main.async {
                guard let self, self.streamID == callbackID, self.sessionActive else { return }
                self.perfPrewarmHit = prewarmHit
                self.perfWsConnectMs = connectMs
                self.perfWsConnectedAt = Date()
            }
        }

        doubao.onPrewarmExpired = { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                guard let self else { return }
                // 连续口述时可能完全没有键鼠活动。
                guard DispatchTime.now() < self.resumeUntil || self.isUserActiveWithin(seconds: 45) else { return }
                self.prewarmIfReady(reason: "refreshActive")
            }
        }

        doubao.onTranscriptUpdate = { [weak self] newlyDefinite, partial in
            let callbackID = self?.doubao.streamID
            DispatchQueue.main.async {
                guard let self, self.streamID == callbackID, (self.sessionActive || self.isFinishingSession) else { return }
                guard !newlyDefinite.isEmpty || !partial.isEmpty else { return }
                let receivedAt = Date()
                self.draft.receive(newlyDefinite, partial)
                self.revealIfNeeded()
                self.routeDraft()
                guard self.sessionActive || self.isFinishingSession else { return }
                if self.draft.detached && !self.manualCopy { self.preview.update(self.draft.text) }
                let firstText = !self.perfFirstCharLogged
                if firstText {
                    self.perfFirstCharLogged = true
                    let now = receivedAt
                    let totalMs = self.perfSpeechStart.map { Int(now.timeIntervalSince($0) * 1000) } ?? 0
                    let serverMs = self.perfWsConnectedAt.map { Int(now.timeIntervalSince($0) * 1000) } ?? 0
                    let eng = String(describing: self.currentWriteEngine)
                    AppLog.shared.info("Perf", "app=\(self.perfAppBundleID) engine=\(eng) prewarm=\(self.perfPrewarmHit ? "hit" : "miss") wsConnect=\(self.perfWsConnectMs)ms serverFirstText=\(serverMs)ms totalToFirstChar=\(totalMs)ms id=\(self.streamID)")
                }
            }
        }

        doubao.onSessionFinished = { [weak self] in
            let callbackID = self?.doubao.streamID
            DispatchQueue.main.async {
                guard let self, self.streamID == callbackID, (self.sessionActive || self.isFinishingSession) else { return }
                self.finishAfterWrites(id: self.streamID, retries: 10)
            }
        }

        doubao.onError = { [weak self] msg in
            let callbackID = self?.doubao.streamID
            DispatchQueue.main.async {
                guard let self, self.streamID == callbackID, (self.sessionActive || self.isFinishingSession) else { return }
                self.finishFallbackTimer?.cancel()
                self.finishFallbackTimer = nil
                self.completeDraft(interrupted: true)
                self.sessionActive = false
                self.isFinishingSession = false
                self.setStreamingAudio(false)
                self.idleTimer?.cancel()
                self.idleTimer = nil
                self.updateState(.error(msg))
                self.prewarmIfReady(reason: "afterError")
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

    private func resetCapture() {
        audioLock.withLock {
            preRoll.clear()
            detectedAt = nil
            lastVoice = nil
            voiceConfirmed = false
            vad.reset()
        }
    }

    private func handleAudioFrame(_ frame: Data) {
        audioLock.lock()
        let speaking = vad.process(pcm16: frame)
        if vad.hasVoiceFrame { lastVoice = .now() }
        if !isStreamingAudio && !speaking { voiceConfirmed = false }
        if vad.sustainedVoice { voiceConfirmed = true }
        if speaking {
            if detectedAt == nil { detectedAt = .now() }
        } else {
            detectedAt = nil
        }
        if isStreamingAudio {
            if vad.hasVoiceFrame { lastSpeechFrame = lastVoice }
            audioSendBuffer.append(frame)
            let targetBytes = streamedAudioBytes < fastStartThresholdBytes ? fastStartChunkBytes : steadyChunkBytes
            if audioSendBuffer.count >= targetBytes {
                doubao.sendAudio(audioSendBuffer)
                streamedAudioBytes += audioSendBuffer.count
                audioSendBuffer.removeAll(keepingCapacity: true)
            }
            audioLock.unlock()
            return
        }
        preRoll.append(frame)
        audioLock.unlock()

        // 未在会话中：检测到人声时尝试启动
        // Keep at most one focus request while an application is slow to respond.
        guard speaking, speechCheck.wait(timeout: .now()) == .success else { return }
        Task { @MainActor in
            defer { self.speechCheck.signal() }
            self.tryStartSessionOnSpeech()
        }
    }

    @MainActor
    private func tryStartSessionOnSpeech() {
        guard ProcessInfo.processInfo.systemUptime >= rapidSwitchUntil else { return }
        guard !isPaused, !isSystemSleeping, !sessionActive, !manualCopy else { return }
        guard inputSource.isSuiShengSelected() else { return }
        guard config.hasCredentials else {
            updateState(.missingCredentials)
            return
        }

        guard recentRealKeyIdle() >= 0.35, !IsSecureEventInputEnabled() else { return }
        guard let front = NSWorkspace.shared.frontmostApplication else { return }
        let pid = front.processIdentifier
        let native = activeController?.hasTextClient == true && activeControllerBundleID == front.bundleIdentifier
        let engine: WriteEngine
        var field: AXUIElement?
        switch AutoFocusManager.shared.verifyCurrentFocus() {
        case .securePassword: return
        case .editable(let current):
            var owner: pid_t = 0
            guard AXUIElementGetPid(current, &owner) == .success, owner == pid else { return }
            field = current
            engine = native ? .imk : .directUnicode
        case .unavailable:
            engine = native ? .imk : .preview
        case .nonEditable(let role):
            AutoFocusManager.shared.ensureEnhancedAccessibility(for: pid)
            engine = native && Self.acceptsNativeFocus(role: role, hadField: false,
                caret: activeController?.confirmsInsertionPoint() == true) ? .imk : .preview
            AppLog.shared.info("Route", "startFocus role=\(role) native=\(native) engine=\(engine)")
        }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
        beginDoubaoStream(engine: engine, field: field, pid: pid)
    }

    private func prewarmIfReady(reason: String, ignoreSelectedCheck: Bool = false) {
        let run = {
            guard !self.isPaused, !self.isSystemSleeping, !self.sessionActive, !self.isFinishingSession else { return }
            guard (ignoreSelectedCheck || self.inputSource.isSuiShengSelected()), self.config.hasCredentials else { return }
            self.doubao.prewarm(using: self.config, reason: reason)
        }
        if Thread.isMainThread { run() } else { DispatchQueue.main.async { run() } }
    }

    private func beginDoubaoStream(engine: WriteEngine, field: AXUIElement?, pid: pid_t) {
        guard !sessionActive, !manualCopy else { return }
        if isFinishingSession {
            completeDraft()
        }
        targetPID = pid
        targetField = field
        uncertain = false
        checkedMarkedRange = false
        writingToken = nil
        draft = VoiceDraft()
        draft.detach()
        manualCopy = false
        gateTimer?.invalidate()
        let gate = Timer(timeInterval: 0.04, repeats: true) { [weak self] _ in self?.revealIfNeeded() }
        gateTimer = gate
        RunLoop.main.add(gate, forMode: .common)
        currentWriteEngine = engine
        perfSpeechStart = Date()
        perfWsConnectedAt = nil
        perfWsConnectMs = 0
        perfPrewarmHit = false
        perfFirstCharLogged = false
        perfAppBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "unknown"
        streamID += 1

        finishFallbackTimer?.cancel()
        finishFallbackTimer = nil
        sessionActive = true
        isFinishingSession = false
        updateState(.writing)
        doubao.connect(using: config, streamID: streamID)
        // Keep the pre-roll and live chunks in FIFO order. No synchronous wait
        // on the microphone queue and no frame can belong to both buffers.
        audioLock.lock()
        let buffered = preRoll.consumeAll()
        let now = DispatchTime.now()
        let vadMs = detectedAt.map { Int((now.uptimeNanoseconds - $0.uptimeNanoseconds) / 1_000_000) }
        let rms = Int(vad.triggerRMS * 32768)
        let snr = Int(vad.triggerSNR)
        if !buffered.isEmpty { doubao.sendAudio(buffered) }
        isStreamingAudio = true
        audioSendBuffer.removeAll(keepingCapacity: true)
        streamedAudioBytes = 0
        lastSpeechFrame = lastVoice ?? now
        audioLock.unlock()
        AppLog.shared.info("Route", "id=\(streamID) initial=\(engine) pid=\(pid) ax=\(field != nil)")
        guard sessionActive else { return }
        AppLog.shared.info("Session", "beginDoubaoStream id=\(streamID) app=\(perfAppBundleID) engine=\(currentWriteEngine)")
        AppLog.shared.info("Perf", "id=\(streamID) vadToStreamMs=\(vadMs ?? -1) preRollMs=\(buffered.count / 32) rms=\(rms) snrDb=\(snr)")
        scheduleIdleCheck()
    }

    private func abortVoiceSessionImmediately(reason: String) {
        let run = {
            guard self.sessionActive || self.isFinishingSession else { return }
            if self.currentWriteEngine == .preview && reason != "escape" && reason != "secure" { return }
            AppLog.shared.info("Session", "abort voice session immediately reason=\(reason) id=\(self.streamID) text=\(self.perfFirstCharLogged)")
            self.idleTimer?.cancel()
            self.idleTimer = nil
            self.finishFallbackTimer?.cancel()
            self.finishFallbackTimer = nil
            self.stopPreview()
            self.writingToken = nil
            self.draft = VoiceDraft()
            self.targetField = nil
            self.sessionActive = false
            self.isFinishingSession = false
            self.setStreamingAudio(false, clearBuffer: true)
            self.doubao.disconnect()
            DirectTextWriter.shared.resetSession()
            self.resetCapture()
            self.refreshListeningState()
        }
        if Thread.isMainThread {
            run()
        } else {
            DispatchQueue.main.async { run() }
        }
    }

    private func endVoiceSession(refreshAfter: Bool = true) {
        idleTimer?.cancel()
        idleTimer = nil

        if sessionActive {
            if !manualCopy { routeDraft() }
            guard sessionActive else { return }
            let remaining = drainAudioBufferAndStopStreaming()
            if !remaining.isEmpty {
                doubao.sendAudio(remaining)
            }
            sessionActive = false
            isFinishingSession = true
            doubao.finishAudio()

            // 等待服务端返回最后一包定稿（最多 1.2 秒），超时则兜底定稿
            let finishingID = streamID
            let fallback = DispatchWorkItem { [weak self] in
                guard let self, self.streamID == finishingID, self.isFinishingSession else { return }
                self.completeDraft(interrupted: true)
                self.isFinishingSession = false
                AppLog.shared.info("Perf", "id=\(self.streamID) finishTimeout")
                self.doubao.disconnect()
                if refreshAfter {
                    self.refreshListeningState()
                    self.prewarmIfReady(reason: "finishTimeout")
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

    // Read the latest VAD timestamp only when a deadline is due.
    private func scheduleIdleCheck() {
        guard sessionActive, let last = audioLock.withLock({ lastSpeechFrame }) else { return }
        let deadline = last + max(2.0, config.idleReturnSeconds)
        let now = DispatchTime.now()
        if now >= deadline {
            resumeUntil = now + .seconds(14)
            let silentMs = (now.uptimeNanoseconds - last.uptimeNanoseconds) / 1_000_000
            AppLog.shared.info("Perf", "id=\(streamID) idleFinish silentMs=\(silentMs) text=\(perfFirstCharLogged)")
            endVoiceSession()
            return
        }
        let lead = warmup.leadMs
        let warmAt = deadline - .milliseconds(lead)
        if now >= warmAt {
            AppLog.shared.info("Perf", "id=\(streamID) prepareNext leadMs=\(lead)")
            doubao.prewarm(using: config, reason: "beforeIdle", allowActive: true)
        }
        let check = DispatchWorkItem { [weak self] in
            self?.idleTimer = nil
            self?.scheduleIdleCheck()
        }
        idleTimer = check
        DispatchQueue.main.asyncAfter(deadline: now >= warmAt ? deadline : warmAt, execute: check)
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

    private func updateMicrophoneState(_ newState: SuiShengState) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isPaused, !self.isSystemSleeping,
                  self.inputSource.isSuiShengSelected(), self.config.hasCredentials else { return }
            if case .error = newState {
                self.endVoiceSession(refreshAfter: false)
            } else if self.sessionActive {
                return
            }
            self.updateState(newState)
        }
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
