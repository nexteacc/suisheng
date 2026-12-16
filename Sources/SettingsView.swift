import SwiftUI
import ServiceManagement

private extension Color {
    /// 克制柔和的中浅绿（浅色 #2EA062 / 深色 #40B274，比原生荧光绿更沉稳耐看）
    static let suishengAccent = Color(nsColor: NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
            return NSColor(srgbRed: 64.0 / 255.0, green: 178.0 / 255.0, blue: 116.0 / 255.0, alpha: 1.0)
        }
        return NSColor(srgbRed: 46.0 / 255.0, green: 160.0 / 255.0, blue: 98.0 / 255.0, alpha: 1.0)
    })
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
                    case .shortcuts: ShortcutsSettingsTab()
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

private struct ShortcutsSettingsTab: View {
    var body: some View {
        SettingsCard {
            HStack {
                Text("暂停 / 恢复聆听")
                Spacer()
                Text("⌥ Space")
                    .font(.system(.body, design: .monospaced))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.secondary.opacity(0.12))
                    .cornerRadius(6)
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
                    Text("v0.3.3")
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
