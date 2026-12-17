import AppKit
import CryptoKit
import IOKit.pwr_mgt
import Network
import SystemConfiguration

/// Glide Remote: a tiny HTTP + WebSocket server on 127.0.0.1 only. `tailscale serve` puts it on the tailnet over
/// HTTPS; nothing listens on the LAN or the internet. The phone gets the web app, then one WebSocket carries the
/// screen, Glide's state, and the phone's requests. Every request goes through the same Agent entry points as
/// local input (userInput / livePartial / haltTask / the confirm flow), so Guardrails apply unchanged.
/// There are deliberately no raw click / key / mouse endpoints.
final class RemoteServer: ObservableObject {
    static let shared = RemoteServer()
    static let port: UInt16 = 8765
    static let devLocal = CommandLine.arguments.contains("--remote-dev")

    static let macName = (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac"
    weak var agent: Agent?
    /// The Mac's speech engine listening to the phone (queue q), and whether streaming works at all.
    private var phoneVoice: Voice?
    private var streamOK = true
    /// The one phone connection whose mic is heard: the last one to turn its mic on (queue q).
    private var streamOwner: ObjectIdentifier?

    func setPhoneVoice(_ v: Voice?) { q.async { self.phoneVoice = v } }

    /// The phone's audio can't be heard live (engine failed): phones go back to sending finished sentences.
    func setStreaming(_ on: Bool) {
        streamOK = on
        q.async { for c in self.clients.values { c.sendText(self.json(["t": "mode", "stream": on])) } }
    }
    let auth = RemoteAuth()
    @Published private(set) var running = false
    @Published private(set) var connected: [String: String] = [:]   // client id -> device name (main thread)
    @Published private(set) var lastError: String?

    private let q = DispatchQueue(label: "glide.remote", qos: .userInitiated)
    private var listener: NWListener?
    private var clients: [String: RemoteClient] = [:]                 // q only
    private var ownerLogin: String?                                    // q only
    private var tick: DispatchSourceTimer?
    private var snapTimer: Timer?
    private var snap = Snapshot()                                      // q only
    private var frameCache: (time: CFAbsoluteTime, width: Int, data: Data, w: Int, h: Int)?
    private var sleepAssertion: IOPMAssertionID = 0
    private let ci = CIContext(options: [.useSoftwareRenderer: false])

    // MARK: lifecycle (main thread)

    func apply(enabled: Bool) {
        if enabled { start() } else { stop() }
    }

    private func start() {
        guard listener == nil else { return }
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            params.requiredInterfaceType = .loopback
            params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Self.port)!)
            let l = try NWListener(using: params)
            l.newConnectionHandler = { [weak self] c in self?.accept(c) }
            l.stateUpdateHandler = { [weak self] s in
                switch s {
                case .ready: Log.write("remote: listening on 127.0.0.1:\(Self.port)\(Self.devLocal ? " (dev: localhost skips the Tailscale check)" : "")")
                    DispatchQueue.main.async { self?.running = true; self?.lastError = nil }
                case .failed(let e):
                    Log.write("remote: listener failed: \(e)")
                    DispatchQueue.main.async { self?.lastError = "\(e)"; self?.stop() }
                default: break
                }
            }
            l.start(queue: q)
            listener = l
        } catch {
            lastError = error.localizedDescription
            Log.write("remote: couldn't listen: \(error)")
            return
        }
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 0.1, repeating: 1.0 / 12)
        t.setEventHandler { [weak self] in self?.pump() }
        t.resume()
        tick = t
        snapTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 12, repeats: true) { [weak self] _ in self?.takeSnapshot() }
        refreshTailscale(startServing: true)
    }

    private func stop() {
        snapTimer?.invalidate(); snapTimer = nil
        let l = listener; listener = nil
        q.async {
            self.tick?.cancel(); self.tick = nil
            l?.cancel()
            for c in self.clients.values { c.close() }
            self.clients.removeAll()
            self.updateSleepAssertion()
        }
        if running { Log.write("remote: stopped") }
        running = false
        connected = [:]
        Tailscale.shared.stopServe()
    }

    private var lastTSRefresh = Date.distantPast
    func refreshTailscale(startServing: Bool = false) {
        lastTSRefresh = Date()
        let ts = Tailscale.shared
        ts.refresh { [weak self] in
            guard let self else { return }
            let login = ts.state == .connected ? ts.login : nil
            self.q.async { self.ownerLogin = login }
            if startServing, self.listener != nil, ts.state == .connected, !ts.serving { ts.startServe() }
        }
    }

    /// Revokes a phone and drops its live connection right away.
    func revoke(_ id: String) {
        auth.revoke(id)
        Log.write("remote: device \(id) revoked")
        q.async { for c in self.clients.values where c.deviceID == id { c.close() } }
    }

    var pairingBase: String? {
        if Self.devLocal && Tailscale.shared.url == nil { return "http://127.0.0.1:\(Self.port)" }
        return Tailscale.shared.url
    }

    // MARK: connections (q)

    private func accept(_ c: NWConnection) {
        let conn = HTTPConnection(c, queue: q)
        conn.onRequest = { [weak self] req in self?.route(req, conn) }
        conn.start()
    }

    private func route(_ r: HTTPRequest, _ conn: HTTPConnection) {
        // 1. Who is asking: must have come through `tailscale serve` as the Mac's own Tailscale user.
        guard RemoteGate.identity(headers: r.headers, ownerLogin: ownerLogin, devLocal: Self.devLocal) == .allow else {
            return conn.respond(401, body: Data("Unauthorized".utf8), type: "text/plain")
        }
        let token = RemoteGate.token(headers: r.headers)
        switch (r.method, r.path) {
        case ("GET", "/ws") where r.headers["upgrade"]?.lowercased() == "websocket":
            guard sameOrigin(r), let dev = auth.device(forToken: token), let key = r.headers["sec-websocket-key"] else {
                Log.write("remote: websocket refused (no valid token)")
                return conn.respond(401, body: Data("Unauthorized".utf8), type: "text/plain")
            }
            upgrade(conn, key: key, device: dev)
        case ("POST", "/api/pair"):
            guard sameOrigin(r) else { return conn.respond(401, body: Data("Unauthorized".utf8), type: "text/plain") }
            let j = (try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any] ?? [:]
            let result = auth.pair(code: j["code"] as? String ?? "", name: j["name"] as? String ?? "iPhone")
            switch result {
            case .ok(let tok, let dev):
                Log.write("remote: paired new device \(dev.id) (\(dev.name))")
                DispatchQueue.main.async { NotificationCenter.default.post(name: .glideRemotePaired, object: nil) }
                conn.respondJSON(200, ["token": tok, "device": dev.id, "name": dev.name])
            case .badCode: Log.write("remote: pairing failed (wrong code)"); conn.respondJSON(401, ["error": "That code didn't match. Make a new one on your Mac."])
            case .expired: Log.write("remote: pairing failed (code expired)"); conn.respondJSON(410, ["error": "That code expired. Make a new one on your Mac."])
            case .rateLimited: Log.write("remote: pairing rate-limited"); conn.respondJSON(429, ["error": "Too many tries. Wait a minute, then make a new code."])
            }
        case ("GET", "/api/ping"):
            guard auth.device(forToken: token) != nil else { return conn.respond(401, body: Data("Unauthorized".utf8), type: "text/plain") }
            conn.respondJSON(200, ["ok": true, "mac": snap.macName])
        case ("GET", _):
            serveStatic(r.path, query: r.query, conn)
        default:
            conn.respond(404, body: Data("Not found".utf8), type: "text/plain")
        }
    }

    /// Browsers always send Origin on WebSocket and POST; it must be this site (blocks other web pages).
    private func sameOrigin(_ r: HTTPRequest) -> Bool {
        guard let o = r.headers["origin"], let host = URL(string: o)?.host?.lowercased() else { return true }
        var ok = Set(["127.0.0.1", "localhost"].filter { _ in Self.devLocal })
        for h in [r.headers["host"], r.headers["x-forwarded-host"]].compactMap({ $0 }) {
            ok.insert(String(h.split(separator: ":").first ?? "").lowercased())
        }
        return ok.contains(host)
    }

    private static let webDir: URL? = {
        if let d = ProcessInfo.processInfo.environment["GLIDE_REMOTE_DIR"] { return URL(fileURLWithPath: d) }
        return Bundle.main.resourceURL?.appendingPathComponent("Remote")
    }()

    private func serveStatic(_ raw: String, query: [String: String], _ conn: HTTPConnection) {
        var path = raw == "/" ? "/index.html" : raw
        if path.hasSuffix("/") { path += "index.html" }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./")
        guard let dir = Self.webDir, !path.contains(".."), path.unicodeScalars.allSatisfy(allowed.contains),
              var data = try? Data(contentsOf: dir.appendingPathComponent(String(path.dropFirst()))) else {
            return conn.respond(404, body: Data("Not found".utf8), type: "text/plain")
        }
        // Opened from the QR code: the Home Screen icon must open with the code too, so it can pair by itself.
        if let code = query["pair"], code.count <= 12, code.allSatisfy({ $0.isLetter || $0.isNumber }), code.allSatisfy(\.isASCII) {
            if path == "/index.html" {
                data = Data(String(decoding: data, as: UTF8.self)
                    .replacingOccurrences(of: "href=\"manifest.webmanifest\"", with: "href=\"manifest.webmanifest?pair=\(code)\"").utf8)
            } else if path == "/manifest.webmanifest" {
                data = Data(String(decoding: data, as: UTF8.self)
                    .replacingOccurrences(of: "\"start_url\": \"/\"", with: "\"start_url\": \"/?pair=\(code)\"").utf8)
            }
        }
        let ext = (path as NSString).pathExtension.lowercased()
        let types = ["html": "text/html; charset=utf-8", "css": "text/css; charset=utf-8", "js": "text/javascript; charset=utf-8",
                     "webmanifest": "application/manifest+json", "png": "image/png", "svg": "image/svg+xml", "json": "application/json"]
        // Always revalidate: an updated Glide must never run yesterday's script. The service worker covers offline.
        conn.respond(200, body: data, type: types[ext] ?? "application/octet-stream", extra: ["Cache-Control": "no-cache"])
    }

    private func upgrade(_ conn: HTTPConnection, key: String, device: RemoteAuth.Device) {
        let accept = Self.acceptKey(key)
        let head = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" +
                   "Sec-WebSocket-Accept: \(accept)\r\nSec-WebSocket-Protocol: glide.v1\r\n\r\n"
        let client = RemoteClient(conn: conn.connection, queue: q, deviceID: device.id, deviceName: device.name)
        conn.connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
        client.leftover = conn.takeBuffer()
        client.onMessage = { [weak self, weak client] m in if let client { self?.handle(m, from: client) } }
        client.onClose = { [weak self, weak client] in
            guard let self, let client else { return }
            self.clients[client.id] = nil
            if self.streamOwner == ObjectIdentifier(client) { self.streamOwner = self.clients.values.first { $0.micOn }.map(ObjectIdentifier.init) }
            Log.write("remote: \(client.deviceName) disconnected")
            self.syncPhoneMic()
            self.updateSleepAssertion()
            let ids = self.clients.mapValues(\.deviceName)
            DispatchQueue.main.async { self.connected = ids }
        }
        clients[client.id] = client
        client.startReading()
        auth.touch(device.id)
        Log.write("remote: \(device.name) connected")
        updateSleepAssertion()
        let ids = clients.mapValues(\.deviceName)
        DispatchQueue.main.async {
            self.connected = ids
            // The phone needs to see the screen: make sure Glide is running (capture only runs in a session).
            if let a = self.agent, !a.sessionActive { a.startSession() }
        }
        client.sendText(snap.hello)
    }

    /// RFC 6455 Sec-WebSocket-Accept.
    static func acceptKey(_ key: String) -> String {
        Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
            .withUnsafeBytes { Data($0) }.base64EncodedString()
    }

    // MARK: messages from the phone (q)

    private func handle(_ m: WSMessage, from c: RemoteClient) {
        switch m {
        case .binary(let d):
            guard d.first == 2 else { return }   // 2 = 16 kHz mono Int16 PCM chunk
            if !c.recording {
                // Streaming: the phone's mic goes straight into the Mac's speech engine (same as the Mac's mic).
                // Only one connection's mic is heard (Glide can be open twice on a phone: two copies of the same
                // voice interleaved turn every word into a stutter).
                if c.micOn, !snap.locked, streamOwner == ObjectIdentifier(c), let v = phoneVoice { v.feedPhone(d.dropFirst()) }
                return
            }
            if c.audio.count < 16000 * 2 * 60 { c.audio.append(d.dropFirst()) }  // max 60 s
        case .text(let s):
            guard let j = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any], let t = j["t"] as? String else { return }
            switch t {
            case "view":
                // Clamp before converting: Int(...) traps on infinity or a huge number (w: 1e300).
                let px = (j["w"] as? Double ?? 390) * (j["dpr"] as? Double ?? 2)
                c.width = px.isFinite ? Int(min(1600, max(320, px))) : 1170
                c.visible = j["visible"] as? Bool ?? true
                if c.visible { c.lastSentFrame = 0; c.lastSentJPEG = nil } // resend the current frame when it comes back
            case "ack":
                c.inflight = max(0, c.inflight - 1)
                if let lat = j["lat"] as? Double { c.latencies.append(lat); if c.latencies.count > 60 { c.latencies.removeFirst() } }
            case "ping": c.sendText(json(["t": "pong", "c": j["c"] ?? 0]))
            case "stats":
                Log.write("remote stats: \(s.prefix(300))")
            case "text":
                guard let text = j["text"] as? String, allowCommand(c) else { return }
                Log.write("remote: typed request from \(c.deviceName)")
                DispatchQueue.main.async { self.agent?.userInput(text, spoken: false) }
            case "live":
                guard let text = j["text"] as? String, !snap.locked else { return }
                DispatchQueue.main.async { self.agent?.livePartial(text) }
            case "audio_start":
                c.audio = Data(); c.recording = true; c.audioStartedAt = CFAbsoluteTimeGetCurrent()
            case "diag":   // the phone reports what happened to its mic
                Log.write("remote: \(c.deviceName) \((j["text"] as? String ?? "").prefix(120))")
            case "audio_cancel":
                c.audio = Data(); c.recording = false
            case "audio_end":
                c.recording = false
                let pcm = c.audio; c.audio = Data()
                let fallback = (j["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard allowCommand(c) else { return }
                transcribe(pcm, fallback: fallback, client: c)
            case "stop":
                Log.write("remote: stop from \(c.deviceName)")
                DispatchQueue.main.async { self.agent?.haltTask(hold: true) }   // stays stopped until resumed
            case "mic":
                c.micOn = j["on"] as? Bool ?? false
                if c.micOn { streamOwner = ObjectIdentifier(c) }
                else if streamOwner == ObjectIdentifier(c) { streamOwner = clients.values.first { $0.micOn }.map(ObjectIdentifier.init) }
                syncPhoneMic()
            case "confirm":
                let ok = j["ok"] as? Bool ?? false
                // A locked Mac takes no approvals (the README promises requests are refused); declining always works.
                if ok, !allowCommand(c) { return }
                DispatchQueue.main.async { self.agent?.remoteConfirm(ok, device: c.deviceName) }
            case "continue":
                guard allowCommand(c) else { return }
                DispatchQueue.main.async { self.agent?.userInput("continue", spoken: false) }
            default: break
            }
        }
    }

    /// Glide's spoken reply, played on the phone(s) whose mic is on: the recorded voice, or the text for the
    /// phone to speak itself when there's no audio.
    func sendSpeech(audio: Data?, text: String) {
        q.async {
            for c in self.clients.values where c.micOn {
                if let audio { c.sendBinary(Data([3]) + audio) } else { c.sendText(self.json(["t": "say", "text": text])) }
            }
        }
    }

    /// Stop talking on the phones (Stop pressed).
    func hush() { q.async { for c in self.clients.values { c.sendText(self.json(["t": "hush"])) } } }

    /// Only one mic listens: while any paired phone has its mic on, the Mac's mic stays quiet.
    private func syncPhoneMic() {
        let on = clients.values.contains { $0.micOn }
        DispatchQueue.main.async { self.agent?.setPhoneMic(on) }
    }

    private func allowCommand(_ c: RemoteClient) -> Bool {
        if snap.locked {
            c.sendText(json(["t": "notice", "text": "Your Mac is locked: unlock it to continue."]))
            return false
        }
        return true
    }

    /// Phone audio -> WAV -> the same Whisper path as the Mac mic -> userInput(spoken: true).
    private func transcribe(_ pcm: Data, fallback: String, client c: RemoteClient) {
        let all = pcm.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        let samples = RemoteAudio.trimSilence(all)
        if all.count - samples.count > 16000 / 2 {
            Log.write(String(format: "remote: trimmed %.1fs of silence (%.1fs of speech left)", Double(all.count - samples.count) / 16000, Double(samples.count) / 16000))
        }
        let seconds = Double(samples.count) / 16000
        let endAt = CFAbsoluteTimeGetCurrent()
        guard seconds >= 0.3 else {
            if !fallback.isEmpty { deliverSpeech(fallback, c) }
            return
        }
        c.sendText(json(["t": "transcribing"]))
        let wav = RemoteAudio.wav(samples)
        Task {
            var text = ""
            do {
                let raw = try await WhisperListener.hedged(wav: wav)
                text = WhisperListener.clean(raw)
                if WhisperListener.isNoise(text, spoken: seconds) { text = "" }
                Log.write(String(format: "remote: %.1fs phone audio -> whisper %d ms", seconds, Int((CFAbsoluteTimeGetCurrent() - endAt) * 1000)))
            } catch {
                Log.write("remote: whisper error \(error.localizedDescription)")
            }
            if text.isEmpty { text = fallback }   // on-phone recognizer's words if Whisper had nothing
            else if SpeechPick.choose(whisper: text, phone: fallback) != text {
                Log.write("remote: whisper heard another language (\(text.prefix(60))); using the phone's words")
                text = fallback
            }
            let final = text
            self.q.async {
                if final.isEmpty { c.sendText(self.json(["t": "heard", "text": "", "empty": true])); return }
                self.deliverSpeech(final, c)
            }
        }
    }

    private func deliverSpeech(_ text: String, _ c: RemoteClient) {
        c.sendText(json(["t": "heard", "text": text]))
        DispatchQueue.main.async { self.agent?.userInput(text, spoken: true) }
    }

    // MARK: state snapshot (main) -> phones (q)

    struct Snapshot {
        var hud = "", info = "", overlay = "", cursor = "", hello = ""
        var macName = RemoteServer.macName
        var locked = false
    }
    private var lastDrawSig = ""
    private var lastDrawJSON = "[]"
    private var lastLockCheck: CFAbsoluteTime = 0
    private var lockState = (locked: false, saver: false, asleep: false)

    private func takeSnapshot() {
        guard let a = agent else { return }
        let m = a.m
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastLockCheck > 1 {
            lastLockCheck = now
            let d = CGSessionCopyCurrentDictionary() as? [String: Any]
            let locked = (d?["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue ?? false
            let saver = NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == "com.apple.ScreenSaver.Engine" }
            lockState = (locked, saver, CGDisplayIsAsleep(CGMainDisplayID()) != 0)
            if Date().timeIntervalSince(lastTSRefresh) > 30 { refreshTailscale(startServing: true) }
        }
        let state: String = {
            switch m.state {
            case .idle: return "idle"; case .listening: return "listening"; case .thinking: return "thinking"
            case .acting: return "acting"; case .paused: return "paused"; case .confirming: return "confirming"; case .error: return "error"
            }
        }()
        let hud = json(["t": "hud", "state": state, "label": m.state.label, "activity": m.activity, "reply": m.reply,
                        "heard": m.heard, "confirm": m.confirmText ?? NSNull(), "session": a.sessionActive,
                        "hearing": m.hearing, "level": (Double(m.level) * 100).rounded() / 100, "macMic": m.micOn, "held": a.heldByStop,
                        "requestCost": max(0, m.cost - m.requestStartCost), "sessionCost": m.cost])
        let today = Spending.shared.days[Spending.key()]?.total ?? 0
        let info = json(["t": "info", "model": Settings.shared.model, "modelName": Settings.modelChoices.first { $0.id == Settings.shared.model }?.name ?? Settings.shared.model,
                         "today": today, "mac": Self.macName, "locked": lockState.locked, "screensaver": lockState.saver,
                         "asleep": lockState.asleep])
        // Overlay: cursor + halo every tick, drawings only when they change.
        let b = a.capture.displayBounds
        // Glide's own cursor while it's out of the cloud (shown with the halo), otherwise the Mac's pointer.
        let own = a.overlay.agentCursor
        let cur = own ?? CGEvent(source: nil)?.location ?? .zero
        let cx = (cur.x - b.minX) / max(1, b.width), cy = (cur.y - b.minY) / max(1, b.height)
        let cursor = json(["t": "cur", "x": round4(cx), "y": round4(cy), "halo": own != nil])
        let ds = a.overlay.drawings
        let sig = ds.map { "\($0.id)@\($0.born)" }.joined(separator: "|")
        if sig != lastDrawSig {
            lastDrawSig = sig
            lastDrawJSON = json(ds.map { RemoteServer.encode($0, in: b) })
        }
        let overlay = "{\"t\":\"draw\",\"font\":\(json([Settings.shared.drawFont]).dropFirst().dropLast()),\"items\":\(lastDrawJSON)}"
        let hello = json(["t": "hello", "mac": Self.macName, "w": b.width, "h": b.height, "stream": a.phoneStreams && streamOK])
        let locked = lockState.locked || lockState.saver
        q.async {
            self.snap.hud = hud; self.snap.info = info; self.snap.cursor = cursor; self.snap.overlay = overlay
            self.snap.hello = hello; self.snap.locked = locked
        }
    }

    static func encode(_ d: Drawing, in b: CGRect) -> [String: Any] {
        func n(_ p: CGPoint) -> [Double] { [round4((p.x - b.minX) / b.width), round4((p.y - b.minY) / b.height)] }
        let c = d.color.usingColorSpace(.sRGB) ?? GlideColor.ns
        let hex = String(format: "#%02x%02x%02x", Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255))
        return ["id": d.id, "kind": d.kind.rawValue, "pts": d.points.map(n), "r": round4(d.radius / b.width),
                "w": round4(d.size.width / b.width), "h": round4(d.size.height / b.height), "text": d.text, "color": hex,
                "fs": round4(d.fontSize / b.width), "lw": round4(d.lineWidth / b.width)]
    }

    // MARK: the pump: 12 times a second, send what changed (q)

    private func pump() {
        guard !clients.isEmpty, let a = agent else { return }
        let frameTime = a.capture.frameTime
        let now = CFAbsoluteTimeGetCurrent()
        for c in clients.values {
            for (k, msg) in [("hud", snap.hud), ("info", snap.info), ("draw", snap.overlay), ("cur", snap.cursor)] where !msg.isEmpty {
                if c.lastSent[k] != msg { c.lastSent[k] = msg; c.sendText(msg) }
            }
            guard c.visible, frameTime > 0 else { continue }
            if c.inflight > 0 && now - c.lastFrameSentAt > 3 { c.inflight = 0 }   // a lost ack never stalls the stream
            // Only new frames, at most 2 unacknowledged, and never while the socket is backed up: no latency builds up.
            guard frameTime != c.lastSentFrame, c.inflight < 2, c.pendingBytes < 400_000 else { continue }
            guard let f = frame(width: c.width, time: frameTime, capture: a.capture) else { continue }
            c.lastSentFrame = frameTime
            if f.data == c.lastSentJPEG { continue }   // same pixels as last time: a still screen costs nothing
            c.lastSentJPEG = f.data
            c.lastFrameSentAt = now
            c.inflight += 1
            c.seq &+= 1
            var head = Data([1])
            var t = (frameTime + kCFAbsoluteTimeIntervalSince1970) * 1000
            var seq = c.seq.littleEndian, w = UInt16(f.w).littleEndian, h = UInt16(f.h).littleEndian
            head.append(Data(bytes: &t, count: 8)); head.append(Data(bytes: &seq, count: 4))
            head.append(Data(bytes: &w, count: 2)); head.append(Data(bytes: &h, count: 2))
            c.sendBinary(head + f.data)
        }
    }

    private func frame(width: Int, time: CFAbsoluteTime, capture: ScreenCapture) -> (data: Data, w: Int, h: Int)? {
        if let fc = frameCache, fc.time == time, fc.width == width { return (fc.data, fc.w, fc.h) }
        guard let r = capture.scaledJPEG(maxWidth: width, quality: 0.6, context: ci) else { return nil }
        frameCache = (time, width, r.data, r.w, r.h)
        return r
    }

    // MARK: keep the Mac awake while a phone is connected (q)

    private func updateSleepAssertion() {
        if !clients.isEmpty && sleepAssertion == 0 {
            let r = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                "Glide Remote: a phone is connected" as CFString, &sleepAssertion)
            Log.write("remote: keeping the Mac awake (\(r == kIOReturnSuccess ? "ok" : "failed \(r)"))")
        } else if clients.isEmpty && sleepAssertion != 0 {
            IOPMAssertionRelease(sleepAssertion)
            sleepAssertion = 0
            Log.write("remote: Mac may sleep again")
        }
    }

    // MARK: helpers

    func json(_ o: Any) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: o, options: [.fragmentsAllowed]) else { return "{}" }
        return String(decoding: d, as: UTF8.self)
    }
}

