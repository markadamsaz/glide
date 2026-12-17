import AppKit
import Combine
import SwiftUI

enum AgentState: Equatable {
    case idle, listening, thinking, acting, paused, confirming, error
    var label: String {
        switch self {
        case .idle: return "Ready"
        case .listening: return "Listening"
        case .thinking: return "Thinking"
        case .acting: return "Working"
        case .paused: return "Paused"
        case .confirming: return "Waiting for your OK"
        case .error: return "Problem"
        }
    }
}

/// Glide's palette: everything is blue.
enum GlideColor {
    static let ice = Color(red: 0.86, green: 0.95, blue: 1.0)
    static let sky = Color(red: 0.52, green: 0.80, blue: 1.0)
    static let blue = Color(red: 0.16, green: 0.50, blue: 1.0)
    static let deep = Color(red: 0.05, green: 0.26, blue: 0.86)
    static let navy = Color(red: 0.03, green: 0.14, blue: 0.48)
    static let ns = NSColor(srgbRed: 0.16, green: 0.50, blue: 1.0, alpha: 1)
}

enum DragPhase { case began, changed, ended }

final class HUDModel: ObservableObject {
    @Published var state: AgentState = .idle
    @Published var heard = "" { didSet { heardAt = Date() } }   // live speech transcript
    @Published var reply = "" { didSet { replyAt = Date() } }   // what Glide last said
    @Published var activity = ""       // last action
    @Published var input = ""
    @Published var confirmText: String?
    @Published var cost: Double = 0
    var requestStartCost: Double = 0   // session cost when the current request began (Glide Remote shows the difference)
    @Published var micOn = true
    /// A paired phone's mic is on and heard by Glide's speech engine.
    var phoneMic = false
    /// "Use this Mac's microphone" is off in Settings.
    @Published var micBlocked = false
    @Published var lastStepMs: Int = 0
    @Published var typing = false
    private(set) var heardAt = Date.distantPast
    /// The user is talking right now (words arriving or the mic is loud): show listening, never "Thinking".
    var hearing: Bool { (micOn || phoneMic) && (Date().timeIntervalSince(heardAt) < 1.2 || level > 0.2) }
    private(set) var replyAt = Date.distantPast

    /// Smoothed mic loudness 0...1 (fast attack, slow release). Read every frame by the blob,
    /// so it is deliberately not @Published (it changes ~40 times a second).
    private(set) var level: CGFloat = 0
    func push(level raw: Float) {
        let target = CGFloat(min(1, max(0, raw)))
        level += (target - level) * (target > level ? 0.5 : 0.1)
    }

    var onSubmit: ((String) -> Void)?
    var onStop: (() -> Void)?
    var onConfirm: ((Bool) -> Void)?
    var onToggleMic: (() -> Void)?
    var onWantsTyping: (() -> Void)?
    /// The user has control (took the mouse, or pressed Stop on the phone): the cloud is grey and Glide ignores this
    /// Mac's mic until they click the cloud.
    @Published var userHasControl = false
    var dragging = false
    var onHandBack: (() -> Void)?
    /// Dragging the cloud or the bubble moves Glide's window: .began / .changed / .ended.
    var onDrag: ((DragPhase) -> Void)?
    var onResetPosition: (() -> Void)?
    /// Glide's cursor is out of the cloud doing work: the cloud shows only a faint ghost of the arrow.
    /// Read every frame by the blob (not @Published). kickDir: which way the cloud gets pulled when it leaves/returns.
    var cursorOut = false
    var cursorChangedAt = Date.distantPast
    var kickDir = CGVector(dx: 0, dy: -1)
    /// Where the pill currently is inside the panel (for letting clicks through everywhere else).
    var pillFrame: CGRect = .zero

    func set(_ change: @escaping (HUDModel) -> Void) {
        if Thread.isMainThread { change(self) } else { DispatchQueue.main.async { change(self) } }
    }
}

// MARK: - Top-of-screen UI: the cloud, and one pill that morphs into replies

struct HUDView: View {
    @ObservedObject var m: HUDModel
    @ObservedObject var settings = Settings.shared

    static let size = CGSize(width: 380, height: 300)   // fixed: the window never moves or resizes

