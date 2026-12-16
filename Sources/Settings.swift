import Foundation

extension Notification.Name { static let glideMacMicPolicy = Notification.Name("glideMacMicPolicy") }

enum SpeedMode: String, CaseIterable, Identifiable {
    case standard = "Default"
    case fastest = "Fastest"
    var id: String { rawValue }

    /// Width the screen is scaled to before it is sent to the model.
    var imageWidth: Int { self == .fastest ? 1024 : 1280 }
    var jpegQuality: Double { self == .fastest ? 0.5 : 0.62 }
    /// Minimum wait after an action before looking at the screen again.
    var minSettle: Double { self == .fastest ? 0.06 : 0.15 }
    /// Screen counts as "settled" once no new frame arrived for this long.
    var quietWindow: Double { self == .fastest ? 0.08 : 0.15 }
    var maxSettle: Double { self == .fastest ? 0.5 : 1.0 }
    /// How long the cursor takes to glide to a target (seconds), before the user's mouse-speed scale.
    var cursorGlide: Double { self == .fastest ? 0.03 : 0.12 }
    var axBudget: Double { self == .fastest ? 0.08 : 0.15 }
    /// Pause in speech that ends an utterance.
    var silenceGap: Double { self == .fastest ? 0.45 : 0.7 }
    var reasoningEffort: String { self == .fastest ? "minimal" : "low" }
    var captureFPS: Int { self == .fastest ? 30 : 15 }
}

/// User settings. The API key lives in a 0600 file under Application Support, never in UserDefaults.
final class Settings: ObservableObject {
    static let shared = Settings()
    private let d = UserDefaults.standard

    struct ModelChoice: Identifiable { let id, name, note, speed, cost: String; var badge: String? = nil }
    /// From Glide's own benchmark (real screens + live tasks, Dec 2026). Cost is per typical 2–4 step task.
    static let modelChoices: [ModelChoice] = [
        .init(id: "google/gemini-3-flash-preview", name: "Gemini 3 Flash", note: "Sees the screen very well and recovers from mistakes. Finished every live test.", speed: "Fast", cost: "~0.5–1¢", badge: "Recommended"),
        .init(id: "anthropic/claude-sonnet-5.5", name: "Claude Sonnet 5.5", note: "The smartest when things go wrong. Fewest steps.", speed: "Fastest", cost: "~1–4¢", badge: "Smartest"),
        .init(id: "anthropic/claude-haiku-5.5", name: "Claude Haiku 5.5", note: "Great for simple requests. Guesses and gives up more on tricky ones.", speed: "Fast", cost: "~0.1¢", badge: "Cheapest"),
        .init(id: "google/gemini-3.8-flash", name: "Gemini 3.8 Flash", note: "Very accurate, but sometimes slow.", speed: "Medium", cost: "~1–2¢"),
        .init(id: "openai/gpt-6.1-terra", name: "GPT-6.1 Terra", note: "The model Skydive uses. Slower inside Glide.", speed: "Slow", cost: "~1¢"),
        .init(id: "deepseek/deepseek-v4.1-flash", name: "DeepSeek v4.1 Flash", note: "Extremely cheap, but got lost on some tasks.", speed: "Medium", cost: "~0.05¢"),
    ]
    static let modelPresets: [(id: String, note: String)] = modelChoices.map { ($0.id, $0.note) }

