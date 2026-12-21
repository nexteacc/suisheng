import Foundation
import Combine

/// 随声全局配置与凭证管理
/// 凭证读取优先级：设置窗口保存的值（UserDefaults） > ~/Library/Application Support/SuiSheng/suisheng.env > 进程环境变量
final class AppConfig: ObservableObject {
    static let shared = AppConfig()

    static let bundleID = "com.sheng.inputmethod.SuiSheng"
    static let connectionName = "SuiSheng_Connection"
    static let defaultEndpoint = "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async"
    static let defaultResourceID = "volc.seedasr.sauc.duration"

    private let defaults = UserDefaults.standard
    private var envValues: [String: String] = [:]

    // MARK: - 豆包 2.0 凭证（仅新版单密钥 X-Api-Key，默认留空）
    @Published var apiKey: String {
        didSet { defaults.set(apiKey, forKey: Keys.apiKey) }
    }

    // MARK: - 聆听与写入选项
    /// 语音检测灵敏度 0.0（最不灵敏）~ 1.0（最灵敏）
    @Published var vadSensitivity: Double {
        didSet { defaults.set(vadSensitivity, forKey: Keys.vadSensitivity) }
    }
    /// 自动润色口语（同时开启去口头语 enable_ddc 与自动标点 enable_punc）
    @Published var autoPolish: Bool {
        didSet { defaults.set(autoPolish, forKey: Keys.autoPolish) }
    }
    /// 外放音乐/视频回声消除（CoreAudio Process Tap + SpeexDSP AEC）
    @Published var echoCancellationEnabled: Bool {
        didSet { defaults.set(echoCancellationEnabled, forKey: Keys.echoCancellationEnabled) }
    }
    /// 选中的麦克风 UID（空字符串表示跟随系统默认）
    @Published var selectedMicrophoneUID: String {
        didSet { defaults.set(selectedMicrophoneUID, forKey: Keys.selectedMicrophoneUID) }
    }
    /// 无光标时自动定位当前窗口输入框并放入光标（需辅助功能权限）
    @Published var autoFocusInputBox: Bool {
        didSet { defaults.set(autoFocusInputBox, forKey: Keys.autoFocusInputBox) }
    }
    /// 暂停/恢复麦克风聆听的全局快捷键（默认 Fn，可自定义单按 Fn/⌥/⌘/⌃、F1~F19 或任意组合键）
    @Published var toggleShortcut: HotKeyShortcut {
        didSet {
            defaults.set(toggleShortcut.kind.rawValue, forKey: Keys.toggleShortcutKind)
            defaults.set(Int(toggleShortcut.keyCode), forKey: Keys.toggleShortcutKeyCode)
            defaults.set(Int(toggleShortcut.carbonModifiers), forKey: Keys.toggleShortcutModifiers)
            defaults.set(toggleShortcut.usesFnModifier, forKey: Keys.toggleShortcutUsesFnMod)
            HotKeyManager.shared.register(toggleShortcut)
        }
    }
    /// 静默 6 秒自动断开豆包连接（省钱、不传静音）
    let idleReturnSeconds: Double = 6.0
    /// 是否已完成首次引导
    @Published var onboardingCompleted: Bool {
        didSet { defaults.set(onboardingCompleted, forKey: Keys.onboardingCompleted) }
    }
    /// 今日已写入字数
    @Published var todayCharCount: Int {
        didSet {
            defaults.set(todayCharCount, forKey: Keys.todayCharCount)
            defaults.set(Self.todayKey(), forKey: Keys.todayCharDate)
        }
    }