    var body: some View {
        VStack(spacing: 4) {
            Blob(model: m)
                .frame(width: 66, height: 66)
                .opacity(m.userHasControl ? 0.6 : (m.micOn ? 1 : 0.45))
                .saturation(m.userHasControl ? 0 : (m.micOn ? 1 : 0.2))
                .animation(.easeInOut(duration: 0.25), value: m.userHasControl)
                .contentShape(Circle())
                .gesture(drag)
                .onTapGesture { if m.userHasControl { m.onHandBack?() } else { m.onToggleMic?() } }
                .contextMenu { menu }
                .help(m.userHasControl ? "You have control · click to hand it back to Glide · drag to move"
                      : m.micOn ? "Click to stop listening · drag to move · right-click for options" : "Click to start listening · drag to move · right-click for options")
            StatusPill(m: m)
                .gesture(drag)
                .background(GeometryReader { g in
                    Color.clear.onAppear { m.pillFrame = g.frame(in: .named("hud")) }
                        .onChange(of: g.frame(in: .named("hud"))) { _, f in m.pillFrame = f }
                })
            Spacer(minLength: 0)
        }
        .frame(width: Self.size.width, height: Self.size.height, alignment: .top)
        .coordinateSpace(name: "hud")
    }

    /// Hold and drag the cloud or the bubble to put Glide anywhere (a plain click still works: it needs a few points
    /// of movement before it counts as a drag).
    private var drag: some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .onChanged { _ in m.onDrag?(m.dragging ? .changed : .began); m.dragging = true }
            .onEnded { _ in m.onDrag?(.ended); m.dragging = false }
    }

    @ViewBuilder private var menu: some View {
        Picker("Speed", selection: $settings.speed) {
            ForEach(SpeedMode.allCases) { Text($0.rawValue).tag($0) }
        }
        Button(m.micOn ? "Turn microphone off" : "Turn microphone on") { m.onToggleMic?() }
        Button("Type a request…") { m.onWantsTyping?() }
        Button("Move back to the top") { m.onResetPosition?() }
        Divider()
        Text(String(format: "This session: $%.3f", m.cost))
        if m.lastStepMs > 0 { Text("Last step: \(m.lastStepMs) ms") }
    }
}

/// The frosted pill under the cloud. Normally "Listening ⏹" / "Working ⏹"; it grows (same style)
/// to show Glide's reply, a confirmation, or the typing box, then shrinks back.
struct StatusPill: View {
    @ObservedObject var m: HUDModel
    var glass = true   // NSVisualEffectView can't be drawn off-screen, so asset renders turn it off
    @FocusState private var focused: Bool

    private enum Mode: Equatable { case status, reply, confirm, typing }

    private func mode(_ now: Date) -> Mode {
        if m.confirmText != nil { return .confirm }
        if m.typing { return .typing }
        // A reply only stays up briefly: an old "Emailed Robert" must never sit there while Glide does something else.
        // (Each new request also clears it.) A question stays longer so there's time to answer.
        let keep: TimeInterval = m.state == .error ? 30 : (m.reply.hasSuffix("?") ? 20 : 6)
        if !m.reply.isEmpty, now.timeIntervalSince(m.replyAt) < keep { return .reply }
        return .status
    }

    /// The user's own words for a moment after they say them, so it's obvious Glide is hearing them.
    private func heardNow(_ now: Date) -> String? {
        guard !m.heard.isEmpty, now.timeIntervalSince(m.heardAt) < 2.5 else { return nil }
        let h = m.heard
        return "“" + (h.count > 42 ? "…" + h.suffix(41) : h) + "”"
    }

