import AVFoundation
import Foundation
import AppKit

/// Listens for speech in the mic stream, cuts each utterance when you pause, and transcribes it with
/// Whisper on OpenRouter. Fed from the audio tap (one thread); results arrive on the main thread, in order.
final class WhisperListener {
    var onUtterance: ((String) -> Void)?
    /// Asked before an utterance is passed on: was there real speech between these times? (main thread)
    /// Glide answers with Apple's on-device recognizer, which ignores typing and clicks.
    var confirmSpeech: ((Date, Date) -> Bool)?
    var onError: ((String) -> Void)?
    /// While you are still talking: the words so far that Whisper has agreed on twice (main thread).
    /// Lets Glide start on the first part of a request before you finish the sentence.
    var onPartial: ((String) -> Void)?
    var livePartials = true
    /// Called (audio thread) the moment an utterance is cut, before it is transcribed.
    var onEnded: (() -> Void)?
    var silenceGap: Double = 0.6
    /// How often to re-transcribe the clip so far while you talk (one request in flight at a time).
    var partialEvery: Double = 0.45

    /// AssemblyAI Universal 3.6 Pro, given the app names as context: best of 10 models on spoken Mac commands
    /// (Dec 2026 bake-off, word errors quiet / some noise / loud: 3% / 17% / 39%, vs Whisper Turbo 13% / 30% / 40%),
    /// fastest (~0.7 s), gets names like Claude, CapCut and Glide right, and returns nothing for pure noise.
    static let defaultModel = "assemblyai/universal-3-6-pro"
    static let oldDefaults: Set<String> = ["openai/whisper-large-v3-turbo", "openai/gpt-transcribe"]

    /// Words to expect, like a dictation app's vocabulary: the app in front, the open apps, and names
    /// Glide hears a lot. Speech models get names right far more often when told them.
    static func context() -> String {
        var apps: [String] = []
        if let front = NSWorkspace.shared.frontmostApplication?.localizedName { apps.append(front) }
        for a in NSWorkspace.shared.runningApplications where a.activationPolicy == .regular {
            if let n = a.localizedName, !apps.contains(n) { apps.append(n) }
        }
        for n in ["Claude", "Glide", "Chrome", "Safari", "Gmail", "YouTube", "Finder", "Messages", "Mail", "Notes", "TextEdit"] where !apps.contains(n) { apps.append(n) }
        var s = "Voice commands to a Mac assistant called Glide: open, click, type, send, search, go to."
        // Names said most often and misheard most: Chrome profile names ("Mark Adams AZ" came out "mark, add items").
        let profiles = ChromeProfiles.list().map { ChromeProfiles.spoken($0.name) }
        if !profiles.isEmpty { s += " Chrome profiles: " + profiles.joined(separator: ", ") + "." }
        s += " Apps: " + apps.joined(separator: ", ") + "."
        if s.count > 480 { s = String(s.prefix(480)) }
        return s
    }

    private let outFmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    private var converter: AVAudioConverter?

    // Voice activity detection state (audio thread only).
    private var floor: Float = 0.2
    private var loudRun = 0
    private var inSpeech = false
    private var preroll: [Int16] = []
    private var clip: [Int16] = []
    private var speechSeconds: Double = 0
    private var lastSpeech = Date.distantPast
    private var utteranceStart = Date()
    private var lastTask: Task<Void, Never>?

    // Live partials. Touched from the audio thread and from request completions, so behind a lock.
    private let plock = NSLock()
    private var utteranceID = 0
    private var partialInFlight = false
    private var lastPartialAt = Date.distantPast
    private var prevHyp: [String] = []
    private var committed = 0

    func prepare(from fmt: AVAudioFormat) {
        converter = AVAudioConverter(from: fmt, to: outFmt)
        reset()
    }

    func reset() {
        inSpeech = false; loudRun = 0; clip = []; preroll = []; speechSeconds = 0
    }

