import AppKit

/// Something Glide drew on top of your screen. Coordinates are global points (top-left origin).
struct Drawing {
    enum Kind: String { case text, note, arrow, circle, rect, highlight, line, freehand }
    var id: String
    var kind: Kind
    var points: [CGPoint]
    var radius: CGFloat = 0
    var size: CGSize = .zero
    var text: String = ""
    var color: NSColor = GlideColor.ns
    var fontSize: CGFloat = 28
    var lineWidth: CGFloat = 4
    var born: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()   // for the pop-in animation

    var summary: String {
        let p = points.first.map { "\(Int($0.x)),\(Int($0.y))" } ?? ""
        return "\(id): \(kind.rawValue)\(text.isEmpty ? "" : " \"\(text.prefix(40))\"") at \(p)"
    }
}

/// Transparent, click-through layer over the whole main screen for drawings and click ripples.
/// It is invisible to screen capture, so the model only learns about drawings from the text list.
final class OverlayController {
    private let window: NSWindow
    private let view: OverlayView

    init() {
        let screen = NSScreen.screens.first ?? NSScreen.main!
        // A non-activating panel, like the cloud's: a plain window is hidden whenever another app is full screen
        // (Chrome full screen made Glide's cursor and drawings invisible while it clicked).
        let panel = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        window = panel
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)))
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        window.sharingType = .readOnly // shows in your screen recordings; Glide's own capture excludes its windows
        view = OverlayView(frame: NSRect(origin: .zero, size: screen.frame.size))
        window.contentView = view
        cursor = AgentCursorView(frame: view.bounds)
        cursor.autoresizingMask = [.width, .height]
        view.addSubview(cursor)
        cursor.onHome = { [weak self] in self?.setPos(nil); self?.onCursorHome?() }
        homeTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.homeIfDone() }
    }

    func show() { window.orderFrontRegardless() }
    func hide() {
        window.orderOut(nil); clear(nil)
        DispatchQueue.main.async {
            let wasOut = self.cursor.visible
            self.cursor.hideNow(); self.setPos(nil)
            if wasOut { self.onCursorHome?() }
        }
    }

    // MARK: Glide's own cursor

    private let cursor: AgentCursorView
    private var homeTimer: Timer?
    private let plock = NSLock()
    private var pos: CGPoint?
    private var lastUse: CFAbsoluteTime = 0
    /// The middle of the cloud, global top-left points (where the cursor lives when it isn't working).
    var homePoint: (() -> CGPoint)?
    /// Is Glide still working? While it is, the cursor waits where it is instead of going home.
    var busy: (() -> Bool)?
    /// The cursor left the cloud, heading towards this point / went back in (main thread).
    var onCursorLeave: ((CGPoint) -> Void)?
    var onCursorHome: (() -> Void)?

    private func setPos(_ p: CGPoint?) { plock.lock(); pos = p; plock.unlock() }
    /// Where Glide's cursor is (any thread), nil while it's in the cloud.
    var agentCursor: CGPoint? { plock.lock(); defer { plock.unlock() }; return pos }

    /// How long a flight takes: quick, a little longer for long trips (Settings ▸ mouse speed scales it).
    static func flightTime(_ a: CGPoint, _ b: CGPoint) -> Double {
        let d = Double(hypot(b.x - a.x, b.y - a.y))
        // Never so quick you can't see it fly, whatever the mouse speed setting (2× made it a 0.14 s blink).
        return max(0.26, min(0.45, 0.26 + d / 3200) / max(0.8, min(1.15, Input.glideSpeed.squareRoot())))
    }

    /// Flies Glide's cursor to p (tip on p) and returns once it has landed. Call off the main thread.
    func flyCursor(to p: CGPoint) {
        let home = homePoint?() ?? p
        let from = agentCursor ?? CGPoint(x: home.x - AgentCursorView.centre.x, y: home.y - AgentCursorView.centre.y)
        lastUse = CFAbsoluteTimeGetCurrent()
        let d = hypot(p.x - from.x, p.y - from.y)
        guard d > 2 else { return }
        let dur = Self.flightTime(from, p)
        let leaving = agentCursor == nil
        setPos(p)
        DispatchQueue.main.async {
            self.window.orderFrontRegardless()
            if leaving { self.onCursorLeave?(p) }
            self.cursor.fly(from: from, to: p, duration: dur, style: .comet)
        }
        usleep(useconds_t((dur + 0.07) * 1e6))
    }

    /// Moves the cursor in a straight, steady line (a drag), without waiting.
    func glideCursor(to p: CGPoint, duration: Double) {
        lastUse = CFAbsoluteTimeGetCurrent() + duration
        setPos(p)
        DispatchQueue.main.async { self.cursor.fly(from: p, to: p, duration: duration, style: .glide) }
    }

    /// The thin white ring of a click, at the cursor's tip.
    func clickRing(at p: CGPoint) {
        lastUse = CFAbsoluteTimeGetCurrent()
        DispatchQueue.main.async { self.cursor.ring(at: p) }
    }

    /// Back into the cloud once the work is done (and it has sat still a moment).
    private func homeIfDone() {
        guard cursor.visible, !cursor.flying, CFAbsoluteTimeGetCurrent() - lastUse > 1.6, busy?() != true,
              let home = homePoint?() else { return }
        let tipHome = CGPoint(x: home.x - AgentCursorView.centre.x, y: home.y - AgentCursorView.centre.y)
        let from = cursor.position ?? tipHome
        cursor.fly(from: from, to: tipHome, duration: Self.flightTime(from, tipHome) + 0.05, style: .comet, homing: true)
    }

    var drawings: [Drawing] { view.drawings }
    /// True while the blue halo follows the cursor (Glide is driving). Main thread.
    var haloOn: Bool { view.haloActive }

    func add(_ d: Drawing) {
        DispatchQueue.main.async {
            self.window.orderFrontRegardless()
            self.view.drawings.removeAll { $0.id == d.id }
            var d = d; d.born = CFAbsoluteTimeGetCurrent()
            self.view.drawings.append(d)
            self.view.animateIn()
        }
    }

    func clear(_ id: String?) {
        DispatchQueue.main.async {
            if let id { self.view.drawings.removeAll { $0.id == id } } else { self.view.drawings.removeAll() }
            self.view.needsDisplay = true
        }
    }

    func ripple(at p: CGPoint) { DispatchQueue.main.async { self.view.addRipple(p) } }

    /// A soft blue glow that follows the mouse while Glide is moving it, so you can see who's driving.
    func glow(for seconds: Double) {
        DispatchQueue.main.async {
            self.window.orderFrontRegardless()
            self.view.showHalo(until: CFAbsoluteTimeGetCurrent() + seconds)
        }
    }
}

