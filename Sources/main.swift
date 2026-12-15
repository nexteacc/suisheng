import Cocoa
import SwiftUI
import InputMethodKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    static weak var shared: AppDelegate?

    private var server: IMKServer?
    private var statusBar: StatusBarController?
    private var settingsWindow: NSWindow?
    private var onboardingWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self
        setupMainMenu()

        let bundleID = Bundle.main.bundleIdentifier ?? AppConfig.bundleID
        self.server = IMKServer(name: AppConfig.connectionName, bundleIdentifier: bundleID)
        self.statusBar = StatusBarController()

        SessionCoordinator.shared.start()

        let forceOnboarding = CommandLine.arguments.contains("--onboarding")
        if forceOnboarding || !AppConfig.shared.onboardingCompleted {
            showOnboarding()
        } else if MicCapture.authorizationStatus() != .authorized || !AutoFocusManager.shared.isAccessibilityGranted() {
            // 启动时如果缺少麦克风或辅助功能权限，直接打开「设置 → 权限」页，避免静默无权限
            showSettings(tab: .permissions)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        SessionCoordinator.shared.stop()
    }

    /// 配置标准编辑菜单，让设置窗口的输入框支持 ⌘C / ⌘V / ⌘X / ⌘A / ⌘Z
    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "退出随声", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        NSApp.mainMenu = mainMenu
    }

    func showSettings(tab: SettingsTab? = nil) {
        if let tab {
            SettingsNavigationState.shared.selectedTab = tab
        } else if !AppConfig.shared.hasCredentials {
            SettingsNavigationState.shared.selectedTab = .speech
        }
        if let win = settingsWindow {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let hosting = NSHostingController(rootView: SettingsView())
        let win = NSWindow(contentViewController: hosting)
        win.title = "随声 设置"
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        win.setContentSize(NSSize(width: 740, height: 500))
        win.center()
        win.isReleasedWhenClosed = false
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.settingsWindow = win
    }

    func showOnboarding() {
        if let win = onboardingWindow {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let view = OnboardingView { [weak self] in
            self?.onboardingWindow?.close()
            self?.onboardingWindow = nil
        }
        let hosting = NSHostingController(rootView: view)
        let win = NSWindow(contentViewController: hosting)
        win.title = "欢迎使用随声"
        win.styleMask = [.titled, .closable]
        win.center()
        win.isReleasedWhenClosed = false
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.onboardingWindow = win
    }
}

// MARK: - 入口

if CommandLine.arguments.contains("--self-test") {
    exit(SelfTestRunner.runAll())
}

// 严格单实例保护：防止手动 open 与 macOS IMK 同时拉起两个进程，导致一个占麦克风、另一个占输入法通道
let myPID = ProcessInfo.processInfo.processIdentifier
let bundleID = Bundle.main.bundleIdentifier ?? AppConfig.bundleID
let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
    .filter { $0.processIdentifier != myPID }
if !others.isEmpty {
    AppLog.shared.info("Core", "duplicate instance exiting (existing pids=\(others.map { $0.processIdentifier }))")
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