    static var supportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("SuiSheng", isDirectory: true)
    }

    static var envFileURL: URL {
        supportDirectory.appendingPathComponent("suisheng.env")
    }

    private enum Keys {
        static let apiKey = "doubao.apiKey"
        static let vadSensitivity = "listen.vadSensitivity"
        static let autoPolish = "write.autoPolish"
        static let echoCancellationEnabled = "listen.echoCancellationEnabled"
        static let selectedMicrophoneUID = "listen.selectedMicrophoneUID"
        static let autoFocusInputBox = "general.autoFocusInputBox"
        static let toggleShortcutKind = "shortcut.toggleKind"
        static let toggleShortcutKeyCode = "shortcut.toggleKeyCode"
        static let toggleShortcutModifiers = "shortcut.toggleModifiers"
        static let toggleShortcutUsesFnMod = "shortcut.toggleUsesFnMod"
        static let onboardingCompleted = "general.onboardingCompleted"
        static let todayCharCount = "stats.todayCharCount"
        static let todayCharDate = "stats.todayCharDate"
    }

    private init() {
        self.envValues = Self.loadEnvFile(at: Self.envFileURL)

        self.apiKey = defaults.string(forKey: Keys.apiKey) ?? ""

        self.vadSensitivity = defaults.object(forKey: Keys.vadSensitivity) as? Double ?? 0.65
        self.autoPolish = defaults.object(forKey: Keys.autoPolish) as? Bool ?? true
        self.echoCancellationEnabled = defaults.object(forKey: Keys.echoCancellationEnabled) as? Bool ?? true
        self.selectedMicrophoneUID = defaults.string(forKey: Keys.selectedMicrophoneUID) ?? ""
        self.autoFocusInputBox = defaults.object(forKey: Keys.autoFocusInputBox) as? Bool ?? true
        if let kindRaw = defaults.string(forKey: Keys.toggleShortcutKind),
           let kind = HotKeyShortcut.Kind(rawValue: kindRaw),
           let savedCode = defaults.object(forKey: Keys.toggleShortcutKeyCode) as? Int,
           let savedMods = defaults.object(forKey: Keys.toggleShortcutModifiers) as? Int {
            let usesFnMod = defaults.bool(forKey: Keys.toggleShortcutUsesFnMod)
            self.toggleShortcut = HotKeyShortcut(
                kind: kind,
                keyCode: UInt32(savedCode),
                carbonModifiers: UInt32(savedMods),
                usesFnModifier: usesFnMod
            )
        } else {
            self.toggleShortcut = .defaultShortcut
        }
        self.onboardingCompleted = defaults.bool(forKey: Keys.onboardingCompleted)

        let savedDate = defaults.string(forKey: Keys.todayCharDate)
        if savedDate == Self.todayKey() {
            self.todayCharCount = defaults.integer(forKey: Keys.todayCharCount)
        } else {
            self.todayCharCount = 0
        }
    }

    /// 如果 Application Support 下还没有 suisheng.env，则复制一份空模板
    func ensureEnvFileExists() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: Self.envFileURL.path) {
            try? fm.createDirectory(at: Self.supportDirectory, withIntermediateDirectories: true)
            if let template = Bundle.main.url(forResource: "suisheng.env", withExtension: "example") {
                try? fm.copyItem(at: template, to: Self.envFileURL)
            } else {
                let defaultContent = """
                # 随声 · 豆包语音 2.0 密钥（留空即可，之后再填）
                DOUBAO_API_KEY=
                """
                try? defaultContent.write(to: Self.envFileURL, atomically: true, encoding: .utf8)
            }
        }
    }

    // MARK: - 生效值（按优先级合并）

    private func resolve(uiValue: String, envKey: String) -> String {
        let trimmedUI = uiValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedUI.isEmpty { return trimmedUI }
        if let fileVal = envValues[envKey]?.trimmingCharacters(in: .whitespacesAndNewlines), !fileVal.isEmpty {
            return fileVal
        }
        if let procVal = ProcessInfo.processInfo.environment[envKey]?.trimmingCharacters(in: .whitespacesAndNewlines), !procVal.isEmpty {
            return procVal
        }
        return ""
    }

    var effectiveAPIKey: String { resolve(uiValue: apiKey, envKey: "DOUBAO_API_KEY") }

    var effectiveResourceID: String {
        let val = resolve(uiValue: "", envKey: "DOUBAO_RESOURCE_ID")
        return val.isEmpty ? Self.defaultResourceID : val
    }

    var effectiveEndpoint: String {
        let val = resolve(uiValue: "", envKey: "DOUBAO_ASR_ENDPOINT")
        return val.isEmpty ? Self.defaultEndpoint : val
    }

    /// 是否已经配置了豆包 API Key
    var hasCredentials: Bool {
        !effectiveAPIKey.isEmpty
    }

    func recordWrittenCharacters(_ text: String) {
        let count = text.count
        guard count > 0 else { return }
        DispatchQueue.main.async {
            if self.defaults.string(forKey: Keys.todayCharDate) != Self.todayKey() {
                self.todayCharCount = count
            } else {
                self.todayCharCount += count
            }
        }
    }

    func resetTodayCount() {
        todayCharCount = 0
    }

    // MARK: - Env 解析器（可供自检测试）

    static func parseEnvContent(_ content: String) -> [String: String] {
        var result: [String: String] = [:]
        for rawLine in content.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let eqIdx = line.firstIndex(of: "=") else { continue }
            let key = line[..<eqIdx].trimmingCharacters(in: .whitespaces)
            var val = line[line.index(after: eqIdx)...].trimmingCharacters(in: .whitespaces)
            if (val.hasPrefix("\"") && val.hasSuffix("\"") && val.count >= 2) ||
               (val.hasPrefix("'") && val.hasSuffix("'") && val.count >= 2) {
                val = String(val.dropFirst().dropLast())
            }
            if !key.isEmpty {
                result[key] = val
            }
        }
        return result
    }

    static func loadEnvFile(at url: URL) -> [String: String] {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        return parseEnvContent(content)
    }

    private static func todayKey() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date())
    }
}
