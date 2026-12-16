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
        check(Guardrails.opensTerminal(URL(fileURLWithPath: "/tmp/x.command")) && Guardrails.opensTerminal(URL(string: "ssh://host")!)
              && !Guardrails.opensTerminal(URL(string: "https://example.com/a.command")!)
              && !Guardrails.opensTerminal(URL(fileURLWithPath: NSHomeDirectory() + "/Downloads")), "links and files that run in Terminal are refused")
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
        check(Guardrails.canonicalKeys("Meta + Shift + Q") == "cmd+shift+q" && Guardrails.neverKeys(Guardrails.canonicalKeys("Meta + Shift + Q"))
              && Guardrails.quitsApp(Guardrails.canonicalKeys("super+q"))
              && Guardrails.keyKind(Guardrails.canonicalKeys("win+option+delete")) == (true, true), "modifier aliases are checked like cmd and alt")
        check(Guardrails.canonicalKeys("Return ") == "return" && Guardrails.canonicalKeys("page_up") == "pageup", "key names lose spaces and underscores")
        check(!Input.canPress("cmd+comma") && Input.canPress("cmd+shift+4") && Input.canPress("Return"), "unknown key names are refused, not guessed")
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
        remote(check)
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
            // The wait after each action (Default speed). It used to hit its 1 s cap on any screen with an animation.
            for _ in 0..<3 {
                let s0 = CFAbsoluteTimeGetCurrent()
                await cap.waitForSettle(min: 0.15, quiet: 0.15, max: 1.0)
                print("Settle: \(Int((CFAbsoluteTimeGetCurrent() - s0) * 1000)) ms (cap 1000)")
            }
            // The old rule for comparison: wait until no new frame at all for 0.15 s.
            let o0 = CFAbsoluteTimeGetCurrent()
            try? await Task.sleep(nanoseconds: 150_000_000)
            while CFAbsoluteTimeGetCurrent() - o0 < 1.0, cap.quietFor < 0.15 { try? await Task.sleep(nanoseconds: 20_000_000) }
            print("Settle (old rule): \(Int((CFAbsoluteTimeGetCurrent() - o0) * 1000)) ms")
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

extension SelfTest {
    /// Glide Remote: tokens, pairing codes, auth gate, HTTP + WebSocket parsing, WAV assembly. No network.
    static func remote(_ check: (Bool, String) -> Void) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("glide-remote-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("devices.json")
        var clock = Date(timeIntervalSince1970: 1_000_000)
        let a = RemoteAuth(file: file)
        a.now = { clock }

        // Pairing code: one-time, expires after 5 minutes.
        let code = a.newPairingCode()
        check(code.code.count == 8 && code.code.allSatisfy { RemoteAuth.alphabet.contains($0) }, "pair code format \(code.code.count) chars")
        guard case .ok(let token, let dev) = a.pair(code: code.code.lowercased(), name: "Test iPhone") else { check(false, "pair with valid code"); return }
        check(token.count == 64 && token.allSatisfy(\.isHexDigit), "device token is 256-bit hex")
        check(a.pair(code: code.code, name: "x") == .badCode, "pair code is single use")
        let stored = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        check(!stored.contains(token) && stored.contains(RemoteAuth.hash(token)), "only the token's hash is stored")
        let perms = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.posixPermissions] as? Int
        check(perms == 0o600, "devices file is 0600 (\(String(perms ?? 0, radix: 8)))")
        check(a.device(forToken: token)?.id == dev.id, "token verifies")
        check(a.device(forToken: String(repeating: "a", count: 64)) == nil, "wrong token rejected")
        check(a.device(forToken: nil) == nil && a.device(forToken: "short") == nil, "missing/garbled token rejected")
        check(RemoteAuth(file: file).device(forToken: token)?.id == dev.id, "token survives a restart")
        a.revoke(dev.id)
        check(a.device(forToken: token) == nil && RemoteAuth(file: file).devices.isEmpty, "revoked token rejected")

        let c2 = a.newPairingCode()
        clock = clock.addingTimeInterval(RemoteAuth.codeLifetime + 1)
        check(a.pair(code: c2.code, name: "x") == .expired, "pair code expires after 5 min")
        check(a.activeCode == nil, "expired code not shown")

        // Rate limit: 5 wrong guesses burn the code and lock pairing for a minute.
        let c3 = a.newPairingCode()
        for _ in 0..<RemoteAuth.maxFailures { _ = a.pair(code: "WRONGWRG", name: "x") }
        check(a.pair(code: c3.code, name: "x") == .rateLimited, "pairing rate-limited after 5 wrong codes")
        clock = clock.addingTimeInterval(61)
        check(a.pair(code: c3.code, name: "x") == .badCode, "code burned after too many guesses")

