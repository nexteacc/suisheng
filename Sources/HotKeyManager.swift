import Foundation
import Carbon
import AppKit

/// 全局快捷键描述（支持单独功能键 F1~F19，或带 ⌘/⌥/⌃ 修饰键的任意组合）
struct HotKeyShortcut: Equatable {
    let keyCode: UInt32
    let carbonModifiers: UInt32

    /// 默认快捷键：F1（单键即可暂停/恢复麦克风聆听）
    static let defaultShortcut = HotKeyShortcut(keyCode: UInt32(kVK_F1), carbonModifiers: 0)

    static let functionKeyCodes: Set<UInt16> = [
        UInt16(kVK_F1), UInt16(kVK_F2), UInt16(kVK_F3), UInt16(kVK_F4),
        UInt16(kVK_F5), UInt16(kVK_F6), UInt16(kVK_F7), UInt16(kVK_F8),
        UInt16(kVK_F9), UInt16(kVK_F10), UInt16(kVK_F11), UInt16(kVK_F12),
        UInt16(kVK_F13), UInt16(kVK_F14), UInt16(kVK_F15), UInt16(kVK_F16),
        UInt16(kVK_F17), UInt16(kVK_F18), UInt16(kVK_F19)
    ]

    static func isFunctionKey(_ keyCode: UInt16) -> Bool {
        functionKeyCodes.contains(keyCode)
    }

    /// 从 NSEvent 录制快捷键；普通按键要求至少带 ⌘ / ⌥ / ⌃，功能键（F1~F19）允许单键
    static func from(event: NSEvent) -> HotKeyShortcut? {
        let code = event.keyCode
        // 忽略纯修饰键本身
        let modifierOnlyKeyCodes: Set<UInt16> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]
        if modifierOnlyKeyCodes.contains(code) { return nil }

        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        var carbonMods: UInt32 = 0
        if flags.contains(.command) { carbonMods |= UInt32(cmdKey) }
        if flags.contains(.option)  { carbonMods |= UInt32(optionKey) }
        if flags.contains(.control) { carbonMods |= UInt32(controlKey) }
        if flags.contains(.shift)   { carbonMods |= UInt32(shiftKey) }

        if isFunctionKey(code) {
            return HotKeyShortcut(keyCode: UInt32(code), carbonModifiers: carbonMods)
        }

