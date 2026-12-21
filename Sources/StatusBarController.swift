import Cocoa
import Combine

/// 菜单栏状态图标与下拉菜单
final class StatusBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let coordinator = SessionCoordinator.shared
    private let config = AppConfig.shared
    private var cancellables = Set<AnyCancellable>()
    private var animTimer: Timer?
    private var animPhase: Int = 0
    private var isFlashingNoCursor = false

    override init() {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        updateIcon(for: coordinator.state)
        observeChanges()
    }

    private func observeChanges() {
        coordinator.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                self?.updateIcon(for: state)
            }
            .store(in: &cancellables)

        coordinator.$noCursorFlashCount
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.flashNoCursorHint()
            }
            .store(in: &cancellables)
    }

    private func flashNoCursorHint() {
        isFlashingNoCursor = true
        updateIcon(for: coordinator.state)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self else { return }
            self.isFlashingNoCursor = false
            self.updateIcon(for: self.coordinator.state)
        }
    }

    // MARK: - 图标绘制（待命 / 书写中 / 已暂停）

    private func updateIcon(for state: SuiShengState) {
        animTimer?.invalidate()
        animTimer = nil

        switch state {
        case .writing:
            animTimer = Timer.scheduledTimer(withTimeInterval: 0.16, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.animPhase = (self.animPhase + 1) % 4
                self.renderIcon(mode: .writing(phase: self.animPhase))
            }
            renderIcon(mode: .writing(phase: animPhase))
        case .startingMic, .paused, .inactiveInputSource, .sleeping:
            renderIcon(mode: .paused)
        case .standby:
            renderIcon(mode: isFlashingNoCursor ? .flashAmber : .standby)
        case .missingCredentials, .missingMicPermission, .error:
            renderIcon(mode: .warning)
        }
    }

    private enum IconMode {
        case standby
        case writing(phase: Int)
        case paused
        case warning
        case flashAmber
    }

    private func renderIcon(mode: IconMode) {
        guard let button = statusItem.button else { return }
        let size = NSSize(width: 22, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            let baseHeights: [CGFloat]
            let color: NSColor
            var drawSlash = false

            switch mode {
            case .standby:
                baseHeights = [0.30, 0.55, 0.85, 0.55, 0.35]
                // Apple 规范：isTemplate = true 的图像必须只用纯黑 + Alpha 通道，由系统在深浅模式自动着色反白
                color = .black
            case .writing(let phase):
                let wave: [[CGFloat]] = [
                    [0.35, 0.70, 0.95, 0.60, 0.45],
                    [0.55, 0.90, 0.65, 0.95, 0.50],
                    [0.40, 0.60, 0.90, 0.75, 0.65],
                    [0.65, 0.80, 0.55, 0.85, 0.40]
                ]
                baseHeights = wave[phase % wave.count]
                color = NSColor(srgbRed: 47.0 / 255.0, green: 179.0 / 255.0, blue: 104.0 / 255.0, alpha: 1.0)
            case .paused:
                baseHeights = [0.30, 0.55, 0.85, 0.55, 0.35]
                color = NSColor.black.withAlphaComponent(0.45)
                drawSlash = true
            case .warning, .flashAmber:
                baseHeights = [0.30, 0.55, 0.85, 0.55, 0.35]
                color = .systemOrange
            }

            let barW: CGFloat = 1.6
            let gap: CGFloat = 1.4
            let maxH: CGFloat = 12.0
            var x: CGFloat = 2.0

            color.setFill()
            for h in baseHeights {
                let bh = maxH * h
                let r = NSRect(x: x, y: rect.midY - bh / 2, width: barW, height: bh)
                NSBezierPath(roundedRect: r, xRadius: barW / 2, yRadius: barW / 2).fill()
                x += barW + gap
            }

            // 右侧 I 形文字光标
            let cx = x + 1.5
            let top = rect.midY + maxH / 2
            let bottom = rect.midY - maxH / 2
            let cursor = NSBezierPath()
            cursor.lineWidth = 1.3
            cursor.lineCapStyle = .round
            cursor.move(to: NSPoint(x: cx, y: bottom))
            cursor.line(to: NSPoint(x: cx, y: top))
            cursor.move(to: NSPoint(x: cx - 1.6, y: top))
            cursor.line(to: NSPoint(x: cx + 1.6, y: top))
            cursor.move(to: NSPoint(x: cx - 1.6, y: bottom))
            cursor.line(to: NSPoint(x: cx + 1.6, y: bottom))
            color.setStroke()
            cursor.stroke()

            if drawSlash {
                let slash = NSBezierPath()
                slash.lineWidth = 1.5
                slash.lineCapStyle = .round
                slash.move(to: NSPoint(x: 2.0, y: 2.5))
                slash.line(to: NSPoint(x: rect.width - 2.0, y: rect.height - 2.5))
                NSColor.black.withAlphaComponent(0.85).setStroke()
                slash.stroke()
            }

            return true
        }

        switch mode {
        case .standby, .paused:
            image.isTemplate = true
        case .writing, .warning, .flashAmber:
            image.isTemplate = false
        }

        button.image = image
        button.toolTip = "随声 · \(coordinator.state.statusText)"
    }

    // MARK: - NSMenuDelegate（极简下拉菜单）

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        // 1. 状态行（如缺权限或密钥，直接合并成一行可点击提示）
        if !InputSourceManager.shared.isSuiShengEnabled() {
            let item = NSMenuItem(title: "启用随声输入法…", action: #selector(openSettingsPermissions), keyEquivalent: "")
            item.target = self
            item.image = makeStatusDot(color: .systemOrange)
            menu.addItem(item)
        } else if config.autoFocusInputBox && !AutoFocusManager.shared.isAccessibilityGranted() {
            let item = NSMenuItem(title: "授权辅助功能…", action: #selector(openAccessibilitySettings), keyEquivalent: "")
            item.target = self
            item.image = makeStatusDot(color: .systemOrange)
            menu.addItem(item)
        } else if !config.hasCredentials {
            let item = NSMenuItem(title: "填写 API Key…", action: #selector(openSettings), keyEquivalent: "")
            item.target = self
            item.image = makeStatusDot(color: .systemOrange)
            menu.addItem(item)
        } else if coordinator.state == .inactiveInputSource {
            let item = NSMenuItem(title: "切到随声输入法（开启聆听）", action: #selector(switchToSuiSheng), keyEquivalent: "")
            item.target = self
            item.image = makeStatusDot(color: .systemGray)
            menu.addItem(item)
        } else {
            let statusRow = NSMenuItem(title: shortStatusText(for: coordinator.state), action: nil, keyEquivalent: "")
            statusRow.isEnabled = false
            statusRow.image = makeStatusDot(for: coordinator.state)
            menu.addItem(statusRow)
        }

        menu.addItem(.separator())

        // 2. 暂停 / 恢复聆听
        let basePauseTitle = coordinator.isPaused ? "恢复聆听" : "暂停聆听"
        let menuKey = config.toggleShortcut.menuKeyEquivalent
        let pauseTitle = menuKey.key.isEmpty ? "\(basePauseTitle)（\(config.toggleShortcut.displayString)）" : basePauseTitle
        let pauseItem = NSMenuItem(title: pauseTitle, action: #selector(togglePause), keyEquivalent: menuKey.key)
        pauseItem.keyEquivalentModifierMask = menuKey.modifiers
        pauseItem.target = self
        menu.addItem(pauseItem)

        // 3. 今日字数
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        let countStr = formatter.string(from: NSNumber(value: config.todayCharCount)) ?? "\(config.todayCharCount)"
        let statsItem = NSMenuItem(title: "今日 \(countStr) 字", action: nil, keyEquivalent: "")
        statsItem.isEnabled = false
        menu.addItem(statsItem)

        menu.addItem(.separator())

        // 4. 设置 & 退出
        let settingsItem = NSMenuItem(title: "设置…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let quitItem = NSMenuItem(title: "退出随声", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private func shortStatusText(for state: SuiShengState) -> String {
        state.statusText
    }

    private func makeStatusDot(for state: SuiShengState) -> NSImage {
        switch state {
        case .standby, .writing: return makeStatusDot(color: .systemGreen)
        case .startingMic, .paused, .inactiveInputSource, .sleeping: return makeStatusDot(color: .systemGray)
        case .missingCredentials, .missingMicPermission, .error: return makeStatusDot(color: .systemOrange)
        }
    }

    private func makeStatusDot(color: NSColor) -> NSImage {
        let size = NSSize(width: 8, height: 8)
        let img = NSImage(size: size, flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: rect).fill()
            return true
        }
        img.isTemplate = false
        return img
    }

    // MARK: - Actions

    @objc private func togglePause() {
        coordinator.togglePause()
    }

    @objc private func switchToSuiSheng() {
        coordinator.activateSuiShengInputSource()
    }

    @objc private func openSettings() {
        AppDelegate.shared?.showSettings()
    }

    @objc private func openSettingsPermissions() {
        AppDelegate.shared?.showSettings(tab: .permissions)
    }

    @objc private func openAccessibilitySettings() {
        AutoFocusManager.shared.requestAccessibilityPermission()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
