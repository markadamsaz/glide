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
    /// Transcribe with Whisper on OpenRouter (accurate) instead of Apple's live on-device recognizer.
    var useWhisper = true
    private let whisper = WhisperListener()

    static func requestPermissions(whisper: Bool = false, _ done: @escaping (Bool) -> Void) {
        if whisper { // Whisper only needs the microphone
            AVCaptureDevice.requestAccess(for: .audio) { mic in DispatchQueue.main.async { done(mic) } }
            return
        }
        SFSpeechRecognizer.requestAuthorization { st in
            AVCaptureDevice.requestAccess(for: .audio) { mic in
                DispatchQueue.main.async { done(st == .authorized && mic) }
            }
        }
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
            whisper.prepare(from: fmt)
            WhisperListener.warmUp()
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buf, _ in
            guard let self else { return }
            if self.onLevel != nil || self.useWhisper {
                var lvl: Float = 0
                if !self.muted, let ch = buf.floatChannelData?[0], buf.frameLength > 0 {
                    let n = Int(buf.frameLength)
                    var sum: Float = 0
                    for i in 0..<n { sum += ch[i] * ch[i] }
                    let db = 20 * log10(max(sqrt(sum / Float(n)), 1e-6))
                    lvl = max(0, min(1, (db + 52) / 38))   // ~-52 dB (room) → 0, ~-14 dB (loud speech) → 1
                }
                DispatchQueue.main.async { self.onLevel?(lvl) }
                if self.useWhisper {
                    if self.muted { self.whisper.reset() } else { self.whisper.feed(buf, level: lvl) }
                    return
                }
            }
            guard !self.muted else { return }
            self.lock.lock(); let r = self.request; self.lock.unlock()
            r?.append(buf)
        }
        engine.prepare()
        do { try engine.start() } catch { onError?("Mic failed: \(error.localizedDescription)"); return }
        running = true
        if !useWhisper { beginRecognition() }
    }

    func stop() {
        guard running else { return }
        running = false
        debounce?.cancel()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        lock.lock()
        request?.endAudio(); task?.cancel(); request = nil; task = nil
        lock.unlock()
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
                        self.onPartial?(text)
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

    private func scheduleFinish() {
        debounce?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.finish() }
        debounce = w
        DispatchQueue.main.asyncAfter(deadline: .now() + silenceGap, execute: w)
    }

    private func finish() {
        debounce?.cancel()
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
        if !text.isEmpty { onUtterance?(text) }
    }
}
