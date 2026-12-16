import AVFoundation
import AppKit
import CoreMedia
import Speech

/// Apple's new on-device speech engine (macOS 26 SpeechAnalyzer + SpeechTranscriber): far more accurate than the
/// old SFSpeechRecognizer, still private, free and live. Glide feeds it the mic continuously; it reports the words
/// so far (fast, may still change) and, when the user pauses, finalizes the sentence and hands over the settled text.
@available(macOS 26.0, *)
final class ModernSpeech {
    /// The whole sentence so far (finished segments + the part still being guessed). Main thread.
    var onText: ((String) -> Void)?
    var onError: ((String) -> Void)?

    private var analyzer: SpeechAnalyzer?
    private var transcriber: SpeechTranscriber?
    private var converter: AVAudioConverter?
    private var format: AVAudioFormat?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?

    // Segments keyed by their start time in the audio (a final result replaces the guesses for its range).
    private let lock = NSLock()
    private var segments: [(start: Double, end: Double, text: String, final: Bool)] = []
    private var framesFed: Int64 = 0
    private var utteranceStart: Double = 0
    private(set) var ready = false
    private func locked<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    /// Words to expect (app names, the user's own names): the model gets them right far more often.
    static func vocabulary() -> [String] {
        var words = ["Glide", "Adaptive AI", "Salt Works", "Outlook", "Gmail", "Chrome", "Claude", "Fleetline", "TextEdit", "CapCut"]
        for a in NSWorkspace.shared.runningApplications where a.activationPolicy == .regular {
            if let n = a.localizedName, !words.contains(n) { words.append(n) }
        }
        return Array(words.prefix(60))
    }

    /// Sets up the engine (downloading Apple's speech model the first time). false = not available, use the old one.
    func prepare(micFormat: AVAudioFormat) async -> Bool {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) else { return false }
        let t = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                  reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
        do {
            if let req = try await AssetInventory.assetInstallationRequest(supporting: [t]) {
                Log.write("voice: downloading Apple's speech model (one time)")
                try await req.downloadAndInstall()
            }
            guard let fmt = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [t], considering: micFormat) else { return false }
            let a = SpeechAnalyzer(modules: [t])
            let ctx = AnalysisContext()
            ctx.contextualStrings[.general] = Self.vocabulary()
            try? await a.setContext(ctx)
            try await a.prepareToAnalyze(in: fmt)
            let (stream, cont) = AsyncStream<AnalyzerInput>.makeStream()
            try await a.start(inputSequence: stream)
            transcriber = t; analyzer = a; format = fmt; input = cont
            converter = AVAudioConverter(from: micFormat, to: fmt)
            resultsTask = Task { [weak self] in await self?.readResults(t) }
            ready = true
            return true
        } catch {
            Log.write("voice: Apple's new speech engine failed to start (\(error.localizedDescription))")
            return false
        }
    }

    /// Audio thread: one mic buffer.
    func feed(_ buf: AVAudioPCMBuffer) {
        guard ready, let converter, let format, let input else { return }
        let ratio = format.sampleRate / buf.format.sampleRate
        let cap = AVAudioFrameCount(Double(buf.frameLength) * ratio + 64)
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: cap) else { return }
        var given = false
        var err: NSError?
        converter.convert(to: out, error: &err) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true; status.pointee = .haveData; return buf
        }
        guard err == nil, out.frameLength > 0 else { return }
        lock.lock()
        let start = CMTime(value: framesFed, timescale: CMTimeScale(format.sampleRate))
        framesFed += Int64(out.frameLength)
        lock.unlock()
        input.yield(AnalyzerInput(buffer: out, bufferStartTime: start))
    }

    private func readResults(_ t: SpeechTranscriber) async {
        do {
            for try await r in t.results {
                let text = String(r.text.characters).trimmingCharacters(in: .whitespaces)
                let s = r.range.start.seconds, e = r.range.end.seconds
                let final = r.isFinal
                let now: String = locked {
                    // A newer result replaces whatever it overlaps (guesses get refined, then finalized).
                    segments.removeAll { $0.start < e - 0.01 && $0.end > s + 0.01 || abs($0.start - s) < 0.01 }
                    if !text.isEmpty { segments.append((s, e, text, final)) }
                    segments.sort { $0.start < $1.start }
                    return sentence(from: utteranceStart)
                }
                DispatchQueue.main.async { self.onText?(now) }
            }
        } catch {
            Log.write("voice: speech results ended (\(error.localizedDescription))")
        }
    }

    /// Call with the lock held.
    private func sentence(from t0: Double, to t1: Double = .infinity) -> String {
        segments.filter { $0.start >= t0 - 0.05 && $0.start < t1 }.map(\.text).joined(separator: " ")
            .replacingOccurrences(of: "  ", with: " ").trimmingCharacters(in: .whitespaces)
    }

    /// The user paused: finalize everything heard so far and return the settled sentence (main thread callback).
    /// Words spoken after this point belong to the next sentence.
    func endUtterance(_ done: @escaping (String) -> Void) {
        guard ready, let analyzer, let format else { DispatchQueue.main.async { done("") }; return }
        lock.lock()
        let boundary = Double(framesFed) / format.sampleRate
        let from = utteranceStart
        utteranceStart = boundary
        lock.unlock()
        Task {
            // Finalizing makes the engine settle its guesses for everything up to now (a little more accurate).
            try? await analyzer.finalize(through: CMTime(seconds: boundary, preferredTimescale: 48000))
            try? await Task.sleep(nanoseconds: 60_000_000)
            let text: String = locked {
                let t = sentence(from: from, to: boundary)
                segments.removeAll { $0.end <= boundary + 0.05 && $0.start < boundary }
                return t
            }
            DispatchQueue.main.async { done(text) }
        }
    }

    /// Forget whatever was heard so far (muted, held off): the next sentence starts clean.
    func discard() {
        guard let format else { return }
        lock.lock()
        utteranceStart = Double(framesFed) / format.sampleRate
        segments.removeAll()
        lock.unlock()
    }

    func stop() {
        ready = false
        input?.finish(); input = nil
        resultsTask?.cancel(); resultsTask = nil
        if let a = analyzer { Task { await a.cancelAndFinishNow() } }
        analyzer = nil; transcriber = nil
    }
}
