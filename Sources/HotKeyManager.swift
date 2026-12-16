import Foundation
import Carbon
import AppKit
import CoreGraphics

/// 全局快捷键描述：
/// - singleModifier：单按并松开单个物理修饰键（Fn、左/右 Option、左/右 Command、左/右 Control）
/// - functionKey：单按或带修饰键的功能键（F1~F19）
/// - combo：任意修饰键（⌘/⌥/⌃/⇧/Fn）+ 主键组合（例如 ⌥ Space、⌥ A、⇧ Space、⌘⇧S、Fn Space）
struct HotKeyShortcut: Equatable {
    enum Kind: String, Equatable {
        case singleModifier
        case functionKey
        case combo
    }

    let kind: Kind
    /// Carbon 虚拟键码（singleModifier 时为物理修饰键码，如 63=Fn, 58=左⌥, 61=右⌥）
    let keyCode: UInt32
    /// Carbon 修饰键掩码（cmdKey / optionKey / controlKey / shiftKey）
    let carbonModifiers: UInt32
    /// 是否包含物理 Fn 修饰键（例如 Fn + Space）
    let usesFnModifier: Bool

    /// 默认快捷键：单按 Fn 键开关麦克风
    static let fnDefault = HotKeyShortcut(
        kind: .singleModifier,
        keyCode: UInt32(kVK_Function),
        carbonModifiers: 0,
        usesFnModifier: false
    )

    static let defaultShortcut = fnDefault

    /// 允许作为「单按触发」的物理修饰键（故意排除 Shift，避免打字切换大小写/中英文时频繁误触）
    static let singleModifierKeyCodes: Set<UInt16> = [
        UInt16(kVK_Function),      // 63: Fn / 🌐
        UInt16(kVK_Option),        // 58: 左 Option
        UInt16(kVK_RightOption),   // 61: 右 Option
        UInt16(kVK_Command),       // 55: 左 Command
        UInt16(kVK_RightCommand),  // 54: 右 Command
        UInt16(kVK_Control),       // 59: 左 Control
        UInt16(kVK_RightControl)   // 62: 右 Control
    ]

