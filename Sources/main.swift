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
