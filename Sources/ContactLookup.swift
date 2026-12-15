import Contacts

/// Fuzzy address-book search, so a misheard name ("Hirum Hurts") still finds the person ("Hyrum Hurst").
/// Runs on this Mac only; nothing leaves it except the few matches shown to the model.
enum ContactLookup {
    static func find(_ query: String, limit: Int = 5) -> String {
        let store = CNContactStore()
        if CNContactStore.authorizationStatus(for: .contacts) == .notDetermined {
            let sem = DispatchSemaphore(value: 0)
            store.requestAccess(for: .contacts) { _, _ in sem.signal() }
            _ = sem.wait(timeout: .now() + 60)
        }
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else {
            return "No access to Contacts (the user can allow it in System Settings ▸ Privacy ▸ Contacts). Search in the app instead."
        }
        let keys: [CNKeyDescriptor] = [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactNicknameKey,
                                       CNContactOrganizationNameKey, CNContactPhoneNumbersKey, CNContactEmailAddressesKey]
            .map { $0 as CNKeyDescriptor }
        let q = norm(query)
        guard !q.isEmpty else { return "error: empty name" }
        let qParts = q.split(separator: " ").map(String.init)
        var scored: [(Double, CNContact)] = []
        do {
            try store.enumerateContacts(with: CNContactFetchRequest(keysToFetch: keys)) { c, _ in
                let full = norm("\(c.givenName) \(c.familyName)")
                let names = [full, norm(c.nickname), norm(c.organizationName)].filter { !$0.isEmpty }
                guard !names.isEmpty else { return }
                var best = 1.0
                for n in names {
                    best = min(best, dist(q, n))
                    let nParts = n.split(separator: " ").map(String.init)
                    // Each word said matched against its closest word in the name (handles first-name-only).
                    if !qParts.isEmpty && !nParts.isEmpty {
                        let per = qParts.map { qp in nParts.map { dist(qp, $0) }.min() ?? 1 }
                        best = min(best, per.reduce(0, +) / Double(per.count) + 0.05)
                    }
                }
                if best < 0.45 { scored.append((best, c)) }
            }
        } catch { return "error reading Contacts: \(error.localizedDescription)" }
        let top = scored.sorted { $0.0 < $1.0 }.prefix(limit)
        if top.isEmpty { return "No contact sounds like \"\(query)\"." }
        return "Closest contacts to \"\(query)\" (best first):\n" + top.map { s, c in
            var line = "- \(c.givenName) \(c.familyName)".trimmingCharacters(in: .whitespaces)
            if line == "-" { line = "- \(c.organizationName)" }
            if !c.organizationName.isEmpty && !line.contains(c.organizationName) { line += " (\(c.organizationName))" }
            if let p = c.phoneNumbers.first?.value.stringValue { line += ", phone \(p)" }
            if let e = c.emailAddresses.first?.value { line += ", email \(e)" }
            return line + String(format: "  [match %.0f%%]", (1 - s) * 100)
        }.joined(separator: "\n")
    }

    /// Lowercased letters/digits/spaces with sound-alike spellings folded together.
    static func norm(_ s: String) -> String {
        var t = s.lowercased().folding(options: .diacriticInsensitive, locale: nil)
        t = String(t.map { $0.isLetter || $0.isNumber ? $0 : " " })
        for (a, b) in [("ph", "f"), ("ck", "k"), ("y", "i"), ("ee", "i"), ("c", "k"), ("z", "s")] {
            t = t.replacingOccurrences(of: a, with: b)
        }
        return t.split(separator: " ").joined(separator: " ")
    }

    /// Edit distance (with swapped neighbours costing 1) divided by length: 0 = same, 1 = nothing alike.
    static func dist(_ a: String, _ b: String) -> Double {
        let x = Array(a), y = Array(b)
        if x.isEmpty || y.isEmpty { return 1 }
        var d = Array(repeating: Array(repeating: 0, count: y.count + 1), count: x.count + 1)
        for i in 0...x.count { d[i][0] = i }
        for j in 0...y.count { d[0][j] = j }
        for i in 1...x.count {
            for j in 1...y.count {
                let cost = x[i-1] == y[j-1] ? 0 : 1
                d[i][j] = min(d[i-1][j] + 1, d[i][j-1] + 1, d[i-1][j-1] + cost)
                if i > 1, j > 1, x[i-1] == y[j-2], x[i-2] == y[j-1] { d[i][j] = min(d[i][j], d[i-2][j-2] + 1) }
            }
        }
        return Double(d[x.count][y.count]) / Double(max(x.count, y.count))
    }
}
