import Foundation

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
    var maxSettle: Double { self == .fastest ? 0.8 : 1.5 }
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

    static let modelPresets: [(id: String, note: String)] = [
        ("google/gemini-3-flash-preview", "Default: sees well, fast, cheap (under 1¢ a task)"),
        ("anthropic/claude-sonnet-5.5", "Smartest at recovering, ~3× the price"),
        ("anthropic/claude-haiku-5.5", "Cheapest Claude, but guesses and gives up more"),
        ("openai/gpt-6.1-terra", "Same model Skydive runs on (~10x the price)"),
        ("google/gemini-4-hydrogen", "Very fast"),
        ("openai/gpt-6.3-astra", "Smartest, slow, expensive"),
        ("qwen/qwen4-35b-a3b", "Cheapest"),
    ]

    @Published var model: String { didSet { d.set(model, forKey: "model") } }
    @Published var speed: SpeedMode { didSet { d.set(speed.rawValue, forKey: "speed") } }
    @Published var speakReplies: Bool { didSet { d.set(speakReplies, forKey: "speakReplies") } }
    @Published var voiceEnabled: Bool { didSet { d.set(voiceEnabled, forKey: "voiceEnabled") } }
    /// 0.25 (slow, easy to follow) ... 2.0 (fast). Scales cursor glide time inversely.
    @Published var mouseSpeed: Double { didSet { d.set(mouseSpeed, forKey: "mouseSpeed") } }
    @Published var apiKey: String { didSet { Self.saveKey(apiKey) } }
    /// "whisper" (OpenRouter, accurate) or "apple" (on-device, live, a little faster).
    @Published var speechEngine: String { didSet { d.set(speechEngine, forKey: "speechEngine") } }
    @Published var whisperModel: String { didSet { d.set(whisperModel, forKey: "whisperModel") } }
    /// Start on the clear first part of a spoken request before you finish the sentence (like Skydive).
    @Published var actWhileTalking: Bool { didSet { d.set(actWhileTalking, forKey: "actWhileTalking") } }

    private init() {
        model = d.string(forKey: "model") ?? "google/gemini-3-flash-preview"
        speed = SpeedMode(rawValue: d.string(forKey: "speed") ?? "") ?? .standard
        speakReplies = d.object(forKey: "speakReplies") as? Bool ?? false
        voiceEnabled = d.object(forKey: "voiceEnabled") as? Bool ?? true
        mouseSpeed = d.object(forKey: "mouseSpeed") as? Double ?? 1.0
        apiKey = Self.loadKey()
        speechEngine = d.string(forKey: "speechEngine") ?? "whisper"
        whisperModel = d.string(forKey: "whisperModel") ?? WhisperListener.defaultModel
        actWhileTalking = d.object(forKey: "actWhileTalking") as? Bool ?? true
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
