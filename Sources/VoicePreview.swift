import Cocoa

struct VoiceDraft {
    private var confirmed = ""
    private var pending = ""
    private(set) var detached = false
    var text: String { confirmed + pending }

    mutating func receive(_ sentences: [String], _ partial: String) {
        guard !sentences.isEmpty || !partial.isEmpty else { return }
        confirmed += sentences.joined()
        pending = partial
    }

    private var frozen = 0
    private var prefix = ""
    private var sentPrefix = ""
    var boundaryChanged: Bool { !prefix.isEmpty && !text.hasPrefix(prefix) }
    private var sentFinal = 0
    private var sentEnd = 0
    private var displayed = ""

    var remaining: String { String(text.dropFirst(frozen)) }

    mutating func detach() {
        if sentEnd > frozen {
            frozen = sentEnd
            prefix = sentPrefix
        }
        displayed = ""
        detached = true
    }

    mutating func acceptProgress(from sent: VoiceDraft) {
        displayed = sent.displayed
        sentFinal = sent.sentFinal
        sentEnd = sent.sentEnd
        sentPrefix = sent.sentPrefix
        detached = false
    }

    mutating func deliver() -> (final: String, partial: String)? {
        detached = false
        let final = String(confirmed.dropFirst(max(sentFinal, frozen)))
        let tail = String(pending.dropFirst(max(0, frozen - confirmed.count)))
        guard !final.isEmpty || displayed != tail else { return nil }
        displayed = tail
        sentFinal = confirmed.count
        sentEnd = sentFinal + pending.count
        sentPrefix = text
        return (final, tail)
    }
}

final class VoicePreview {
    private let view = CapsuleView(frame: NSRect(x: 0, y: 0, width: 192, height: 40))
    private lazy var panel: NSPanel = {
        let p = NSPanel(contentRect: view.bounds, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]
        p.sharingType = .none
        p.contentView = view
        p.animationBehavior = .none
        return p
    }()
    private var dismiss: DispatchWorkItem?
    private var revision = 0
    private(set) var showing = false
    var onCopy: (() -> Void)?

    func begin(level: @escaping () -> CGFloat) {
        revision += 1
        dismiss?.cancel()
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let frame = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(x: floor(frame.midX - 96), y: frame.minY + 2))
        showing = true
        panel.ignoresMouseEvents = true
        view.onCopy = { [weak self] in self?.onCopy?() }
        panel.alphaValue = 1
        view.start(level)
        panel.orderFrontRegardless()
    }

    func update(_ text: String) {
        guard showing else { return }
        panel.ignoresMouseEvents = text.isEmpty
        view.interactive = !text.isEmpty
        view.change(String(text.suffix(48)).replacingOccurrences(of: "\n", with: " "), notice: false)
    }

    func completing() {
        view.interactive = false
        panel.ignoresMouseEvents = true
        view.change("正在完成转写…", notice: true)
        view.stop()
    }

    func finish(_ notice: String? = nil) {
        guard showing else { return }
        showing = false
        view.interactive = false
        panel.ignoresMouseEvents = true
        dismiss?.cancel()
        if let notice { view.change(notice, notice: true) }
        view.stop()
        let id = revision
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.revision == id else { return }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.16
                self.panel.animator().alphaValue = 0
            } completionHandler: { [weak self] in
                guard let self, self.revision == id else { return }
                self.panel.orderOut(nil)
                self.view.change("", notice: false)
            }
        }
        dismiss = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (notice == nil ? 0 : 1.65), execute: work)
    }
}