    private func status(_ now: Date) -> String {
        // Your words come first whenever you're talking, whatever Glide is doing.
        if m.micOn, m.state != .confirming, let h = heardNow(now) { return h }
        if m.userHasControl { return "You have control · click the cloud" }
        if m.activity.hasPrefix("Stopped") { return m.activity }
        if !m.micOn, m.micBlocked, m.state == .listening || m.state == .idle { return "Mac mic off · talk through your phone" }
        if !m.micOn, m.state == .listening || m.state == .idle { return "Not listening · click the cloud" }
        if m.state == .acting, !m.activity.isEmpty { return m.activity }
        if m.state == .paused { return "Paused – you have control" }
        if m.state == .listening, !m.micOn { return "Ready" }
        return m.state.label
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { ctx in
            let md = mode(ctx.date)
            content(md, now: ctx.date)
                .padding(.leading, md == .status ? 11 : 8)
                .padding(.trailing, md == .status ? 4 : 8)   // expanded: equal sides, so text sits dead centre
                .padding(.vertical, md == .status ? 4 : 8)
                .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(Color.white.opacity(glass ? 0.78 : 0.92)))
                .background(glass ? AnyView(GlassBlur().clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous)))
                                  : AnyView(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(Color(white: 0.93))))
                .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(Color.white.opacity(0.7), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                .animation(.spring(response: 0.38, dampingFraction: 0.86), value: md)
                .animation(.spring(response: 0.38, dampingFraction: 0.86), value: m.reply)
        }
        .environment(\.colorScheme, .light)
    }

    @ViewBuilder private func content(_ md: Mode, now: Date) -> some View {
        switch md {
        case .status:
            HStack(spacing: 7) {
                if m.state == .error {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10)).foregroundStyle(.orange)
                }
                Text(status(now)).font(.system(size: 12, weight: .medium)).foregroundStyle(Color.black.opacity(0.82))
                    .lineLimit(1).truncationMode(.tail).frame(maxWidth: 230).fixedSize()
                    .contentTransition(.opacity)
                stop
            }
        case .reply:
            HStack(alignment: .center, spacing: 8) {
                Color.clear.frame(width: 17, height: 17)   // balances the stop button so the text is truly centred
                Text(m.reply).font(.system(size: 13, weight: .medium)).foregroundStyle(Color.black.opacity(0.85))
                    .lineLimit(5).multilineTextAlignment(.center)
                    .frame(maxWidth: 280, alignment: .center).fixedSize(horizontal: false, vertical: true)
                    .transition(.opacity)
                stop
            }
        case .confirm:
            VStack(alignment: .center, spacing: 9) {
                HStack(alignment: .center, spacing: 6) {
                    Image(systemName: "hand.raised.fill").foregroundStyle(GlideColor.blue)
                    Text(m.confirmText ?? "").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.black.opacity(0.85))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 250).fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    Button { m.onConfirm?(false) } label: {
                        Text("Cancel").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.black.opacity(0.8))
                            .padding(.horizontal, 12).padding(.vertical, 5)
                            .background(Capsule().fill(Color.black.opacity(0.07)))
                    }.buttonStyle(.plain).keyboardShortcut(.cancelAction)
                    // ⌘Return, never plain Return: a stray Return keypress must not approve a send/delete.
                    Button { m.onConfirm?(true) } label: {
                        Text("Go ahead ⌘↩").font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 12).padding(.vertical, 5)
                            .background(Capsule().fill(GlideColor.blue))
                    }.buttonStyle(.plain).keyboardShortcut(.return, modifiers: .command)
                }
                Text(heardNow(now) ?? "Say “go ahead” or “no”")
                    .font(.system(size: 11)).foregroundStyle(Color.black.opacity(heardNow(now) == nil ? 0.4 : 0.7))
                    .lineLimit(1)
            }
            .padding(.trailing, 9)
            .frame(width: 290)
        case .typing:
            HStack(spacing: 8) {
                Color.clear.frame(width: 17, height: 17)
                TextField(m.micOn ? "Type, or just speak…" : "What should Glide do?", text: $m.input)
                    .textFieldStyle(.plain).font(.system(size: 13)).foregroundStyle(Color.black.opacity(0.85))
                    .multilineTextAlignment(.center)
                    .frame(width: 250)
                    .focused($focused)
                    .onAppear { DispatchQueue.main.async { focused = true } }
                    .onExitCommand { m.typing = false; m.input = "" }
                    .onSubmit {
                        let t = m.input.trimmingCharacters(in: .whitespacesAndNewlines)
                        m.input = ""
                        m.typing = false
                        if !t.isEmpty { m.onSubmit?(t) }
                    }
                stop
            }
        }
    }

    private var stop: some View {
        Button { m.onStop?() } label: {
            ZStack {
                Circle().fill(Color.black.opacity(0.88))
                RoundedRectangle(cornerRadius: 1.5).fill(.white).frame(width: 6, height: 6)
            }
            .frame(width: 17, height: 17)
        }
        .buttonStyle(.plain)
        .help("Stop Glide (Esc Esc)")
    }
}

/// The soft blue blob with a cursor arrow inside. Its edge ripples with your voice,
/// breathes when idle and churns while Glide is thinking or working.
struct Blob: View {
    let model: HUDModel
    var fixedLevel: CGFloat? = nil   // for rendering stills/video assets
    var fixedState: AgentState? = nil
    var fixedTime: Double? = nil