    /// One tap buffer plus its loudness (0...1).
    func feed(_ buf: AVAudioPCMBuffer, level: Float) {
        let samples = to16k(buf)
        guard !samples.isEmpty else { return }
        let dur = Double(samples.count) / 16000

        // Adaptive noise floor: falls fast, rises slowly, so steady background noise doesn't count as speech.
        if level < floor { floor += (level - floor) * 0.3 } else { floor += (level - floor) * 0.003 }
        let loud = level > max(0.28, floor + 0.14)

        if !inSpeech {
            preroll.append(contentsOf: samples)
            if preroll.count > 6400 { preroll.removeFirst(preroll.count - 6400) } // keep 0.4 s before you start
            loudRun = loud ? loudRun + 1 : 0
            if loudRun >= 3 { // ~60 ms of voice: an utterance has started
                plock.lock(); utteranceID += 1; prevHyp = []; committed = 0; lastPartialAt = Date(); plock.unlock()
                inSpeech = true
                utteranceStart = Date()
                clip = preroll
                preroll = []
                speechSeconds = 0
                lastSpeech = Date()
            }
            return
        }

        clip.append(contentsOf: samples)
        if loud { speechSeconds += dur; lastSpeech = Date() }
        let quiet = Date().timeIntervalSince(lastSpeech)
        if quiet >= silenceGap || Double(clip.count) / 16000 > 25 {
            let audio = clip, spoken = speechSeconds
            plock.lock(); utteranceID += 1; plock.unlock() // late partials for this utterance are now stale
            reset()
            onEnded?()
            if spoken >= 0.25 { transcribe(audio, spoken: spoken, from: utteranceStart, to: Date()) }
            return
        }
        maybePartial()
    }

    /// Re-transcribe what you've said so far, if it's time and nothing is already in flight.
    private func maybePartial() {
        guard livePartials, onPartial != nil, speechSeconds >= 0.5, clip.count >= 12800 else { return } // ≥0.8 s
        plock.lock()
        guard !partialInFlight, Date().timeIntervalSince(lastPartialAt) >= partialEvery else { plock.unlock(); return }
        partialInFlight = true
        lastPartialAt = Date()
        let id = utteranceID
        plock.unlock()
        let wav = Self.wav(clip)
        let secs = Double(clip.count) / 16000
        Task { [weak self] in
            let started = Date()
            let text = try? await Self.request(wav: wav)
            guard let self else { return }
            let stable = self.settlePartial(id: id, text: text)
            guard let text else { return }
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            Log.write(String(format: "whisper partial: %.1fs -> %d ms: %@  | stable: %@", secs, ms, text, stable ?? "–"))
            if let stable { await MainActor.run { self.onPartial?(stable) } }
        }
    }

    private func settlePartial(id: Int, text: String?) -> String? {
        plock.lock(); defer { plock.unlock() }
        partialInFlight = false
        guard id == utteranceID, let text, !text.isEmpty else { return nil }
        return agree(text)
    }

    /// LocalAgreement: a word is final once two transcriptions in a row agree on everything up to it.
    /// Returns the newly longer stable prefix, or nil if nothing new is stable. Call with plock held.
    private func agree(_ text: String) -> String? {
        let words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        func norm(_ w: String) -> String { w.lowercased().trimmingCharacters(in: .punctuationCharacters) }
        var n = 0
        while n < min(words.count, prevHyp.count), norm(words[n]) == norm(prevHyp[n]) { n += 1 }
        prevHyp = words
        guard n > committed else { return nil }
        committed = n
        var out = words.prefix(n).joined(separator: " ")
        while let last = out.last, ",;:".contains(last) { out.removeLast() }
        return out
    }

