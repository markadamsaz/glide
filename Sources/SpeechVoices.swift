import AVFoundation
import Foundation

/// Text-to-speech models on OpenRouter (/api/v1/audio/speech), their voices and prices.
/// The list comes from OpenRouter's model catalogue and is cached on disk so Settings opens instantly.
final class SpeechCatalog: ObservableObject {
    static let shared = SpeechCatalog()

    struct Model: Codable, Identifiable, Hashable {
        let id: String
        let name: String
        let prompt: Double       // OpenRouter "prompt" price (per input character/token)
        let completion: Double   // OpenRouter "completion" price (per audio token), 0 if none
        let voices: [String]

        /// Rough cost of 100 typical replies (~60 characters, ~3.5 s of audio each).
        var per100: Double {
            completion > 0 ? 100 * (15 * prompt + 90 * completion) : 100 * 60 * prompt
        }
        var priceLabel: String {
            if prompt == 0 && completion == 0 { return "free" }
            let p = per100
            return "≈ " + (p < 0.01 ? String(format: "$%.4f", p) : String(format: "$%.2f", p)) + " per 100 replies"
        }
    }

    @Published private(set) var models: [Model] = []
    @Published private(set) var status = ""
    private var cacheURL: URL { Settings.supportDir.appendingPathComponent("speech-models.json") }

    private init() {
        if let d = try? Data(contentsOf: cacheURL), let m = try? JSONDecoder().decode([Model].self, from: d) { models = m }
        if models.isEmpty { refresh() }
    }

    func model(_ id: String) -> Model? { models.first { $0.id == id } }

    func refresh() {
        status = "Loading voices from OpenRouter…"
        Task {
            do {
                var req = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/models?output_modalities=speech")!)
                req.timeoutInterval = 15
                let (data, _) = try await URLSession.shared.data(for: req)
                let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                let list = (root?["data"] as? [[String: Any]]) ?? []
                let parsed: [Model] = list.compactMap { m in
                    guard let id = m["id"] as? String else { return nil }
                    let pr = m["pricing"] as? [String: Any] ?? [:]
                    func num(_ k: String) -> Double { Double(pr[k] as? String ?? "") ?? (pr[k] as? Double ?? 0) }
                    let name = (m["name"] as? String ?? id)
                    return Model(id: id, name: name, prompt: num("prompt"), completion: num("completion"),
                                 voices: m["supported_voices"] as? [String] ?? [])
                }.sorted { $0.per100 < $1.per100 }
                await MainActor.run {
                    self.models = parsed
                    self.status = parsed.isEmpty ? "OpenRouter returned no voice models." : "\(parsed.count) voice models"
                }
                if let d = try? JSONEncoder().encode(parsed) { try? d.write(to: cacheURL) }
            } catch {
                await MainActor.run { self.status = "Couldn't load voices: \(error.localizedDescription)" }
            }
        }
    }
}

/// Speaks Glide's replies with an OpenRouter voice. Falls back to the Mac's own voice if anything fails.
final class CloudSpeaker: NSObject, AVAudioPlayerDelegate {
    static let shared = CloudSpeaker()
    private var player: AVAudioPlayer?
    private var finished: ((Bool) -> Void)?
    private var task: Task<Void, Never>?

    /// done(true) when it finished playing, done(false) if it couldn't (caller falls back). Main thread.
    func speak(_ text: String, model: String, voice: String, key: String, done: @escaping (Bool) -> Void) {
        stop()
        finished = done
        task = Task {
            do {
                let t0 = CFAbsoluteTimeGetCurrent()
                let audio = try await Self.fetch(text: text, model: model, voice: voice, key: key)
                if Task.isCancelled { return }
                Log.write("voice reply: \(model) \(voice) \(audio.count / 1024) KB in \(Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)) ms")
                if let m = SpeechCatalog.shared.model(model) {
                    let est = m.completion > 0 ? Double(text.count) / 4 * m.prompt + Double(text.count) * 1.5 * m.completion
                                               : Double(text.count) * m.prompt
                    Spending.shared.add(est, model: model, kind: .voice)
                }
                await MainActor.run {
                    guard !Task.isCancelled else { return }
                    do {
                        let p = try AVAudioPlayer(data: audio)
                        p.delegate = self
                        self.player = p
                        if !p.play() { self.finish(false) }
                    } catch { Log.write("voice reply: can't play (\(error.localizedDescription))"); self.finish(false) }
                }
            } catch {
                if Task.isCancelled { return }
                Log.write("voice reply failed: \(error.localizedDescription)")
                await MainActor.run { self.finish(false) }
            }
        }
    }

    func stop() {
        task?.cancel(); task = nil
        if player?.isPlaying == true { player?.stop() }
        player = nil
        if let f = finished { finished = nil; f(true) }
    }

    private func finish(_ ok: Bool) {
        let f = finished; finished = nil; player = nil
        f?(ok)
    }

    func audioPlayerDidFinishPlaying(_ p: AVAudioPlayer, successfully ok: Bool) { finish(true) }

    /// MP3 where the model offers it (small, fast); some models (Gemini) only return WAV, so retry with that
    /// and remember it for next time.
    static func fetch(text: String, model: String, voice: String, key: String) async throws -> Data {
        let d = UserDefaults.standard
        var formats = d.string(forKey: "ttsFormat.\(model)").map { [$0] } ?? ["mp3", "wav"]
        if formats.count == 1 && formats[0] == "mp3" { formats.append("wav") }
        var last: Error = URLError(.badServerResponse)
        for f in formats {
            var req = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/audio/speech")!)
            req.httpMethod = "POST"
            req.timeoutInterval = 20
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Glide", forHTTPHeaderField: "X-Title")
            var body: [String: Any] = ["model": model, "input": text, "response_format": f]
            if !voice.isEmpty { body["voice"] = voice }
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let type = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") ?? ""
            if code == 200, !type.contains("json"), data.count > 200 {
                d.set(f, forKey: "ttsFormat.\(model)")
                return data
            }
            let msg = String(data: data.prefix(300), encoding: .utf8) ?? ""
            last = NSError(domain: "Glide", code: code, userInfo: [NSLocalizedDescriptionKey: "OpenRouter speech \(code): \(msg)"])
        }
        throw last
    }
}
