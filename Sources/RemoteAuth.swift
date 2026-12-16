import CryptoKit
import Foundation
import Security

/// Paired phones and one-time pairing codes for Glide Remote.
/// The Mac keeps only a SHA-256 hash of each device token, in a 0600 file. Tokens never touch the log.
final class RemoteAuth {
    struct Device: Codable, Identifiable, Equatable {
        var id: String
        var name: String
        var tokenHash: String
        var created: Date
        var lastSeen: Date?
    }
    struct PairingCode { let code: String; let expires: Date }
    enum PairResult: Equatable { case ok(token: String, device: Device), badCode, expired, rateLimited }

    static let codeLifetime: TimeInterval = 5 * 60
    static let maxFailures = 5               // wrong codes allowed per window
    static let failureWindow: TimeInterval = 60
    static let alphabet = Array("ABCDEFGHJKMNPQRSTUVWXYZ23456789") // no 0/O, 1/I/L

    private let file: URL
    private let lock = NSLock()
    private(set) var devices: [Device] = []
    /// A copy of the list taken under the lock, for callers on other threads (the Phone pane).
    var deviceList: [Device] { lock.lock(); defer { lock.unlock() }; return devices }
    private var pending: PairingCode?
    private var failures: [Date] = []
    var now: () -> Date = Date.init          // tests move the clock
    var onChange: (() -> Void)?

    init(file: URL = Settings.supportDir.appendingPathComponent("remote-devices.json")) {
        self.file = file
        if let d = try? Data(contentsOf: file) {
            let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
            devices = (try? dec.decode([Device].self, from: d)) ?? []
        }
    }

    // MARK: pairing

    /// Makes a fresh one-time code (the old one stops working).
    func newPairingCode() -> PairingCode {
        lock.lock(); defer { lock.unlock() }
        var bytes = [UInt8](repeating: 0, count: 8)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let code = String(bytes.map { Self.alphabet[Int($0) % Self.alphabet.count] })
        let p = PairingCode(code: code, expires: now().addingTimeInterval(Self.codeLifetime))
        pending = p
        failures = []
        return p
    }

    var activeCode: PairingCode? {
        lock.lock(); defer { lock.unlock() }
        guard let p = pending, p.expires > now() else { return nil }
        return p
    }

    func cancelPairing() { lock.lock(); pending = nil; lock.unlock() }

    /// Trades a pairing code for a long random device token. Codes are single use and rate-limited.
    func pair(code raw: String, name: String) -> PairResult {
        lock.lock()
        let t = now()
        failures = failures.filter { t.timeIntervalSince($0) < Self.failureWindow }
        if failures.count >= Self.maxFailures { lock.unlock(); return .rateLimited }
        let code = raw.uppercased().filter { !$0.isWhitespace && $0 != "-" }
        guard let p = pending, !code.isEmpty, Self.constantTimeEqual(Array(code.utf8), Array(p.code.utf8)) else {
            failures.append(t)
            if failures.count >= Self.maxFailures { pending = nil } // too many guesses: the code is burned
            lock.unlock()
            return .badCode
        }
        guard p.expires > t else { pending = nil; lock.unlock(); return .expired }
        pending = nil
        let token = Self.randomHex(32)
        let cleanName = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        let dev = Device(id: Self.randomHex(8), name: cleanName.isEmpty ? "iPhone" : cleanName,
                         tokenHash: Self.hash(token), created: t, lastSeen: t)
        devices.append(dev)
        saveLocked()
        lock.unlock()
        onChange?()
        return .ok(token: token, device: dev)
    }

    // MARK: tokens

    /// The paired device this token belongs to, or nil.
    func device(forToken token: String?) -> Device? {
        guard let token, token.count == 64, token.allSatisfy(\.isHexDigit) else { return nil }
        let h = Array(Self.hash(token).utf8)
        lock.lock(); defer { lock.unlock() }
        return devices.first { Self.constantTimeEqual(Array($0.tokenHash.utf8), h) }
    }

    func touch(_ id: String) {
        lock.lock()
        if let i = devices.firstIndex(where: { $0.id == id }) { devices[i].lastSeen = now(); saveLocked() }
        lock.unlock()
        onChange?()
    }

    func revoke(_ id: String) {
        lock.lock(); devices.removeAll { $0.id == id }; saveLocked(); lock.unlock()
        onChange?()
    }

    private func saveLocked() {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = .prettyPrinted
        guard let d = try? enc.encode(devices) else { return }
        let tmp = file.appendingPathExtension("tmp")
        FileManager.default.createFile(atPath: tmp.path, contents: d, attributes: [.posixPermissions: 0o600])
        _ = try? FileManager.default.replaceItemAt(file, withItemAt: tmp)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    // MARK: helpers

    static func hash(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    static func randomHex(_ n: Int) -> String {
        var b = [UInt8](repeating: 0, count: n)
        _ = SecRandomCopyBytes(kSecRandomDefault, n, &b)
        return b.map { String(format: "%02x", $0) }.joined()
    }
    static func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= a[i] ^ b[i] }
        return diff == 0
    }
}

/// Who may talk to the remote server at all. Pure so the self-tests can cover every case.
enum RemoteGate {
    enum Verdict: Equatable { case allow, reject(String) }

    /// - ownerLogin: the Mac's own Tailscale login (nil if Tailscale isn't connected).
    /// - devLocal: launched with --remote-dev; lets requests that came straight to 127.0.0.1 (no Tailscale
    ///   proxy headers at all) skip the Tailscale identity check. Never applies to proxied requests.
    static func identity(headers h: [String: String], ownerLogin: String?, devLocal: Bool) -> Verdict {
        let login = h["tailscale-user-login"]
        let proxied = login != nil || h["x-forwarded-for"] != nil || h["tailscale-user-name"] != nil
        if devLocal && !proxied {
            let host = (h["host"] ?? "").lowercased()
            if host.hasPrefix("127.0.0.1:") || host.hasPrefix("localhost:") || host == "127.0.0.1" || host == "localhost" {
                return .allow
            }
            return .reject("not local")
        }
        guard let login, !login.isEmpty else { return .reject("did not come through tailscale serve") }
        guard let owner = ownerLogin, !owner.isEmpty else { return .reject("tailscale owner unknown") }
        return login.caseInsensitiveCompare(owner) == .orderedSame ? .allow : .reject("different tailscale user")
    }

    /// Token from `Authorization: Bearer …` or the WebSocket subprotocol list (`glide.v1, tok.<hex>`).
    static func token(headers h: [String: String]) -> String? {
        if let a = h["authorization"], a.lowercased().hasPrefix("bearer ") {
            return String(a.dropFirst(7)).trimmingCharacters(in: .whitespaces)
        }
        if let p = h["sec-websocket-protocol"] {
            for part in p.split(separator: ",") {
                let s = part.trimmingCharacters(in: .whitespaces)
                if s.hasPrefix("tok.") { return String(s.dropFirst(4)) }
            }
        }
        return nil
    }
}