    var body: some View {
        TimelineView(.animation) { ctx in
            let t = fixedTime ?? ctx.date.timeIntervalSinceReferenceDate
            Canvas { g, size in
                // The cursor leaving or coming home tugs the cloud like jelly, then it springs back.
                let dt = fixedTime == nil ? Date().timeIntervalSince(model.cursorChangedAt) : 99
                let fade = CGFloat(min(1, max(0, dt / 0.3)))
                let smooth = fade * fade * (3 - 2 * fade)
                let out = fixedTime == nil ? (model.cursorOut ? smooth : 1 - smooth) : 0
                if dt < 1.5 {
                    let w = CGFloat(exp(-dt * 6) * sin(dt * 22))
                    let d = model.kickDir
                    let c = CGPoint(x: size.width / 2, y: size.height / 2)
                    g.translateBy(x: c.x + d.dx * 2.5 * w, y: c.y + d.dy * 2.5 * w)
                    // Stretch along the pull, thin across it.
                    let ang = atan2(d.dy, d.dx)
                    g.rotate(by: .radians(Double(ang)))
                    g.scaleBy(x: 1 + 0.10 * w, y: 1 - 0.08 * w)
                    g.rotate(by: .radians(Double(-ang)))
                    g.translateBy(x: -c.x, y: -c.y)
                }
                Blob.draw(in: &g, size: size, t: t,
                          level: fixedLevel ?? model.level, state: fixedState ?? model.state, out: out)
            }
        }
    }

