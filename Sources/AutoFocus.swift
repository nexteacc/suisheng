import Foundation
import Cocoa
import ApplicationServices

/// 自动定位当前窗口输入框（基于 macOS 辅助功能 API，纯软件、毫秒级、无需视觉模型）
/// 支持：已有焦点检查、鼠标悬停/压窗优先、关掉前置窗口后按屏幕视觉最顶层可见窗口查找、密码框跳过、按钮/弹窗防误点
final class AutoFocusManager {
    static let shared = AutoFocusManager()

    /// 记录最近一次由程序发出的模拟点击时间，避免触发“手动操作优先”保护
    private(set) var lastSyntheticActionTime: Date = .distantPast
    /// 记录最近一次是否命中的是常用聊天软件底部输入区兜底点击
    private(set) var didClickKnownChatComposer: Bool = false
    /// 已开启过 AXEnhancedUserInterface 的应用 PID 缓存，避免每次重复跨进程 IPC
    private var enhancedPIDs: Set<pid_t> = []

    /// 常见聊天软件：如果其自定义界面未向 AX 暴露底部聊天框，则按窗口底部安全区点击（点击前会校验非按钮/非弹窗）
    private let knownChatBundleIDs: Set<String> = [
        "com.tencent.xinWeChat",
        "com.vng.zalo",
        "com.electron.lark",
        "com.bytedance.feishu",
        "jp.naver.line.mac",
        "ru.keepcoder.Telegram",
        "com.tinyspeck.slackmacgap"
    ]

    /// 跨任意窗口尺寸通用的「活输入框记忆」：存的是系统活 AXUIElement 句柄而非死坐标，
    /// 窗口从全屏缩小、拖动或分屏后，每次都会实时读取它的最新屏幕位置。
    private var rememberedInputs: [pid_t: AXUIElement] = [:]

    /// 当前系统焦点的三态核验结果（用于在 Electron/浏览器假占 IMK 通道时识别是否真的有闪烁光标）
    enum FocusVerification {
        case editable(AXUIElement)
        case securePassword
        case nonEditable(String)
        case unavailable
    }

    /// 候选输入框（也供自检测试排序逻辑）
    struct InputCandidate {
        let role: String
        let subrole: String
        let frame: CGRect
        let isSearch: Bool
    }

