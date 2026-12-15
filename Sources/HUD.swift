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

final class HUDModel: ObservableObject {
    @Published var state: AgentState = .idle
    @Published var heard = "" { didSet { heardAt = Date() } }   // live speech transcript
    @Published var reply = "" { didSet { replyAt = Date() } }   // what Glide last said
    @Published var activity = ""       // last action
    @Published var input = ""
    @Published var confirmText: String?
    @Published var cost: Double = 0
    @Published var micOn = true
    @Published var lastStepMs: Int = 0
    @Published var typing = false
    private(set) var heardAt = Date.distantPast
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

    func set(_ change: @escaping (HUDModel) -> Void) {
        if Thread.isMainThread { change(self) } else { DispatchQueue.main.async { change(self) } }
    }
}

// MARK: - Top-of-screen UI: blob, status pill, speech bubble

struct HUDView: View {
    @ObservedObject var m: HUDModel
    @ObservedObject var settings = Settings.shared
    @FocusState private var focused: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { ctx in
            VStack(spacing: 4) {
                Blob(model: m)
                    .frame(width: 66, height: 66)
                    .contentShape(Circle())
                    .onTapGesture { m.onWantsTyping?() }
                    .contextMenu { menu }
                    .help("Click to type · right-click for options")
                StatusPill(m: m)
                bubble(now: ctx.date)
                if m.typing { field }
            }
            .padding(.horizontal, 14).padding(.bottom, 12)
            .fixedSize()
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.8), value: m.state)
        .animation(.spring(response: 0.32, dampingFraction: 0.8), value: m.confirmText)
        .animation(.spring(response: 0.32, dampingFraction: 0.8), value: m.typing)
    }

    @ViewBuilder private var menu: some View {
        Picker("Speed", selection: $settings.speed) {
            ForEach(SpeedMode.allCases) { Text($0.rawValue).tag($0) }
        }
        Button(m.micOn ? "Turn microphone off" : "Turn microphone on") { m.onToggleMic?() }
        Button("Type a request…") { m.onWantsTyping?() }
        Divider()
        Text(String(format: "This session: $%.3f", m.cost))
        if m.lastStepMs > 0 { Text("Last step: \(m.lastStepMs) ms") }
    }

    @ViewBuilder private func bubble(now: Date) -> some View {
        if let c = m.confirmText {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "hand.raised.fill").foregroundStyle(GlideColor.sky)
                    Text(c).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    Spacer()
                    Button { m.onConfirm?(false) } label: {
                        Text("Cancel").font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(Capsule().fill(Color.white.opacity(0.16)))
                    }.buttonStyle(.plain).keyboardShortcut(.cancelAction)
                    // ⌘Return, never plain Return: a stray Return keypress must not approve a send/delete.
                    Button { m.onConfirm?(true) } label: {
                        Text("Go ahead ⌘↩").font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(Capsule().fill(GlideColor.blue))
                    }.buttonStyle(.plain).keyboardShortcut(.return, modifiers: .command)
                }
            }
            .padding(12)
            .frame(width: 330)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.black.opacity(0.88)))
            .transition(.scale(scale: 0.85, anchor: .top).combined(with: .opacity))
        } else if let (text, live) = bubbleText(now: now) {
            Text(text)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(live ? Color.white.opacity(0.72) : .white)
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .frame(maxWidth: 340)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 17, style: .continuous).fill(Color.black.opacity(0.86)))
                .transition(.scale(scale: 0.85, anchor: .top).combined(with: .opacity))
        }
    }

    /// What you just said (while it's fresh), else Glide's last reply for a few seconds.
    private func bubbleText(now: Date) -> (String, Bool)? {
        if !m.heard.isEmpty, now.timeIntervalSince(m.heardAt) < 3, m.state == .listening || m.state == .thinking {
            return ("“\(m.heard)”", true)
        }
        let replyFor: TimeInterval = m.state == .error ? 30 : 7
        if !m.reply.isEmpty, now.timeIntervalSince(m.replyAt) < replyFor { return (m.reply, false) }
        return nil
    }

    private var field: some View {
        TextField(m.micOn ? "Type, or just speak…" : "What should Glide do?", text: $m.input)
            .textFieldStyle(.plain)
            .font(.system(size: 13))
            .foregroundStyle(.white)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .frame(width: 330)
            .background(Capsule().fill(Color.black.opacity(0.86)))
            .overlay(Capsule().stroke(GlideColor.blue.opacity(0.7), lineWidth: 1))
            .focused($focused)
            .onAppear { DispatchQueue.main.async { focused = true } }
            .onExitCommand { m.typing = false; m.input = "" }
            .onSubmit {
                let t = m.input.trimmingCharacters(in: .whitespacesAndNewlines)
                m.input = ""
                m.typing = false
                if !t.isEmpty { m.onSubmit?(t) }
            }
            .transition(.opacity)
    }
}