final class OverlayView: NSView {
    var drawings: [Drawing] = []
    private var ripples: [(p: CGPoint, t0: CFAbsoluteTime)] = []
    private var timer: Timer?
    private var haloUntil: CFAbsoluteTime = 0
    var haloActive: Bool { CFAbsoluteTimeGetCurrent() < haloUntil + 0.15 }
    private var popTimer: Timer?

    /// Redraw at 60 fps for a moment so new drawings can grow in.
    func animateIn() {
        needsDisplay = true
        guard popTimer == nil else { return }
        let t = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.needsDisplay = true
            let now = CFAbsoluteTimeGetCurrent()
            if !self.drawings.contains(where: { now - $0.born < $0.drawDuration + 0.05 }) { self.popTimer?.invalidate(); self.popTimer = nil }
        }
        RunLoop.main.add(t, forMode: .common)
        popTimer = t
    }
    private var haloTimer: Timer?

    func showHalo(until t: CFAbsoluteTime) {
        haloUntil = max(haloUntil, t)
        guard haloTimer == nil else { return }
        haloTimer = Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { [weak self] _ in
            guard let self else { return }
            if CFAbsoluteTimeGetCurrent() > self.haloUntil + 0.5 { self.haloTimer?.invalidate(); self.haloTimer = nil }
            self.needsDisplay = true
        }
        RunLoop.main.add(haloTimer!, forMode: .common)
    }

    override var isFlipped: Bool { true } // top-left origin matches global coordinates on the main screen

    func addRipple(_ p: CGPoint) {
        ripples.append((p, CFAbsoluteTimeGetCurrent()))
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { [weak self] _ in
                guard let self else { return }
                let now = CFAbsoluteTimeGetCurrent()
                self.ripples.removeAll { now - $0.t0 > 0.45 }
                if self.ripples.isEmpty { self.timer?.invalidate(); self.timer = nil }
                self.needsDisplay = true
            }
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        for d in drawings { render(d) }
        let now = CFAbsoluteTimeGetCurrent()
        if haloTimer != nil {
            let fade = CGFloat(max(0, min(1, 1 - (now - haloUntil) / 0.5)))
            let m = NSEvent.mouseLocation
            let c = CGPoint(x: m.x - (window?.frame.minX ?? 0), y: bounds.height - (m.y - (window?.frame.minY ?? 0)))
            let pulse = 1 + 0.08 * CGFloat(sin(now * 9))
            for (r, a) in [(26.0, 0.10), (17.0, 0.16), (10.0, 0.22)] as [(CGFloat, CGFloat)] {
                let rr = r * pulse
                GlideColor.ns.withAlphaComponent(a * fade).setFill()
                NSBezierPath(ovalIn: NSRect(x: c.x - rr, y: c.y - rr, width: rr * 2, height: rr * 2)).fill()
            }
            GlideColor.ns.withAlphaComponent(0.75 * fade).setStroke()
            let ring = NSBezierPath(ovalIn: NSRect(x: c.x - 13 * pulse, y: c.y - 13 * pulse, width: 26 * pulse, height: 26 * pulse))
            ring.lineWidth = 2
            ring.stroke()
        }
        for r in ripples {
            let k = CGFloat((now - r.t0) / 0.45)
            let rad = 8 + 26 * k
            let path = NSBezierPath(ovalIn: NSRect(x: r.p.x - rad, y: r.p.y - rad, width: rad * 2, height: rad * 2))
            NSColor.systemBlue.withAlphaComponent(0.55 * (1 - k)).setStroke()
            path.lineWidth = 3
            path.stroke()
        }
    }

    private func render(_ d: Drawing) {
        let age = CFAbsoluteTimeGetCurrent() - d.born
        let k = Hand.ease(CGFloat(min(1, age / d.drawDuration)))
        var g = Hand.RNG(d.id + d.kind.rawValue)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }

        if d.kind == .text || d.kind == .note { renderWriting(d, k, &g); return }

        var strokes: [[CGPoint]] = []
        var width = d.lineWidth + 0.5
        var markerMode = false
        switch d.kind {
        case .arrow:
            guard d.points.count >= 2 else { return }
            strokes = Hand.arrow(d.points[0], d.points[1], width: d.lineWidth, &g)
        case .line:
            guard d.points.count >= 2 else { return }
            strokes = [Hand.line(d.points[0], d.points[1], bow: g.r(min(6, hypot(d.points[1].x - d.points[0].x, d.points[1].y - d.points[0].y) * 0.02)), &g)]
        case .circle:
            guard let c = d.points.first else { return }
            let w = d.size.width > 0 ? d.size.width : d.radius * 2, h = d.size.height > 0 ? d.size.height : d.radius * 2
            strokes = [Hand.ellipse(c, rx: w / 2, ry: h / 2, &g)]
        case .rect:
            guard let p = d.points.first else { return }
            strokes = Hand.box(CGRect(origin: p, size: d.size), &g)
        case .highlight:
            guard let p = d.points.first else { return }
            let m = Hand.marker(CGRect(origin: p, size: d.size), &g)
            strokes = m.strokes; width = m.width; markerMode = true
        case .freehand:
            strokes = [Hand.smooth(d.points)]
        case .text, .note: return
        }
        let path = Hand.partial(strokes, k)
        path.lineCapStyle = .round; path.lineJoinStyle = .round
        if markerMode {
            d.color.withAlphaComponent(0.32).setStroke()
            path.lineWidth = width; path.lineCapStyle = .butt
            path.stroke()
            return
        }
        // White under-stroke + soft glow so the ink reads on any background.
        let glow = NSShadow()
        glow.shadowColor = d.color.withAlphaComponent(0.45)
        glow.shadowBlurRadius = 8
        glow.shadowOffset = .zero
        glow.set()
        NSColor.white.withAlphaComponent(0.9).setStroke()
        path.lineWidth = width + 3.5
        path.stroke()
        NSShadow().set()
        d.color.setStroke()
        path.lineWidth = width
        path.stroke()
    }

    /// Handwritten words: plain text with a white edge, or a note card. Letters appear as if being written.
    private func renderWriting(_ d: Drawing, _ k: CGFloat, _ g: inout Hand.RNG) {
        guard let p = d.points.first, !d.text.isEmpty else { return }
        let font = Hand.font(d.fontSize)
        let para = NSMutableParagraphStyle(); para.lineSpacing = 2
        let shown = String(d.text.prefix(Int((CGFloat(d.text.count) * k).rounded(.up))))
        if d.kind == .text {
            let halo: [NSAttributedString.Key: Any] = [.font: font, .strokeColor: NSColor.white, .strokeWidth: 14, .paragraphStyle: para]
            let ink: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: d.color, .paragraphStyle: para]
            let glow = NSShadow(); glow.shadowColor = NSColor.black.withAlphaComponent(0.25); glow.shadowBlurRadius = 6; glow.shadowOffset = .zero
            glow.set()
            NSAttributedString(string: shown, attributes: halo).draw(at: p)
            NSShadow().set()
            NSAttributedString(string: shown, attributes: ink).draw(at: p)
            return
        }
        // Note card: paper with a hand-drawn edge, slightly tilted, text written onto it.
        let ink: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: d.color, .paragraphStyle: para]
        let full = NSAttributedString(string: d.text, attributes: ink)
        let maxW = max(160, d.size.width > 0 ? d.size.width : 360)
        let tb = full.boundingRect(with: CGSize(width: maxW, height: 2000), options: [.usesLineFragmentOrigin, .usesFontLeading])
        let pad: CGFloat = 18
        let card = CGRect(x: p.x, y: p.y, width: ceil(tb.width) + pad * 2, height: ceil(tb.height) + pad * 2)
        let tilt = g.r(0.022)
        let tr = NSAffineTransform()
        tr.translateX(by: card.midX, yBy: card.midY); tr.rotate(byRadians: tilt); tr.translateX(by: -card.midX, yBy: -card.midY)
        tr.concat()
        let appear = min(1, k * 4)
        let shadow = NSShadow(); shadow.shadowColor = NSColor.black.withAlphaComponent(0.28 * appear); shadow.shadowBlurRadius = 14; shadow.shadowOffset = NSSize(width: 0, height: -4)
        shadow.set()
        NSColor(calibratedRed: 1, green: 0.99, blue: 0.95, alpha: 0.96 * appear).setFill()
        NSBezierPath(roundedRect: card, xRadius: 6, yRadius: 6).fill()
        NSShadow().set()
        let edge = Hand.partial(Hand.box(card.insetBy(dx: 3, dy: 3), &g), min(1, k * 2.5))
        edge.lineWidth = 2; edge.lineCapStyle = .round
        d.color.withAlphaComponent(0.7).setStroke()
        edge.stroke()
        NSAttributedString(string: shown, attributes: ink)
            .draw(with: CGRect(x: card.minX + pad, y: card.minY + pad, width: maxW, height: tb.height + 4),
                  options: [.usesLineFragmentOrigin, .usesFontLeading])
    }
}

extension NSColor {
    static func named(_ s: String?) -> NSColor {
        guard let s = s?.lowercased().trimmingCharacters(in: .whitespaces), !s.isEmpty else { return GlideColor.ns }
        let map: [String: NSColor] = ["red": .systemRed, "blue": GlideColor.ns, "green": .systemGreen, "yellow": .systemYellow,
                                      "orange": .systemOrange, "purple": .systemPurple, "pink": .systemPink, "white": .white,
                                      "black": .black, "gray": .systemGray, "grey": .systemGray, "teal": .systemTeal, "cyan": .cyan]
        if let c = map[s] { return c }
        var hex = s.hasPrefix("#") ? String(s.dropFirst()) : s
        if hex.count == 3 { hex = hex.map { "\($0)\($0)" }.joined() }
        guard hex.count == 6, let v = UInt32(hex, radix: 16) else { return GlideColor.ns }
        return NSColor(srgbRed: CGFloat((v >> 16) & 0xff) / 255, green: CGFloat((v >> 8) & 0xff) / 255,
                       blue: CGFloat(v & 0xff) / 255, alpha: 1)
    }
}
