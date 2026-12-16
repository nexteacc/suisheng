import SwiftUI
import ServiceManagement
import Carbon

private extension Color {
    /// 居于原深绿 (#1F8A56) 与苹果亮绿 (#34C759) 正中间的清透中绿 (#2FB368)
    static let suishengAccent = Color(red: 47.0 / 255.0, green: 179.0 / 255.0, blue: 104.0 / 255.0)
}

enum SettingsTab: String, CaseIterable, Identifiable {
    case general = "通用"
    case speech = "语音识别"
    case shortcuts = "快捷键"
    case permissions = "权限"
    case about = "关于"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .general: return "gearshape"
        case .speech: return "waveform"
        case .shortcuts: return "keyboard"
        case .permissions: return "checkmark.shield"
        case .about: return "info.circle"
        }
    }
}

final class SettingsNavigationState: ObservableObject {
    static let shared = SettingsNavigationState()
    @Published var selectedTab: SettingsTab = .general
}

struct SettingsView: View {
    @ObservedObject private var config = AppConfig.shared
    @ObservedObject private var nav = SettingsNavigationState.shared

    var body: some View {
        NavigationSplitView {
            List(SettingsTab.allCases, selection: $nav.selectedTab) { tab in
                Label(tab.rawValue, systemImage: tab.icon)
                    .padding(.vertical, 3)
                    .tag(tab)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 165, ideal: 175, max: 195)
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    Text(nav.selectedTab.rawValue)
                        .font(.system(size: 22, weight: .semibold))

                    switch nav.selectedTab {
                    case .general: GeneralSettingsTab(config: config)
                    case .speech: SpeechSettingsTab(config: config)
                    case .shortcuts: ShortcutsSettingsTab(config: config)
                    case .permissions: PermissionsSettingsTab()
                    case .about: AboutSettingsTab()
                    }
                }
                .padding(.horizontal, 32)
                .padding(.vertical, 28)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .tint(.suishengAccent)
        .frame(minWidth: 700, minHeight: 480)
    }
}

// MARK: - 通用

private struct GeneralSettingsTab: View {
    @ObservedObject var config: AppConfig
    @State private var launchAtLogin = (SMAppService.mainApp.status == .enabled)

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsCard {
                VStack(spacing: 0) {
                    SettingsToggleRow(title: "开机自动启动", isOn: $launchAtLogin)
                        .onChange(of: launchAtLogin) { enabled in
                            do {
                                if enabled {
                                    try SMAppService.mainApp.register()
                                } else {
                                    try SMAppService.mainApp.unregister()
                                }
                            } catch {
                                launchAtLogin = (SMAppService.mainApp.status == .enabled)
                            }
                        }

                    Divider().padding(.vertical, 12)

                    SettingsToggleRow(title: "自动进入输入框", isOn: $config.autoFocusInputBox)
                }
            }

            SettingsCard {
                HStack(spacing: 12) {
                    Text("今日已写入")
                    Spacer()
                    Text("\(config.todayCharCount) 字")
                        .foregroundColor(.secondary)
                        .monospacedDigit()
                    Button("清零") { config.resetTodayCount() }
                        .disabled(config.todayCharCount == 0)
                }
            }
        }
    }
}

// MARK: - 语音识别

private struct SpeechSettingsTab: View {
    @ObservedObject var config: AppConfig
    @State private var testing = false
    @State private var testStatusMessage: String?
    @State private var testSucceeded: Bool?
    @State private var showAPIKey = false
    @State private var inputDevices: [AudioInputDevice] = MicCapture.listInputDevices()

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            SettingsCard(title: "豆包语音") {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 10) {
                        Text("连接状态")
                        statusPill
                        Spacer()
                        Button(testing ? "测试中…" : "测试连接") {
                            runConnectionTest()
                        }
                        .disabled(testing)
                    }

                    Divider().padding(.vertical, 12)