/// Frosted pill under the blob: "Listening ⏹", "Working ⏹", or the current action.
struct StatusPill: View {
    @ObservedObject var m: HUDModel
    var glass = true   // NSVisualEffectView can't be drawn off-screen, so asset renders turn it off

    private var text: String {
        if m.state == .acting, !m.activity.isEmpty { return m.activity }
        if m.state == .paused { return "Paused – you have control" }
        if m.state == .listening, !m.micOn { return "Ready" }
        return m.state.label
    }

    var body: some View {
        HStack(spacing: 7) {
            if m.state == .error {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10)).foregroundStyle(.orange)
            }
            Text(text)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.black.opacity(0.82))
                .lineLimit(1)
                .frame(maxWidth: 220)
                .fixedSize()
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
        .padding(.leading, 11).padding(.trailing, 4).padding(.vertical, 4)
        .background(Capsule().fill(Color.white.opacity(glass ? 0.78 : 0.92)))   // white tint on top of the glass
        .background(glass ? AnyView(GlassBlur().clipShape(Capsule())) : AnyView(Capsule().fill(Color(white: 0.93))))
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.7), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
        .environment(\.colorScheme, .light)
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
                Blob.draw(in: &g, size: size, t: t,
                          level: fixedLevel ?? model.level, state: fixedState ?? model.state)
            }
        }
    }

    static func draw(in g: inout GraphicsContext, size: CGSize, t: Double, level lvl: CGFloat, state: AgentState) {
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
        g.fill(body, with: .color(Color(red: 0.93, green: 0.97, blue: 1.0)))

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
        rim.stroke(body, with: .color(.white.opacity(0.95)), lineWidth: R * 0.11)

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
        g.fill(tri, with: .linearGradient(Gradient(colors: [Color(red: 0.03, green: 0.36, blue: 0.47),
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

    init() {
        let host = NSHostingView(rootView: HUDView(m: model))
        host.wantsLayer = true
        host.layer?.backgroundColor = .clear
        panel = HUDPanel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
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
        // Keep the panel sized to its content, centred, top edge pinned under the menu bar.
        sub = model.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.fit() }
        }
        // Bubbles expire on a clock, not on a model change: re-fit now and then so the panel shrinks back.
        refit = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self, self.panel.isVisible else { return }
            self.fit()
        }
    }
    private var refit: Timer?
    private var sub: AnyCancellable?

    private func fit() {
        guard let host = panel.contentView else { return }
        let size = host.fittingSize
        let screen = NSScreen.screens.first ?? NSScreen.main!
        let top = screen.visibleFrame.maxY + 2
        let f = NSRect(x: (screen.frame.midX - size.width / 2).rounded(), y: top - size.height,
                       width: size.width, height: size.height)
        if f != panel.frame { panel.setFrame(f, display: true) }
    }

    func show() {
        fit()
        panel.orderFrontRegardless()
    }

    func hide() { panel.orderOut(nil) }

    func focusInput() {
        model.typing = true
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    /// Panel frame in global top-left coordinates (what CGEvent uses).
    var globalFrame: CGRect {
        let f = panel.frame
        let mainH = NSScreen.screens.first?.frame.height ?? f.maxY
        return CGRect(x: f.minX, y: mainH - f.maxY, width: f.width, height: f.height)
    }

    /// Glide's own clicks must never land on its UI: let them pass through while it acts nearby.
    func setClickThrough(_ on: Bool) {
        DispatchQueue.main.async { self.panel.ignoresMouseEvents = on }
    }
}
