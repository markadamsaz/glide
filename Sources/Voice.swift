import AVFoundation
import Speech

/// Always-on, on-device speech recognition. Emits live partial text and finished utterances
/// as soon as you pause, so work can start before you are done talking.
final class Voice: NSObject {
    var onPartial: ((String) -> Void)?
    var onUtterance: ((String) -> Void)?
    var onError: ((String) -> Void)?
    /// Mic loudness 0...1, about 40 times a second, on the main thread (drives the blob).
    var onLevel: ((Float) -> Void)?
    var silenceGap: Double = 0.7

    private let engine = AVAudioEngine()
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")) ?? SFSpeechRecognizer()!
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var lastText = ""
    private var generation = 0
    private var debounce: DispatchWorkItem?
    private(set) var running = false
    /// Mute while Glide is speaking so it doesn't hear itself.
    var muted = false
    /// Another mic (the paired phone) is the one listening, or listening is switched off: hear nothing here.
    var heldOff = false
    var isMuted: Bool { muted || heldOff }
    /// Words so far while you're still talking (stable enough to act on). Main thread.
    var onLivePartial: ((String) -> Void)?
    /// Transcribe with Whisper on OpenRouter (accurate) instead of Apple's live on-device recognizer.
    var useWhisper = true
    private let whisper = WhisperListener()
    private var liveApple = false
    private var appleWordsAt = Date.distantPast   // last time the on-device recognizer heard actual words
    /// Apple's new engine (macOS 26), when it's available: used instead of the old recognizer.
    private var modern: AnyObject?
    private var modernOn = false
    private var finishing = false
    /// When the mic last heard someone talking (by loudness), and the room's quiet level. Guarded by `lock`.
    private var loudAt: CFAbsoluteTime = 0
    private var floor: Float = 0.1

    /// Audio thread: loudness of one buffer (0...1). The engine sends words in bursts up to ~1.2 s apart, so a
    /// sentence only ends once the sound has gone quiet too, not just the words.
    private func noteLevel(_ lvl: Float) {
        lock.lock()
        floor = lvl < floor ? floor * 0.8 + lvl * 0.2 : floor * 0.998 + lvl * 0.002
        if lvl > max(0.22, floor + 0.15) { loudAt = CFAbsoluteTimeGetCurrent() }
        lock.unlock()
    }

    private static func level(_ ch: UnsafePointer<Float>, _ n: Int) -> Float {
        var sum: Float = 0
        for i in 0..<n { sum += ch[i] * ch[i] }
        let db = 20 * log10(max(sqrt(sum / Float(max(1, n))), 1e-6))
        return max(0, min(1, (db + 52) / 38))   // ~-52 dB (room) → 0, ~-14 dB (loud speech) → 1
    }

    static func requestPermissions(whisper: Bool = false, _ done: @escaping (Bool) -> Void) {
        if whisper { // Whisper needs only the mic; Speech Recognition (live words while you talk) is a bonus
            SFSpeechRecognizer.requestAuthorization { _ in
                AVCaptureDevice.requestAccess(for: .audio) { mic in DispatchQueue.main.async { done(mic) } }
            }
            return
        }
        SFSpeechRecognizer.requestAuthorization { st in
            AVCaptureDevice.requestAccess(for: .audio) { mic in
                DispatchQueue.main.async { done(st == .authorized && mic) }
            }
        }
    }

    /// Hears a paired phone instead of this Mac's mic: the phone streams its audio here (feedPhone) and the very
    /// same engine and pause logic turn it into words, so the phone listens exactly like the Mac.
    private(set) var external = false
    static let phoneFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!

    /// Phone mode needs Apple's new engine (macOS 26).
    static var phoneStreamAvailable: Bool {
        if #available(macOS 26.0, *) { return SpeechTranscriber.isAvailable }
        return false
    }

    /// Start listening to the phone. done(false) = the engine couldn't start.
    func startPhone(_ done: @escaping (Bool) -> Void) {
        guard !running, #available(macOS 26.0, *) else { done(running); return }
        external = true; useWhisper = false; running = true
        let m = ModernSpeech()
        modern = m
        m.onText = { [weak self] t in self?.heard(t) }
        Task { [weak self] in
            let ok = await m.prepare(micFormat: Voice.phoneFormat)
            DispatchQueue.main.async {
                guard let self, self.running else { m.stop(); return }
                self.modernOn = ok
                if !ok { self.running = false; self.modern = nil }
                Log.write(ok ? "voice: the phone's mic goes through Apple's new on-device speech engine (same as the Mac)" : "voice: phone stream unavailable")
                done(ok)
            }
        }
    }