private func round4(_ v: CGFloat) -> Double { (Double(v) * 10000).rounded() / 10000 }

extension Notification.Name {
    static let glideRemotePaired = Notification.Name("glideRemotePaired")
}

// MARK: - HTTP

struct HTTPRequest {
    var method = "", path = "", query: [String: String] = [:]
    var headers: [String: String] = [:]
    var body = Data()

    /// Parses a request head + body from a buffer. Returns nil until the whole request has arrived.
    static func parse(_ buf: Data) throws -> (HTTPRequest, Int)? {
        guard let end = buf.range(of: Data("\r\n\r\n".utf8)) else {
            if buf.count > 16_384 { throw URLError(.badServerResponse) }
            return nil
        }
        guard let head = String(data: buf[buf.startIndex..<end.lowerBound], encoding: .utf8) else { throw URLError(.badServerResponse) }
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        guard first.count >= 2 else { throw URLError(.badServerResponse) }
        var r = HTTPRequest()
        r.method = String(first[0])
        let target = String(first[1])
        let comps = URLComponents(string: target)
        r.path = comps?.percentEncodedPath ?? target
        for i in comps?.queryItems ?? [] { r.query[i.name] = i.value ?? "" }
        for l in lines {
            guard let c = l.firstIndex(of: ":") else { continue }
            let k = l[..<c].trimmingCharacters(in: .whitespaces).lowercased()
            let v = l[l.index(after: c)...].trimmingCharacters(in: .whitespaces)
            r.headers[k] = r.headers[k].map { "\($0), \(v)" } ?? v
        }
        let len = Int(r.headers["content-length"] ?? "0") ?? 0
        guard len >= 0, len <= 8192 else { throw URLError(.dataLengthExceedsMaximum) }   // a negative length would trap on the slice below
        let bodyStart = end.upperBound
        guard buf.count - (bodyStart - buf.startIndex) >= len else { return nil }
        r.body = buf[bodyStart..<(bodyStart + len)]
        return (r, bodyStart - buf.startIndex + len)
    }
}

