import AppKit

/// Turns Glide's drawings into pen strokes that look drawn by hand: slightly bowed lines, loops that
/// overshoot where they started, open "V" arrowheads, marker highlights. Each drawing's wobble is seeded
/// by its id, so it stays still while it animates and redraws.
enum Hand {
    struct RNG {
        var s: UInt64
        init(_ key: String) {
            var h: UInt64 = 1469598103934665603
            for b in key.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
            s = h | 1
        }
        mutating func unit() -> CGFloat { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return CGFloat(s % 1_000_003) / 1_000_003 }
        mutating func r(_ a: CGFloat) -> CGFloat { (unit() * 2 - 1) * a }
    }

    /// Handwriting families that ship with macOS, nicest first.
    static let fonts = ["Bradley Hand", "Noteworthy", "Marker Felt", "Chalkboard SE", "Chalkduster",
                        "Comic Sans MS", "Snell Roundhand", "Apple Chancery", "Savoye LET", "Zapfino", "Papyrus"]

    static func font(_ size: CGFloat, family: String = Settings.shared.drawFont) -> NSFont {
        let fm = NSFontManager.shared
        if family == "System" { return NSFont.systemFont(ofSize: size, weight: .semibold) }
        return fm.font(withFamily: family, traits: .boldFontMask, weight: 9, size: size)
            ?? fm.font(withFamily: family, traits: [], weight: 5, size: size)
            ?? NSFont(name: family, size: size)
            ?? NSFont.systemFont(ofSize: size, weight: .semibold)
    }

    // MARK: strokes

    static func line(_ a: CGPoint, _ b: CGPoint, bow: CGFloat, _ g: inout RNG) -> [CGPoint] {
        let dx = b.x - a.x, dy = b.y - a.y, len = max(1, hypot(dx, dy))
        let nx = -dy / len, ny = dx / len
        let n = max(10, Int(len / 5))
        let (f1, p1, a1) = (1.0 + g.unit() * 1.5, g.unit() * .pi * 2, min(1.6, len * 0.006))
        return (0...n).map { i in
            let t = CGFloat(i) / CGFloat(n)
            let off = bow * sin(.pi * t) + a1 * sin(2 * .pi * f1 * t + p1)
            return CGPoint(x: a.x + dx * t + nx * off, y: a.y + dy * t + ny * off)
        }
    }

    static func ellipse(_ c: CGPoint, rx: CGFloat, ry: CGFloat, _ g: inout RNG) -> [CGPoint] {
        let start = -2.3 + g.r(0.5)                // people start a circle near the top left
        let sweep = 2 * .pi + 0.42 + g.r(0.12)     // and run past where they began
        let tilt = g.r(0.07)
        let phase = g.unit() * .pi * 2
        let n = 90
        return (0...n).map { i in
            let t = CGFloat(i) / CGFloat(n)
            let th = start + sweep * t
            let k = 1 + 0.03 * sin(th * 2 + phase) + (t - 0.5) * 0.09   // a gentle spiral, so the ends don't meet
            let x = cos(th) * rx * k, y = sin(th) * ry * k
            return CGPoint(x: c.x + x * cos(tilt) - y * sin(tilt), y: c.y + x * sin(tilt) + y * cos(tilt))
        }
    }

