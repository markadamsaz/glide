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
        case .paused: return "Paused – you have control"
        case .confirming: return "Waiting for your OK"
        case .error: return "Problem"
        }
    }
    var color: Color {
        switch self {
        case .idle: return .gray
        case .listening: return .green
        case .thinking: return .purple
        case .acting: return .blue
        case .paused: return .orange
        case .confirming: return .yellow
        case .error: return .red
        }
    }
}

final class HUDModel: ObservableObject {
    @Published var state: AgentState = .idle
    @Published var heard = ""          // live speech transcript
    @Published var reply = ""          // what Glide last said
    @Published var activity = ""       // last action
    @Published var input = ""
    @Published var confirmText: String?
    @Published var cost: Double = 0
    @Published var micOn = true
    @Published var lastStepMs: Int = 0

    var onSubmit: ((String) -> Void)?
    var onStop: (() -> Void)?
    var onConfirm: ((Bool) -> Void)?
    var onToggleMic: (() -> Void)?

    func set(_ change: @escaping (HUDModel) -> Void) {
        if Thread.isMainThread { change(self) } else { DispatchQueue.main.async { change(self) } }
    }
}

struct HUDView: View {
    @ObservedObject var m: HUDModel
    @ObservedObject var settings = Settings.shared
    @FocusState private var focused: Bool
    @State private var pulse = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Circle().fill(m.state.color)
                    .frame(width: 12, height: 12)
                    .scaleEffect(pulse && m.state != .idle && m.state != .paused ? 1.35 : 1)
                    .animation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true), value: pulse)
                    .onAppear { pulse = true }
                Text(m.state.label).font(.system(size: 13, weight: .semibold))
                if !m.activity.isEmpty {
                    Text(m.activity).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 6)
                if m.lastStepMs > 0 {
                    Text("\(m.lastStepMs) ms").font(.system(size: 11).monospacedDigit()).foregroundStyle(.tertiary)
                }
                Text(String(format: "$%.3f", m.cost)).font(.system(size: 11).monospacedDigit()).foregroundStyle(.tertiary)
                Picker("", selection: $settings.speed) {
                    ForEach(SpeedMode.allCases) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).frame(width: 130).labelsHidden()
                Button { m.onToggleMic?() } label: {
                    Image(systemName: m.micOn ? "mic.fill" : "mic.slash.fill")
                }.buttonStyle(.borderless).help("Microphone on/off")
                Button { m.onStop?() } label: {
                    Image(systemName: "stop.circle.fill").font(.system(size: 18)).foregroundStyle(.red)
                }.buttonStyle(.borderless).help("Stop (Esc Esc)")
            }
            if !m.heard.isEmpty {
                Text("“\(m.heard)”").font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(2)
            }
            if !m.reply.isEmpty {
                Text(m.reply).font(.system(size: 14, weight: .medium)).lineLimit(4).textSelection(.enabled)
            }
            if let c = m.confirmText {
                HStack {
                    Image(systemName: "hand.raised.fill").foregroundStyle(.yellow)
                    Text(c).font(.system(size: 13, weight: .semibold)).lineLimit(2)
                    Spacer()
                    Button("Cancel") { m.onConfirm?(false) }.keyboardShortcut(.cancelAction)
                    // ⌘Return, never plain Return: a stray Return keypress must not approve a send/delete.
                    Button("Go ahead ⌘↩") { m.onConfirm?(true) }.keyboardShortcut(.return, modifiers: .command)
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.yellow.opacity(0.15)))
            }
            TextField(m.micOn ? "Speak, or type here…" : "Type what you want…", text: $m.input)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 9).fill(Color.white.opacity(0.08)))
                .focused($focused)
                .onSubmit {
                    let t = m.input.trimmingCharacters(in: .whitespacesAndNewlines)
                    m.input = ""
                    if !t.isEmpty { m.onSubmit?(t) }
                }
        }
        .padding(14)
        .frame(width: 620)
        .background(RoundedRectangle(cornerRadius: 18).fill(.ultraThinMaterial))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.white.opacity(0.12)))
        .environment(\.colorScheme, .dark)
    }
}

final class HUDPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// The floating control bar at the bottom of the screen.
final class HUDController {
    let model = HUDModel()
    private(set) var panel: HUDPanel!

    init() {
        let host = NSHostingView(rootView: HUDView(m: model))
        host.wantsLayer = true
        host.layer?.backgroundColor = .clear
        panel = HUDPanel(contentRect: NSRect(x: 0, y: 0, width: 620, height: 120),
                         styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
                         backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.sharingType = .none
        panel.contentView = host
        host.translatesAutoresizingMaskIntoConstraints = true
        host.autoresizingMask = [.width, .height]
        // Keep the panel sized to its SwiftUI content, anchored at the bottom (it grows upward).
        sub = model.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.fit() }
        }
    }
    private var sub: AnyCancellable?

    private func fit() {
        guard let host = panel.contentView else { return }
        let size = host.fittingSize
        var f = panel.frame
        if abs(f.height - size.height) > 1 {
            f.size.height = size.height // origin is bottom-left, so the bottom edge stays put
            panel.setFrame(f, display: true)
        }
    }

    func show() {
        let screen = NSScreen.screens.first ?? NSScreen.main!
        let size = panel.contentView?.fittingSize ?? NSSize(width: 620, height: 110)
        let vf = screen.visibleFrame
        panel.setFrame(NSRect(x: vf.midX - size.width / 2, y: vf.minY + 24, width: size.width, height: size.height), display: true)
        panel.orderFrontRegardless()
    }

    func hide() { panel.orderOut(nil) }

    func focusInput() {
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    /// Panel frame in global top-left coordinates (what CGEvent uses).
    var globalFrame: CGRect {
        let f = panel.frame
        let mainH = NSScreen.screens.first?.frame.height ?? f.maxY
        return CGRect(x: f.minX, y: mainH - f.maxY, width: f.width, height: f.height)
    }

    /// Glide's own clicks must never land on its bar: let them pass through while it acts nearby.
    func setClickThrough(_ on: Bool) {
        DispatchQueue.main.async { self.panel.ignoresMouseEvents = on }
    }
}