final class HTTPConnection {
    let connection: NWConnection
    private let q: DispatchQueue
    private var buf = Data()
    private var handled = false
    var onRequest: ((HTTPRequest) -> Void)?

    init(_ c: NWConnection, queue: DispatchQueue) { connection = c; q = queue }

    func start() {
        connection.start(queue: q)
        read()
        q.asyncAfter(deadline: .now() + 10) { [weak self] in   // slow or idle clients don't hold a socket
            guard let self, !self.handled else { return }
            self.connection.cancel()
        }
    }

    func takeBuffer() -> Data { let b = buf; buf = Data(); return b }

    private func read() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, err in
            guard let self else { return }
            if let data { self.buf.append(data) }
            do {
                if let (req, used) = try HTTPRequest.parse(self.buf) {
                    self.buf.removeFirst(used)
                    self.handled = true
                    self.onRequest?(req)
                    return
                }
            } catch { self.respond(400, body: Data(), type: "text/plain"); return }
            if done || err != nil { self.connection.cancel(); return }
            self.read()
        }
    }

    func respond(_ code: Int, body: Data, type: String, extra: [String: String] = [:]) {
        handled = true
        let reason = [200: "OK", 400: "Bad Request", 401: "Unauthorized", 404: "Not Found", 410: "Gone", 429: "Too Many Requests"][code] ?? "Error"
        var h = "HTTP/1.1 \(code) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
        h += "X-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nX-Frame-Options: DENY\r\n"
        h += "Content-Security-Policy: default-src 'self'; img-src 'self' blob: data:; connect-src 'self' ws: wss:; style-src 'self'; script-src 'self'; worker-src 'self'; media-src 'self' blob:\r\n"
        if extra["Cache-Control"] == nil { h += "Cache-Control: no-store\r\n" }
        for (k, v) in extra { h += "\(k): \(v)\r\n" }
        connection.send(content: Data((h + "\r\n").utf8) + body, completion: .contentProcessed { [weak self] _ in self?.connection.cancel() })
    }

    func respondJSON(_ code: Int, _ o: [String: Any]) {
        respond(code, body: (try? JSONSerialization.data(withJSONObject: o)) ?? Data(), type: "application/json")
    }
}