        // 非功能键必须带有 ⌘、⌥ 或 ⌃，避免误占普通打字键
        let hasPrimaryMod = flags.contains(.command) || flags.contains(.option) || flags.contains(.control)
        guard hasPrimaryMod else { return nil }
        return HotKeyShortcut(keyCode: UInt32(code), carbonModifiers: carbonMods)
    }

    var displayString: String {
        var parts = ""
        if (carbonModifiers & UInt32(controlKey)) != 0 { parts += "⌃" }
        if (carbonModifiers & UInt32(optionKey)) != 0  { parts += "⌥" }
        if (carbonModifiers & UInt32(shiftKey)) != 0   { parts += "⇧" }
        if (carbonModifiers & UInt32(cmdKey)) != 0     { parts += "⌘" }
        let keyName = Self.keyCodeName(UInt16(keyCode))
        return parts.isEmpty ? keyName : "\(parts) \(keyName)"
    }

    var menuKeyEquivalent: (key: String, modifiers: NSEvent.ModifierFlags) {
        var mods: NSEvent.ModifierFlags = []
        if (carbonModifiers & UInt32(controlKey)) != 0 { mods.insert(.control) }
        if (carbonModifiers & UInt32(optionKey)) != 0  { mods.insert(.option) }
        if (carbonModifiers & UInt32(shiftKey)) != 0   { mods.insert(.shift) }
        if (carbonModifiers & UInt32(cmdKey)) != 0     { mods.insert(.command) }
        return (Self.menuKeyChar(UInt16(keyCode)), mods)
    }

    private static func menuKeyChar(_ code: UInt16) -> String {
        switch Int(code) {
        case kVK_F1:  return String(UnicodeScalar(NSF1FunctionKey)!)
        case kVK_F2:  return String(UnicodeScalar(NSF2FunctionKey)!)
        case kVK_F3:  return String(UnicodeScalar(NSF3FunctionKey)!)
        case kVK_F4:  return String(UnicodeScalar(NSF4FunctionKey)!)
        case kVK_F5:  return String(UnicodeScalar(NSF5FunctionKey)!)
        case kVK_F6:  return String(UnicodeScalar(NSF6FunctionKey)!)
        case kVK_F7:  return String(UnicodeScalar(NSF7FunctionKey)!)
        case kVK_F8:  return String(UnicodeScalar(NSF8FunctionKey)!)
        case kVK_F9:  return String(UnicodeScalar(NSF9FunctionKey)!)
        case kVK_F10: return String(UnicodeScalar(NSF10FunctionKey)!)
        case kVK_F11: return String(UnicodeScalar(NSF11FunctionKey)!)
        case kVK_F12: return String(UnicodeScalar(NSF12FunctionKey)!)
        case kVK_Space: return " "
        default:
            let name = keyCodeName(code)
            return name.count == 1 ? name.lowercased() : ""
        }
    }

    static func keyCodeName(_ code: UInt16) -> String {
        switch Int(code) {
        case kVK_F1: return "F1"
        case kVK_F2: return "F2"
        case kVK_F3: return "F3"
        case kVK_F4: return "F4"
        case kVK_F5: return "F5"
        case kVK_F6: return "F6"
        case kVK_F7: return "F7"
        case kVK_F8: return "F8"
        case kVK_F9: return "F9"
        case kVK_F10: return "F10"
        case kVK_F11: return "F11"
        case kVK_F12: return "F12"
        case kVK_F13: return "F13"
        case kVK_F14: return "F14"
        case kVK_F15: return "F15"
        case kVK_F16: return "F16"
        case kVK_F17: return "F17"
        case kVK_F18: return "F18"
        case kVK_F19: return "F19"
        case kVK_Space: return "Space"
        case kVK_Return: return "Return"
        case kVK_Tab: return "Tab"
        case kVK_Delete: return "⌫"
        case kVK_Escape: return "Esc"
        case kVK_ANSI_A: return "A"
        case kVK_ANSI_B: return "B"
        case kVK_ANSI_C: return "C"
        case kVK_ANSI_D: return "D"
        case kVK_ANSI_E: return "E"
        case kVK_ANSI_F: return "F"
        case kVK_ANSI_G: return "G"
        case kVK_ANSI_H: return "H"
        case kVK_ANSI_I: return "I"
        case kVK_ANSI_J: return "J"
        case kVK_ANSI_K: return "K"
        case kVK_ANSI_L: return "L"
        case kVK_ANSI_M: return "M"
        case kVK_ANSI_N: return "N"
        case kVK_ANSI_O: return "O"
        case kVK_ANSI_P: return "P"
        case kVK_ANSI_Q: return "Q"
        case kVK_ANSI_R: return "R"
        case kVK_ANSI_S: return "S"
        case kVK_ANSI_T: return "T"
        case kVK_ANSI_U: return "U"
        case kVK_ANSI_V: return "V"
        case kVK_ANSI_W: return "W"
        case kVK_ANSI_X: return "X"
        case kVK_ANSI_Y: return "Y"
        case kVK_ANSI_Z: return "Z"
        case kVK_ANSI_0: return "0"
        case kVK_ANSI_1: return "1"
        case kVK_ANSI_2: return "2"
        case kVK_ANSI_3: return "3"
        case kVK_ANSI_4: return "4"
        case kVK_ANSI_5: return "5"
        case kVK_ANSI_6: return "6"
        case kVK_ANSI_7: return "7"
        case kVK_ANSI_8: return "8"
        case kVK_ANSI_9: return "9"
        case kVK_ANSI_Minus: return "-"
        case kVK_ANSI_Equal: return "="
        case kVK_ANSI_LeftBracket: return "["
        case kVK_ANSI_RightBracket: return "]"
        case kVK_ANSI_Semicolon: return ";"
        case kVK_ANSI_Quote: return "'"
        case kVK_ANSI_Comma: return ","
        case kVK_ANSI_Period: return "."
        case kVK_ANSI_Slash: return "/"
        case kVK_ANSI_Backslash: return "\\"
        case kVK_ANSI_Grave: return "`"
        default: return "Key(\(code))"
        }
    }
}

/// 全局快捷键管理（Carbon RegisterEventHotKey，无需辅助功能权限）
/// 默认：F1 切换暂停/恢复聆听，支持用户自定义
final class HotKeyManager {
    static let shared = HotKeyManager()

    var onTogglePause: (() -> Void)?

    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?

    private init() {}

    func registerDefaultHotKey() {
        register(AppConfig.shared.toggleShortcut)
    }

    @discardableResult
    func register(_ shortcut: HotKeyShortcut) -> Bool {
        unregister()

        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, userData in
                guard let userData else { return noErr }
                let manager = Unmanaged<HotKeyManager>.fromOpaque(userData).takeUnretainedValue()
                DispatchQueue.main.async {
                    manager.onTogglePause?()
                }
                return noErr
            },
            1,
            &eventSpec,
            selfPtr,
            &eventHandlerRef
        )

        let hotKeyID = EventHotKeyID(signature: OSType(0x53554953), id: 1) // 'SUIS'
        let status = RegisterEventHotKey(
            shortcut.keyCode,
            shortcut.carbonModifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        if status == noErr {
            AppLog.shared.info("HotKey", "registered \(shortcut.displayString) (code=\(shortcut.keyCode) mods=\(shortcut.carbonModifiers))")
            return true
        } else {
            AppLog.shared.warn("HotKey", "register failed status=\(status) for \(shortcut.displayString)")
            return false
        }
    }

    func unregister() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
    }
}
