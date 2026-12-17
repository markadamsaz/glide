import AppKit
import AVFoundation

let args = CommandLine.arguments

if args.contains("--guard-probe") {
    let f = NSWorkspace.shared.frontmostApplication
    let line = "guard-probe front: \(f?.localizedName ?? "?") | window: \(Guardrails.frontWindowTitle(f)) | protected: \(Guardrails.protectedPane(f) ?? "no")"
    print(line); Log.write(line); usleep(400_000)
    exit(0)
}
if args.contains("--dump-prompt") { // for offline model-behaviour tests
    let obj: [String: Any] = ["system": Prompt.system, "tools": Prompt.tools]
    FileHandle.standardOutput.write(try! JSONSerialization.data(withJSONObject: obj))
    exit(0)
}
if let i = args.firstIndex(of: "--ocr-test"), i + 3 < args.count, // --ocr-test image.png x y (pixels)
   let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: args[i + 1]) as CFURL, nil),
   let img = CGImageSourceCreateImageAtIndex(src, 0, nil), let x = Double(args[i + 2]), let y = Double(args[i + 3]) {
    print("label at point: \(TextFinder.near(CGPoint(x: x, y: y), in: img, scale: 2) ?? "nil")")
    exit(0)
}
if let i = args.firstIndex(of: "--tts-test"), i + 2 < args.count { // --tts-test model voice [text]: fetch + play one reply
    let text = i + 3 < args.count ? args[i + 3] : "Yep, I hear you."
    let sem = DispatchSemaphore(value: 0)
    Task {
        do {
            let t0 = CFAbsoluteTimeGetCurrent()
            let d = try await CloudSpeaker.fetch(text: text, model: args[i + 1], voice: args[i + 2], key: Settings.shared.apiKey)
            print("tts ok: \(d.count / 1024) KB in \(Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)) ms, format \(UserDefaults.standard.string(forKey: "ttsFormat.\(args[i + 1])") ?? "?")")
            let p = try AVAudioPlayer(data: d); p.volume = 0.0; print("playable: \(p.duration > 0) (\(String(format: "%.1f", p.duration)) s)")
        } catch { print("tts failed: \(error.localizedDescription)") }
        sem.signal()
    }
    sem.wait(); exit(0)
}
if let i = args.firstIndex(of: "--cursor-frames"), i + 1 < args.count {
    // Renders Glide's cursor flying, clicking and landing into PNG frames (nothing is shown on screen).
    let dir = args[i + 1]
    let v = AgentCursorView(frame: NSRect(x: 0, y: 0, width: 520, height: 300))
    v.fly(from: CGPoint(x: 60, y: 230), to: CGPoint(x: 420, y: 70), duration: 0.36, style: .comet)
    let t0 = CFAbsoluteTimeGetCurrent()
    var n = 0
    var rang = false
    while CFAbsoluteTimeGetCurrent() - t0 < 1.0 {
        if !rang, CFAbsoluteTimeGetCurrent() - t0 > 0.5 { v.ring(at: CGPoint(x: 420, y: 70)); rang = true }
        RunLoop.current.run(until: Date().addingTimeInterval(1 / 30))
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1040, pixelsHigh: 600, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = v.bounds.size
        NSGraphicsContext.saveGraphicsState()
        let ctx = NSGraphicsContext(bitmapImageRep: rep)!
        NSGraphicsContext.current = ctx
        ctx.cgContext.translateBy(x: 0, y: v.bounds.height); ctx.cgContext.scaleBy(x: 1, y: -1)
        NSColor(srgbRed: 0.09, green: 0.11, blue: 0.15, alpha: 1).setFill(); v.bounds.fill()
        v.draw(v.bounds)
        NSGraphicsContext.restoreGraphicsState()
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: String(format: "%@/c%03d.png", dir, n)))
        n += 1
    }
    exit(0)
}
if args.contains("--logic-test") {
    exit(LogicTest.run() ? 0 : 1)
}
if args.contains("--parse-test") {
    exit(SelfTest.parser() ? 0 : 1)
}

if let i = args.firstIndex(of: "--whisper-test"), i + 1 < args.count {
    WhisperListener.fileTest(args[i + 1])
}

let app = NSApplication.shared
if let i = args.firstIndex(of: "--render-assets") {
    let dir = i + 1 < args.count ? args[i + 1] : "assets"
    app.setActivationPolicy(.accessory)
    MainActor.assumeIsolated { AssetRender.run(dir: dir) }
    exit(0)
}
if let i = args.firstIndex(of: "--speech-test"), i + 1 < args.count {
    // Feeds a 16 kHz mono 16-bit WAV to the phone listener in real time and prints when each word arrives.
    let data = try! Data(contentsOf: URL(fileURLWithPath: args[i + 1])).dropFirst(44)
    let v = Voice(); v.silenceGap = 0.9
    let t0 = Date()
    func ms() -> Int { Int(Date().timeIntervalSince(t0) * 1000) }
    v.onPartial = { print("\(ms()) ms  partial: \($0)") }
    v.onUtterance = { print("\(ms()) ms  FINISHED: \($0)") }
    v.startPhone { ok in
        print("\(ms()) ms  ready \(ok)")
        DispatchQueue.global().async {
            let start = Date(); var k = 0
            let chunk = Int(args.count > i + 2 ? args[i + 2] : "3200")!
            var off = data.startIndex
            while off < data.endIndex {
                let end = min(off + chunk, data.endIndex)
                v.feedPhone(Data(data[off..<end])); off = end; k += 1
                let due = start.addingTimeInterval(Double(k * chunk) / 32000)
                Thread.sleep(until: due)
            }
            print("\(ms()) ms  audio done")
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { exit(0) }
        }
    }
    app.setActivationPolicy(.accessory)
    app.run()
}
if args.contains("--cursor-demo") {
    // Shows the cloud and Glide's cursor flying to a few spots and clicking (no real clicks), then quits.
    app.setActivationPolicy(.accessory)
    let hud = HUDController(), overlay = OverlayController()
    hud.show(); overlay.show()
    hud.model.state = .listening
    var working = false
    overlay.homePoint = { hud.cloudCentre }
    overlay.busy = { working }
    overlay.onCursorLeave = { hud.cursorLeft(towards: $0) }
    overlay.onCursorHome = { hud.cursorCameHome() }
    DispatchQueue.global().async {
        sleep(1)
        let c = hud.cloudCentre
        DispatchQueue.main.sync { working = true; hud.model.state = .acting }
        for (dx, dy) in [(-260.0, 220.0), (180.0, 380.0), (320.0, 160.0)] {
            let p = CGPoint(x: c.x + dx, y: c.y + dy)
            overlay.flyCursor(to: p)
            usleep(250_000)
            overlay.clickRing(at: p)
            usleep(600_000)
        }
        DispatchQueue.main.sync { working = false; hud.model.state = .listening }
        sleep(2)
        exit(0)
    }
    app.run()
}
if args.contains("--self-test") {
    app.setActivationPolicy(.accessory)
    Task { await SelfTest.system(); exit(0) }
    app.run()
} else {
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    app.run()
}