    static func draw(in g: inout GraphicsContext, size: CGSize, t: Double, level lvl: CGFloat, state: AgentState, out: CGFloat = 0) {
        let busy = state == .thinking || state == .acting
        let c = CGPoint(x: size.width / 2, y: size.height / 2)
        let R = min(size.width, size.height) / 2 * 0.86
        let speed = busy ? 2.2 : 1.0
        // Seven rounded lobes; they deepen and ripple with your voice, and slowly turn.
        let depth = 0.03 + Double(lvl) * 0.25 + (busy ? 0.06 : 0)
        let wob = 0.006 + lvl * 0.025 + (busy ? 0.008 : 0)
        let rot = t * (busy ? 0.5 : 0.12)

        func flower(_ scale: CGFloat) -> Path {
            var p = Path()
            let n = 210
            for i in 0...n {
                let a = Double(i) / Double(n) * 2 * .pi
                // Outline of seven overlapping circles (a cloud); each lobe swells on its own when you talk.
                var lobe = 0.0
                for k in 0..<7 {
                    let ca = Double(k) / 7 * 2 * .pi + rot
                    var dA = a - ca
                    dA = atan2(sin(dA), cos(dA))
                    let rl = 0.40 + depth * 0.25 * sin(t * 2.3 * speed + Double(k) * 1.9)
                    let d = 0.62, sd = d * sin(dA)
                    if abs(sd) <= rl { lobe = max(lobe, d * cos(dA) + (rl * rl - sd * sd).squareRoot()) }
                }
                let ripple = 1 + wob * (sin(2 * a + t * 1.7 * speed) + 0.7 * sin(5 * a - t * 2.6 * speed) + 0.4 * sin(9 * a + t * 3.9 * speed))
                let r = R * scale * CGFloat(lobe * ripple)
                let pt = CGPoint(x: c.x + r * CGFloat(cos(a)), y: c.y + r * CGFloat(sin(a)))
                if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
            }
            p.closeSubpath()
            return p
        }
        let body = flower(1)

        // Soft drop glow behind.
        var halo = g
        halo.addFilter(.blur(radius: R * (0.08 + lvl * 0.12)))
        halo.opacity = 0.35 + Double(lvl) * 0.4
        halo.fill(flower(1.02), with: .color(Color(red: 0.55, green: 0.85, blue: 1)))

        // Milky white body.
        // Milky white while the cursor is home; clear sky-blue glass while it's out working.
        g.fill(body, with: .color(Color(red: 0.93 - 0.33 * out, green: 0.97 - 0.13 * out, blue: 1.0)))

        var inner = g
        inner.clip(to: body)
        // Cyan → blue glow from the middle, fading to the white rim.
        var glow = inner
        glow.addFilter(.blur(radius: R * 0.10))
        glow.fill(Path(ellipseIn: CGRect(x: c.x - R * 0.95, y: c.y - R * 0.95, width: R * 1.9, height: R * 1.9)),
                  with: .radialGradient(Gradient(stops: [
                    .init(color: Color(red: 0.18, green: 0.55, blue: 0.97), location: 0),
                    .init(color: Color(red: 0.25, green: 0.70, blue: 0.98), location: 0.3),
                    .init(color: Color(red: 0.36, green: 0.85, blue: 0.98), location: 0.6),
                    .init(color: Color(red: 0.62, green: 0.92, blue: 1.0, opacity: 0.8), location: 0.82),
                    .init(color: .clear, location: 1)]),
                    center: c, startRadius: 0, endRadius: R * 0.95))
        // Violet-blue hotspot under the pointer; pulses with your voice.
        var hot = inner
        hot.addFilter(.blur(radius: R * 0.16))
        hot.opacity = 0.75 + Double(lvl) * 0.25
        let hr = R * (0.26 + lvl * 0.08)
        hot.fill(Path(ellipseIn: CGRect(x: c.x + R * 0.08 - hr, y: c.y + R * 0.42 - hr * 0.8, width: hr * 2, height: hr * 1.6)),
                 with: .color(Color(red: 0.33, green: 0.36, blue: 0.95)))
        // Inner white rim.
        var rim = inner
        rim.addFilter(.blur(radius: R * 0.05))
        rim.stroke(body, with: .color(.white.opacity(0.95 - 0.6 * Double(out))), lineWidth: R * 0.11)

        // Thin blue-grey outline.
        g.stroke(body, with: .color(Color(red: 0.42, green: 0.52, blue: 0.70, opacity: 0.75)), lineWidth: max(0.6, R * 0.012))

        // Rounded-triangle pointer (tip up-left), navy, nudged by your voice.
        let bob = CGFloat(sin(t * (busy ? 4.5 : 1.8))) * R * (0.008 + lvl * 0.025)
        func P(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: c.x + R * x * 1.2, y: c.y + R * y * 1.2 + bob) }
        // Arrowhead: tip top-left, wing right, notch, tail bottom.
        let A = P(-0.34, -0.36), B = P(0.40, -0.06), D = P(0.15, 0.11), C = P(-0.04, 0.41)
        var tri = Path()
        tri.move(to: CGPoint(x: (C.x + A.x) / 2, y: (C.y + A.y) / 2))
        tri.addArc(tangent1End: A, tangent2End: B, radius: R * 0.13)
        tri.addArc(tangent1End: B, tangent2End: D, radius: R * 0.09)
        tri.addArc(tangent1End: D, tangent2End: C, radius: R * 0.06)
        tri.addArc(tangent1End: C, tangent2End: A, radius: R * 0.09)
        tri.closeSubpath()
        var ghost = g
        ghost.opacity = 1 - 0.8 * Double(out)   // only a faint ghost of the arrow stays while the cursor is out
        ghost.fill(tri, with: .linearGradient(Gradient(colors: [Color(red: 0.03, green: 0.36, blue: 0.47),
                                                            Color(red: 0.02, green: 0.05, blue: 0.36)]),
                                          startPoint: P(0, -0.34), endPoint: P(0, 0.41)))
    }
}

/// macOS frosted glass.
struct GlassBlur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.appearance = NSAppearance(named: .aqua)   // light frosted glass, like Skydive's pill
        v.material = .popover
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

final class HUDPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Glide's UI, pinned to the top centre of the screen just under the menu bar.
final class HUDController {
    let model = HUDModel()
    private(set) var panel: HUDPanel!
    private var mouseTimer: Timer?
    private var forcedThrough = false

    init() {
        let host = NSHostingView(rootView: HUDView(m: model))
        host.wantsLayer = true
        host.layer?.backgroundColor = .clear
        panel = HUDPanel(contentRect: NSRect(origin: .zero, size: HUDView.size),
                         styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
                         backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false
        // Glide's own screen capture already leaves out its windows, so let your screen
        // recordings see the UI (handy for demo videos).
        panel.sharingType = .readOnly
        panel.contentView = host
        host.translatesAutoresizingMaskIntoConstraints = true
        host.autoresizingMask = [.width, .height]
        model.onWantsTyping = { [weak self] in self?.focusInput() }
        model.onDrag = { [weak self] phase in self?.drag(phase) }
        model.onResetPosition = { [weak self] in
            UserDefaults.standard.removeObject(forKey: "hudOrigin")
            self?.place()
        }
        // The window is a fixed size, so clicks on its empty parts must fall through to the app
        // underneath: only the cloud and the pill take the mouse.
        mouseTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self, self.panel.isVisible else { return }
            let p = NSEvent.mouseLocation
            let f = self.panel.frame
            let local = CGPoint(x: p.x - f.minX, y: f.maxY - p.y) // top-left origin, like SwiftUI
            let through = self.forcedThrough || !self.interactiveLocal.contains(local)
            if self.panel.ignoresMouseEvents != through { self.panel.ignoresMouseEvents = through }
        }
    }