    @Published var model: String { didSet { d.set(model, forKey: "model") } }
    @Published var speed: SpeedMode { didSet { d.set(speed.rawValue, forKey: "speed") } }
    @Published var speakReplies: Bool { didSet { d.set(speakReplies, forKey: "speakReplies") } }
    /// Glide's speaking voice: "apple" (the Mac's own, free) or an OpenRouter speech model id.
    @Published var ttsModel: String { didSet { d.set(ttsModel, forKey: "ttsModel") } }
    @Published var ttsVoice: String { didSet { d.set(ttsVoice, forKey: "ttsVoice") } }
    @Published var voiceEnabled: Bool { didSet { d.set(voiceEnabled, forKey: "voiceEnabled") } }
    /// Off = Glide never opens this Mac's microphone: not from the cloud button, not when the phone disconnects.
    /// Only a paired phone can talk to it. For stepping away from the Mac.
    @Published var macMicAllowed: Bool {
        didSet { d.set(macMicAllowed, forKey: "macMicAllowed"); NotificationCenter.default.post(name: .glideMacMicPolicy, object: nil) }
    }
    /// 0.25 (slow, easy to follow) ... 2.0 (fast). Scales cursor glide time inversely.
    @Published var mouseSpeed: Double { didSet { d.set(mouseSpeed, forKey: "mouseSpeed") } }
    @Published var apiKey: String { didSet { Self.saveKey(apiKey) } }
    /// "whisper" (OpenRouter, accurate) or "apple" (on-device, live, a little faster).
    @Published var speechEngine: String { didSet { d.set(speechEngine, forKey: "speechEngine") } }
    @Published var whisperModel: String { didSet { d.set(whisperModel, forKey: "whisperModel") } }
    /// Start on the clear first part of a spoken request before you finish the sentence (like Skydive).
    @Published var actWhileTalking: Bool { didSet { d.set(actWhileTalking, forKey: "actWhileTalking") } }
    /// The handwriting Glide uses when it writes on your screen.
    @Published var drawFont: String { didSet { d.set(drawFont, forKey: "drawFont") } }
    /// Glide Remote: let paired phones watch and control Glide over Tailscale. Off until you turn it on.
    @Published var remoteEnabled: Bool { didSet { d.set(remoteEnabled, forKey: "remoteEnabled"); RemoteServer.shared.apply(enabled: remoteEnabled) } }

    private init() {
        model = d.string(forKey: "model") ?? "google/gemini-3-flash-preview"
        speed = SpeedMode(rawValue: d.string(forKey: "speed") ?? "") ?? .standard
        speakReplies = d.object(forKey: "speakReplies") as? Bool ?? false
        voiceEnabled = d.object(forKey: "voiceEnabled") as? Bool ?? true
        macMicAllowed = d.object(forKey: "macMicAllowed") as? Bool ?? true
        ttsModel = d.string(forKey: "ttsModel") ?? "apple"
        ttsVoice = d.string(forKey: "ttsVoice") ?? ""
        mouseSpeed = d.object(forKey: "mouseSpeed") as? Double ?? 1.0
        apiKey = Self.loadKey()
        // Dec 16 2026: Apple on-device is the default and the one-time choice for everyone. The cloud transcript
        // arrived a second later and replaced the words on the bar ("$150" became "$1.50"); on-device words are
        // instant and never rewritten. Whisper stays selectable in Settings.
        if d.object(forKey: "speechEngineApple2026") == nil {
            d.set(true, forKey: "speechEngineApple2026"); d.set("apple", forKey: "speechEngine")
        }
        speechEngine = d.string(forKey: "speechEngine") ?? "apple"
        // Older defaults move up to the current best; a model the user typed in themselves is kept.
        let wm = d.string(forKey: "whisperModel") ?? WhisperListener.defaultModel
        whisperModel = WhisperListener.oldDefaults.contains(wm) ? WhisperListener.defaultModel : wm
        actWhileTalking = d.object(forKey: "actWhileTalking") as? Bool ?? true
        drawFont = d.string(forKey: "drawFont") ?? "Bradley Hand"
        remoteEnabled = d.object(forKey: "remoteEnabled") as? Bool ?? false
    }

    static var supportDir: URL {
        let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Glide", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        return u
    }
    private static var keyFile: URL { supportDir.appendingPathComponent("openrouter.key") }

    private static func loadKey() -> String {
        if let env = ProcessInfo.processInfo.environment["OPENROUTER_API_KEY"], !env.isEmpty { return env }
        return (try? String(contentsOf: keyFile, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
    private static func saveKey(_ key: String) {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if k.isEmpty { try? FileManager.default.removeItem(at: keyFile); return }
        FileManager.default.createFile(atPath: keyFile.path, contents: Data(k.utf8),
                                       attributes: [.posixPermissions: 0o600])
    }
}
