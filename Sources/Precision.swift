import Foundation

/// How the user answered a "Go ahead?" question, from their words (live or finished).
enum ConfirmWords {
    enum Answer: Equatable { case approve, decline, unclear }

    // "not" and any "…n't" count as a no: "I'm not sure", "absolutely not", "that isn't right" and "I can't confirm that"
    // each contain a yes word ("sure", "absolutely", "that's right", "confirm") and used to approve.
    private static let no = #"\b(no|not|nope|nah|\w+n't|don'?t|do not|cancel|stop|wait|hold on|hang on|not yet|never ?mind|negative)\b"#
    private static let yes = #"\b(yes|yeah|yep|yup|ya|sure|ok|okay|o\.k\.|alright|all right|go ahead|go for it|do it|send it|send|save it|save|submit( it)?|post it|confirm(ed)?|approved?|please do|proceed|correct|that'?s right|sounds good|absolutely|definitely|perfect|yes please)\b"#

    /// "Alright, go ahead", "um yes", "Yeah send it" approve; "no", "wait", "don't send it" decline (a no always wins).
    /// Anything else is unclear: short filler keeps waiting, a real sentence is a new instruction.
    static func classify(_ text: String) -> Answer {
        let low = text.lowercased().replacingOccurrences(of: "’", with: "'")
        // Only the start counts: "yes" buried in a long sentence about something else isn't an answer.
        let head = low.split(whereSeparator: { $0.isWhitespace }).prefix(8).joined(separator: " ")
        if head.range(of: no, options: .regularExpression) != nil { return .decline }
        // "Alright, ready?" is a question back, not a yes.
        if low.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?") { return .unclear }
        if head.range(of: yes, options: .regularExpression) != nil { return .approve }
        return .unclear
    }

    /// Words that are only an answer to the question (so the finished transcript of an answer already
    /// taken from live words isn't treated as a brand-new request).
    static func isBareAnswer(_ text: String) -> Bool {
        let words = text.split(whereSeparator: { $0.isWhitespace })
        return words.count <= 6 && classify(text) != .unclear
    }

    /// Filler that is neither yes nor no ("um", "uh", "hmm"): keep waiting instead of declining.
    static func isFiller(_ text: String) -> Bool {
        let words = text.lowercased().split(whereSeparator: { !$0.isLetter && $0 != "'" }).map(String.init)
        let filler: Set<String> = ["um", "uh", "uhh", "umm", "hmm", "hm", "er", "erm", "ah", "oh", "so", "like", "glide", "hey", "well"]
        return words.isEmpty || (words.count <= 2 && words.allSatisfy { filler.contains($0) })
    }
}

/// Does what the model said it is clicking match what is actually under the pointer?
enum TargetMatch {
    static func words(_ s: String) -> [String] {
        let stop: Set<String> = ["the", "a", "an", "on", "in", "of", "to", "for", "and", "button", "link", "icon", "tab", "menu", "item", "field", "box", "this", "that", "small", "little", "blue", "top", "bottom", "left", "right", "first", "row", "checkbox", "option"]
        return s.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init).filter { $0.count >= 2 && !stop.contains($0) }
    }

    /// How telling a word is when hunting for it on screen: numbers and long words beat short common ones.
    static func weight(_ w: String) -> Int { (w.contains(where: \.isNumber) ? 100 : 0) + w.count }

    /// Share of the target's words (by weight) that the label contains, 0...1. "$150 a Month prompt" vs
    /// "$150 a Month" is high; vs "+ Save current prompt" is low.
    static func coverage(target: String, label: String) -> Double {
        let t = words(target), l = words(label)
        guard !t.isEmpty, !l.isEmpty else { return 0 }
        let lj = l.joined(separator: " ")
        var got = 0, all = 0
        for w in t {
            let wt = weight(w); all += wt
            if l.contains(w) || (w.count >= 4 && lj.contains(String(w.prefix(4)))) { got += wt }
        }
        return all == 0 ? 0 : Double(got) / Double(all)
    }

    /// True when the target describes text that the label clearly contains (fuzzy: shared word or 4-letter stem).
    /// Returns nil when there's nothing to compare (icon descriptions, empty label).
    static func matches(target: String, label: String?) -> Bool? {
        // An icon has no words to compare: trust the position (the readable text nearby is something else).
        if target.lowercased().range(of: #"\b(icon|logo|symbol|arrow|chevron|avatar|image|picture|checkbox|toggle|switch|x button|close button)\b"#, options: .regularExpression) != nil { return nil }
        let t = words(target)
        guard !t.isEmpty, let label, !label.isEmpty else { return nil }
        let l = words(label)
        guard !l.isEmpty else { return nil }
        let lj = l.joined(separator: " ")
        for w in t {
            if l.contains(w) { return true }
            if w.count >= 4, lj.contains(String(w.prefix(4))) { return true }
        }
        return false
    }
}