final class CapsuleView: NSView {
    var onCopy: (() -> Void)?
    private var hoverWork: DispatchWorkItem?
    private var hovering = false
    private var tracking: NSTrackingArea?
    var interactive = false {
        didSet {
            guard oldValue != interactive else { return }
            if !interactive { cancelHover() }
            needsDisplay = true
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { interactive }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds.insetBy(dx: 11, dy: 4), options: [.activeAlways, .mouseEnteredAndExited, .cursorUpdate], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func cursorUpdate(with event: NSEvent) {
        if interactive { NSCursor.pointingHand.set() }
    }

    private func cancelHover() {
        hoverWork?.cancel()
        hoverWork = nil
        hovering = false
        needsDisplay = true
    }

    override func mouseEntered(with event: NSEvent) {
        guard interactive else { return }
        cancelHover()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.interactive else { return }
            self.hovering = true
            self.needsDisplay = true
        }
        hoverWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    override func mouseExited(with event: NSEvent) { cancelHover() }

    override func mouseDown(with event: NSEvent) {
        guard interactive, event.clickCount == 1,
              bounds.insetBy(dx: 11, dy: 4).contains(convert(event.locationInWindow, from: nil)) else { return }
        onCopy?()
    }

    private var timer: Timer?
    private var level: (() -> CGFloat)?
    private var bars = [CGFloat](repeating: 0, count: 20)
    private var width: CGFloat = 118
    private var shift: CGFloat = 0
    private var lastTick = CACurrentMediaTime()
    private var label = NSAttributedString(string: "")
    private var size = NSSize.zero
    private var notice = false
    private var reduced = false
    private static let colors = (0..<20).map { i in
        NSColor(srgbRed: 0, green: 0.83, blue: 0.86, alpha: 1)
            .blended(withFraction: CGFloat(i)/19, of: NSColor(srgbRed: 0.34, green: 0.62, blue: 1, alpha: 1))!
    }

    func start(_ meter: @escaping () -> CGFloat) {
        stop()
        reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        level = meter
        bars = .init(repeating: 0, count: 20)
        width = reduced ? 118 : 100
        change("", notice: false)
        lastTick = CACurrentMediaTime()
        let t = Timer(timeInterval: 1/Double(max(60, window?.screen?.maximumFramesPerSecond ?? 60)), repeats: true) { [weak self] _ in self?.tick() }
        timer = t
        RunLoop.main.add(t, forMode: .common)
        tick()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        level = nil
        shift = 0
        width = targetWidth
        needsDisplay = true
    }

    private var targetWidth: CGFloat { notice ? max(164, ceil(size.width)+24) : (label.length == 0 ? 118 : 170) }

    func change(_ text: String, notice: Bool) {
        guard label.string != text || self.notice != notice else { return }
        let old = size.width
        self.notice = notice
        label = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: notice ? NSColor(white: 0.88, alpha: 1) : NSColor.white])
        size = label.size()
        shift = reduced || notice || text.isEmpty || old == 0 ? 0 : min(96, max(0, shift + size.width - max(120, old)))
        needsDisplay = true
    }

    private func tick() {
        let now = CACurrentMediaTime()
        let dt = min(0.05, max(0.001, now - lastTick))
        lastTick = now
        let sample = min(1, max(0, level?() ?? 0))
        let before = width
        width += (targetWidth - width) * (reduced ? 1 : 1 - exp(-dt * 18))
        if abs(targetWidth - width) < 0.1 { width = targetWidth }
        let moving = shift > 0
        shift = shift < 0.25 ? 0 : shift * exp(-dt * 13)
        if sample < 0.005 && bars.allSatisfy({ $0 == 0 }) && before == width && !moving { return }
        for i in bars.indices.reversed() {
            let next = i == 0 ? sample : bars[i-1]
            bars[i] += (next - bars[i]) * (1 - exp(-dt * (i == 0 ? 38 : 60)))
            if bars[i] < 0.005 { bars[i] = 0 }
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)
        let box = NSRect(x: bounds.midX-width/2, y: 4, width: width, height: 32)
        let pill = NSBezierPath(roundedRect: box.insetBy(dx: 0.5, dy: 0.5), xRadius: 16, yRadius: 16)
        NSColor.black.setFill()
        pill.fill()
        NSColor(white: 0.32, alpha: 1).setStroke()
        pill.stroke()
        if hovering && interactive {
            let hint = NSAttributedString(string: "点击结束并复制", attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.white])
            hint.draw(at: NSPoint(x: box.midX-hint.size().width/2-10, y: round(box.midY-hint.size().height/2)))
            NSColor.cyan.setStroke()
            let icon = NSRect(x: box.midX+hint.size().width/2, y: box.midY-3, width: 9, height: 10)
            NSBezierPath(roundedRect: icon, xRadius: 2, yRadius: 2).stroke()
            let top = NSBezierPath(roundedRect: icon.offsetBy(dx: 3, dy: -3), xRadius: 2, yRadius: 2)
            NSColor.black.setFill()
            top.fill()
            top.stroke()
            return
        }
        let compact = label.length > 0
        if compact {
            let area = notice ? box : NSRect(x: box.minX+15, y: box.minY, width: max(1,width-50), height: 32)
            ctx.saveGState()
            ctx.clip(to: area.insetBy(dx: 0, dy: 3))
            let overflow = !notice && size.width > area.width
            let x = notice ? area.midX-size.width/2 : (overflow ? area.maxX-size.width+shift : area.minX)
            label.draw(at: NSPoint(x: x, y: round(area.midY-size.height/2)))
            if overflow, let fade = NSGradient(starting: .black, ending: NSColor.black.withAlphaComponent(0)) {
                fade.draw(in: NSRect(x: area.minX,y: area.minY,width: 18,height: 32), angle: 0)
            }
            ctx.restoreGState()
        }
        guard !notice else { return }
        for i in 0..<(compact ? 3 : 20) {
            let x = compact ? box.maxX-25+CGFloat(i*4) : box.midX-39+CGFloat(i*4)
            let amplitude = compact ? bars[i*3] : bars[19-i] * (1-abs(CGFloat(i)-9.5)/18)
            let h = reduced ? CGFloat(6) : 3+round(amplitude*12)
            Self.colors[compact ? i*9 : i].setFill()
            NSBezierPath(roundedRect: NSRect(x:x,y:box.midY-h/2,width:2,height:h), xRadius:1,yRadius:1).fill()
        }
    }
}
