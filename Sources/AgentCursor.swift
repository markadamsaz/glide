import AppKit

/// Glide's own pointer, drawn over the screen, so it never has to take yours. It lives in the cloud, pops out and
/// flies to what it works on, clicks with a thin white ring, travels between spots as a little comet that reforms
/// into the arrow where it lands, and flies home into the cloud when the work is done.
/// Coordinates are global points with a top-left origin (the overlay covers the main screen).
final class AgentCursorView: NSView {
    enum Style { case comet, glide }
    private struct Flight { var from: CGPoint; var to: CGPoint; var t0: CFAbsoluteTime; var dur: Double; var style: Style; var homing: Bool }

    private(set) var tip: CGPoint = .zero
    private(set) var visible = false
    private var flight: Flight?
    private var landedAt: CFAbsoluteTime = 0
    private var rings: [(p: CGPoint, t0: CFAbsoluteTime)] = []
    private var timer: Timer?
    /// The cursor reached the cloud and went in (main thread).
    var onHome: (() -> Void)?
    /// Where it is now (main thread), nil while it's in the cloud.
    var position: CGPoint? { visible ? current(CFAbsoluteTimeGetCurrent()).p : nil }
    var flying: Bool { flight != nil }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func fly(from: CGPoint, to: CGPoint, duration: Double, style: Style, homing: Bool = false) {
        let now = CFAbsoluteTimeGetCurrent()
        let start = visible ? current(now).p : from
        visible = true
        flight = Flight(from: start, to: to, t0: now, dur: max(0.05, duration), style: style, homing: homing)
        run()
    }

    func ring(at p: CGPoint) { rings.append((p, CFAbsoluteTimeGetCurrent())); run() }

    func hideNow() { visible = false; flight = nil; rings.removeAll(); needsDisplay = true }

    private func run() {
        needsDisplay = true
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tick() {
        let now = CFAbsoluteTimeGetCurrent()
        if let f = flight, now - f.t0 >= f.dur {
            tip = f.to; flight = nil; landedAt = now
            if f.homing { visible = false; onHome?() }
        }
        rings.removeAll { now - $0.t0 > 0.55 }
        needsDisplay = true
        if flight == nil, rings.isEmpty, now - landedAt > 0.45 { timer?.invalidate(); timer = nil }
    }

    private static func easeInOut(_ u: Double) -> Double { u < 0.5 ? 4 * u * u * u : 1 - pow(-2 * u + 2, 3) / 2 }

    /// Tip position and flight progress (u = 1 when resting).
    private func current(_ now: CFAbsoluteTime) -> (p: CGPoint, u: Double, dir: CGVector, speed: CGFloat) {
        guard let f = flight else { return (tip, 1, CGVector(dx: 1, dy: 0), 0) }
        let u = min(1, max(0, (now - f.t0) / f.dur))
        func at(_ u: Double) -> CGPoint {
            let e = CGFloat(f.style == .glide ? u : Self.easeInOut(u))
            let dx = f.to.x - f.from.x, dy = f.to.y - f.from.y
            let len = max(1, hypot(dx, dy))
            let bow = f.style == .glide ? 0 : min(50, len * 0.07)
            let arc = 4 * e * (1 - e)
            return CGPoint(x: f.from.x + dx * e - dy / len * bow * arc, y: f.from.y + dy * e + dx / len * bow * arc)
        }
        let p = at(u), q = at(max(0, u - 0.02))
        let v = CGVector(dx: p.x - q.x, dy: p.y - q.y)
        let l = max(0.001, hypot(v.dx, v.dy))
        return (p, u, CGVector(dx: v.dx / l, dy: v.dy / l), l / CGFloat(0.02 * f.dur))
    }

    // MARK: drawing

    /// The arrow (tip up-left, rounded), the same shape as the one inside the cloud, with its tip at the origin.
    static let unit: CGFloat = 44
    static func arrowPath() -> CGPath {
        let u = unit
        func P(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: (x + 0.34) * u, y: (y + 0.36) * u) }
        let A = P(-0.34, -0.36), B = P(0.40, -0.06), D = P(0.15, 0.11), C = P(-0.04, 0.41)
        let R = u / 1.2
        let p = CGMutablePath()
        p.move(to: CGPoint(x: (C.x + A.x) / 2, y: (C.y + A.y) / 2))
        p.addArc(tangent1End: A, tangent2End: B, radius: R * 0.13)
        p.addArc(tangent1End: B, tangent2End: D, radius: R * 0.09)
        p.addArc(tangent1End: D, tangent2End: C, radius: R * 0.06)
        p.addArc(tangent1End: C, tangent2End: A, radius: R * 0.09)
        p.closeSubpath()
        return p
    }
    private static let arrow = arrowPath()
    /// The middle of the arrow, measured from its tip.
    static let centre = CGPoint(x: 0.3825 * unit, y: 0.385 * unit)
    private static let ink = [CGColor(srgbRed: 0.08, green: 0.17, blue: 0.26, alpha: 1), CGColor(srgbRed: 0.03, green: 0.06, blue: 0.13, alpha: 1)]