    private func to16k(_ buf: AVAudioPCMBuffer) -> [Int16] {
        guard let conv = converter, buf.frameLength > 0 else { return [] }
        let cap = AVAudioFrameCount(Double(buf.frameLength) * 16000 / buf.format.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: cap) else { return [] }
        var fed = false
        var err: NSError?
        conv.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buf
        }
        guard err == nil, let p = out.int16ChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: p, count: Int(out.frameLength)))
    }

    private func transcribe(_ samples: [Int16], spoken: Double, from: Date = .distantPast, to: Date = .distantFuture) {
        let wav = Self.wav(samples)
        let seconds = Double(samples.count) / 16000
        let prev = lastTask
        lastTask = Task { [weak self] in
            let started = Date()
            let result: Result<String, Error>
            do { result = .success(try await Self.hedged(wav: wav)) } catch { result = .failure(error) }
            _ = await prev?.value // hand results over in the order you spoke
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            let listener = self
            await MainActor.run {
                guard let self = listener else { return }
                switch result {
                case .success(let raw):
                    let text = Self.clean(raw)
                    Log.write(String(format: "whisper: %.1fs clip (%.1fs voice) -> %d ms: %@%@", seconds, spoken, ms, raw,
                                     text == raw ? "" : "  => \"\(text)\""))
                    if text.isEmpty || Self.isNoise(text, spoken: spoken) { Log.write("whisper: dropped as noise"); return }
                    if let ok = self.confirmSpeech, !ok(from, to) {
                        Log.write("whisper: dropped, on-device recognizer heard no words then (typing/clicks/background)")
                        return
                    }
                    self.onUtterance?(text)
                case .failure(let e):
                    Log.write("whisper error: \(e.localizedDescription)")
                    self.onError?("Whisper: \(e.localizedDescription)")
                }
            }
        }
    }

    /// Removes what Whisper invents for non-speech: sound tags like *click* [music] (applause) ♪,
    /// and the "Thank you." / "Thanks for watching!" it likes to tack onto the end of a clip.
    static func clean(_ raw: String) -> String {
        var t = raw
        for p in [#"\*[^*]{0,40}\*"#, #"\[[^\]]{0,40}\]"#, #"\((?:[^)]{0,30})\)"#, "[♪♫]+"] {
            t = t.replacingOccurrences(of: p, with: " ", options: .regularExpression)
        }
        let tail = #"(?i)[\s,.!-]*(thank you( (so|very) much)?|thanks( for watching)?|thank you for watching|please subscribe|bye( bye)?)[\s.!]*$"#
        let before = t
        t = t.replacingOccurrences(of: tail, with: "", options: .regularExpression)
        if t.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).isEmpty {
            t = before.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)) // only "thank you" left: isNoise drops it
        } // the whole thing was "thank you": let isNoise decide
        t = t.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
        t = t.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-–—")))
        return t.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)).isEmpty ? "" : t
    }

    /// Whisper's well-known guesses on breath, clicks and room noise.
    static func isNoise(_ text: String, spoken: Double) -> Bool {
        let t = text.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        if t.isEmpty { return true }
        let junk: Set<String> = ["you", "thank you", "thanks", "thank you very much", "thanks for watching",
                                 "thank you for watching", "bye", "bye bye", "okay", "uh", "um", "hmm", "so"]
        // Whisper says "Thank you." for long stretches of typing too, so these never pass on their own.
        let always: Set<String> = ["thank you", "thanks", "thank you very much", "thank you so much", "thanks for watching",
                                   "thank you for watching", "you", "bye", "bye bye", "please subscribe"]
        return always.contains(t) || (spoken < 1.2 && junk.contains(t))
    }

    private static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 30
        c.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: c)
    }()

    private static func request(wav: Data) async throws -> String {
        let key = Settings.shared.apiKey
        guard !key.isEmpty else { throw NSError(domain: "Glide", code: 1, userInfo: [NSLocalizedDescriptionKey: "no OpenRouter key"]) }
        var req = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/audio/transcriptions")!)
        req.httpMethod = "POST"
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Glide", forHTTPHeaderField: "X-Title")
        let body: [String: Any] = [
            "model": Settings.shared.whisperModel,
            "prompt": context(),
            "input_audio": ["data": wav.base64EncodedString(), "format": "wav"],
            "language": "en",
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if let cost = ((json?["usage"] as? [String: Any])?["cost"] as? NSNumber)?.doubleValue {
            Spending.shared.add(cost, model: Settings.shared.whisperModel, kind: .voice)
        }
        guard (200..<300).contains(code), let text = json?["text"] as? String else {
            let msg = ((json?["error"] as? [String: Any])?["message"] as? String) ?? "HTTP \(code)"
            throw NSError(domain: "Glide", code: code, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// OpenRouter's Whisper is usually ~0.7 s but sometimes takes 5–10 s. If the first try is slow,
    /// fire a second identical request and take whichever answers first.
    static func hedged(wav: Data, after: Double = 2.6) async throws -> String {
        try await withThrowingTaskGroup(of: String.self) { g in
            g.addTask { try await request(wav: wav) }
            g.addTask {
                try await Task.sleep(nanoseconds: UInt64(after * 1_000_000_000))
                Log.write("whisper: slow, sent a backup request")
                return try await request(wav: wav)
            }
            var lastError: Error?
            for _ in 0..<2 {
                do {
                    if let text = try await g.next() { g.cancelAll(); return text }
                } catch is CancellationError { continue } catch { lastError = error }
            }
            throw lastError ?? CancellationError()
        }
    }

    /// Opens the HTTPS connection early so the first utterance doesn't pay for the handshake.
    static func warmUp() {
        var req = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/models?limit=1")!)
        req.httpMethod = "HEAD"
        session.dataTask(with: req).resume()
    }

    static func wav(_ s: [Int16]) -> Data {
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        let bytes = UInt32(s.count * 2)
        d.append("RIFF".data(using: .ascii)!); u32(36 + bytes); d.append("WAVE".data(using: .ascii)!)
        d.append("fmt ".data(using: .ascii)!); u32(16); u16(1); u16(1); u32(16000); u32(32000); u16(2); u16(16)
        d.append("data".data(using: .ascii)!); u32(bytes)
        s.withUnsafeBufferPointer { d.append(Data(buffer: $0)) }
        return d
    }
}

extension WhisperListener {
    /// `Glide --whisper-test <audio file>`: runs a recording through the same speech detection and
    /// Whisper path as the mic (plus trailing silence) and prints what it hears. Makes no sound.
    static func fileTest(_ path: String) {
        guard let f = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) else { print("can't read \(path)"); exit(1) }
        let fmt = f.processingFormat
        let l = WhisperListener()
        l.silenceGap = 0.6
        var heard: [String] = []
        l.onUtterance = { heard.append($0); print("HEARD: \($0)") }
        l.onError = { print("ERROR: \($0)") }
        l.onPartial = { _ in } // partials are logged as they settle
        l.prepare(from: fmt)
        func level(_ b: AVAudioPCMBuffer) -> Float {
            guard let ch = b.floatChannelData?[0], b.frameLength > 0 else { return 0 }
            var sum: Float = 0
            for i in 0..<Int(b.frameLength) { sum += ch[i] * ch[i] }
            return max(0, min(1, (20 * log10(max(sqrt(sum / Float(b.frameLength)), 1e-6)) + 52) / 38))
        }
        let chunk = AVAudioFrameCount(fmt.sampleRate * 0.021)
        func silence(_ seconds: Double) {
            for _ in 0..<Int(seconds / 0.021) {
                let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: chunk)!
                b.frameLength = chunk // zeroed
                l.feed(b, level: level(b))
                Thread.sleep(forTimeInterval: 0.021) // real time, so the pause timer works
            }
        }
        silence(0.5)
        while true {
            let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: chunk)!
            guard (try? f.read(into: b, frameCount: chunk)) != nil, b.frameLength > 0 else { break }
            l.feed(b, level: level(b))
            Thread.sleep(forTimeInterval: Double(b.frameLength) / fmt.sampleRate)
        }
        silence(1.0)
        let deadline = Date().addingTimeInterval(15)
        while heard.isEmpty, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        exit(heard.isEmpty ? 1 : 0)
    }
}
