import Foundation
import Cocoa
import CoreGraphics

/// 纯函数增量文本差分器：将流式语音识别的「新定稿句 + 当前识别中预览」转为最小退格与追加操作
/// 供 DirectTextWriter 在 Electron / Antigravity / 微信 等未激活 IMK 通道的窗口中直接实时书写与动态纠错
final class DirectDiffEngine {
    struct WriteOp: Equatable {
        let backspaces: Int
        let textToInsert: String
        var isEmpty: Bool { backspaces == 0 && textToInsert.isEmpty }
    }

    /// 当前屏幕上尚未定稿、仍可能被豆包后续包改写的尾部文字
    private(set) var displayedPartial: String = ""

    func reset() {
        displayedPartial = ""
    }

    /// 用户手动按了回车、退格或方向键后，当前屏幕上的预览字已经成为既定文本，不再回删
    func commitInPlace() {
        displayedPartial = ""
    }

    /// 输入本次收到的新定稿句数组与最新未定稿文本，计算最小屏幕修改操作
    func apply(newlyDefinite: [String], partial: String) -> WriteOp {
        let target = newlyDefinite.joined() + partial
        let oldChars = Array(displayedPartial)
        let targetChars = Array(target)

        var common = 0
        let limit = min(oldChars.count, targetChars.count)
        while common < limit && oldChars[common] == targetChars[common] {
            common += 1
        }

        let backspaces = oldChars.count - common
        let toInsert = common < targetChars.count ? String(targetChars[common...]) : ""

        // 执行完该操作后，newlyDefinite 已经固化在前面，屏幕上仅末尾 partial 属于未定稿区
        displayedPartial = partial
        return WriteOp(backspaces: backspaces, textToInsert: toInsert)
    }
}

/// 精确追踪由 DirectTextWriter 刚发出的合成按键（避免 NSEvent 全局监听丢失 CGEvent userData 导致自我打断吞字）
struct SyntheticKeyTracker {
    private var backspaces = 0
    private var backspaceDeadline: UInt64 = 0
    private var unicodeBatches = 0
    private var unicodeDeadline: UInt64 = 0
    private let ttlNs: UInt64

    init(ttlMs: UInt64 = 200) {
        self.ttlNs = ttlMs * 1_000_000
    }

    mutating func recordBackspace(now: UInt64) {
        if now > backspaceDeadline { backspaces = 0 }
        backspaces += 1
        backspaceDeadline = now &+ ttlNs
    }

    mutating func recordUnicode(now: UInt64) {
        if now > unicodeDeadline { unicodeBatches = 0 }
        unicodeBatches += 1
        unicodeDeadline = now &+ ttlNs
    }

    mutating func consume(keyCode: UInt16, now: UInt64) -> Bool {
        if keyCode == 51 {
            if now > backspaceDeadline { backspaces = 0; return false }
            guard backspaces > 0 else { return false }
            backspaces -= 1
            return true
        }
        if keyCode == 0 {
            if now > unicodeDeadline { unicodeBatches = 0; return false }
            guard unicodeBatches > 0 else { return false }
            unicodeBatches -= 1
            return true
        }
        return false
    }
}

/// 基于 CGEvent Unicode 的直接文字写入器（无需切换剪贴板、无需 IMK Mach 连接，全应用通用）
final class DirectTextWriter {
    static let shared = DirectTextWriter()

    /// 标记由随声自己发出的合成键盘事件，避免被误判为用户手动打字
    static let syntheticEventTag: Int64 = 0x53554953 // 'SUIS'

    private let diffEngine = DirectDiffEngine()
    private let writerQueue = DispatchQueue(label: "com.sheng.suisheng.directwriter", qos: .userInteractive)
    private(set) var lastSyntheticKeyTime: Date = .distantPast

    private init() {}

    private let lock = NSLock()
    private var generation = 0
    private var syntheticTracker = SyntheticKeyTracker()

    func consumeSyntheticKeyDown(keyCode: UInt16) -> Bool {
        let now = DispatchTime.now().uptimeNanoseconds
        return lock.withLock { syntheticTracker.consume(keyCode: keyCode, now: now) }
    }

    func resetSession() {
        lock.withLock { generation &+= 1 }
        writerQueue.async {
            self.diffEngine.reset()
        }
    }

    func commitInPlaceOnUserKey() {
        writerQueue.async {
            self.diffEngine.commitInPlace()
        }
    }

    func applyTranscript(newlyDefinite: [String], partial: String, targetPID: pid_t, field: AXUIElement, completion: @escaping (Bool) -> Void) {
        let token = lock.withLock { generation }
        let valid = {
            self.lock.withLock { self.generation == token }
                && NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID
        }
        writerQueue.async {
            let permitted = { valid() && AutoFocusManager.shared.stillFocused(field) }
            var sent = false
            defer {
                let ok = sent
                DispatchQueue.main.async { completion(ok) }
            }
            guard permitted() else { return }
            let op = self.diffEngine.apply(newlyDefinite: newlyDefinite, partial: partial)
            sent = op.isEmpty || self.postWriteOp(op, valid: permitted)
        }
    }

    private func postWriteOp(_ op: DirectDiffEngine.WriteOp, valid: () -> Bool) -> Bool {
        guard let src = CGEventSource(stateID: .privateState) else { return false }
        lastSyntheticKeyTime = Date()

        // 1. 先发送必要的退格键（修正之前未定稿的同音错字）
        if op.backspaces > 0 {
            for _ in 0..<op.backspaces {
                guard valid() else { return false }
                guard postKey(source: src, virtualKey: 51) else { return false }
                usleep(600)
            }
        }

        // 2. 按字符边界分块（每块不超过 16 个 UTF-16 单元，绝不劈开代理对/Emoji）发送 Unicode 文字
        guard !op.textToInsert.isEmpty else { return true }
        var batch: [UniChar] = []
        batch.reserveCapacity(16)

        for ch in op.textToInsert {
            let units = Array(String(ch).utf16)
            if !batch.isEmpty && (batch.count + units.count > 16) {
                guard valid() else { return false }
                guard postUnicodeBatch(source: src, units: &batch) else { return false }
                batch.removeAll(keepingCapacity: true)
                usleep(600)
            }
            batch.append(contentsOf: units)
        }
        if !batch.isEmpty {
            guard valid() else { return false }
            guard postUnicodeBatch(source: src, units: &batch) else { return false }
        }

        lastSyntheticKeyTime = Date()
        AppLog.shared.info("DirectWriter", "wrote backspaces=\(op.backspaces) insertLen=\(op.textToInsert.count)")
        return true
    }

    private func postKey(source: CGEventSource, virtualKey: CGKeyCode) -> Bool {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: false) else { return false }
        down.flags = []
        up.flags = []
        down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
        up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
        if virtualKey == 51 {
            let now = DispatchTime.now().uptimeNanoseconds
            lock.withLock { syntheticTracker.recordBackspace(now: now) }
        }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }

    private func postUnicodeBatch(source: CGEventSource, units: inout [UniChar]) -> Bool {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else { return false }
        down.flags = []
        up.flags = []
        down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
        up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
        down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
        up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
        let now = DispatchTime.now().uptimeNanoseconds
        lock.withLock { syntheticTracker.recordUnicode(now: now) }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }
}