// MARK: - WebSocket (RFC 6455, server side)

enum WSMessage: Equatable { case text(String), binary(Data) }

struct WSFrameParser {
    enum Event: Equatable { case message(WSMessage), ping(Data), close }
    static let maxPayload = 2_000_000
    private var buf = Data()
    private var fragments = Data()
    private var fragOpcode: UInt8 = 0

    mutating func feed(_ d: Data) throws -> [Event] {
        buf.append(d)
        var out: [Event] = []
        while true {
            let b = [UInt8](buf.prefix(14))
            guard b.count >= 2 else { break }
            let fin = b[0] & 0x80 != 0, op = b[0] & 0x0f
            let masked = b[1] & 0x80 != 0
            guard masked else { throw URLError(.badServerResponse) }   // clients must mask
            var len = Int(b[1] & 0x7f), off = 2
            if len == 126 { guard b.count >= 4 else { break }; len = Int(b[2]) << 8 | Int(b[3]); off = 4 }
            else if len == 127 {
                guard b.count >= 10 else { break }
                len = 0; for i in 2..<10 { len = len << 8 | Int(b[i]) }; off = 10
            }
            // len < 0: a 64-bit length with the top bit set. It would pass the size check and trap on the slice below.
            guard len >= 0, len <= Self.maxPayload else { throw URLError(.dataLengthExceedsMaximum) }
            guard buf.count >= off + 4 + len else { break }
            let s = buf.startIndex
            let mask = [UInt8](buf[(s + off)..<(s + off + 4)])
            var payload = [UInt8](buf[(s + off + 4)..<(s + off + 4 + len)])
            for i in 0..<payload.count { payload[i] ^= mask[i & 3] }
            buf.removeFirst(off + 4 + len)
            switch op {
            case 0x0:  // continuation
                // The size limit covers the whole message, not just each piece of it.
                guard fragments.count + payload.count <= Self.maxPayload else { throw URLError(.dataLengthExceedsMaximum) }
                fragments.append(contentsOf: payload)
                if fin { out.append(.message(Self.msg(fragOpcode, fragments))); fragments = Data() }
            case 0x1, 0x2:
                if fin { out.append(.message(Self.msg(op, Data(payload)))) } else { fragOpcode = op; fragments = Data(payload) }
            case 0x8: out.append(.close)
            case 0x9: out.append(.ping(Data(payload)))
            default: break  // pong and reserved
            }
        }
        return out
    }

