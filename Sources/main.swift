import AppKit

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
