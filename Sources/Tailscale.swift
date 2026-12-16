import Foundation

/// Reads Tailscale's state through its CLI and publishes Glide's page on the tailnet with `tailscale serve`.
/// Glide never installs Tailscale, never logs in, and never uses `funnel` (that would make the page public).
final class Tailscale: ObservableObject {
    static let shared = Tailscale()
    enum State: Equatable { case unknown, notInstalled, stopped, loggedOut, connected }

    @Published private(set) var state: State = .unknown
    @Published private(set) var dnsName = ""        // e.g. marks-mac.tail1234.ts.net
    @Published private(set) var login = ""          // the Mac's own Tailscale user (e.g. mark@icloud.com)
    @Published private(set) var serving = false     // our `tailscale serve` rule is in place
    @Published private(set) var serveError: String?
    private let q = DispatchQueue(label: "glide.tailscale")

    var url: String? { dnsName.isEmpty ? nil : "https://\(dnsName)" }
    var serveCommand: String { "\(cli ?? "tailscale") serve --bg --https=443 http://127.0.0.1:\(RemoteServer.port)" }

    var cli: String? {
        let paths = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale",
                     "/usr/local/bin/tailscale", "/usr/bin/tailscale"]
        return paths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    @discardableResult
    private func run(_ args: [String], timeout: Double = 8) -> (code: Int32, out: String, err: String)? {
        guard let cli else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cli)
        p.arguments = args
        let o = Pipe(), e = Pipe()
        p.standardOutput = o; p.standardError = e
        do { try p.run() } catch { return nil }
        // Read both pipes while the command runs. Reading only after it exits stalls once the output is bigger
        // than the pipe buffer (about 64 KB): `status --json` on a large tailnet blocked until the timeout and
        // came back cut short, so Glide showed "not connected" and refused every phone request.
        final class Sink { let lock = NSLock(); var data = Data() }
        let outSink = Sink(), errSink = Sink()
        let readers = DispatchGroup()
        for (pipe, sink) in [(o, outSink), (e, errSink)] {
            DispatchQueue.global(qos: .utility).async(group: readers) {
                while true {
                    let d = pipe.fileHandleForReading.availableData   // waits for output; empty at end of file
                    if d.isEmpty { break }
                    sink.lock.lock(); sink.data.append(d); sink.lock.unlock()
                }
            }
        }
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning && Date() < deadline { usleep(20_000) }
        let timedOut = p.isRunning
        if timedOut { p.terminate(); p.waitUntilExit() }
        _ = readers.wait(timeout: .now() + 2)   // the pipes close when the command ends; don't hang if one is held open
        func text(_ s: Sink) -> String { s.lock.lock(); defer { s.lock.unlock() }; return String(data: s.data, encoding: .utf8) ?? "" }
        let out = text(outSink), err = text(errSink)
        // A first-time `serve` waits for Serve to be enabled on the tailnet and prints the link: keep it.
        if timedOut { return (-1, out, err.isEmpty && out.isEmpty ? "timed out" : err) }
        return (p.terminationStatus, out, err)
    }

    /// Re-reads `tailscale status --json`. Calls back on the main thread.
    func refresh(_ done: (() -> Void)? = nil) {
        q.async {
            var st: State = .notInstalled, dns = "", who = "", serving = false
            if self.cli != nil {
                st = .stopped
                if let r = self.run(["status", "--json"]), let d = r.out.data(using: .utf8),
                   let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] {
                    let backend = j["BackendState"] as? String ?? ""
                    switch backend {
                    case "Running": st = .connected
                    case "NeedsLogin", "NeedsMachineAuth": st = .loggedOut
                    default: st = .stopped
                    }
                    if let me = j["Self"] as? [String: Any] {
                        dns = (me["DNSName"] as? String ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "."))
                        if let uid = me["UserID"] as? NSNumber, let users = j["User"] as? [String: Any],
                           let u = users[uid.stringValue] as? [String: Any] {
                            who = u["LoginName"] as? String ?? ""
                        }
                    }
                }
                if st == .connected, let r = self.run(["serve", "status", "--json"]) {
                    serving = r.out.contains("127.0.0.1:\(RemoteServer.port)")
                }
            }
            DispatchQueue.main.async {
                self.state = st; self.dnsName = dns; self.login = who; self.serving = serving
                done?()
            }
        }
    }

    /// The tailnet's "enable Serve" page, when tailscale asked for it (first use only).
    var serveEnableLink: URL? {
        guard let e = serveError, let r = e.range(of: #"https://login\.tailscale\.com/\S+"#, options: .regularExpression) else { return nil }
        return URL(string: String(e[r]))
    }

    /// Points https://<this-mac>.<tailnet>.ts.net at Glide's localhost server (tailnet only).
    func startServe() {
        q.async {
            guard self.cli != nil else { return }
            let r = self.run(["serve", "--bg", "--https=443", "http://127.0.0.1:\(RemoteServer.port)"], timeout: 15)
            let ok = r?.code == 0
            let msg = ok ? nil : ((r?.err.isEmpty == false ? r?.err : r?.out) ?? "couldn't run tailscale")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            Log.write("remote: tailscale serve \(ok ? "on" : "failed: \(msg ?? "")")")
            DispatchQueue.main.async { self.serveError = msg; self.refresh() }
        }
    }

    /// Removes our serve rule (only if it is ours).
    func stopServe() {
        q.async {
            guard self.cli != nil, let s = self.run(["serve", "status", "--json"]),
                  s.out.contains("127.0.0.1:\(RemoteServer.port)") else { return }
            self.run(["serve", "--https=443", "off"])
            Log.write("remote: tailscale serve off")
            DispatchQueue.main.async { self.refresh() }
        }
    }
}
