import Foundation
import Carbon
import AppKit

/// 系统输入法管理器：负责检测随声输入法是否已启用、是否被选中以及按需手动切入随声
final class InputSourceManager {
    static let shared = InputSourceManager()

    private let suiShengID = AppConfig.bundleID
    private var previousSourceID: String?

    private init() {}

    /// 随声输入法是否已在系统设置中启用
    func isSuiShengEnabled() -> Bool {
        guard let source = findInputSource(id: suiShengID, includeAllInstalled: false) else {
            return false
        }
        return boolProperty(source, key: kTISPropertyInputSourceIsEnabled)
    }

    /// 当前选中的输入法是否是随声
    func isSuiShengSelected() -> Bool {
        currentInputSourceID() == suiShengID
    }

    /// 尝试通过系统 API 启用随声输入法；返回是否成功启用
    @discardableResult
    func enableSuiSheng() -> Bool {
        // 先注册 bundle（如果刚安装进 ~/Library/Input Methods）
        let appURL = Bundle.main.bundleURL
        TISRegisterInputSource(appURL as CFURL)

        if let source = findInputSource(id: suiShengID, includeAllInstalled: true) {
            let status = TISEnableInputSource(source)
            if status == noErr {
                return true
            }
        }
        return isSuiShengEnabled()
    }

    /// 打开系统设置 → 键盘设置
    func openKeyboardSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    /// 记住当前非随声输入法（仅供无辅助功能时的内部重绑兜底参考）
    func rememberCurrentIfNotSuiSheng() {
        if let currentID = currentInputSourceID(), currentID != suiShengID {
            previousSourceID = currentID
        }
    }

    /// 切换到随声输入法
    @discardableResult
    func switchToSuiSheng() -> Bool {
        rememberCurrentIfNotSuiSheng()
        guard let target = findInputSource(id: suiShengID, includeAllInstalled: false) else {
            return false
        }
        return TISSelectInputSource(target) == noErr
    }

    /// 内部快速重绑：短暂切到另一个已启用输入法再立刻切回随声，强制 macOS 向当前有光标的输入框补发 activateServer
    func bounceToForceActivation(completion: @escaping () -> Void) {
        let fallbackSource: TISInputSource? = {
            if let prevID = previousSourceID, prevID != suiShengID,
               let prev = findInputSource(id: prevID, includeAllInstalled: false) {
                return prev
            }
            return findAnyOtherEnabledKeyboardSource()
        }()

        guard let other = fallbackSource,
              let target = findInputSource(id: suiShengID, includeAllInstalled: false) else {
            completion()
            return
        }

        TISSelectInputSource(other)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
            TISSelectInputSource(target)
            completion()
        }
    }

    private func findAnyOtherEnabledKeyboardSource() -> TISInputSource? {
        let filter: [String: Any] = [
            kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String,
            kTISPropertyInputSourceIsSelectCapable as String: kCFBooleanTrue!
        ]
        guard let list = TISCreateInputSourceList(filter as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource] else {
            return nil
        }
        for src in list {
            if let id = stringProperty(src, key: kTISPropertyInputSourceID), id != suiShengID {
                return src
            }
        }
        return nil
    }

    func currentInputSourceID() -> String? {
        guard let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else {
            return nil
        }
        return stringProperty(current, key: kTISPropertyInputSourceID)
    }

    // MARK: - Carbon TIS Helpers

    private func findInputSource(id: String, includeAllInstalled: Bool) -> TISInputSource? {
        let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
        guard let list = TISCreateInputSourceList(filter, includeAllInstalled)?.takeRetainedValue() as? [TISInputSource] else {
            return nil
        }
        return list.first
    }

    private func stringProperty(_ source: TISInputSource, key: CFString) -> String? {
        guard let raw = TISGetInputSourceProperty(source, key) else { return nil }
        return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
    }

    private func boolProperty(_ source: TISInputSource, key: CFString) -> Bool {
        guard let raw = TISGetInputSourceProperty(source, key) else { return false }
        return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(raw).takeUnretainedValue())
    }
}