        // Identity gate: must come through tailscale serve as the Mac's own user.
        let owner = "mark@example.com"
        let viaTS = ["host": "mac.tail.ts.net", "tailscale-user-login": owner, "x-forwarded-for": "100.64.0.2"]
        check(RemoteGate.identity(headers: viaTS, ownerLogin: owner, devLocal: false) == .allow, "gate: owner via tailscale allowed")
        check(RemoteGate.identity(headers: viaTS.merging(["tailscale-user-login": "eve@example.com"]) { $1 }, ownerLogin: owner, devLocal: false) != .allow,
              "gate: other tailscale user rejected")
        check(RemoteGate.identity(headers: ["host": "127.0.0.1:8765"], ownerLogin: owner, devLocal: false) != .allow, "gate: missing tailscale header rejected")
        check(RemoteGate.identity(headers: viaTS, ownerLogin: nil, devLocal: false) != .allow, "gate: unknown owner rejected")
        check(RemoteGate.identity(headers: ["host": "127.0.0.1:8765"], ownerLogin: nil, devLocal: true) == .allow, "gate: dev flag allows direct localhost")
        check(RemoteGate.identity(headers: ["host": "evil.example:8765"], ownerLogin: nil, devLocal: true) != .allow, "gate: dev flag needs localhost host")
        check(RemoteGate.identity(headers: viaTS.merging(["tailscale-user-login": "eve@example.com"]) { $1 }, ownerLogin: owner, devLocal: true) != .allow,
              "gate: dev flag never covers proxied requests")
        check(RemoteGate.token(headers: ["authorization": "Bearer abc"]) == "abc", "token from Authorization")
        check(RemoteGate.token(headers: ["sec-websocket-protocol": "glide.v1, tok.abc"]) == "abc", "token from websocket protocol")
        check(RemoteGate.token(headers: [:]) == nil, "no token")

        // HTTP parsing.
        let raw = Data("POST /api/pair?x=1 HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\nX-A: 1\r\n\r\nhello".utf8)
        if let (r, used) = try? HTTPRequest.parse(raw) {
            check(r.method == "POST" && r.path == "/api/pair" && r.query["x"] == "1" && r.headers["x-a"] == "1" && r.body == Data("hello".utf8) && used == raw.count,
                  "http request parsed")
        } else { check(false, "http request parsed") }
        check((try? HTTPRequest.parse(raw.prefix(raw.count - 2))) as? (HTTPRequest, Int) == nil, "http waits for full body")
        check((try? HTTPRequest.parse(Data("POST /api/pair HTTP/1.1\r\nContent-Length: -5\r\n\r\nhello".utf8))) == nil, "http negative content-length rejected")

        // WebSocket frames: masked text, a 70 KB binary (64-bit length), fragmentation, ping, close.
        func masked(_ op: UInt8, _ p: Data, fin: Bool = true) -> Data {
            let mask: [UInt8] = [1, 2, 3, 4]
            var d = Data([(fin ? 0x80 : 0) | op])
            let n = p.count
            if n < 126 { d.append(0x80 | UInt8(n)) } else if n < 65536 { d.append(0x80 | 126); d.append(UInt8(n >> 8)); d.append(UInt8(n & 255)) }
            else { d.append(0x80 | 127); for i in (0..<8).reversed() { d.append(UInt8((n >> (i * 8)) & 255)) } }
            d.append(contentsOf: mask)
            d.append(contentsOf: p.enumerated().map { $0.element ^ mask[$0.offset & 3] })
            return d
        }
        var wp = WSFrameParser()
        let big = Data((0..<70_000).map { UInt8($0 & 255) })
        let stream = masked(1, Data("{\"t\":\"stop\"}".utf8)) + masked(2, big) + masked(1, Data("ab".utf8), fin: false) + masked(0, Data("cd".utf8))
            + masked(9, Data("p".utf8)) + masked(8, Data())
        var events: [WSFrameParser.Event] = []
        for i in stride(from: 0, to: stream.count, by: 1000) { events += (try? wp.feed(stream[i..<min(stream.count, i + 1000)])) ?? [] } // arrives in pieces
        check(events == [.message(.text("{\"t\":\"stop\"}")), .message(.binary(big)), .message(.text("abcd")), .ping(Data("p".utf8)), .close],
              "websocket frames parsed (\(events.count) events)")
        var bad = WSFrameParser()
        check((try? bad.feed(Data([0x81, 0x02, 0x61, 0x62]))) == nil, "unmasked client frame rejected")
        var huge = WSFrameParser()
        check((try? huge.feed(Data([0x82, 0xFF, 0xFF, 0, 0, 0, 0, 0, 0, 0, 1, 2, 3, 4]))) == nil, "websocket frame with a negative 64-bit length rejected")
        check(RemoteServer.acceptKey("dGhlIHNhbXBsZSBub25jZQ==") == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", "websocket accept key (RFC 6455 example)")
        check(WSFrameParser.frame(1, Data("hi".utf8)) == Data([0x81, 2, 0x68, 0x69]), "server frame encoded")
        check(WSFrameParser.frame(2, Data(count: 300)).prefix(4) == Data([0x82, 126, 1, 44]), "server frame 16-bit length")

        // WAV assembly from phone PCM.
        let samples: [Int16] = (0..<1600).map { Int16(sin(Double($0) / 10) * 8000) }
        let wav = RemoteAudio.wav(samples)
        let b = [UInt8](wav)
        func u32(_ o: Int) -> UInt32 { UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24 }
        check(wav.count == 44 + 3200 && String(bytes: b[0..<4], encoding: .ascii) == "RIFF" && String(bytes: b[8..<12], encoding: .ascii) == "WAVE",
              "wav header")
        check(u32(24) == 16000 && b[22] == 1 && b[34] == 16 && u32(40) == 3200, "wav is 16 kHz mono 16-bit")
        check(Int16(bitPattern: UInt16(b[44 + 20]) | UInt16(b[45 + 20]) << 8) == samples[10], "wav samples intact")
    }
}
