import Foundation

/// What Glide has learned about you: short, reusable notes ("'my notes' = the Work folder in Notes",
/// "use Chrome, not Safari"). Kept small on purpose (max 40 one-liners) so every request stays fast.
/// Stored at ~/Library/Application Support/Glide/memory.json (0600).
final class Memory: ObservableObject {
    static let shared = Memory()
    static let maxNotes = 40
    static let maxChars = 200

    struct Note: Codable, Identifiable, Equatable {
        var id: Int
        var text: String
        var updated: Date
        var byUser: Bool? = nil   // true = you typed it in the Glide window; nil/false = Glide learned it
    }

    @Published private(set) var notes: [Note] = []
    /// The same list, guarded by `lock`: what remember, forget and promptBlock read and write. `notes` is for the
    /// UI and only catches up on the main thread, so reading it from the action queue lost a note saved a moment before.
    private var stored: [Note] = []
    private let url: URL
    private let lock = NSLock()

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Glide", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("memory.json")
        if let d = try? Data(contentsOf: url), let n = try? JSONDecoder().decode([Note].self, from: d) { notes = n; stored = n }
    }

    /// Adds a note, or rewrites note `replaces`. Returns a short result for the model.
    func remember(_ raw: String, replaces: Int? = nil, byUser: Bool = false) -> String {
        let text = String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxChars))
        guard !text.isEmpty else { return "error: empty note" }
        lock.lock(); defer { lock.unlock() }
        var n = stored
        if let r = replaces, let i = n.firstIndex(where: { $0.id == r }) {
            n[i].text = text; n[i].updated = Date()
            if byUser { n[i].byUser = true }
        } else if let i = n.firstIndex(where: { $0.text.lowercased() == text.lowercased() }) {
            n[i].updated = Date()
        } else {
            n.append(Note(id: (n.map(\.id).max() ?? 0) + 1, text: text, updated: Date(), byUser: byUser ? true : nil))
            // Full: drop the note that has gone longest without being written or refreshed.
            while n.count > Self.maxNotes, let old = n.min(by: { $0.updated < $1.updated }) { n.removeAll { $0.id == old.id } }
        }
        commit(n)
        Log.write("memory remember\(replaces.map { " (replaces #\($0))" } ?? ""): \(text)")
        return "remembered"
    }

    func forget(_ id: Int) -> String {
        lock.lock(); defer { lock.unlock() }
        guard stored.contains(where: { $0.id == id }) else { return "no note #\(id)" }
        commit(stored.filter { $0.id != id })
        Log.write("memory forget #\(id)")
        return "forgot #\(id)"
    }

    func clear() { lock.lock(); commit([]); lock.unlock(); Log.write("memory cleared") }

    /// The block appended to the system prompt.
    var promptBlock: String {
        lock.lock(); let n = stored; lock.unlock()
        if n.isEmpty { return "What you know about this user: nothing yet." }
        return "What you know about this user. Use a note only when the user's words clearly refer to it (e.g. they say the exact phrase); never let a note pick an app or action the user didn't ask for:\n"
            + n.map { "#\($0.id) \($0.text)" }.joined(separator: "\n")
    }

    /// Call with `lock` held.
    private func commit(_ n: [Note]) {
        stored = n
        if let d = try? JSONEncoder().encode(n) {
            try? d.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        if Thread.isMainThread { notes = n } else { DispatchQueue.main.async { self.notes = n } }  // never sync under the lock
    }
}