    static func box(_ r: CGRect, _ g: inout RNG) -> [[CGPoint]] {
        func j(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x + g.r(2.5), y: p.y + g.r(2.5)) }
        let c = [j(CGPoint(x: r.minX, y: r.minY)), j(CGPoint(x: r.maxX, y: r.minY)),
                 j(CGPoint(x: r.maxX, y: r.maxY)), j(CGPoint(x: r.minX, y: r.maxY))]
        return (0..<4).map { i in
            let a = c[i], b = c[(i + 1) % 4]
            let len = max(1, hypot(b.x - a.x, b.y - a.y))
            let ux = (b.x - a.x) / len, uy = (b.y - a.y) / len
            let e1 = 2 + g.unit() * 4, e2 = 3 + g.unit() * 6   // corners overshoot a little
            return line(CGPoint(x: a.x - ux * e1, y: a.y - uy * e1), CGPoint(x: b.x + ux * e2, y: b.y + uy * e2),
                        bow: g.r(min(4, len * 0.015)), &g)
        }
    }

    static func arrow(_ a: CGPoint, _ b: CGPoint, width: CGFloat, _ g: inout RNG) -> [[CGPoint]] {
        let len = hypot(b.x - a.x, b.y - a.y)
        let shaft = line(a, b, bow: (g.unit() > 0.5 ? 1 : -1) * min(28, len * 0.09), &g)
        let tail = shaft[max(0, shaft.count - 4)]
        let ang = atan2(b.y - tail.y, b.x - tail.x)
        let hl = 16 + width * 2.2
        func wing(_ s: CGFloat) -> [CGPoint] {
            let a2 = ang + .pi - s * (0.5 + g.r(0.08))
            let l = hl * (1 + g.r(0.12))
            return line(b, CGPoint(x: b.x + l * cos(a2), y: b.y + l * sin(a2)), bow: g.r(1.5), &g)
        }
        return [shaft, wing(1), wing(-1)]
    }

    /// Marker strokes across the area, like a highlighter going back and forth.
    static func marker(_ r: CGRect, _ g: inout RNG) -> (strokes: [[CGPoint]], width: CGFloat) {
        let rows = max(1, Int((r.height / 22).rounded()))
        let w = r.height / CGFloat(rows) * 1.15
        var pts: [CGPoint] = []
        for i in 0..<rows {
            let y = r.minY + (CGFloat(i) + 0.5) * r.height / CGFloat(rows)
            let (x0, x1) = i % 2 == 0 ? (r.minX + 2, r.maxX - 2) : (r.maxX - 2, r.minX + 2)
            pts += line(CGPoint(x: x0, y: y + g.r(1.5)), CGPoint(x: x1, y: y + g.r(1.5)), bow: g.r(2), &g)
        }
        return ([pts], w)
    }

    static func smooth(_ p: [CGPoint]) -> [CGPoint] {
        guard p.count > 2 else { return p }
        var out: [CGPoint] = []
        for i in 0..<(p.count - 1) {
            let p0 = p[max(0, i - 1)], p1 = p[i], p2 = p[i + 1], p3 = p[min(p.count - 1, i + 2)]
            for s in 0..<6 {
                let t = CGFloat(s) / 6, t2 = t * t, t3 = t2 * t
                func cr(_ a: CGFloat, _ b: CGFloat, _ c: CGFloat, _ d: CGFloat) -> CGFloat {
                    0.5 * (2 * b + (-a + c) * t + (2 * a - 5 * b + 4 * c - d) * t2 + (-a + 3 * b - 3 * c + d) * t3)
                }
                out.append(CGPoint(x: cr(p0.x, p1.x, p2.x, p3.x), y: cr(p0.y, p1.y, p2.y, p3.y)))
            }
        }
        out.append(p[p.count - 1])
        return out
    }

    // MARK: drawing with a moving pen

    /// Builds the visible part of the strokes: everything up to `progress` (0...1) of their total length.
    static func partial(_ strokes: [[CGPoint]], _ progress: CGFloat) -> NSBezierPath {
        let lens = strokes.map { s in zip(s, s.dropFirst()).reduce(CGFloat(0)) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) } }
        var left = lens.reduce(0, +) * min(1, max(0, progress))
        let path = NSBezierPath()
        for s in strokes {
            guard let first = s.first, left > 0 else { break }
            path.move(to: first)
            for (a, b) in zip(s, s.dropFirst()) {
                let l = hypot(b.x - a.x, b.y - a.y)
                if l <= left { path.line(to: b); left -= l }
                else { let t = left / max(l, 0.001); path.line(to: CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)); left = 0; break }
            }
        }
        return path
    }

    static func ease(_ k: CGFloat) -> CGFloat { k < 0.5 ? 2 * k * k : 1 - pow(-2 * k + 2, 2) / 2 }
}

extension Drawing {
    /// How long the pen takes to draw it.
    var drawDuration: Double {
        switch kind {
        case .text: return min(1.1, 0.15 + Double(text.count) * 0.03)
        case .note: return min(1.8, 0.35 + Double(text.count) * 0.018)
        case .arrow: return 0.5
        case .highlight: return 0.4
        default: return 0.55
        }
    }
}
