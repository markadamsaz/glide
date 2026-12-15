import AppKit

let args = CommandLine.arguments

if args.contains("--parse-test") {
    exit(SelfTest.parser() ? 0 : 1)
}

let app = NSApplication.shared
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
