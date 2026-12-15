import Foundation

/// Plain-text log at ~/Library/Logs/Glide.log (stays on this Mac). Records steps, timings,
/// tool calls and errors so problems can be diagnosed. No screenshots or audio are written.
enum Log {
    private static let queue = DispatchQueue(label: "glide.log")
    private static let url: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let u = dir.appendingPathComponent(ProcessInfo.processInfo.environment["GLIDE_LOG_NAME"] ?? "Glide.log") // tests can log elsewhere
        // Start fresh when it gets big.
        if let size = (try? FileManager.default.attributesOfItem(atPath: u.path))?[.size] as? Int, size > 5_000_000 {
            try? FileManager.default.removeItem(at: u)
        }
        if !FileManager.default.fileExists(atPath: u.path) {
            FileManager.default.createFile(atPath: u.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        return u
    }()
    private static let fmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f }()

    static func write(_ s: String) {
        let line = "\(fmt.string(from: Date())) \(s)\n"
        queue.async {
            guard let h = try? FileHandle(forWritingTo: url) else { return }
            h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
        }
    }
}
