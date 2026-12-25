import Cocoa
import InputMethodKit

/// 随声 macOS 输入法控制器
/// 系统只在当前存在可输入的文字光标时才会调用 activateServer，因此无需猜测光标位置。
@objc(SuiShengInputController)
final class SuiShengInputController: IMKInputController {
    private weak var currentClient: (AnyObject & IMKTextInput)?
    private var currentMarkedText: String = ""

    override func activateServer(_ sender: Any!) {
        super.activateServer(sender)
        let resolvedClient: (AnyObject & IMKTextInput)? = (sender as? (AnyObject & IMKTextInput)) ?? self.client()
        currentClient = resolvedClient
        currentMarkedText = ""
        SessionCoordinator.shared.controllerDidActivate(self)
    }

    override func deactivateServer(_ sender: Any!) {
        commitMarkedTextIfNeeded()
        SessionCoordinator.shared.controllerDidDeactivate(self)
        currentClient = nil
        super.deactivateServer(sender)
    }

    override func commitComposition(_ sender: Any!) {
        commitMarkedTextIfNeeded()
    }

    /// 显示正在识别中的文字（带下划线，可被豆包后续返回动态纠错替换）
    @discardableResult
    func updateMarkedText(_ text: String) -> Bool {
        guard let client = activeClient() else {
            AppLog.shared.warn("IMK", "updateMarkedText skipped: activeClient is nil")
            return false
        }
        if text.isEmpty && currentMarkedText.isEmpty { return true }
        currentMarkedText = text
        let attr: [NSAttributedString.Key: Any] = [
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        let attributed = NSAttributedString(string: text, attributes: attr)
        let selection = NSRange(location: (text as NSString).length, length: 0)
        let replace = NSRange(location: NSNotFound, length: NSNotFound)
        client.setMarkedText(attributed, selectionRange: selection, replacementRange: replace)
        return true
    }

    /// 正式写入已定稿的文字（下划线消失，成为正式内容）
    @discardableResult
    func commitText(_ text: String) -> Bool {
        guard let client = activeClient(), !text.isEmpty else {
            if !text.isEmpty { AppLog.shared.warn("IMK", "commitText skipped: activeClient is nil") }
            return false
        }
        currentMarkedText = ""
        let replace = NSRange(location: NSNotFound, length: NSNotFound)
        client.insertText(text, replacementRange: replace)
        AppLog.shared.info("IMK", "insertText len=\(text.count)")
        AppConfig.shared.recordWrittenCharacters(text)
        return true
    }

    /// 将当前残留的未定稿文字直接定稿写入
    func commitMarkedTextIfNeeded() {
        guard !currentMarkedText.isEmpty else { return }
        let text = currentMarkedText
        commitText(text)
    }

    /// 清空未定稿文字（不写入）
    func clearMarkedText() {
        guard let client = activeClient(), !currentMarkedText.isEmpty else { return }
        currentMarkedText = ""
        let replace = NSRange(location: NSNotFound, length: NSNotFound)
        client.setMarkedText("", selectionRange: NSRange(location: 0, length: 0), replacementRange: replace)
    }

    /// 处理键盘事件：
    /// - 回车键：先把未定稿的字正式写入，立即断开当前识别流防止延迟复写，再把回车交给目标应用（发送）
    /// - ESC：取消当前未定稿文字并断开识别流
    /// - 其他按键：定稿当前字并中断当前语音流防冲突，直接透传按键，绝不自动切走随声输入法
    override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        guard let event, event.type == .keyDown else { return false }

        // 忽略随声 DirectTextWriter 自己发出的合成键盘事件
        if event.cgEvent?.getIntegerValueField(.eventSourceUserData) == DirectTextWriter.syntheticEventTag {
            return false
        }

        let keyCode = event.keyCode
        let isReturn = (keyCode == 36 || keyCode == 76)
        let isEscape = (keyCode == 53)

        if isReturn {
            commitMarkedTextIfNeeded()
            SessionCoordinator.shared.userPressedReturn()
            return false // 让回车继续传给微信/浏览器等应用执行发送
        }

        if isEscape {
            if !currentMarkedText.isEmpty {
                clearMarkedText()
                SessionCoordinator.shared.userCanceledUtterance()
                return true
            }
            SessionCoordinator.shared.userCanceledUtterance()
            return false
        }

        // 非打字控制键（退格、删除、方向键、Tab、PageUp/Down、Home/End）直接透传给应用，
        // 中断当前语音流防止延迟包覆盖刚删改的字，且绝不切走输入法
        let nonTypingKeyCodes: Set<UInt16> = [
            48,  // Tab
            51,  // Backspace / Delete
            115, // Home
            116, // Page Up
            117, // Forward Delete
            119, // End
            121, // Page Down
            123, 124, 125, 126 // Left, Right, Down, Up
        ]
        if nonTypingKeyCodes.contains(keyCode) {
            commitMarkedTextIfNeeded()
            SessionCoordinator.shared.userEditedText()
            return false
        }

        // 敲空格/字母/数字/标点（不带 Cmd/Ctrl/Opt 修饰键）时，定稿当前字并中断当前语音流，
        // 直接把按键交给应用，绝不切走随声输入法
        let mods = event.modifierFlags.intersection([.command, .control, .option])
        if mods.isEmpty, let chars = event.charactersIgnoringModifiers, !chars.isEmpty {
            let isPrintable = chars.unicodeScalars.contains { scalar in
                scalar.value >= 0x20 && scalar.value != 0x7F
            }
            if isPrintable {
                commitMarkedTextIfNeeded()
                SessionCoordinator.shared.userStartedManualTyping()
            }
        }
        return false
    }

    override func menu() -> NSMenu! {
        let menu = NSMenu(title: "随声")
        let settings = NSMenuItem(title: "随声设置…", action: #selector(openSettingsFromIMK), keyEquivalent: "")
        settings.target = self
        menu.addItem(settings)
        return menu
    }

    @objc private func openSettingsFromIMK() {
        AppDelegate.shared?.showSettings()
    }


    func confirmsInsertionPoint() -> Bool {
        guard let client = currentClient else { return false }
        let range = client.selectedRange()
        guard range.location != NSNotFound else { return false }
        var rect = NSRect.zero
        _ = client.attributes(forCharacterIndex: range.location, lineHeightRectangle: &rect)
        return rect.height > 0 && NSScreen.screens.contains { $0.frame.contains(NSPoint(x: rect.minX, y: rect.midY)) }
    }

    func hasMarkedRange() -> Bool? {
        guard !currentMarkedText.isEmpty, let client = activeClient() else { return nil }
        let range = client.markedRange()
        return range.location != NSNotFound && range.length > 0
    }

    var hasTextClient: Bool { activeClient() != nil }

    func currentBundleID() -> String {
        activeClient()?.bundleIdentifier() ?? "unknown"
    }

    private func activeClient() -> (AnyObject & IMKTextInput)? {
        if let c = currentClient { return c }
        return client()
    }
}
