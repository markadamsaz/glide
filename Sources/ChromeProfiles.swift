import Foundation

/// The user's Chrome profiles ("Mark", "MarkAdamsAZ", …), read from Chrome's own Local State file.
/// Chrome's "Who's using Chrome?" picker shows only pictures to accessibility, so Glide picked profiles by guessing.
/// Now it opens the one the user names directly, and speech recognition is told the names.
enum ChromeProfiles {
    struct Profile: Equatable { let dir: String; let name: String }

    static func list() -> [Profile] {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Google/Chrome/Local State")
        guard let d = try? Data(contentsOf: url),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let cache = (j["profile"] as? [String: Any])?["info_cache"] as? [String: Any] else { return [] }
        return cache.compactMap { dir, v in
            guard let n = (v as? [String: Any])?["name"] as? String, !n.isEmpty else { return nil }
            return Profile(dir: dir, name: n)
        }.sorted { $0.dir < $1.dir }
    }

    static func norm(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }

    /// "MarkAdamsAZ" → "Mark Adams AZ": how it's said out loud, for the speech recogniser.
    static func spoken(_ name: String) -> String {
        var out = ""
        let cs = Array(name)
        for (i, c) in cs.enumerated() {
            if i > 0, c.isUppercase, cs[i - 1].isLowercase { out.append(" ") }
            out.append(c)
        }
        return out
    }

    /// The profile a name refers to: exact first, then the longest profile name contained in it (or containing it).
    static func match(_ said: String, in all: [Profile]) -> Profile? {
        let n = norm(said)
        guard !n.isEmpty else { return nil }
        if let p = all.first(where: { norm($0.name) == n }) { return p }
        let hits = all.filter { let pn = norm($0.name); return pn.count >= 4 && (n.contains(pn) || (n.count >= 4 && pn.contains(n))) }
        return hits.max { norm($0.name).count < norm($1.name).count }
    }

    /// The profile named in a whole sentence ("open the Mark Adams AZ account"), if any; longest name wins.
    static func named(in text: String, in all: [Profile]) -> Profile? {
        let n = norm(text)
        return all.filter { norm($0.name).count >= 4 && n.contains(norm($0.name)) }
            .max { norm($0.name).count < norm($1.name).count }
    }

    /// Opens (or brings forward) a Chrome window in that profile.
    static func open(_ p: Profile) -> Bool {
        let pr = Process()
        pr.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        pr.arguments = ["-na", "Google Chrome", "--args", "--profile-directory=\(p.dir)"]
        pr.standardError = FileHandle.nullDevice
        do { try pr.run(); pr.waitUntilExit() } catch { return false }
        return pr.terminationStatus == 0
    }

    static func isChrome(_ app: String) -> Bool {
        let a = app.lowercased().replacingOccurrences(of: ".app", with: "").trimmingCharacters(in: .whitespaces)
        return a == "google chrome" || a == "chrome"
    }
}