                    HStack(spacing: 12) {
                        Text("API Key")
                        Spacer(minLength: 16)
                        HStack(spacing: 6) {
                            Group {
                                if showAPIKey {
                                    TextField("粘贴 API Key", text: $config.apiKey)
                                } else {
                                    SecureField("粘贴 API Key", text: $config.apiKey)
                                }
                            }
                            .textFieldStyle(.plain)

                            Button {
                                showAPIKey.toggle()
                            } label: {
                                Image(systemName: showAPIKey ? "eye.slash" : "eye")
                                    .foregroundColor(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help(showAPIKey ? "隐藏" : "显示")
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(width: 280)
                        .background(Color(nsColor: .textBackgroundColor))
                        .cornerRadius(7)
                        .overlay(
                            RoundedRectangle(cornerRadius: 7)
                                .stroke(Color.secondary.opacity(0.22), lineWidth: 1)
                        )
                    }

                    if let msg = testStatusMessage {
                        Text(msg)
                            .font(.caption)
                            .foregroundColor(testSucceeded == true ? .suishengAccent : .orange)
                            .padding(.top, 10)
                    }
                }
            }

            SettingsCard(title: "收音与转写") {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text("麦克风")
                        Spacer()
                        Picker("", selection: Binding(
                            get: { config.selectedMicrophoneUID },
                            set: { SessionCoordinator.shared.selectMicrophone(uid: $0) }
                        )) {
                            Text("跟随系统（\(MicCapture.defaultInputDeviceName())）").tag("")
                            ForEach(inputDevices) { dev in
                                Text(dev.name).tag(dev.uid)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 280)
                    }

                    Divider().padding(.vertical, 12)

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("拾音灵敏度")
                            Spacer()
                            Text("\(Int(config.vadSensitivity * 100))%")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: $config.vadSensitivity, in: 0.1...1.0)
                        HStack {
                            Text("防误触")
                            Spacer()
                            Text("更灵敏")
                        }
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    }

                    Divider().padding(.vertical, 12)

                    SettingsToggleRow(
                        title: "自动润色口语",
                        subtitle: "去口头语、自动加标点",
                        isOn: $config.autoPolish
                    )
                }
            }
        }
        .onAppear {
            inputDevices = MicCapture.listInputDevices()
        }
    }

    @ViewBuilder
    private var statusPill: some View {
        let configured = config.hasCredentials
        let label = testSucceeded == true ? "已连接" : (configured ? "已配置" : "未填写")
        let color: Color = testSucceeded == true ? .suishengAccent : (configured ? .suishengAccent : .orange)
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label).font(.caption).fontWeight(.medium).foregroundColor(color)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
        .background(color.opacity(0.12))
        .clipShape(Capsule())
    }

    private func runConnectionTest() {
        testing = true
        testStatusMessage = nil
        testSucceeded = nil
        DoubaoClient.testConnection(config: config) { result in
            testing = false
            switch result {
            case .success(let msg):
                testSucceeded = true
                testStatusMessage = msg
            case .failure(let err):
                testSucceeded = false
                testStatusMessage = err.localizedDescription
            }
        }
    }
}

// MARK: - 快捷键

/// 引用类型录制器：同时监听本地与全局 .keyDown + .flagsChanged，
/// 完美支持单按 Fn、单按 F1~F19 以及 ⌘/⌥/⌃/⇧/Fn 任意组合键，并实时显示按住的修饰键。
private final class ShortcutRecorder: ObservableObject {
    @Published var isRecording = false
    @Published var liveHint: String = "请按下快捷键…"
    @Published var statusNote: String?

    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var fnPhysicalHeld = false
    private var fnPressedAlone = false
    private var lastEventTime: TimeInterval = 0

    func toggle() {
        if isRecording {
            stop(reregister: true)
        } else {
            start()
        }
    }