    private init() {
        // Busy clients must not hold the input method's event loop for seconds.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.03)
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

    /// 当前系统焦点是否已经位于某个可编辑（且非密码）输入框中
    func isFocusedElementEditable() -> Bool {
        if case .editable = verifyCurrentFocus() {
            return true
        }
        return false
    }

    /// 唤醒指定应用的 Chromium/Electron 辅助功能树（每 PID 仅执行一次）
    func ensureEnhancedAccessibility(for pid: pid_t) {
        guard isAccessibilityGranted(), !enhancedPIDs.contains(pid) else { return }
        if enhancedPIDs.count > 64 { enhancedPIDs.removeAll(keepingCapacity: true) }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        enhancedPIDs.insert(pid)
    }

    /// 毫秒级核验当前系统焦点：
    /// - .editable：明确在普通可编辑输入框内（同步刷新该应用的活控件记忆）
    /// - .securePassword：密码框，绝不写入
    /// - .nonEditable：明确点在了空白区/聊天记录/侧边栏等非输入框元素上（识破 Electron 假激活）
    /// - .unavailable：未授辅助功能或目标软件未暴露 AX 焦点（不误伤，照常信任 IMK）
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
            rememberElementIfValid(focused)
            return .editable(focused)
        }
        let role = stringAttribute(focused, attribute: kAXRoleAttribute as String) ?? "unknown"
        return .nonEditable(role)
    }

    private func rememberElementIfValid(_ el: AXUIElement) {
        guard let pid = pidOfElement(el),
              let frame = frameOfElement(el),
              frame.width >= 30, frame.height >= 16 else { return }
        if rememberedInputs.count >= 16, rememberedInputs[pid] == nil,
           let evictedPID = rememberedInputs.keys.first {
            rememberedInputs.removeValue(forKey: evictedPID)
        }
        rememberedInputs[pid] = el
    }

    /// 尝试把光标放入当前眼前最合理的输入框中。
    /// 返回 true 表示已触发聚焦或点击。
    @MainActor
    func focusBestInputInFrontmostWindow(isCurrent: () -> Bool) async -> Bool {
        var searched = Set<pid_t>()
        didClickKnownChatComposer = false
        guard isAccessibilityGranted() else {
            AppLog.shared.warn("AutoFocus", "Accessibility not granted")
            return false
        }
        let sysWide = AXUIElementCreateSystemWide()

        // 0. 如果当前焦点已经是普通可编辑输入框（但 IMK 尚未收到 activateServer，例如应用刚重启），
        //    在框内轻点一次触发系统重新绑定输入法，而不能直接空返回！
        if let focused = copyElementAttribute(sysWide, attribute: kAXFocusedUIElementAttribute as String) {
            if isSecurePasswordField(focused) {
                AppLog.shared.info("AutoFocus", "skip secure password field")
                return false
            }
            if isEditableTextElement(focused) {
                if let frame = frameOfElement(focused), frame.width > 4, frame.height > 4 {
                    AppLog.shared.info("AutoFocus", "step0 re-click already focused editable element")
                    performSilentClick(at: CGPoint(x: frame.midX, y: frame.midY))
                    return true
                }
            }
        }

        let mouseLoc = CGEvent(source: nil)?.location ?? .zero

        // 1. 优先检查鼠标指针正下方是不是可编辑输入框（含后台未激活窗口）
        if let hit = elementAtPosition(sysWide, point: mouseLoc) {
            if isSecurePasswordField(hit) { return false }
            if let editableUnderMouse = findEditableAncestor(hit, maxDepth: 4) {
                AppLog.shared.info("AutoFocus", "step1 hover editable element")
                activateOwnerAppIfNeeded(for: editableUnderMouse)
                return activateElement(editableUnderMouse, preferredClickPoint: mouseLoc)
            }
        }

        // 2. 检查当前前台激活软件的聚焦窗口
        if let frontApp = NSWorkspace.shared.frontmostApplication {
            let bundleID = frontApp.bundleIdentifier ?? ""
            if bundleID != AppConfig.bundleID && bundleID != "com.apple.finder" {
                if searched.insert(frontApp.processIdentifier).inserted, await tryFocusInApplication(isCurrent: isCurrent, pid: frontApp.processIdentifier, bundleID: bundleID, mouseLoc: mouseLoc, activateApp: false) {
                    AppLog.shared.info("AutoFocus", "step2 frontmost app=\(bundleID)")
                    return true
                }
            }
        }

        guard isCurrent() else { return false }
        // 3. 鼠标压着某个后台可见窗口时，检查该窗口里的主输入框
        if let hit = elementAtPosition(sysWide, point: mouseLoc),
           let pid = pidOfElement(hit),
           let running = NSRunningApplication(processIdentifier: pid) {
            let bundleID = running.bundleIdentifier ?? ""
            if bundleID != AppConfig.bundleID && bundleID != "com.apple.finder" {
                if searched.insert(pid).inserted, await tryFocusInApplication(isCurrent: isCurrent, pid: pid, bundleID: bundleID, mouseLoc: mouseLoc, activateApp: true) {
                    AppLog.shared.info("AutoFocus", "step3 hovered window app=\(bundleID)")
                    return true
                }
            }
        }

        guard isCurrent() else { return false }
        // 4. 关掉备忘录等窗口后，当前激活软件成了“0 窗口空壳”或桌面：
        //    按屏幕从前到后（z-order）查找眼前最靠上的可见正常窗口
        if let topApp = findTopmostVisibleWindowApp() {
            if searched.insert(topApp.pid).inserted, await tryFocusInApplication(isCurrent: isCurrent, pid: topApp.pid, bundleID: topApp.bundleID, mouseLoc: mouseLoc, activateApp: true) {
                AppLog.shared.info("AutoFocus", "step4 topmost visible app=\(topApp.bundleID)")
                return true
            }
        }

        AppLog.shared.info("AutoFocus", "no editable input found")
        return false
    }

    // MARK: - 在指定应用窗口中定位输入框

    @MainActor
    private func tryFocusInApplication(
        isCurrent: () -> Bool,
        pid: pid_t,
        bundleID: String,
        mouseLoc: CGPoint,
        activateApp: Bool
    ) async -> Bool {
        let appEl = AXUIElementCreateApplication(pid)
        // 仅对尚未唤醒过的应用设置一次辅助功能树开关，减少重复跨进程 IPC
        ensureEnhancedAccessibility(for: pid)

        // 先拿聚焦窗口，拿不到（后台未激活软件常见）再拿主窗口或第一个可见窗口
        let window: AXUIElement? = copyElementAttribute(appEl, attribute: kAXFocusedWindowAttribute as String)
            ?? copyElementAttribute(appEl, attribute: kAXMainWindowAttribute as String)
            ?? firstNormalWindow(of: appEl)

        guard let window else { return false }

        // 安全检查：如果该窗口本身是弹窗/对话框（Sheet / Dialog），不要盲目操作
        let subrole = stringAttribute(window, attribute: kAXSubroleAttribute as String) ?? ""
        if subrole == "AXDialog" || subrole == "AXSystemDialog" || subrole == "AXSheet" {
            return false
        }

        let winFrame = frameOfElement(window) ?? .zero
        guard winFrame.width >= 200, winFrame.height >= 120 else { return false }

        // 优先尝试该应用上次成功写入的活 AXUIElement 记忆（实时查当前位置，全屏/缩放/拖动均通用，<1ms）
        if tryFocusRememberedInput(for: pid, windowFrame: winFrame, activateApp: activateApp) {
            AppLog.shared.info("AutoFocus", "remembered live AX input hit for \(bundleID)")
            return true
        }

        // 首次或旧控件已销毁：24 层剪枝深搜（覆盖 Antigravity / 浏览器 / Codex 等深层 DOM）
        let found = await collectEditableElements(in: window, windowFrame: winFrame,
                                                  maxNodes: 500, maxDepth: 24)
        guard isCurrent(), let current = copyElementAttribute(appEl, attribute: kAXFocusedWindowAttribute as String)
                ?? copyElementAttribute(appEl, attribute: kAXMainWindowAttribute as String)
                ?? firstNormalWindow(of: appEl), CFEqual(current, window) else { return false }
        if !found.isEmpty {
            let candidates = found.map { $0.candidate }
            if let bestIdx = Self.pickBestCandidateIndex(candidates, mouseLocation: mouseLoc) {
                let target = found[bestIdx]
                rememberElementIfValid(target.element)
                if activateApp {
                    NSRunningApplication(processIdentifier: pid)?.activate(options: .activateIgnoringOtherApps)
                }
                let clickPt = CGPoint(x: target.candidate.frame.midX, y: target.candidate.frame.midY)
                return activateElement(target.element, preferredClickPoint: clickPt)
            }
        }

        // 常用聊天软件兜底（例如微信 Mac 版未向 AX 暴露底部输入框节点时）
        if knownChatBundleIDs.contains(bundleID),
           winFrame.width >= 480, winFrame.height >= 360 {
            let composerPoint = CGPoint(
                x: winFrame.minX + winFrame.width * 0.62,
                y: winFrame.maxY - 72
            )
            // 安全闸门：点击前检查目标点底下是不是按钮/菜单/弹窗，避免误点“发送/确认/付款”
            guard isSafeToFallbackClick(at: composerPoint) else { return false }
            if activateApp {
                NSRunningApplication(processIdentifier: pid)?.activate(options: .activateIgnoringOtherApps)
            }
            didClickKnownChatComposer = true
            performSilentClick(at: composerPoint)
            return true
        }

        return false
    }

    /// 按屏幕从前到后（z-order）找最顶层的正常可见应用窗口
    private func findTopmostVisibleWindowApp() -> (pid: pid_t, bundleID: String)? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }

        let ignoredBundles: Set<String> = [
            AppConfig.bundleID,
            "com.apple.finder",
            "com.apple.dock",
            "com.apple.WindowManager",
            "com.apple.SystemUIServer",
            "com.apple.controlcenter",
            "com.apple.notificationcenterui"
        ]

        for info in list {
            let layer = info[kCGWindowLayer as String] as? Int ?? -1
            guard layer == 0 else { continue } // 只要普通应用窗口层

            let alpha = info[kCGWindowAlpha as String] as? Double ?? 0
            guard alpha > 0.1 else { continue }

            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= 300, bounds.height >= 200 else { continue }

            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let app = NSRunningApplication(processIdentifier: pid),
                  let bundleID = app.bundleIdentifier,
                  !ignoredBundles.contains(bundleID) else { continue }

            return (pid, bundleID)
        }
        return nil
    }

    /// 兜底坐标点击前的安全校验：目标点下如果是按钮、菜单或弹窗，坚决不点
    private func isSafeToFallbackClick(at point: CGPoint) -> Bool {
        let sysWide = AXUIElementCreateSystemWide()
        guard let hit = elementAtPosition(sysWide, point: point) else { return false }

        let forbiddenRoles: Set<String> = [
            kAXButtonRole as String,
            kAXPopUpButtonRole as String,
            kAXCheckBoxRole as String,
            kAXRadioButtonRole as String,
            kAXMenuItemRole as String,
            kAXMenuRole as String,
            "AXLink",
            "AXSheet",
            "AXDialog"
        ]

        var current: AXUIElement? = hit
        for _ in 0..<4 {
            guard let el = current else { break }
            if isSecurePasswordField(el) { return false }
            let role = stringAttribute(el, attribute: kAXRoleAttribute as String) ?? ""
            let subrole = stringAttribute(el, attribute: kAXSubroleAttribute as String) ?? ""
            if forbiddenRoles.contains(role) || subrole == "AXDialog" || subrole == "AXSheet" {
                return false
            }
            current = copyElementAttribute(el, attribute: kAXParentAttribute as String)
        }
        return true
    }

    // MARK: - 候选排序算法（纯函数，可供自检验证）

    static func pickBestCandidateIndex(_ candidates: [InputCandidate], mouseLocation: CGPoint) -> Int? {
        guard !candidates.isEmpty else { return nil }
        if candidates.count == 1 {
            return 0
        }

        let nonSearchIndices = candidates.indices.filter { !candidates[$0].isSearch }
        let pool = nonSearchIndices.isEmpty ? Array(candidates.indices) : nonSearchIndices

        var nearestIdx: Int?
        var nearestDist = CGFloat.greatestFiniteMagnitude
        for idx in pool {
            let dist = distance(from: mouseLocation, to: candidates[idx].frame)
            if dist < nearestDist {
                nearestDist = dist
                nearestIdx = idx
            }
        }
        if let nearestIdx, nearestDist <= 100 {
            return nearestIdx
        }

        return pool.max { a, b in
            score(candidates[a]) < score(candidates[b])
        }
    }

    private static func score(_ c: InputCandidate) -> Double {
        var s = 0.0
        if c.role == (kAXTextAreaRole as String) { s += 1000.0 }
        if !c.isSearch { s += 200.0 }
        s += Double(c.frame.midY) * 0.25
        s += min(500.0, Double(c.frame.width * c.frame.height) / 1000.0)
        return s
    }

    private static func distance(from p: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - p.x, 0, p.x - rect.maxX)
        let dy = max(rect.minY - p.y, 0, p.y - rect.maxY)
        return hypot(dx, dy)
    }

    // MARK: - AX 遍历与激活

    private func activateOwnerAppIfNeeded(for element: AXUIElement) {
        guard let pid = pidOfElement(element) else { return }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
            NSRunningApplication(processIdentifier: pid)?.activate(options: .activateIgnoringOtherApps)
        }
    }

    private func activateElement(_ element: AXUIElement, preferredClickPoint: CGPoint) -> Bool {
        let err = AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        if err == .cannotComplete { return false }
        if err == .success {
            let sysWide = AXUIElementCreateSystemWide()
            if let focused = copyElementAttribute(sysWide, attribute: kAXFocusedUIElementAttribute as String),
               CFEqual(focused, element) {
                return true
            }
        }

        if let frame = frameOfElement(element), frame.width > 4, frame.height > 4 {
            let pt = frame.contains(preferredClickPoint)
                ? preferredClickPoint
                : CGPoint(x: frame.midX, y: frame.midY)
            performSilentClick(at: pt)
            return true
        }
        return err == .success
    }

    /// 在目标位置发一次左键点击，并立刻把鼠标指针恢复到用户原位置，避免“抢鼠标”感
    private func performSilentClick(at point: CGPoint) {
        let originalPos = CGEvent(source: nil)?.location
        lastSyntheticActionTime = Date()

        let src = CGEventSource(stateID: .privateState)
        if let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
           let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) {
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }

        if let orig = originalPos {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
                self.lastSyntheticActionTime = Date()
                CGWarpMouseCursorPosition(orig)
            }
        }
    }

    /// 使用活 AXUIElement 记忆快速找回输入框：实时校验元素仍存活、可编辑且落在当前窗口可视范围内
    private func tryFocusRememberedInput(for pid: pid_t, windowFrame: CGRect, activateApp: Bool) -> Bool {
        guard let el = rememberedInputs[pid] else { return false }
        guard isEditableTextElement(el),
              let liveFrame = frameOfElement(el),
              liveFrame.width >= 30, liveFrame.height >= 16,
              windowFrame.intersects(liveFrame) else {
            rememberedInputs.removeValue(forKey: pid)
            return false
        }
        if activateApp {
            NSRunningApplication(processIdentifier: pid)?.activate(options: .activateIgnoringOtherApps)
        }
        let clickPt = CGPoint(x: liveFrame.midX, y: liveFrame.midY)
        return activateElement(el, preferredClickPoint: clickPt)
    }

    // Nonisolated async work runs on the cooperative executor. Only inspect AX
    // attributes here. Activation and the per-application cache stay on main.
    private nonisolated func collectEditableElements(
        in root: AXUIElement,
        windowFrame: CGRect,
        maxNodes: Int,
        maxDepth: Int
    ) async -> [(element: AXUIElement, candidate: InputCandidate)] {
        // 明显不可能包含输入框的叶子/菜单角色，直接剪枝跳过，保证 24 层深搜依然毫秒级完成
        let prunedRoles: Set<String> = [
            kAXMenuBarRole as String,
            kAXMenuRole as String,
            kAXImageRole as String,
            kAXStaticTextRole as String,
            kAXCheckBoxRole as String,
            kAXRadioButtonRole as String,
            kAXSliderRole as String,
            kAXProgressIndicatorRole as String,
            kAXScrollBarRole as String
        ]

        var results: [(AXUIElement, InputCandidate)] = []
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var head = 0
        let deadline = DispatchTime.now() + .milliseconds(300)
        while head < queue.count && DispatchTime.now() < deadline {
            let (el, depth) = queue[head]
            head += 1

            let role = stringAttribute(el, attribute: kAXRoleAttribute as String) ?? ""
            if prunedRoles.contains(role) { continue }

            if isEditableTextElement(el, knownRole: role), let frame = frameOfElement(el),
               frame.width >= 30, frame.height >= 16,
               (windowFrame.isEmpty || windowFrame.intersects(frame)) {
                let subrole = stringAttribute(el, attribute: kAXSubroleAttribute as String) ?? ""
                let desc = (stringAttribute(el, attribute: kAXDescriptionAttribute as String) ?? "").lowercased()
                let title = (stringAttribute(el, attribute: kAXTitleAttribute as String) ?? "").lowercased()
                let placeholder = (stringAttribute(el, attribute: "AXPlaceholderValue") ?? "").lowercased()
                let isTopSingleLineBar = (role == (kAXTextFieldRole as String))
                    && !windowFrame.isEmpty
                    && (frame.minY - windowFrame.minY) < 95
                    && frame.height <= 42
                let isSearchOrAddress = (subrole == "AXSearchField")
                    || (role == "AXSearchField")
                    || isTopSingleLineBar
                    || desc.contains("search") || desc.contains("搜索")
                    || desc.contains("address") || desc.contains("url") || desc.contains("地址") || desc.contains("网址")
                    || title.contains("address") || title.contains("地址")
                    || placeholder.contains("search") || placeholder.contains("搜索") || placeholder.contains("网址")
                results.append((el, InputCandidate(role: role, subrole: subrole, frame: frame, isSearch: isSearchOrAddress)))
                continue
            }

            guard depth < maxDepth, queue.count < maxNodes else { continue }
            for child in childrenOfElement(el, limit: maxNodes - queue.count) {
                queue.append((child, depth + 1))
            }
        }
        return results
    }

    private func elementAtPosition(_ sysWide: AXUIElement, point: CGPoint) -> AXUIElement? {
        var el: AXUIElement?
        guard AXUIElementCopyElementAtPosition(sysWide, Float(point.x), Float(point.y), &el) == .success else {
            return nil
        }
        return el
    }

    private func pidOfElement(_ el: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        guard AXUIElementGetPid(el, &pid) == .success, pid > 0 else { return nil }
        return pid
    }

    private func firstNormalWindow(of appEl: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return nil }
        for win in windows {
            if boolAttribute(win, attribute: kAXMinimizedAttribute as String) == true { continue }
            if let f = frameOfElement(win), f.width >= 200, f.height >= 120 {
                return win
            }
        }
        return nil
    }

    private func findEditableAncestor(_ start: AXUIElement, maxDepth: Int) -> AXUIElement? {
        var current: AXUIElement? = start
        for _ in 0..<maxDepth {
            guard let el = current else { break }
            if isSecurePasswordField(el) { return nil }
            if isEditableTextElement(el) { return el }
            current = copyElementAttribute(el, attribute: kAXParentAttribute as String)
        }
        return nil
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

    private func childrenOfElement(_ el: AXUIElement, limit: Int) -> [AXUIElement] {
        var value: CFArray?
        guard AXUIElementCopyAttributeValues(el, kAXChildrenAttribute as CFString, 0, limit, &value) == .success
        else { return [] }
        return value as? [AXUIElement] ?? []
    }

    private func frameOfElement(_ el: AXUIElement) -> CGRect? {
        var posVal: CFTypeRef?
        var sizeVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posVal) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeVal) == .success,
              let pRef = posVal, let sRef = sizeVal,
              CFGetTypeID(pRef) == AXValueGetTypeID(),
              CFGetTypeID(sRef) == AXValueGetTypeID() else { return nil }

        var pos = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(pRef as! AXValue, .cgPoint, &pos)
        AXValueGetValue(sRef as! AXValue, .cgSize, &size)
        return CGRect(origin: pos, size: size)
    }
}