    /// Any thread: 16 kHz mono Int16 samples from the phone.
    func feedPhone(_ pcm: Data) {
        guard external, running, modernOn, !muted, #available(macOS 26.0, *), let m = modern as? ModernSpeech else { return }
        let n = pcm.count / 2
        guard n > 0, let buf = AVAudioPCMBuffer(pcmFormat: Voice.phoneFormat, frameCapacity: AVAudioFrameCount(n)) else { return }
        buf.frameLength = AVAudioFrameCount(n)
        let out = buf.floatChannelData![0]
        pcm.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: Int16.self)
            for i in 0..<n { out[i] = Float(src[i]) / 32768 }
        }
        noteLevel(Voice.level(out, n))
        m.feed(buf)
    }

    func start() {
        guard !running else { return }
        let input = engine.inputNode
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0 else { onError?("No microphone found"); return }
        if useWhisper {
            whisper.silenceGap = silenceGap
            whisper.onUtterance = { [weak self] t in self?.onUtterance?(t) }
            whisper.onError = { [weak self] e in self?.onError?(e) }
            whisper.livePartials = false // Whisper is too slow and uneven on OpenRouter for mid-sentence words
            whisper.confirmSpeech = { [weak self] from, _ in
                guard let self, self.liveApple else { return true } // no second opinion available
                return self.appleWordsAt >= from.addingTimeInterval(-0.3)
            }
            whisper.onEnded = { [weak self] in DispatchQueue.main.async { self?.whisperUtteranceEnded() } }
            whisper.prepare(from: fmt)
            WhisperListener.warmUp()
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buf, _ in
            guard let self else { return }
            if self.onLevel != nil || self.useWhisper {
                var lvl: Float = 0
                if !self.isMuted, let ch = buf.floatChannelData?[0], buf.frameLength > 0 {
                    lvl = Voice.level(ch, Int(buf.frameLength))
                    self.noteLevel(lvl)
                }
                DispatchQueue.main.async { self.onLevel?(lvl) }
                if self.useWhisper {
                    if self.isMuted { self.whisper.reset() } else { self.whisper.feed(buf, level: lvl) }
                    if !self.liveApple { return }
                }
            }
            guard !self.isMuted else { return }
            if self.modernOn, #available(macOS 26.0, *), let m = self.modern as? ModernSpeech { m.feed(buf); return }
            self.lock.lock(); let r = self.request; self.lock.unlock()
            r?.append(buf)
        }
        engine.prepare()
        do { try engine.start() } catch {
            // Take the tap back off: start() runs again on the next try, and a second tap on the same bus is a crash.
            input.removeTap(onBus: 0)
            onError?("Mic failed: \(error.localizedDescription)"); return
        }
        running = true
        // With Whisper, Apple's on-device recognizer still runs alongside: it's instant, so its words drive
        // acting while you talk; Whisper's transcript is what counts once you pause.
        liveApple = useWhisper && SFSpeechRecognizer.authorizationStatus() == .authorized && recognizer.isAvailable
        if !useWhisper, #available(macOS 26.0, *) {
            // Apple's new engine: much better at hearing what was said. Until it's ready, the old one listens.
            beginRecognition()
            let m = ModernSpeech()
            modern = m
            m.onText = { [weak self] t in self?.heard(t) }
            Task { [weak self] in
                let ok = await m.prepare(micFormat: fmt)
                DispatchQueue.main.async {
                    guard let self, self.running else { m.stop(); return }
                    if ok {
                        // Switch over: stop the old recognizer, from now on the new one hears everything.
                        self.lock.lock(); self.request?.endAudio(); self.task?.cancel(); self.request = nil; self.task = nil; self.lock.unlock()
                        self.debounce?.cancel(); self.lastText = ""
                        self.modernOn = true
                        Log.write("voice: Apple's new on-device speech engine is listening")
                    } else { self.modern = nil }
                }
            }
            Log.write("voice: live words while talking on")
            return
        }
        if !useWhisper || liveApple { beginRecognition() }
        Log.write("voice: live words while talking \(useWhisper ? (liveApple ? "on (Apple on-device)" : "off (no Speech Recognition permission)") : "on")")
    }

    func stop() {
        guard running else { return }
        running = false
        debounce?.cancel()
        if !external {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        lock.lock()
        request?.endAudio(); task?.cancel(); request = nil; task = nil
        lock.unlock()
        if #available(macOS 26.0, *), let m = modern as? ModernSpeech { m.stop() }
        modern = nil; modernOn = false
    }

    /// New engine: the whole sentence so far changed.
    private func heard(_ text: String) {
        guard running, modernOn, !finishing, text != lastText else { return }
        lastText = text
        if !text.isEmpty { appleWordsAt = Date() }
        onPartial?(text)
        // The newest word may still change; everything before it is settled enough to act on.
        let words = text.split(whereSeparator: { $0.isWhitespace })
        if words.count >= 3 { onLivePartial?(words.dropLast().joined(separator: " ")) }
        scheduleFinish()
    }

    private func beginRecognition() {
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.addsPunctuation = true
        req.taskHint = .dictation
        if recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        lock.lock()
        generation += 1
        let gen = generation
        request = req
        lastText = ""
        lock.unlock()
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            guard let self else { return }
            DispatchQueue.main.async {
                guard self.running, gen == self.generation else { return }
                if let result {
                    let text = result.bestTranscription.formattedString
                    if text != self.lastText {
                        self.lastText = text
                        if !text.isEmpty { self.appleWordsAt = Date() }
                        self.onPartial?(text)
                        // Apple's newest word is still guessing; everything before it is settled enough to act on.
                        let words = text.split(whereSeparator: { $0.isWhitespace })
                        if words.count >= 3 { self.onLivePartial?(words.dropLast().joined(separator: " ")) }
                        self.scheduleFinish()
                    }
                    if result.isFinal { self.finish() }
                } else if error != nil {
                    // Recognition sessions time out after ~1 minute or on long silence: just restart.
                    self.finish()
                }
            }
        }
    }

    private func scheduleFinish(after delay: Double? = nil) {
        debounce?.cancel()
        if delay == nil { wordsAt = CFAbsoluteTimeGetCurrent() }
        let w = DispatchWorkItem { [weak self] in self?.finishIfQuiet() }
        debounce = w
        DispatchQueue.main.asyncAfter(deadline: .now() + (delay ?? silenceGap), execute: w)
    }
    private var wordsAt: CFAbsoluteTime = 0

    /// No new words for a moment: end the sentence only if the sound is quiet too (the next words may just be
    /// late). Noise with no words (music, a fan) can hold it open for at most 3 s.
    private func finishIfQuiet() {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock(); let quietFor = now - loudAt; lock.unlock()
        if modernOn, quietFor < silenceGap, now - wordsAt < 3 {
            scheduleFinish(after: max(0.1, silenceGap - quietFor))
            return
        }
        finish()
    }

    private func finish() {
        debounce?.cancel()
        if modernOn, #available(macOS 26.0, *), let m = modern as? ModernSpeech {
            // The pause ended the sentence: let the engine settle its final words, then hand them over.
            let live = lastText
            lastText = ""
            guard !live.trimmingCharacters(in: .whitespaces).isEmpty else { return }
            finishing = true
            m.endUtterance { [weak self] final in
                guard let self else { return }
                self.finishing = false
                let text = (final.isEmpty ? live : final).trimmingCharacters(in: .whitespacesAndNewlines)
                if text != live { self.onPartial?(text) }
                if !text.isEmpty { self.onUtterance?(text) }
            }
            return
        }
        let text = lastText.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.lock()
        request?.endAudio(); task?.cancel(); request = nil; task = nil
        lock.unlock()
        if running {
            if text.isEmpty { // error with nothing heard: back off a little instead of spinning
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    guard let self, self.running, self.request == nil else { return }
                    self.beginRecognition()
                }
            } else { beginRecognition() }
        }
        if !text.isEmpty, !useWhisper { onUtterance?(text) } // with Whisper, Whisper delivers the finished words
    }

    /// Whisper decided you stopped talking: start a fresh Apple session so its leftovers can't leak into the next request.
    private func whisperUtteranceEnded() {
        guard liveApple, running else { return }
        debounce?.cancel()
        lock.lock()
        request?.endAudio(); task?.cancel(); request = nil; task = nil
        lock.unlock()
        beginRecognition()
    }
}