    override func draw(_ dirtyRect: NSRect) {
        guard let g = NSGraphicsContext.current?.cgContext else { return }
        let now = CFAbsoluteTimeGetCurrent()
        for r in rings {
            let a = CGFloat(min(1, (now - r.t0) / 0.5))
            let k = 1 - pow(1 - a, 3)
            let rad = 5 + 26 * k
            let rect = CGRect(x: r.p.x - rad, y: r.p.y - rad, width: rad * 2, height: rad * 2)
            g.setStrokeColor(CGColor(srgbRed: 0.1, green: 0.2, blue: 0.35, alpha: 0.22 * (1 - a)))
            g.setLineWidth(4); g.strokeEllipse(in: rect)
            g.setStrokeColor(CGColor(gray: 1, alpha: 0.95 * (1 - a)))
            g.setLineWidth(2.2); g.strokeEllipse(in: rect)
        }
        guard visible else { return }
        let c = current(now)
        guard let f = flight else {
            // Landed: a quick springy pop, then still.
            let age = now - landedAt
            let s = 1 + 0.16 * CGFloat(exp(-age * 11) * cos(age * 26))
            drawArrow(g, tip: c.p, scale: s, squash: 1, alpha: 1)
            return
        }
        if f.style == .glide { drawArrow(g, tip: c.p, scale: 1, squash: 1, alpha: 1); return }
        let u = c.u
        if u < 0.16 {
            // It turns edge-on, like a card flipping, before it shoots off.
            let k = CGFloat(u / 0.16)
            drawArrow(g, tip: c.p, scale: 1 + 0.08 * k, squash: 1 - 0.72 * k, alpha: 1)
        } else if u < 0.84 {
            drawComet(g, head: CGPoint(x: c.p.x + Self.centre.x * 0.6, y: c.p.y + Self.centre.y * 0.6), dir: c.dir, speed: c.speed)
        } else {
            let k = CGFloat((u - 0.84) / 0.16)
            if f.homing {
                drawComet(g, head: CGPoint(x: c.p.x + Self.centre.x * 0.6, y: c.p.y + Self.centre.y * 0.6), dir: c.dir, speed: c.speed * (1 - k), alpha: 1 - k)
            } else {
                // Reforms into the arrow, a little big, then springs to size.
                drawArrow(g, tip: c.p, scale: 0.45 + 0.71 * k, squash: 0.3 + 0.7 * k, alpha: 1)
            }
        }
    }

    private func drawArrow(_ g: CGContext, tip: CGPoint, scale: CGFloat, squash: CGFloat, alpha: CGFloat) {
        g.saveGState()
        g.translateBy(x: tip.x + Self.centre.x, y: tip.y + Self.centre.y)
        g.scaleBy(x: scale * squash, y: scale)
        g.translateBy(x: -Self.centre.x, y: -Self.centre.y)
        g.setAlpha(alpha)
        // A soft sky-blue glow (shows on dark pages) under a dark drop shadow (shows on light ones).
        g.setShadow(offset: .zero, blur: 14, color: CGColor(srgbRed: 0.45, green: 0.78, blue: 1, alpha: 0.9))
        g.addPath(Self.arrow); g.setFillColor(.white); g.fillPath()
        g.setShadow(offset: CGSize(width: 0, height: 2), blur: 6, color: CGColor(gray: 0, alpha: 0.4))
        g.addPath(Self.arrow); g.setFillColor(.white); g.fillPath()
        g.setShadow(offset: .zero, blur: 0, color: nil)
        // White outline: stroke inside a slightly smaller copy.
        g.translateBy(x: Self.centre.x, y: Self.centre.y)
        g.scaleBy(x: 0.80, y: 0.80)   // a thick white outline, like the recording
        g.translateBy(x: -Self.centre.x, y: -Self.centre.y)
        g.addPath(Self.arrow)
        g.clip()
        let grad = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: Self.ink as CFArray, locations: [0, 1])!
        g.drawLinearGradient(grad, start: .zero, end: CGPoint(x: 0, y: Self.unit * 0.8), options: [])
        g.restoreGState()
    }

    /// A teardrop: round head where it's going, a pointed tail behind that grows with its speed.
    private func drawComet(_ g: CGContext, head: CGPoint, dir: CGVector, speed: CGFloat, alpha: CGFloat = 1) {
        let r: CGFloat = 8.5
        let len = min(130, max(r * 1.5, speed * 0.045))
        let nx = -dir.dy, ny = dir.dx
        let tail = CGPoint(x: head.x - dir.dx * len, y: head.y - dir.dy * len)
        let p = CGMutablePath()
        p.move(to: tail)
        p.addQuadCurve(to: CGPoint(x: head.x + nx * r, y: head.y + ny * r),
                       control: CGPoint(x: head.x - dir.dx * len * 0.35 + nx * r, y: head.y - dir.dy * len * 0.35 + ny * r))
        p.addArc(center: head, radius: r, startAngle: atan2(ny, nx), endAngle: atan2(-ny, -nx), clockwise: dir.dx * ny - dir.dy * nx > 0)
        p.addQuadCurve(to: tail, control: CGPoint(x: head.x - dir.dx * len * 0.35 - nx * r, y: head.y - dir.dy * len * 0.35 - ny * r))
        p.closeSubpath()
        g.saveGState()
        g.setAlpha(alpha)
        g.setShadow(offset: .zero, blur: 12, color: CGColor(srgbRed: 0.45, green: 0.78, blue: 1, alpha: 0.85))
        g.addPath(p); g.setFillColor(.white); g.fillPath()
        g.setShadow(offset: CGSize(width: 0, height: 1), blur: 4, color: CGColor(gray: 0, alpha: 0.35))
        g.addPath(p); g.setFillColor(.white); g.fillPath()
        g.setShadow(offset: .zero, blur: 0, color: nil)
        g.addPath(p); g.setFillColor(Self.ink[1]); g.setStrokeColor(.white); g.setLineWidth(2.4)
        g.drawPath(using: .fillStroke)
        g.restoreGState()
    }
}
