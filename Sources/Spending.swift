import Foundation

/// What Glide has spent, by day and by model, kept on this Mac (spending.json), plus the
/// OpenRouter key's own totals (which also include anything else that uses the same key).
final class Spending: ObservableObject {
    static let shared = Spending()

    struct Day: Codable {
        var ai = 0.0            // the model that looks at the screen and acts
        var voice = 0.0         // Whisper speech-to-text
        var requests = 0        // things you asked Glide to do
        var steps = 0           // model calls
        var byModel: [String: Double] = [:]
        var total: Double { ai + voice }
    }
    struct Account { var total, daily, weekly, monthly: Double; var limit, remaining: Double?; var fetched: Date }

    @Published private(set) var days: [String: Day] = [:]
    @Published private(set) var since: Date = Date()
    @Published private(set) var account: Account?
    @Published private(set) var accountError: String?

    private struct File: Codable { var since: Date; var days: [String: Day] }
    private let url = Settings.supportDir.appendingPathComponent("spending.json")
    private let q = DispatchQueue(label: "glide.spending")
    private var saveScheduled = false

    private init() {
        if let d = try? Data(contentsOf: url), let f = try? JSONDecoder().decode(File.self, from: d) {
            days = f.days; since = f.since
        }
    }

    static func key(_ date: Date = Date()) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
    }

    enum Kind { case ai, voice }

    func add(_ cost: Double, model: String, kind: Kind) {
        guard cost > 0, cost.isFinite else { return }
        update { d in
            if kind == .ai { d.ai += cost; d.steps += 1 } else { d.voice += cost }
            d.byModel[model, default: 0] += cost
        }
    }

    func countRequest() { update { $0.requests += 1 } }

    private func update(_ f: @escaping (inout Day) -> Void) {
        let apply = {
            let k = Self.key()
            var d = self.days[k] ?? Day()
            f(&d)
            self.days[k] = d
            self.scheduleSave()
        }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    private func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            self.saveScheduled = false
            // Keep about 13 months.
            let cutoff = Self.key(Date().addingTimeInterval(-400 * 86400))
            let f = File(since: self.since, days: self.days.filter { $0.key >= cutoff })
            self.q.async {
                if let d = try? JSONEncoder().encode(f) {
                    try? d.write(to: self.url, options: .atomic)
                    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: self.url.path)
                }
            }
        }
    }

    /// Sum over the last `n` days including today.
    func last(_ n: Int) -> Day {
        var out = Day()
        for i in 0..<n {
            guard let d = days[Self.key(Date().addingTimeInterval(-Double(i) * 86400))] else { continue }
            out.ai += d.ai; out.voice += d.voice; out.requests += d.requests; out.steps += d.steps
            for (m, c) in d.byModel { out.byModel[m, default: 0] += c }
        }
        return out
    }

    var thisMonth: Day {
        let prefix = String(Self.key().prefix(7))
        var out = Day()
        for (k, d) in days where k.hasPrefix(prefix) {
            out.ai += d.ai; out.voice += d.voice; out.requests += d.requests; out.steps += d.steps
            for (m, c) in d.byModel { out.byModel[m, default: 0] += c }
        }
        return out
    }

    var allTime: Day {
        var out = Day()
        for d in days.values {
            out.ai += d.ai; out.voice += d.voice; out.requests += d.requests; out.steps += d.steps
            for (m, c) in d.byModel { out.byModel[m, default: 0] += c }
        }
        return out
    }

    /// OpenRouter's own numbers for this API key.
    func refreshAccount() {
        let key = Settings.shared.apiKey
        guard !key.isEmpty else { accountError = "No API key"; return }
        var req = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/key")!)
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 15
        URLSession.shared.dataTask(with: req) { data, _, err in
            let d = (data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])?["data"] as? [String: Any]
            DispatchQueue.main.async {
                guard let d else { self.accountError = err?.localizedDescription ?? "Couldn't reach OpenRouter"; return }
                func n(_ k: String) -> Double? { (d[k] as? NSNumber)?.doubleValue }
                self.account = Account(total: n("usage") ?? 0, daily: n("usage_daily") ?? 0, weekly: n("usage_weekly") ?? 0,
                                       monthly: n("usage_monthly") ?? 0, limit: n("limit"), remaining: n("limit_remaining"), fetched: Date())
                self.accountError = nil
            }
        }.resume()
    }

    static func money(_ v: Double) -> String {
        if v == 0 { return "$0.00" }
        if v < 0.01 { return String(format: "$%.4f", v) }
        if v < 1 { return String(format: "$%.3f", v) }
        return String(format: "$%.2f", v)
    }
}
