import AppKit

/// Checks that don't need an API key: run with --parse-test or --self-test.
enum SelfTest {
    /// Feeds a recorded-style SSE stream through the parser and checks tool calls come out early and intact.
    static func parser() -> Bool {
        let lines = [
            ": OPENROUTER PROCESSING",
            #"data: {"choices":[{"delta":{"role":"assistant","content":""}}]}"#,
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","type":"function","function":{"name":"click","arguments":""}}]}}]}"#,
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"elem"}}]}}]}"#,
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"ent\": 12}"}}]}}]}"#,
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":1,"id":"c2","type":"function","function":{"name":"type","arguments":"{\"text\":\"hi\\nthere\"}"}}]}}]}"#,
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":2,"id":"c3","type":"function","function":{"name":"done","arguments":"{}"}}]}}]}"#,
            #"data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#,
            #"data: {"choices":[],"usage":{"prompt_tokens":1200,"completion_tokens":40,"cost":0.0021}}"#,
            "data: [DONE]",
        ]
        let p = SSEToolParser()
        var order: [String] = []
        var firstEmittedAtLine = -1
        var lineNo = 0
        p.onToolCall = { c in order.append(c.name); if firstEmittedAtLine < 0 { firstEmittedAtLine = lineNo } }
        do {
            for (i, l) in lines.enumerated() { lineNo = i; if try !p.feed(line: l) { break } }
        } catch { print("FAIL threw \(error)"); return false }
        let r = p.result
        var ok = true
        func check(_ c: Bool, _ msg: String) { print((c ? "PASS " : "FAIL ") + msg); ok = ok && c }
        check(order == ["click", "type", "done"], "tool order \(order)")
        check(firstEmittedAtLine == 5, "first call handed out while still streaming (line \(firstEmittedAtLine))")
        check(r.toolCalls.first?.args["element"] as? Int == 12, "click args parsed \(r.toolCalls.first?.arguments ?? "")")
        check(r.toolCalls[1].args["text"] as? String == "hi\nthere", "type args parsed")
        check(abs(r.cost - 0.0021) < 1e-9, "cost read \(r.cost)")
        check(r.finishReason == "tool_calls", "finish reason")
        let err = SSEToolParser()
        do { _ = try err.feed(line: #"data: {"error":{"code":429,"message":"Rate limited"}}"#); check(false, "error chunk throws") }
        catch { check(error.localizedDescription == "Rate limited", "error chunk throws") }
        // Key parsing
        check(Input.keyCodes["return"] == 36 && Input.keyCodes["t"] == 17, "key codes")
        for (raw, want) in [("x-apple.systempreferences:com.apple.Displays-Settings.extension", "x-apple.systempreferences:com.apple.Displays-Settings.extension"),
                            ("maps://?saddr=Phoenix&daddr=Tucson", "maps://?saddr=Phoenix&daddr=Tucson"),
                            ("wikipedia.org", "https://wikipedia.org"), ("localhost:3000", "https://localhost:3000"),
                            ("https://example.com/a", "https://example.com/a"), ("mailto:a@b.com", "mailto:a@b.com")] {
            let got = Agent.makeURL(raw)?.absoluteString ?? "nil"
            check(got == want, "url \(raw) -> \(got)")
        }
        check(Agent.makeURL("~/Downloads")?.path == NSHomeDirectory() + "/Downloads", "url ~/Downloads")
        for (l, want) in [("Allow", true), ("Always Allow", true), ("Allow While Using App", true), ("Trust", true), ("Allow all cookies? no", false),
                          ("Allowance calculator", false), ("Open", false), ("Send", false)] {
            check(Guardrails.matches(Guardrails.grantLabels, l) == want, "grant label \(l)")
        }
        for (l, want) in [("Empty Trash", true), ("Erase All Content and Settings", true), ("Delete Immediately…", true), ("Delete", false), ("Format Painter", true)] {
            check(Guardrails.matches(Guardrails.permanentLabels, l) == want, "permanent label \(l)")
        }
        for (c, want) in [("rm -rf ~/x", true), ("sudo ls", true), ("ls -la", false), ("echo hi > /etc/hosts", true), ("git status", false),
                          ("defaults write com.x y", true), ("tccutil reset All", true), ("cd ~/Downloads && rm a.txt", true)] {
            check(Guardrails.matches(Guardrails.dangerousShell, c) == want, "shell \(c)")
        }
        check(Guardrails.keyKind("cmd+delete") == (true, false), "key cmd+delete trashes")
        check(Guardrails.keyKind("cmd+shift+delete") == (true, true), "key cmd+shift+delete permanent")
        check(Guardrails.keyKind("cmd+alt+backspace") == (true, true), "key cmd+alt+backspace permanent")
        check(Guardrails.keyKind("delete") == (false, false), "key delete is just typing")
        for (heard, target, want) in [("go on my calculator app and see", "Calculator", true), ("go on my calculator app and see", "Notes", false),
                                        ("open google chrome and", "Google Chrome", true), ("go to youtube and search", "https://youtube.com", true),
                                        ("get directions to tucson", "maps://?daddr=Tucson", true), ("open my downloads folder", "~/Downloads", true),
                                        ("go on my", "https://google.com", false), ("open system settings and", "x-apple.systempreferences:com.apple.Displays-Settings.extension", true)] {
            check(Agent.namedIn(heard, target) == want, "named \(target) in '\(heard)'")
        }
        check(Guardrails.neverKeys("cmd+shift+q") && Guardrails.neverKeys("cmd+alt+escape") && Guardrails.neverKeys("ctrl+cmd+q"), "never keys")
        check(!Guardrails.neverKeys("cmd+q") && !Guardrails.neverKeys("cmd+shift+t"), "normal keys allowed")
        check(Guardrails.quitsApp("cmd+q") && !Guardrails.quitsApp("cmd+shift+q") && !Guardrails.quitsApp("q"), "quit needs OK")
        // Whisper's inventions, taken from real logs.
        let cleanCases: [(String, String)] = [
            ("*crickets*", ""), ("*ahem*  -", ""),
            ("*punch*  *Tonk*  .  .  *thud*  *punch*  *Tickle*  Thank you.", "Thank you"),
            ("sweets as in S U I T E S  Thank you.", "sweets as in S U I T E S"),
            ("and then just click Save Lead.", "and then just click Save Lead."),
            ("[Music] Open Safari", "Open Safari"),
            ("Thank you.", "Thank you"), // left whole for the noise check, which always drops it
            ("Can you thank Sarah for the email", "Can you thank Sarah for the email"),
        ]
        for (raw, want) in cleanCases {
            let got = WhisperListener.clean(raw)
            check(got == want, "whisper clean \"\(raw)\" -> \"\(got)\"")
        }
        return ok
    }

    /// Captures the screen, reads the frontmost app's controls and flashes a drawing. Never clicks or types.
    static func system() async {
        print("Accessibility: \(AXScanner.hasPermission)  ScreenRecording: \(ScreenCapture.hasPermission)")
        let cap = ScreenCapture()
        do {
            let t0 = CFAbsoluteTimeGetCurrent()
            try await cap.start(width: 1280, fps: 15)
            try? await Task.sleep(nanoseconds: 700_000_000)
            let t1 = CFAbsoluteTimeGetCurrent()
            let jpg = cap.latestJPEG(quality: 0.62)
            let t2 = CFAbsoluteTimeGetCurrent()
            print("Capture: started in \(Int((t1 - t0 - 0.7) * 1000)) ms, frame \(Int(cap.imageSize.width))x\(Int(cap.imageSize.height)), jpeg \(jpg.map { "\($0.count / 1024) KB" } ?? "none") in \(Int((t2 - t1) * 1000)) ms")
            if let jpg { try? jpg.write(to: URL(fileURLWithPath: NSTemporaryDirectory() + "glide-selftest.jpg")) }
        } catch {
            print("Capture failed: \(error.localizedDescription)")
        }
        let ax = AXScanner()
        let t3 = CFAbsoluteTimeGetCurrent()
        var scan = ax.scan(app: nil, budget: 0.15, visible: CGDisplayBounds(CGMainDisplayID()))
        print("AX first pass: roots \(scan.roots), visited \(scan.visited), elements \(scan.elements.count)")
        try? await Task.sleep(nanoseconds: 800_000_000) // Electron/Chrome build their tree after being asked
        scan = ax.scan(app: nil, budget: 0.15, visible: CGDisplayBounds(CGMainDisplayID()))
        print("AX second pass: roots \(scan.roots), visited \(scan.visited)")
        print("AX: \(scan.app) — \(scan.elements.count) elements in \(Int((CFAbsoluteTimeGetCurrent() - t3) * 1000)) ms\(scan.truncated ? " (truncated)" : "")")
        for e in scan.elements.prefix(8) { print("   [\(e.id)] \(e.role) \"\(e.label)\" \(Int(e.frame.midX)),\(Int(e.frame.midY))") }
        await MainActor.run {
            let o = OverlayController()
            o.show()
            o.add(Drawing(id: "t", kind: .text, points: [CGPoint(x: 120, y: 120)], text: "Glide self-test", color: .systemPink, fontSize: 40))
            o.add(Drawing(id: "c", kind: .circle, points: [CGPoint(x: 400, y: 300)], radius: 60, color: .systemBlue))
            o.ripple(at: CGPoint(x: 400, y: 300))
            RunLoop.main.run(until: Date().addingTimeInterval(1.5))
            o.hide()
        }
        await cap.stop()
        print("Self-test finished")
    }
}