    private static func msg(_ op: UInt8, _ d: Data) -> WSMessage { op == 1 ? .text(String(decoding: d, as: UTF8.self)) : .binary(d) }

    static func frame(_ op: UInt8, _ payload: Data) -> Data {
        var d = Data([0x80 | op])
        let n = payload.count
        if n < 126 { d.append(UInt8(n)) }
        else if n < 65_536 { d.append(126); d.append(UInt8(n >> 8)); d.append(UInt8(n & 0xff)) }
        else { d.append(127); for i in (0..<8).reversed() { d.append(UInt8((n >> (i * 8)) & 0xff)) } }
        return d + payload
    }
}

final class RemoteClient {
    let id = UUID().uuidString
    let conn: NWConnection
    let deviceID: String, deviceName: String
    private let q: DispatchQueue
    private var parser = WSFrameParser()
    private var closed = false
    var leftover = Data()
    var onMessage: ((WSMessage) -> Void)?
    var onClose: (() -> Void)?

    // stream state (server queue)
    var width = 1170
    var visible = true
    var inflight = 0
    var seq: UInt32 = 0
    var lastSentFrame: CFAbsoluteTime = 0
    var lastSentJPEG: Data?
    var lastFrameSentAt: CFAbsoluteTime = 0
    var pendingBytes = 0
    var lastSent: [String: String] = [:]
    var latencies: [Double] = []
    // audio
    var recording = false
    var micOn = false   // this phone's mic is the one listening
    var audio = Data()
    var audioStartedAt: CFAbsoluteTime = 0