/// What counts as a request at all, and whether text Glide is about to type was asked for.
enum RequestWords {
    private static let ackWords: Set<String> = ["mm", "mmm", "mhm", "hmm", "hm", "um", "uh", "ah", "oh", "wow", "good", "ok", "okay",
        "cool", "nice", "great", "thanks", "thank", "you", "alright", "right", "yeah", "yep", "yes", "sure", "awesome", "perfect",
        "got", "it", "i", "see", "all", "very", "so", "well", "fine", "neat", "sweet", "huh", "interesting"]

    /// "Mmm. Good", "okay thanks", "cool": talk, not a task. Nothing to do.
    static func isAcknowledgment(_ s: String) -> Bool {
        let w = s.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
        return !w.isEmpty && w.count <= 5 && w.allSatisfy { ackWords.contains($0) }
    }

    private static let writeVerbs = try! NSRegularExpression(pattern:
        #"\b(type|write|enter|fill|put|reply|respond|answer|draft|compose|message|text|email|e-mail|tell|say|ask|search|look up|google|find|send|note|add|rename|name|title|caption|post|comment|dm|paste|log ?in|sign ?in|address|url|go to|change|edit|fix|correct|update|set|make it|rewrite|reword|shorter|longer|spell|dictate|list|subject)\b"#,
        options: [.caseInsensitive])

    /// Typing is fine when the user asked for writing of some kind, or when most of the typed words are theirs.
    /// Text lifted off the screen ("Wait, why does it say…") with neither is refused.
    static func typingAsked(request: String, typed: String) -> Bool {
        if writeVerbs.firstMatch(in: request, range: NSRange(request.startIndex..., in: request)) != nil { return true }
        let words = typed.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init).filter { $0.count >= 3 }
        guard !words.isEmpty else { return true }   // a number or a letter or two: harmless
        let req = request.lowercased()
        let squashed = req.filter { $0.isLetter || $0.isNumber }   // "santan brewing dot com" holds "santanbrewing"
        let reqWords = req.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        // A word counts when the user said it, even misspelled ("unasigned" → "unassigned").
        func said(_ w: String) -> Bool {
            if req.contains(w) || squashed.contains(w) { return true }
            guard w.count >= 5 else { return false }
            return reqWords.contains { abs($0.count - w.count) <= 2 && editDistance($0, w) <= (w.count >= 8 ? 2 : 1) }
        }
        let hits = words.filter(said).count
        return Double(hits) / Double(words.count) >= 0.5
    }

    static func editDistance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty || b.isEmpty { return max(a.count, b.count) }
        var prev = Array(0...b.count)
        for i in 1...a.count {
            var cur = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count { cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1)) }
            prev = cur
        }
        return prev[b.count]
    }
}

/// Whisper sometimes invents words in another language from noisy phone audio ("Amaskinjö, hvað sýn?").
/// When that happens and the phone's own recognizer heard English, trust the phone.
enum SpeechPick {
    static func looksForeign(_ s: String) -> Bool {
        let odd = s.unicodeScalars.filter { $0.properties.isAlphabetic && ($0.value > 0x24F || "ðþæøåöäüßñ".unicodeScalars.contains($0)) }.count
        return odd >= 2
    }
    static func choose(whisper: String, phone: String) -> String {
        let p = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        if !p.isEmpty, looksForeign(whisper), !looksForeign(p) { return p }
        return whisper
    }
}
