import AppKit
import ApplicationServices

/// Live dictation. Once the model has started it (the `dictate` tool), Glide types the user's own words into the field
/// itself as they speak, with no model round trip per chunk, and when the finished transcript arrives it goes back and
/// fixes words and punctuation so the field matches exactly what they said.
final class Dictation {
    let anchor: [String]          // normalized words said right before the text ("say", "that"); empty = from the start
    let pid: pid_t
    let field: AXUIElement?
    var typed: String             // exactly what Glide has typed into the field for this dictation
    var lastAt = CFAbsoluteTimeGetCurrent()

    init(anchor: String, pid: pid_t, field: AXUIElement?, typed: String) {
        self.anchor = Dictation.words(anchor).map(\.norm)
        self.pid = pid; self.field = field; self.typed = typed
    }

    struct Word { let norm: String; let range: Range<String.Index> }

    static func words(_ s: String) -> [Word] {
        var out: [Word] = []
        var i = s.startIndex
        while i < s.endIndex {
            while i < s.endIndex, s[i].isWhitespace { i = s.index(after: i) }
            guard i < s.endIndex else { break }
            var j = i
            while j < s.endIndex, !s[j].isWhitespace { j = s.index(after: j) }
            let n = s[i..<j].lowercased().trimmingCharacters(in: .punctuationCharacters.union(.symbols))
            if !n.isEmpty { out.append(Word(norm: n, range: i..<j)) }
            i = j
        }
        return out
    }

    /// The text after the anchor words in a transcript (nil if the anchor isn't in it).
    func content(of transcript: String) -> String? {
        let w = Self.words(transcript)
        var start = transcript.startIndex
        if !anchor.isEmpty {
            // Accept the full anchor, or (speech recognisers disagree) just its last two words / last word.
            var found: String.Index?
            for tail in [anchor, Array(anchor.suffix(2)), Array(anchor.suffix(1))] where !tail.isEmpty && found == nil {
                guard w.count >= tail.count else { continue }
                for k in 0...(w.count - tail.count) where (0..<tail.count).allSatisfy({ w[k + $0].norm == tail[$0] }) {
                    found = w[k + tail.count - 1].range.upperBound; break
                }
            }
            guard let f = found else { return nil }
            start = f
        }
        var c = String(transcript[start...])
        while let ch = c.first, ch.isWhitespace || ",;:-–—".contains(ch) { c.removeFirst() }
        return c
    }

    /// Words at the very end that are a command for Glide, not text to type ("…right now. Save lead.").
    static let commandStart = try! NSRegularExpression(pattern:
        #"^\s*(and\s+)?(then\s+)?(save|send|submit|click|press|hit|open|go|next field|tab|create|add (it|the lead|lead)|cancel|stop|close|scroll|that's it|that's all|done|okay glide|glide)\b"#,
        options: [.caseInsensitive])

    /// Splits the finished words into the text to type and any trailing command sentences.
    static func splitCommands(_ s: String) -> (text: String, command: String) {
        var sentences: [String] = []
        var cur = ""
        for ch in s {
            cur.append(ch)
            if ".!?".contains(ch) { sentences.append(cur); cur = "" }
        }
        if !cur.trimmingCharacters(in: .whitespaces).isEmpty { sentences.append(cur) }
        var cmd: [String] = []
        while sentences.count > 0, let last = sentences.last,
              commandStart.firstMatch(in: last, range: NSRange(last.startIndex..., in: last)) != nil {
            cmd.insert(last.trimmingCharacters(in: .whitespaces), at: 0); sentences.removeLast()
        }
        return (sentences.joined().trimmingCharacters(in: .whitespaces), cmd.joined(separator: " "))
    }

    /// While they are still talking: everything but the last word (it may still change), without the
    /// recogniser's guessed punctuation at the end.
    static func settledPart(_ s: String) -> String {
        var w = s.split(separator: " ", omittingEmptySubsequences: true)
        guard w.count > 1 else { return "" }
        w.removeLast()
        var t = w.joined(separator: " ")
        while let ch = t.last, ".,!?;:".contains(ch) { t.removeLast() }
        return t
    }