    static let allModifierKeyCodes: Set<UInt16> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]

    static let functionKeyCodes: Set<UInt16> = [
        UInt16(kVK_F1), UInt16(kVK_F2), UInt16(kVK_F3), UInt16(kVK_F4),
        UInt16(kVK_F5), UInt16(kVK_F6), UInt16(kVK_F7), UInt16(kVK_F8),
        UInt16(kVK_F9), UInt16(kVK_F10), UInt16(kVK_F11), UInt16(kVK_F12),
        UInt16(kVK_F13), UInt16(kVK_F14), UInt16(kVK_F15), UInt16(kVK_F16),
        UInt16(kVK_F17), UInt16(kVK_F18), UInt16(kVK_F19)
    ]

    static func singleModifier(_ keyCode: UInt16) -> HotKeyShortcut {
        HotKeyShortcut(kind: .singleModifier, keyCode: UInt32(keyCode), carbonModifiers: 0, usesFnModifier: false)
    }

    static func isFunctionKey(_ keyCode: UInt16) -> Bool {
        functionKeyCodes.contains(keyCode)
    }

    static func isSupportedSingleModifier(_ keyCode: UInt16) -> Bool {
        singleModifierKeyCodes.contains(keyCode)
    }

    /// 单个修饰键对应的 NSEvent 标志位
    static func modifierFlag(forSingleKeyCode code: UInt16) -> NSEvent.ModifierFlags? {
        switch Int(code) {
        case kVK_Function: return .function
        case kVK_Option, kVK_RightOption: return .option
        case kVK_Command, kVK_RightCommand: return .command
        case kVK_Control, kVK_RightControl: return .control
        default: return nil
        }
    }

    /// 单个修饰键对应的 CGEventFlags 掩码
    static func cgFlag(forSingleKeyCode code: UInt16) -> CGEventFlags? {
        switch Int(code) {
        case kVK_Function: return .maskSecondaryFn
        case kVK_Option, kVK_RightOption: return .maskAlternate
        case kVK_Command, kVK_RightCommand: return .maskCommand
        case kVK_Control, kVK_RightControl: return .maskControl
        default: return nil
        }
    }

    /// 从 CGEvent（或 NSEvent）的 keyDown 构造组合键或功能键：
    /// - F1~F19 允许单键或带任意修饰键
    /// - 普通键允许带 ⌘ / ⌥ / ⌃ / ⇧ / 物理 Fn 任一修饰键组合
    static func fromKeyDown(keyCode: UInt16, cocoaMods: NSEvent.ModifierFlags, fnPhysicalHeld: Bool) -> HotKeyShortcut? {
        if allModifierKeyCodes.contains(keyCode) { return nil }

        let mods = cocoaMods.intersection([.command, .option, .control, .shift])
        var carbonMods: UInt32 = 0
        if mods.contains(.command) { carbonMods |= UInt32(cmdKey) }
        if mods.contains(.option)  { carbonMods |= UInt32(optionKey) }
        if mods.contains(.control) { carbonMods |= UInt32(controlKey) }
        if mods.contains(.shift)   { carbonMods |= UInt32(shiftKey) }

        if isFunctionKey(keyCode) {
            return HotKeyShortcut(
                kind: .functionKey,
                keyCode: UInt32(keyCode),
                carbonModifiers: carbonMods,
                usesFnModifier: false
            )
        }

        let hasAnyMod = !mods.isEmpty || fnPhysicalHeld
        guard hasAnyMod else { return nil }

        return HotKeyShortcut(
            kind: .combo,
            keyCode: UInt32(keyCode),
            carbonModifiers: carbonMods,
            usesFnModifier: fnPhysicalHeld
        )
    }

    var displayString: String {
        if kind == .singleModifier {
            return Self.singleModifierName(UInt16(keyCode))
        }
        var parts: [String] = []
        if usesFnModifier { parts.append("Fn") }
        var sym = ""
        if (carbonModifiers & UInt32(controlKey)) != 0 { sym += "⌃" }
        if (carbonModifiers & UInt32(optionKey)) != 0  { sym += "⌥" }
        if (carbonModifiers & UInt32(shiftKey)) != 0   { sym += "⇧" }
        if (carbonModifiers & UInt32(cmdKey)) != 0     { sym += "⌘" }
        if !sym.isEmpty { parts.append(sym) }
        parts.append(Self.keyCodeName(UInt16(keyCode)))
        return parts.joined(separator: " ")
    }

    var menuKeyEquivalent: (key: String, modifiers: NSEvent.ModifierFlags) {
        if kind == .singleModifier || usesFnModifier {
            return ("", [])
        }
        return (Self.menuKeyChar(UInt16(keyCode)), cocoaModifiers)
    }

    var cocoaModifiers: NSEvent.ModifierFlags {
        var mods: NSEvent.ModifierFlags = []
        if (carbonModifiers & UInt32(controlKey)) != 0 { mods.insert(.control) }
        if (carbonModifiers & UInt32(optionKey)) != 0  { mods.insert(.option) }
        if (carbonModifiers & UInt32(shiftKey)) != 0   { mods.insert(.shift) }
        if (carbonModifiers & UInt32(cmdKey)) != 0     { mods.insert(.command) }
        return mods
    }

    static func singleModifierName(_ code: UInt16) -> String {
        switch Int(code) {
        case kVK_Function:     return "Fn"
        case kVK_Option:       return "左 ⌥"
        case kVK_RightOption:  return "右 ⌥"
        case kVK_Command:      return "左 ⌘"
        case kVK_RightCommand: return "右 ⌘"
        case kVK_Control:      return "左 ⌃"
        case kVK_RightControl: return "右 ⌃"
        default:               return keyCodeName(code)
        }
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
        case kVK_Function: return "Fn"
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
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_DownArrow: return "↓"
        case kVK_UpArrow: return "↑"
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

/// 全局快捷键管理：
/// - 单按修饰键（Fn / 左⌥ / 右⌥ / 左⌘ / 右⌘ / 左⌃ / 右⌃）或 Fn 组合键：
///   通过 NSEvent 全局 + 本地事件监听精准识别单按松开，绝不误触组合键
/// - 其他标准组合键与 F1~F19：通过 Carbon RegisterEventHotKey 全局注册并拦截
final class HotKeyManager {
    static let shared = HotKeyManager()

    var onTogglePause: (() -> Void)?
    private(set) var lastRegisterSucceeded = true

    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var activeShortcut: HotKeyShortcut = .defaultShortcut

    // 单按修饰键检测状态
    private var modDownAt: Date?
    private var modCombinedWithOther = false
    private var fnPhysicalHeld = false
    private var lastTriggerTime: Date = .distantPast

    private init() {}

    func registerDefaultHotKey() {
        register(AppConfig.shared.toggleShortcut)
    }

    @discardableResult
    func register(_ shortcut: HotKeyShortcut) -> Bool {
        unregister()
        activeShortcut = shortcut

        if shortcut.kind == .singleModifier || shortcut.usesFnModifier {
            installMonitor(for: shortcut)
            lastRegisterSucceeded = true
            AppLog.shared.info("HotKey", "registered \(shortcut.displayString) (kind=\(shortcut.kind.rawValue) code=\(shortcut.keyCode))")
            return true
        }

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
                    manager.fireToggle()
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
            lastRegisterSucceeded = true
            AppLog.shared.info("HotKey", "registered \(shortcut.displayString) (carbon code=\(shortcut.keyCode) mods=\(shortcut.carbonModifiers))")
            return true
        } else {
            lastRegisterSucceeded = false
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
        if let gm = globalMonitor {
            NSEvent.removeMonitor(gm)
            globalMonitor = nil
        }
        if let lm = localMonitor {
            NSEvent.removeMonitor(lm)
            localMonitor = nil
        }
        modDownAt = nil
        modCombinedWithOther = false
        fnPhysicalHeld = false
    }

    // MARK: - 单按修饰键与 Fn 组合监听

    private func installMonitor(for shortcut: HotKeyShortcut) {
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown]
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handleMonitorEvent(event, shortcut: shortcut)
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            let consumed = self?.handleMonitorEvent(event, shortcut: shortcut) ?? false
            return consumed ? nil : event
        }
    }

    @discardableResult
    private func handleMonitorEvent(_ event: NSEvent, shortcut: HotKeyShortcut) -> Bool {
        if event.type == .flagsChanged {
            if event.keyCode == UInt16(kVK_Function) {
                fnPhysicalHeld = event.modifierFlags.contains(.function)
            }

            if shortcut.kind == .singleModifier,
               let targetFlag = HotKeyShortcut.modifierFlag(forSingleKeyCode: UInt16(shortcut.keyCode)) {
                let isTargetKey = (event.keyCode == UInt16(shortcut.keyCode))
                let targetPressed = event.modifierFlags.contains(targetFlag)
                let allCheckable: NSEvent.ModifierFlags = [.command, .option, .control, .shift, .function]
                let otherMods = event.modifierFlags.intersection(allCheckable.subtracting(targetFlag))

                if isTargetKey {
                    if targetPressed {
                        if otherMods.isEmpty {
                            modDownAt = Date()
                            modCombinedWithOther = false
                        } else {
                            modDownAt = nil
                            modCombinedWithOther = true
                        }
                    } else if let downAt = modDownAt {
                        let elapsed = Date().timeIntervalSince(downAt)
                        let cleanTap = !modCombinedWithOther && elapsed < 0.6 && otherMods.isEmpty
                        modDownAt = nil
                        modCombinedWithOther = false
                        if cleanTap {
                            fireToggle()
                        }
                    }
                } else if modDownAt != nil {
                    modCombinedWithOther = true
                }
            }
            return false
        }

        if event.type == .keyDown {
            if event.cgEvent?.getIntegerValueField(.eventSourceUserData) == DirectTextWriter.syntheticEventTag {
                return false
            }
            if modDownAt != nil {
                modCombinedWithOther = true
            }
            if shortcut.usesFnModifier && fnPhysicalHeld {
                let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
                if event.keyCode == UInt16(shortcut.keyCode) && mods == shortcut.cocoaModifiers {
                    fireToggle()
                    return true
                }
            }
        }
        return false
    }

    private func fireToggle() {
        let now = Date()
        guard now.timeIntervalSince(lastTriggerTime) >= 0.18 else { return }
        lastTriggerTime = now
        AppLog.shared.info("HotKey", "triggered \(activeShortcut.displayString)")
        onTogglePause?()
    }
}