    func start() {
        stop(reregister: false)
        isRecording = true
        statusNote = nil
        liveHint = "请按下快捷键…"
        fnPhysicalHeld = false
        fnPressedAlone = false
        lastEventTime = 0

        // 录制期间暂时注销全局热键，防止按原快捷键误触发开关麦克风
        HotKeyManager.shared.unregister()

        let mask: NSEvent.EventTypeMask = [.keyDown, .flagsChanged]
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self else { return event }
            let handled = self.handle(event)
            return handled ? nil : event
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            _ = self?.handle(event)
        }
    }

    func stop(reregister: Bool) {
        if let lm = localMonitor {
            NSEvent.removeMonitor(lm)
            localMonitor = nil
        }
        if let gm = globalMonitor {
            NSEvent.removeMonitor(gm)
            globalMonitor = nil
        }
        fnPhysicalHeld = false
        fnPressedAlone = false
        isRecording = false
        if reregister {
            HotKeyManager.shared.register(AppConfig.shared.toggleShortcut)
        }
    }

    deinit {
        stop(reregister: false)
    }

    private func handle(_ event: NSEvent) -> Bool {
        // 本地与全局监听器若收到同一时间戳事件，去重
        if event.timestamp == lastEventTime {
            return event.type == .keyDown
        }
        lastEventTime = event.timestamp

        if event.type == .flagsChanged {
            let isFnKey = (event.keyCode == UInt16(kVK_Function))
            let hasFn = event.modifierFlags.contains(.function)
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])

            if isFnKey {
                if hasFn {
                    fnPhysicalHeld = true
                    if mods.isEmpty {
                        fnPressedAlone = true
                        liveHint = "Fn（松开确认）"
                    } else {
                        fnPressedAlone = false
                        liveHint = formatHeldModifiers(mods, includeFn: true)
                    }
                } else {
                    fnPhysicalHeld = false
                    if fnPressedAlone && mods.isEmpty {
                        finishWith(.fnDefault)
                        return true
                    }
                    fnPressedAlone = false
                    liveHint = mods.isEmpty ? "请按下快捷键…" : formatHeldModifiers(mods, includeFn: false)
                }
            } else {
                if !mods.isEmpty {
                    fnPressedAlone = false
                }
                let text = formatHeldModifiers(mods, includeFn: fnPhysicalHeld)
                liveHint = text.isEmpty ? "请按下快捷键…" : text
            }
            return false
        }

        if event.type == .keyDown {
            fnPressedAlone = false
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])

            // Esc 取消录制
            if event.keyCode == 53 && mods.isEmpty && !fnPhysicalHeld {
                statusNote = nil
                stop(reregister: true)
                return true
            }

            if let shortcut = HotKeyShortcut.fromKeyDown(event: event, fnPhysicalHeld: fnPhysicalHeld) {
                finishWith(shortcut)
                return true
            }

            statusNote = "普通键需配合 ⌘ / ⌥ / ⌃ / Fn 组合，或单按 Fn / F1~F12"
            NSSound.beep()
            return true
        }

        return false
    }

    private func finishWith(_ shortcut: HotKeyShortcut) {
        stop(reregister: false)
        AppConfig.shared.toggleShortcut = shortcut
        if HotKeyManager.shared.lastRegisterSucceeded {
            statusNote = nil
            AppLog.shared.info("HotKey", "user recorded shortcut: \(shortcut.displayString)")
        } else {
            statusNote = "「\(shortcut.displayString)」可能被系统占用，建议换一个组合"
        }
    }

    private func formatHeldModifiers(_ mods: NSEvent.ModifierFlags, includeFn: Bool) -> String {
        var parts: [String] = []
        if includeFn { parts.append("Fn") }
        var sym = ""
        if mods.contains(.control) { sym += "⌃" }
        if mods.contains(.option)  { sym += "⌥" }
        if mods.contains(.shift)   { sym += "⇧" }
        if mods.contains(.command) { sym += "⌘" }
        if !sym.isEmpty { parts.append(sym) }
        return parts.isEmpty ? "" : "\(parts.joined(separator: " ")) …"
    }
}

private struct ShortcutsSettingsTab: View {
    @ObservedObject var config: AppConfig
    @StateObject private var recorder = ShortcutRecorder()

    var body: some View {
        SettingsCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Text("开关麦克风（暂停 / 恢复）")
                    Spacer()

                    Button {
                        recorder.toggle()
                    } label: {
                        Text(recorder.isRecording ? recorder.liveHint : config.toggleShortcut.displayString)
                            .font(.system(.body, design: .monospaced))
                            .foregroundColor(recorder.isRecording ? .suishengAccent : .primary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(
                                recorder.isRecording
                                ? Color.suishengAccent.opacity(0.14)
                                : Color.secondary.opacity(0.12)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(recorder.isRecording ? Color.suishengAccent : Color.clear, lineWidth: 1.2)
                            )
                            .cornerRadius(6)
                    }
                    .buttonStyle(.plain)

                    if config.toggleShortcut != .defaultShortcut {
                        Button("恢复 Fn") {
                            recorder.stop(reregister: false)
                            recorder.statusNote = nil
                            config.toggleShortcut = .defaultShortcut
                        }
                        .controlSize(.small)
                    }
                }

                if let note = recorder.statusNote {
                    Text(note)
                        .font(.caption)
                        .foregroundColor(.orange)
                }
            }
        }
        .onDisappear {
            if recorder.isRecording {
                recorder.stop(reregister: true)
            }
        }
    }
}