    /// Is the field the user was dictating into still the focused one in the same app?
    func stillFocused() -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
        guard let field else { return true }
        let sys = AXUIElementCreateSystemWide()
        var f: CFTypeRef?
        guard AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &f) == .success, let f else { return true }
        return CFEqual(f, field)
    }

    /// Edits the field from what Glide typed to `target`: backspaces to where they differ, then types the rest.
    func reconcile(to target: String, fast: Bool) {
        let a = Array(typed), b = Array(target)
        var i = 0
        while i < a.count, i < b.count, a[i] == b[i] { i += 1 }
        let back = a.count - i
        // Input.key presses at most 200 times a call: a long correction needs several, or old text is left behind.
        var left = back
        while left > 0 { Input.key("backspace", repeatCount: min(200, left)); left -= 200 }
        if back > 0 { usleep(15_000) }
        if i < b.count { Input.type(String(b[i...]), fast: fast) }
        typed = target
        lastAt = CFAbsoluteTimeGetCurrent()
    }

    static func focusedElement() -> AXUIElement? {
        let sys = AXUIElementCreateSystemWide()
        var f: CFTypeRef?
        guard AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &f) == .success, let f else { return nil }
        return (f as! AXUIElement)
    }
}

/// The last text Glide typed, so a continuation can remove a sentence end the recogniser guessed at a pause.
struct LastTyped {
    var text = ""
    var pid: pid_t = 0
    var field: AXUIElement?
    var at: CFAbsoluteTime = 0

    /// True if `text` was typed into the field that still has focus within the last 90 s.
    func continuable() -> Bool {
        guard !text.isEmpty, CFAbsoluteTimeGetCurrent() - at < 90,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
        guard let field, let now = Dictation.focusedElement() else { return true }
        return CFEqual(now, field)
    }
}

/// Is the user just talking to Glide, or asking a plain question, rather than asking it to do something on the Mac?
/// For these Glide answers in its bubble and doesn't touch the screen.
enum Intent {
    case chat, question, screenQuestion, task

    static func of(_ raw: String) -> Intent {
        var s = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        // "Hmm, what about…", "So is this…": the question starts after the filler.
        if let r = s.range(of: #"^((hmm+|mm+|um+|uh+|so|and|okay|ok|well|oh|alright|no|nope|i said|i'm asking|i am asking|i mean)[ ,.]+)+"#, options: .regularExpression) { s.removeSubrange(r) }
        guard !s.isEmpty else { return .chat }
        func has(_ p: String) -> Bool { s.range(of: p, options: .regularExpression) != nil }
        // Talking to Glide itself.
        if has(#"^(hey |hi |hello |okay |ok |so )?(glide[, ]*)?(can|do) you (hear|understand|see) me\b"#)
            || has(#"^(hey|hi|hello|yo|hey glide|hi glide|hello glide|testing|test|testing testing|are you there|you there|glide|are you listening|are you working|how are you|how's it going|what's up|good morning|good afternoon|good evening|thanks|thank you|thank you glide|thanks glide|cool|nice|awesome|great|perfect|okay|ok|got it|never mind|nevermind)( glide)?$"#)
            || has(#"^(what can you do|who are you|what are you|what's your name|are you (an? )?ai|how do you work)\b"#) { return .chat }
        // Anything that points at the screen, the user's own stuff, or asks for an action is a task.
        let action = #"\b(open|go to|goto|click|press|type|write|send|email|text|message|call|find|search|look up|google|show|point|draw|circle|highlight|note|jot|play|pause|close|quit|add|create|make|save|delete|remove|move|copy|paste|fill|enter|put|schedule|book|remind|set|turn|change|switch|scroll|select|start|stop|read|explain|teach|help me|walk me|take me|navigate|download|upload|install|calculate|work out|figure out|convert|translate)\b"#
        let screen = #"\b(this|that|these|those|here|there|screen|page|window|tab|app|my|mine|i'm|i am|button|field|email|emailed|texted|messaged|called|sent|inbox|calendar|meeting|file|folder|today|tonight|tomorrow|yesterday|week)\b"#
        let questionStart = #"^(who|what|what's|whats|when|where|why|which|whose|how many|how much|how old|how long|how far|how big|how tall|is|are|was|were|did|does|do|can|could|would|will|should|tell me)\b"#
        if has(questionStart) && !has(action) && !has(screen) { return .question }
        // A question about what's on screen ("what about that one?", "what is this?") with no action asked for:
        // look and answer (pointing is fine), but don't click, type or open anything.
        if has(#"^(what|what's|whats|which|who|whose|is|are|isn't|does|did|has|have|why)\b"#) && !has(action)
            && !has(#"\b(my|me|i|inbox|calendar|email|emailed|texted|messaged|called|sent|meeting|file|folder|today|tonight|tomorrow|yesterday|week)\b"#) { return .screenQuestion }
        return .task
    }
}