    init(conn: NWConnection, queue: DispatchQueue, deviceID: String, deviceName: String) {
        self.conn = conn; q = queue; self.deviceID = deviceID; self.deviceName = deviceName
    }

    func startReading() {
        if !leftover.isEmpty { let l = leftover; leftover = Data(); process(l) }
        read()
    }

    private func read() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] data, _, done, err in
            guard let self, !self.closed else { return }
            if let data { self.process(data) }
            if done || err != nil { self.close(err.map { "read error \($0)" } ?? "peer closed"); return }
            if !self.closed { self.read() }
        }
    }

    private func process(_ d: Data) {
        do {
            for e in try parser.feed(d) {
                switch e {
                case .message(let m): onMessage?(m)
                case .ping(let p): send(WSFrameParser.frame(0xA, p))
                case .close: close("close frame"); return
                }
            }
        } catch { close("bad frame") }
    }

    func sendText(_ s: String) { send(WSFrameParser.frame(0x1, Data(s.utf8))) }
    func sendBinary(_ d: Data) { send(WSFrameParser.frame(0x2, d)) }

    private func send(_ d: Data) {
        guard !closed else { return }
        pendingBytes += d.count
        conn.send(content: d, completion: .contentProcessed { [weak self] err in
            guard let self else { return }
            self.q.async { self.pendingBytes -= d.count; if let err { self.close("send error \(err)") } }
        })
    }

    func close(_ why: String = "server") {
        guard !closed else { return }
        closed = true
        Log.write("remote: socket closed (\(why))")
        conn.send(content: WSFrameParser.frame(0x8, Data()), completion: .contentProcessed { [conn] _ in conn.cancel() })
        onClose?()
    }
}

// MARK: - audio

enum RemoteAudio {
    /// 16 kHz mono Int16 samples -> WAV (same format the Mac mic path sends to Whisper).
    static func wav(_ s: [Int16]) -> Data { WhisperListener.wav(s) }

    /// Cuts the quiet before and after the speech (keeping 0.3 s either side). Long stretches of room noise
    /// are where speech models invent words.
    static func trimSilence(_ s: [Int16]) -> [Int16] {
        let frame = 320   // 20 ms
        guard s.count > frame * 10 else { return s }
        var rms: [Double] = []
        var i = 0
        while i + frame <= s.count {
            var e = 0.0
            for j in i..<(i + frame) { let v = Double(s[j]); e += v * v }
            rms.append((e / Double(frame)).squareRoot()); i += frame
        }
        let sorted = rms.sorted()
        let floor = sorted[sorted.count / 5]                     // the quietest fifth is the room
        let thr = max(floor * 3, 300)
        guard let first = rms.firstIndex(where: { $0 > thr }), let last = rms.lastIndex(where: { $0 > thr }) else { return s }
        let a = max(0, (first - 15) * frame), b = min(s.count, (last + 16) * frame)
        return b - a >= frame * 10 ? Array(s[a..<b]) : s
    }
}