// MARK: - 权限

private struct PermissionsSettingsTab: View {
    @State private var micAuthorized = (MicCapture.authorizationStatus() == .authorized)
    @State private var imeEnabled = InputSourceManager.shared.isSuiShengEnabled()
    @State private var axGranted = AutoFocusManager.shared.isAccessibilityGranted()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PermissionRowCard(
                icon: "mic.fill",
                title: "麦克风",
                isGranted: micAuthorized,
                actionTitle: "去授权"
            ) {
                MicCapture.requestPermission { granted in
                    micAuthorized = granted
                    SessionCoordinator.shared.refreshListeningState()
                }
            }

            PermissionRowCard(
                icon: "keyboard",
                title: "随声输入法",
                isGranted: imeEnabled,
                actionTitle: "去启用"
            ) {
                if !InputSourceManager.shared.enableSuiSheng() {
                    InputSourceManager.shared.openKeyboardSettings()
                }
                imeEnabled = InputSourceManager.shared.isSuiShengEnabled()
            }

            PermissionRowCard(
                icon: "cursorarrow.click.2",
                title: "辅助功能",
                subtitle: "自动进入输入框",
                isGranted: axGranted,
                actionTitle: "去授权"
            ) {
                AutoFocusManager.shared.requestAccessibilityPermission()
                axGranted = AutoFocusManager.shared.isAccessibilityGranted()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            micAuthorized = (MicCapture.authorizationStatus() == .authorized)
            imeEnabled = InputSourceManager.shared.isSuiShengEnabled()
            axGranted = AutoFocusManager.shared.isAccessibilityGranted()
        }
    }
}

// MARK: - 关于

private struct AboutSettingsTab: View {
    var body: some View {
        SettingsCard {
            HStack(spacing: 16) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 52, height: 52)
                VStack(alignment: .leading, spacing: 4) {
                    Text("随声").font(.title3).fontWeight(.semibold)
                    Text("v0.3.7")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button("查看日志") {
                    NSWorkspace.shared.open(AppLog.logFileURL)
                }
            }
        }
    }
}

// MARK: - 基础组件

private struct SettingsToggleRow: View {
    let title: String
    var subtitle: String? = nil
    @Binding var isOn: Bool

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            Spacer()
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
        }
    }
}

private struct SettingsCard<Content: View>: View {
    var title: String? = nil
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(title)
                    .font(.caption)
                    .fontWeight(.medium)
                    .foregroundColor(.secondary)
                    .padding(.leading, 4)
            }
            content()
                .padding(.horizontal, 18)
                .padding(.vertical, 15)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .controlBackgroundColor))
                .cornerRadius(12)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.secondary.opacity(0.14), lineWidth: 1)
                )
        }
    }
}

struct PermissionRowCard: View {
    let icon: String
    let title: String
    var subtitle: String? = nil
    let isGranted: Bool
    let actionTitle: String
    let action: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(Color.secondary.opacity(0.10))
                    .frame(width: 36, height: 36)
                Image(systemName: icon)
                    .foregroundColor(.primary)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.body).fontWeight(.medium)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.caption).foregroundColor(.secondary)
                }
            }

            Spacer()

            if isGranted {
                Label("已启用", systemImage: "checkmark.circle.fill")
                    .foregroundColor(.suishengAccent)
                    .font(.subheadline)
            } else {
                Button(actionTitle, action: action)
                    .buttonStyle(.borderedProminent)
                    .tint(.suishengAccent)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 15)
        .background(Color(nsColor: .controlBackgroundColor))
        .cornerRadius(12)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.secondary.opacity(0.14), lineWidth: 1)
        )
    }
}
