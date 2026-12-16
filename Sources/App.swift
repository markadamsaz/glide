import AppKit
import AVFoundation
import Carbon.HIToolbox
import SwiftUI

/// Global ⌃⌥Space hotkey via Carbon (no extra permission needed).
final class HotKey {
    private var ref: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    fileprivate static var action: (() -> Void)?

    init(keyCode: UInt32 = UInt32(kVK_Space), modifiers: UInt32 = UInt32(controlKey | optionKey), action: @escaping () -> Void) {
        HotKey.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { HotKey.action?() }
            return noErr
        }, 1, &spec, nil, &handlerRef)
        let id = EventHotKeyID(signature: OSType(0x474C4445), id: 1) // 'GLDE'
        RegisterEventHotKey(keyCode, modifiers, id, GetApplicationEventTarget(), 0, &ref)
    }
}

/// Glide's speaking voice: the Mac's own voice, or any OpenRouter speech model and voice, with prices.
struct VoiceSection: View {
    @ObservedObject var s = Settings.shared
    @ObservedObject var cat = SpeechCatalog.shared
    @State private var sampleStatus = ""

    private var current: SpeechCatalog.Model? { cat.model(s.ttsModel) }

    var body: some View {
        Section("Glide's voice") {
            Toggle("Speak replies out loud", isOn: $s.speakReplies)
            Picker("Voice model", selection: $s.ttsModel) {
                Text("Mac voice (free, on this Mac)").tag("apple")
                if s.ttsModel != "apple" && current == nil { Text(s.ttsModel).tag(s.ttsModel) }
                ForEach(cat.models) { m in
                    Text("\(m.name)  ·  \(m.priceLabel)").tag(m.id)
                }
            }
            .onChange(of: s.ttsModel) { _, id in
                if let m = cat.model(id), !m.voices.contains(s.ttsVoice) { s.ttsVoice = m.voices.first ?? "" }
            }
            if s.ttsModel != "apple" {
                if let m = current, !m.voices.isEmpty {
                    Picker("Voice", selection: $s.ttsVoice) {
                        if !m.voices.contains(s.ttsVoice) { Text(s.ttsVoice.isEmpty ? "Default" : s.ttsVoice).tag(s.ttsVoice) }
                        ForEach(m.voices, id: \.self) { Text($0).tag($0) }
                    }
                } else {
                    TextField("Voice (name or id; empty = model's default)", text: $s.ttsVoice)
                }
                if let m = current {
                    Text(priceDetail(m)).font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack {
                Button("Play sample") { sample() }
                Button("Refresh list") { cat.refresh() }
                Text(sampleStatus.isEmpty ? cat.status : sampleStatus).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Text("Prices are OpenRouter's, estimated for short replies (about one sentence). Voice costs show under Usage. If a voice fails, Glide uses the Mac voice.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func priceDetail(_ m: SpeechCatalog.Model) -> String {
        func usd(_ v: Double) -> String { v >= 0.01 ? String(format: "$%.2f", v) : String(format: "$%.4f", v) }
        var parts: [String] = []
        if m.prompt > 0 { parts.append("\(usd(m.prompt * 1_000_000)) per 1M input \(m.completion > 0 ? "tokens" : "characters")") }
        if m.completion > 0 { parts.append("\(usd(m.completion * 1_000_000)) per 1M audio tokens") }
        return (parts.isEmpty ? "Free" : parts.joined(separator: " + ")) + " · \(m.voices.count) voices"
    }

    private func sample() {
        let text = "Hi, I'm Glide. Tell me what you need and I'll do it."
        if s.ttsModel == "apple" {
            let u = AVSpeechUtterance(string: text); u.rate = 0.55
            SampleTTS.shared.speak(u); sampleStatus = "Mac voice"; return
        }
        sampleStatus = "Loading sample…"
        CloudSpeaker.shared.speak(text, model: s.ttsModel, voice: s.ttsVoice, key: s.apiKey) { ok in
            sampleStatus = ok ? "" : "That voice didn't work. Try another (see ~/Library/Logs/Glide.log)."
        }
    }
}

enum SampleTTS { static let shared = AVSpeechSynthesizer() }

struct SettingsView: View {
    @ObservedObject var s = Settings.shared
    @State private var keyStatus = ""
    @State private var keyDraft = ""
    let client: OpenRouterClient

    var body: some View {
        Form {
            Section("OpenRouter") {
                SecureField("API key (sk-or-…)", text: $keyDraft)
                    .onAppear { keyDraft = s.apiKey }
                HStack {
                    Button("Save key") { s.apiKey = keyDraft; test() }
                    Button("Test") { test() }
                    Text(keyStatus).font(.caption).foregroundStyle(.secondary)
                }
                Text("Stored only on this Mac in ~/Library/Application Support/Glide (readable by you only).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Behaviour") {
                Picker("Speed", selection: $s.speed) { ForEach(SpeedMode.allCases) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.segmented)
                HStack {
                    Text("Mouse speed")
                    Slider(value: $s.mouseSpeed, in: 0.25...2.0)
                    Text(String(format: "%.2g×", s.mouseSpeed)).monospacedDigit().frame(width: 40)
                }
                Toggle("Use this Mac's microphone", isOn: $s.macMicAllowed)
                Text(s.macMicAllowed ? "Turn off when you step away: Glide then hears nothing in the room, and only your paired phone can talk to it. The cloud button can't turn it back on, and neither can the phone disconnecting."
                     : "Off: Glide hears nothing through this Mac. Talk to it through your paired phone (Glide Remote). Typing in the bar still works.")
                    .font(.caption).foregroundStyle(s.macMicAllowed ? Color.secondary : Color.orange)
                Toggle("Listen to my voice", isOn: $s.voiceEnabled).disabled(!s.macMicAllowed)
                Toggle("Start acting while I'm still talking", isOn: $s.actWhileTalking)
                Picker("Speech recognition", selection: $s.speechEngine) {
                    Text("Apple on-device (instant, free, private)").tag("apple")
                    Text("Cloud (better with names, ~1 s, words can change)").tag("whisper")
                }
                if s.speechEngine == "whisper" {
                    TextField("Whisper model", text: $s.whisperModel).font(.system(size: 12, design: .monospaced))
                }
                Text("Changes apply the next time you start Glide (⌃⌥Space twice).").font(.caption).foregroundStyle(.secondary)
            }
            VoiceSection()
            Section("Drawing on your screen") {
                Picker("Handwriting", selection: $s.drawFont) {
                    ForEach(Hand.fonts + ["System"], id: \.self) { f in
                        Text(f == "System" ? "System (neat)" : f).font(Font(Hand.font(14, family: f))).tag(f)
                    }
                }
                HStack(spacing: 14) {
                    Text("Click here →").font(Font(Hand.font(22, family: s.drawFont))).foregroundStyle(GlideColor.blue)
                    Text("remember: milk, eggs").font(Font(Hand.font(18, family: s.drawFont))).foregroundStyle(GlideColor.blue)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 5).fill(Color(red: 1, green: 0.99, blue: 0.95)))
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(GlideColor.blue.opacity(0.6), lineWidth: 1.5))
                        .rotationEffect(.degrees(-1.2))
                }
                .padding(.vertical, 4)
                Text("Glide writes notes, labels and arrows by hand in this style. Changes show right away.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Controls") {
                Text("⌃⌥Space start/stop  •  Esc Esc stop  •  click anywhere to take over  •  click the Glide app to open this window")
                    .font(.caption)
            }
        }
        .formStyle(.grouped)
    }

    private func test() {
        keyStatus = "Checking…"
        let k = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { let r = await client.check(key: k); await MainActor.run { keyStatus = r } }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let agent = Agent()
    private var status: NSStatusItem!
    private var hotkey: HotKey?
    private var settingsWindow: NSWindow?

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.applicationIconImage = Self.icon()
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status.button?.image = NSImage(systemSymbolName: "wind", accessibilityDescription: "Glide")
        let menu = NSMenu()
        menu.addItem(withTitle: "Start / Stop  (⌃⌥Space)", action: #selector(toggle), keyEquivalent: "")
        menu.addItem(withTitle: "Open Glide…  (model, memory, settings)", action: #selector(openSettings), keyEquivalent: ",")
        menu.addItem(withTitle: "Permissions…", action: #selector(openPermissions), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Glide", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.items.forEach { $0.target = $0.action == #selector(NSApplication.terminate(_:)) ? nil : self }
        status.menu = menu
        hotkey = HotKey { [weak self] in self?.agent.toggleSession() }
        NotificationCenter.default.addObserver(forName: .glideOpenSettings, object: nil, queue: .main) { [weak self] _ in
            self?.openSettings()
        }
        // Ask for everything up front so the first session just works.
        if !AXScanner.hasPermission { AXScanner.requestPermission() }
        if !ScreenCapture.hasPermission { ScreenCapture.requestPermission() }
        if Settings.shared.apiKey.isEmpty { openWindow(tab: .settings) } else { agent.startSession() }
        // No big window at launch: it covered the screen, and Glide can't see its own windows, so it
        // answered about the app underneath ("Claude is already open"). Settings live in the menu bar.
        NotificationCenter.default.addObserver(forName: .glideTaskStarting, object: nil, queue: .main) { [weak self] _ in
            // A task is starting: Glide's own window gets out of the way so the screen matches what Glide sees.
            if let w = self?.settingsWindow, w.isVisible { w.orderOut(nil); Log.write("hid Glide's window for the task") }
        }
        if CommandLine.arguments.contains("--dev-inbox") { startDevInbox() }
        RemoteServer.shared.agent = agent
        if Settings.shared.remoteEnabled { RemoteServer.shared.apply(enabled: true) }
        else { Tailscale.shared.refresh() }
    }

    /// Testing aid, only when launched with --dev-inbox: text written to
    /// ~/Library/Application Support/Glide/inbox.txt is treated as typed input, then the file is deleted.
    private var devTimer: Timer?
    private func startDevInbox() {
        let url = Settings.supportDir.appendingPathComponent("inbox.txt")
        Log.write("dev inbox on: \(url.path)")
        agent.noMic = CommandLine.arguments.contains("--no-mic")
        devTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
            try? FileManager.default.removeItem(at: url)
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty, let self else { return }
            if !self.agent.sessionActive { self.agent.startSession() }
            // Test lines: "~words" = live words while still talking, "!words" = finished spoken request.
            for line in t.split(separator: "\n").map(String.init) {
                if line == "#stop" { self.agent.haltTask(hold: true) }   // the phone's Stop button
                else if line == "#reset" { self.agent.resetForTest() }
                else if line == "#pair" {   // a pairing code for testing Glide Remote (dev inbox only)
                    let c = RemoteServer.shared.auth.newPairingCode()
                    try? c.code.write(to: Settings.supportDir.appendingPathComponent("dev-pair.txt"), atomically: true, encoding: .utf8)
                }
                else if line == "#cursor" {   // Glide's own cursor: fly to two spots and ring (no clicks)
                    let o = self.agent.overlay
                    DispatchQueue.global().async {
                        for p in [CGPoint(x: 400, y: 500), CGPoint(x: 900, y: 300)] { o.flyCursor(to: p); o.clickRing(at: p); usleep(500_000) }
                    }
                }
                else if line == "#forget-apps" { AppMemory.shared.clear() }   // test runner: a cold start   // test runner: next task starts clean
                else if line.hasPrefix("~") { self.agent.livePartial(String(line.dropFirst())) }
                else if line.hasPrefix("!") { self.agent.userInput(String(line.dropFirst()), spoken: true) }
                else { self.agent.userInput(line, spoken: false) }
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Clicking the app opens its window (and the bar, if Glide isn't running).
        if !agent.sessionActive { agent.startSession() }
        openSettings()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    @objc func toggle() { agent.toggleSession() }

    @objc func openSettings() { openWindow(tab: .model) }

    func openWindow(tab: HomeView.Tab) {
        if settingsWindow == nil || tab == .settings {
            let w = settingsWindow ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 600),
                             styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
            w.title = "Glide"
            w.titlebarAppearsTransparent = true
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: HomeView(tab: tab, client: agent.client))
            if settingsWindow == nil { w.center() }
            settingsWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    @objc func openPermissions() {
        let panes = ["Privacy_Accessibility", "Privacy_ScreenCapture", "Privacy_Microphone", "Privacy_SpeechRecognition"]
        let missing = panes.filter {
            switch $0 {
            case "Privacy_Accessibility": return !AXScanner.hasPermission
            case "Privacy_ScreenCapture": return !ScreenCapture.hasPermission
            default: return false
            }
        }
        let pane = missing.first ?? panes[0]
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
    }

    static func icon() -> NSImage {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"), let img = NSImage(contentsOf: url) { return img }
        let img = NSImage(size: NSSize(width: 512, height: 512))
        img.lockFocus()
        let r = NSRect(x: 40, y: 40, width: 432, height: 432)
        NSGradient(colors: [NSColor(srgbRed: 0.35, green: 0.55, blue: 1, alpha: 1),
                            NSColor(srgbRed: 0.62, green: 0.32, blue: 0.98, alpha: 1)])!
            .draw(in: NSBezierPath(roundedRect: r, xRadius: 100, yRadius: 100), angle: -45)
        if let sym = NSImage(systemSymbolName: "wind", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 230, weight: .semibold)) {
            let tinted = NSImage(size: sym.size, flipped: false) { rect in
                sym.draw(in: rect); NSColor.white.set(); rect.fill(using: .sourceAtop); return true
            }
            let s = tinted.size
            tinted.draw(in: NSRect(x: 256 - s.width / 2, y: 256 - s.height / 2, width: s.width, height: s.height))
        }
        img.unlockFocus()
        return img
    }
}

extension Notification.Name { static let glideTaskStarting = Notification.Name("glideTaskStarting") }
