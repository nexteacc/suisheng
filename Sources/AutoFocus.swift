import Foundation
import Cocoa
import ApplicationServices

final class AutoFocusManager {
    static let shared = AutoFocusManager()

    /// 已开启过 AXEnhancedUserInterface 的应用 PID 缓存，避免每次重复跨进程 IPC
    private var enhancedPIDs: Set<pid_t> = []

    private init() {
        // 避免繁忙宿主（Electron/浏览器）在跨进程 AX 查询时长时间阻塞主线程
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.03)
    }

    enum FocusVerification {
        case editable(AXUIElement)
        case securePassword
        case nonEditable(String)
        case unavailable
    }

    /// 是否已获得「辅助功能」权限
    func isAccessibilityGranted() -> Bool {
        AXIsProcessTrusted()
    }

    /// 弹出系统「辅助功能」授权提示并打开对应设置页
    func requestAccessibilityPermission() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
    func ensureEnhancedAccessibility(for pid: pid_t) {
        guard isAccessibilityGranted(), !enhancedPIDs.contains(pid) else { return }
        if enhancedPIDs.count > 64 { enhancedPIDs.removeAll(keepingCapacity: true) }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.03)
        AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        enhancedPIDs.insert(pid)
    }

    func verifyCurrentFocus() -> FocusVerification {
        guard isAccessibilityGranted() else { return .unavailable }
        let sysWide = AXUIElementCreateSystemWide()
        guard let focused = copyElementAttribute(sysWide, attribute: kAXFocusedUIElementAttribute as String) else {
            return .unavailable
        }
        if isSecurePasswordField(focused) {
            return .securePassword
        }
        if isEditableTextElement(focused) {
            return .editable(focused)
        }
        let role = stringAttribute(focused, attribute: kAXRoleAttribute as String) ?? "unknown"
        return .nonEditable(role)
    }

    func hasSecureFocus() -> Bool {
        guard isAccessibilityGranted(),
              let current = copyElementAttribute(AXUIElementCreateSystemWide(), attribute: kAXFocusedUIElementAttribute as String) else { return false }
        return isSecurePasswordField(current)
    }

    func stillFocused(_ field: AXUIElement) -> Bool {
        guard let current = copyElementAttribute(AXUIElementCreateSystemWide(), attribute: kAXFocusedUIElementAttribute as String) else { return false }
        return CFEqual(field, current) && !isSecurePasswordField(current)
    }

    private func isSecurePasswordField(_ el: AXUIElement) -> Bool {
        let role = stringAttribute(el, attribute: kAXRoleAttribute as String) ?? ""
        let subrole = stringAttribute(el, attribute: kAXSubroleAttribute as String) ?? ""
        return role == "AXSecureTextField" || subrole == "AXSecureTextField"
    }

    private func isEditableTextElement(_ el: AXUIElement, knownRole: String? = nil) -> Bool {
        // 单次读取 role + subrole，既跳过密码框又避免重复 AX IPC
        let role = knownRole ?? stringAttribute(el, attribute: kAXRoleAttribute as String) ?? ""
        if role == "AXSecureTextField" { return false }
        let subrole = stringAttribute(el, attribute: kAXSubroleAttribute as String) ?? ""
        if subrole == "AXSecureTextField" { return false }

        if let enabled = boolAttribute(el, attribute: kAXEnabledAttribute as String), !enabled {
            return false
        }
        let textRoles: Set<String> = [
            kAXTextAreaRole as String,
            kAXTextFieldRole as String,
            kAXComboBoxRole as String,
            "AXSearchField"
        ]
        if textRoles.contains(role) {
            // 注意：Chromium/浏览器（如 Polar）的地址栏与网页输入框常返回 AXValue settable=false，
            // 不能因此误判为不可编辑；仅当明确声明 AXEditable == false 时才视为只读。
            if let explicitEditable = boolAttribute(el, attribute: "AXEditable"), !explicitEditable {
                return false
            }
            return true
        }
        if boolAttribute(el, attribute: "AXEditable") == true {
            return true
        }
        return false
    }

    // MARK: - AX Attribute Helpers

    private func copyElementAttribute(_ el: AXUIElement, attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attribute as CFString, &value) == .success,
              let v = value, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    private func stringAttribute(_ el: AXUIElement, attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private func boolAttribute(_ el: AXUIElement, attribute: String) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attribute as CFString, &value) == .success else { return nil }
        return (value as? NSNumber)?.boolValue
    }

}