    /// Cloud + pill, in panel coordinates (top-left origin).
    private var interactiveLocal: CGRect {
        let w = HUDView.size.width
        let cloud = CGRect(x: w / 2 - 36, y: 0, width: 72, height: 70)
        return cloud.union(model.pillFrame).insetBy(dx: -4, dy: -4)
    }

    private func place() {
        let screen = NSScreen.screens.first ?? NSScreen.main!
        let top = screen.visibleFrame.maxY + 2
        let s = HUDView.size
        var f = NSRect(x: (screen.frame.midX - s.width / 2).rounded(), y: top - s.height, width: s.width, height: s.height)
        // Where the user dragged it last time, if that spot is still on a screen.
        if let saved = UserDefaults.standard.array(forKey: "hudOrigin") as? [Double], saved.count == 2 {
            let g = NSRect(x: saved[0], y: saved[1], width: s.width, height: s.height)
            if NSScreen.screens.contains(where: { $0.frame.insetBy(dx: -40, dy: -40).contains(CGPoint(x: g.midX, y: g.maxY - 40)) }) { f = g }
        }
        if f != panel.frame { panel.setFrame(f, display: true) }
    }

    private var dragStart: (mouse: CGPoint, origin: CGPoint)?

    /// Moves the whole window with the mouse (from global mouse positions, so it can't jitter).
    private func drag(_ phase: DragPhase) {
        let mouse = NSEvent.mouseLocation
        switch phase {
        case .began:
            dragStart = (mouse, panel.frame.origin)
        case .changed:
            guard let s = dragStart else { dragStart = (mouse, panel.frame.origin); return }
            var o = CGPoint(x: s.origin.x + mouse.x - s.mouse.x, y: s.origin.y + mouse.y - s.mouse.y)
            // Keep the cloud reachable: its top can't go above the screen it's on.
            if let scr = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) {
                o.y = min(o.y, scr.frame.maxY - panel.frame.height + 2)
            }
            panel.setFrameOrigin(o)
        case .ended:
            dragStart = nil
            UserDefaults.standard.set([Double(panel.frame.minX), Double(panel.frame.minY)], forKey: "hudOrigin")
        }
    }

    func show() {
        place()
        panel.orderFrontRegardless()
    }

    func hide() { panel.orderOut(nil) }

    func focusInput() {
        model.typing = true
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    /// The whole (fixed) panel in global top-left coordinates (what CGEvent uses).
    var globalFrame: CGRect {
        let f = panel.frame
        let mainH = NSScreen.screens.first?.frame.height ?? f.maxY
        return CGRect(x: f.minX, y: mainH - f.maxY, width: f.width, height: f.height)
    }

    /// The middle of the cloud, global top-left points: where Glide's cursor lives.
    var cloudCentre: CGPoint {
        let g = globalFrame
        return CGPoint(x: g.minX + g.width / 2, y: g.minY + 33)
    }

    func cursorLeft(towards p: CGPoint) {
        let c = cloudCentre
        let l = max(1, hypot(p.x - c.x, p.y - c.y))
        model.kickDir = CGVector(dx: (p.x - c.x) / l, dy: (p.y - c.y) / l)
        model.cursorOut = true; model.cursorChangedAt = Date()
    }

    func cursorCameHome() {
        model.kickDir = CGVector(dx: -model.kickDir.dx, dy: -model.kickDir.dy)
        model.cursorOut = false; model.cursorChangedAt = Date()
    }

    /// Just the cloud and pill, in global top-left coordinates.
    var interactiveGlobalFrame: CGRect {
        let g = globalFrame
        return interactiveLocal.offsetBy(dx: g.minX, dy: g.minY)
    }

    /// Glide's own clicks must never land on its UI: let them pass through while it acts nearby.
    func setClickThrough(_ on: Bool) {
        DispatchQueue.main.async {
            self.forcedThrough = on
            self.panel.ignoresMouseEvents = on || !self.panel.isVisible
        }
    }
}
