import AppKit

/// Something Glide drew on top of your screen. Coordinates are global points (top-left origin).
struct Drawing {
    enum Kind: String { case text, arrow, circle, rect, highlight, line, freehand }
    var id: String
    var kind: Kind
    var points: [CGPoint]
    var radius: CGFloat = 0
    var size: CGSize = .zero
    var text: String = ""
    var color: NSColor = GlideColor.ns
    var fontSize: CGFloat = 28
    var lineWidth: CGFloat = 4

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
        window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)))
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        window.sharingType = .readOnly // shows in your screen recordings; Glide's own capture excludes its windows
        view = OverlayView(frame: NSRect(origin: .zero, size: screen.frame.size))
        window.contentView = view
    }

    func show() { window.orderFrontRegardless() }
    func hide() { window.orderOut(nil); clear(nil) }

    var drawings: [Drawing] { view.drawings }

    func add(_ d: Drawing) {
        DispatchQueue.main.async {
            self.view.drawings.removeAll { $0.id == d.id }
            self.view.drawings.append(d)
            self.view.needsDisplay = true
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
        d.color.setStroke()
        switch d.kind {
        case .text:
            guard let p = d.points.first else { return }
            let font = NSFont.systemFont(ofSize: d.fontSize, weight: .bold)
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: d.color]
            let s = NSAttributedString(string: d.text, attributes: attrs)
            let sz = s.size()
            let bg = NSRect(x: p.x - 8, y: p.y - 4, width: sz.width + 16, height: sz.height + 8)
            NSColor.black.withAlphaComponent(0.55).setFill()
            NSBezierPath(roundedRect: bg, xRadius: 8, yRadius: 8).fill()
            s.draw(at: p)
        case .arrow, .line:
            guard d.points.count >= 2 else { return }
            let a = d.points[0], b = d.points[1]
            let path = NSBezierPath()
            path.move(to: a); path.line(to: b)
            path.lineWidth = d.lineWidth; path.lineCapStyle = .round
            path.stroke()
            if d.kind == .arrow {
                let ang = atan2(b.y - a.y, b.x - a.x), len: CGFloat = 18 + d.lineWidth * 2
                let head = NSBezierPath()
                head.move(to: b)
                head.line(to: CGPoint(x: b.x - len * cos(ang - .pi / 7), y: b.y - len * sin(ang - .pi / 7)))
                head.line(to: CGPoint(x: b.x - len * cos(ang + .pi / 7), y: b.y - len * sin(ang + .pi / 7)))
                head.close()
                d.color.setFill(); head.fill()
            }
        case .circle:
            guard let c = d.points.first else { return }
            let path = NSBezierPath(ovalIn: NSRect(x: c.x - d.radius, y: c.y - d.radius, width: d.radius * 2, height: d.radius * 2))
            path.lineWidth = d.lineWidth; path.stroke()
        case .rect, .highlight:
            guard let p = d.points.first else { return }
            let r = NSRect(origin: p, size: d.size)
            let path = NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6)
            if d.kind == .highlight { d.color.withAlphaComponent(0.25).setFill(); path.fill() }
            path.lineWidth = d.lineWidth; path.stroke()
        case .freehand:
            guard d.points.count >= 2 else { return }
            let path = NSBezierPath()
            path.move(to: d.points[0])
            for p in d.points.dropFirst() { path.line(to: p) }
            path.lineWidth = d.lineWidth; path.lineCapStyle = .round; path.lineJoinStyle = .round
            path.stroke()
        }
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
