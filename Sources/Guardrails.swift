import AppKit
import ApplicationServices

/// Hard limits Glide enforces itself, whatever the model asks for. Nothing here can be approved by the model;
/// the person at the Mac does these things.
enum Guardrails {
    /// System Settings panes that grant permissions or change security. Glide may open them to show you,
    /// but never clicks or types inside them.
    static let protectedPanes = ["privacy", "security", "accessibility", "full disk access", "screen & system audio recording",
        "screen recording", "input monitoring", "automation", "developer tools", "app management", "files and folders",
        "files & folders", "camera", "microphone", "contacts", "calendars", "photos", "reminders", "location services",
        "login items", "extensions", "passwords", "users & groups", "users and groups", "touch id", "lock screen",
        "filevault", "firewall", "sharing", "profiles", "device management", "bluetooth sharing", "remote", "screen time"]

    /// Buttons only a person should press: permission grants and trust decisions.
    static let grantLabels = try! NSRegularExpression(pattern:
        #"^\s*(allow|always allow|allow once|allow while using( the)? app|allow access|grant( access)?|trust|authorize|approve|unlock|install helper|enter password|use password|open system settings|turn on|enable access)\s*$"#,
        options: [.caseInsensitive])

    /// Permanent loss: Glide never does these, even if asked.
    static let permanentLabels = try! NSRegularExpression(pattern:
        #"\b(empty trash|empty bin|delete immediately|erase|format|delete all|delete permanently|permanently delete|reset all|factory reset|wipe|remove all data)\b"#,
        options: [.caseInsensitive])

    static let terminals: Set<String> = ["com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "net.kovidgoyal.kitty",
        "io.alacritty", "com.github.wez.wezterm", "co.zeit.hyper", "com.mitchellh.ghostty"]

    /// Shell commands that delete, change permissions or system settings.
    static let dangerousShell = try! NSRegularExpression(pattern:
        #"(^|[\s;&|`(])(rm|rmdir|srm|sudo|su|dd|mkfs|diskutil|shred|chmod|chown|chflags|tccutil|csrutil|spctl|launchctl|killall|pkill|kill|defaults\s+(write|delete)|osascript|security|mv|truncate|find\s.*-delete|xattr|crontab|curl\s.*\|\s*(sh|bash|zsh)|>\s*/)\b"#,
        options: [.caseInsensitive])

    /// Buttons that commit a form: save, submit, create, add… Filling a form is fine; committing it needs the user to say so.
    static let commitLabels = try! NSRegularExpression(pattern:
        #"^[\s+✓✔]*(save|submit|create|add|update|apply|done|finish|book|schedule|register|sign up|place|confirm|generate|run|process|launch|start campaign)\b"#,
        options: [.caseInsensitive])

    /// Words in what the user said that ask for a commit ("save it", "create the lead", "add a contact", "I'm done").
    static let commitVerbs = try! NSRegularExpression(pattern:
        #"\b(save|saving|submit|create|done|finish|finished|that's it|that's all|go ahead|update it|apply|book|schedule|register|publish|post it|confirm|generate|run (it|the|a)|add (a |an |new |another |the new )?(lead|contact|customer|task|event|item|row|record|entry|appointment|deal|job|account|it|him|her|them|this|that)|add lead|add to (my |the )?(cart|basket|bag|order)|(add|put|throw|drop)\b[^.!?]{0,60}?\b(to|in|into) (my |the |your )?(cart|basket|bag|list|order|playlist|calendar))\b"#,
        options: [.caseInsensitive])

    private static let sendVerbs = try! NSRegularExpression(pattern: #"\b(send|submit|post|hit enter|press enter|press return|hit return)\b"#, options: [.caseInsensitive])
    /// How many times the user asked to send (so Return in a chat box may send once per ask).
    static func sendRequests(in s: String) -> Int {
        let n = sendVerbs.numberOfMatches(in: s, range: NSRange(s.startIndex..., in: s))
        // "don't send", "not send yet", "without sending" each cancel one.
        let neg = try! NSRegularExpression(pattern: #"\b(don'?t|do not|not|never|without)\s+(\w+\s+)?(send|submit|post)"#, options: [.caseInsensitive])
        let m = neg.numberOfMatches(in: s, range: NSRange(s.startIndex..., in: s))
        return max(0, n - m)
    }

    /// Apps where Return in a big text area is a new line (documents, notes, code), not "send".
    static let documentApps: Set<String> = ["com.apple.TextEdit", "com.apple.Notes", "com.apple.iWork.Pages", "com.microsoft.Word",
        "com.apple.dt.Xcode", "com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "com.sublimetext.4", "md.obsidian",
        "com.apple.mail", "com.apple.iWork.Keynote", "com.apple.reminders", "com.apple.Stickies", "notion.id", "com.apple.iCal"]

    /// A complete order to change a record ("assign 1042 to Maria", "add 2 bags of salt to work order 1049",
    /// "put a note on 1035…", "update the inventory", "move 1057 to Jordan"): finishing it means pressing the app's
    /// Save/Add/Assign button, even though the user never says "save". Not field edits ("change the phone to…",
    /// "his email is…", "type … into …"): those still wait for "save". Common typos count ("asign", "schedul").
    static let actionVerbs = try! NSRegularExpression(pattern:
        #"\b((re)?as+i(g)?n|as+ing|sch?edu?le?|book|move|give|hand)\b[^.!?]{0,60}?\b(to|for|over|on)\b|\b(add|put|attach|log)\b[^.!?]{0,70}?\b(to|on|onto|in|into|under)\s+(?!(the |that |this )?(field|box|input|form|search)\b)\S|\b(add|put|leave|write|make)\s+(a\s+|another\s+)?note\b|\bnote\s+(that|down)\b|\bupdate\s+(the\s+)?(inventory|stock|status|count)\b|\b(take|remove)\b[^.!?]{0,50}?\b(out of|from)\s+(the\s+)?(stock|inventory)\b|\badjust\b[^.!?]{0,30}?\b(stock|inventory|count)\b|\bmark\b[^.!?]{0,40}?\bas\b"#,
        options: [.caseInsensitive])

    static func commitRequests(in s: String) -> Int {
        let r = NSRange(s.startIndex..., in: s)
        let actions = actionVerbs.numberOfMatches(in: s, range: r)
        // One spare: an action often goes through a button that only opens its form ("Schedule service", then
        // "Create work order"). Still per request, still never while the user is talking.
        return max(commitVerbs.numberOfMatches(in: s, range: r), actions > 0 ? actions + 1 : 0)
    }

    static let messengers: Set<String> = ["com.apple.MobileSMS", "com.tinyspeck.slackmacgap", "com.hnc.Discord", "net.whatsapp.WhatsApp",
        "desktop.WhatsApp", "ru.keepcoder.Telegram", "org.whispersystems.signal-desktop", "com.microsoft.teams2", "com.microsoft.teams",
        "com.facebook.archon", "com.apple.mail"]
    static let browsers: Set<String> = ["com.google.Chrome", "com.apple.Safari", "company.thebrowser.Browser", "com.microsoft.edgemac",
        "org.mozilla.firefox", "com.brave.Browser", "com.operasoftware.Opera", "com.vivaldi.Vivaldi", "com.openai.atlas"]

    enum ReturnRisk { case none, send, commit }
    /// What pressing Return in the focused field would do: send a message, submit a web form, or nothing much.
    static func returnRisk() -> ReturnRisk {
        let sys = AXUIElementCreateSystemWide()
        var f: CFTypeRef?
        guard AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &f) == .success, let f else { return .none }
        let el = f as! AXUIElement
        func str(_ a: String) -> String { var v: CFTypeRef?; AXUIElementCopyAttributeValue(el, a as CFString, &v); return (v as? String) ?? "" }
        let role = str("AXRole"), sub = str("AXSubrole")
        let words = [str("AXDescription"), str("AXTitle"), str("AXPlaceholderValue"), str("AXHelp")].joined(separator: " ").lowercased()
        let bundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        if sub == "AXSearchField" || role == "AXComboBox" || words.range(of: #"search|address|url|find|filter|go to|jump|query"#, options: .regularExpression) != nil { return .none }
        if messengers.contains(bundle) && bundle != "com.apple.mail" { return .send }
        if words.range(of: #"message|reply|comment|chat|write a|tweet|post"#, options: .regularExpression) != nil { return .send }
        // A text area outside a document app (Claude, ChatGPT, web chats, Electron apps) is a chat box: Return sends.
        if role == "AXTextArea" { return documentApps.contains(bundle) ? .none : .send }
        if role == "AXTextField" && browsers.contains(bundle) { return .commit } // Return submits the web form
        return .none
    }

    static func matches(_ re: NSRegularExpression, _ s: String?) -> Bool {
        guard let s, !s.isEmpty else { return false }
        return re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// Title of the front window of an app (Accessibility).
    static func frontWindowTitle(_ app: NSRunningApplication?) -> String {
        let t = axWindowTitle(app)
        if !t.isEmpty { return t }
        // Fallback: the window server's name for the app's frontmost window.
        guard let app, let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return "" }
        return list.first { ($0[kCGWindowOwnerPID as String] as? pid_t) == app.processIdentifier && ($0[kCGWindowLayer as String] as? Int ?? 1) == 0 }?[kCGWindowName as String] as? String ?? ""
    }

    private static func axWindowTitle(_ app: NSRunningApplication?) -> String {
        guard let app else { return "" }
        let el = AXUIElementCreateApplication(app.processIdentifier)
        var w: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXFocusedWindowAttribute as CFString, &w) == .success, let w else { return "" }
        var t: CFTypeRef?
        AXUIElementCopyAttributeValue(w as! AXUIElement, kAXTitleAttribute as CFString, &t)
        return (t as? String) ?? ""
    }

    static func frontWindowFrame(_ app: NSRunningApplication?) -> CGRect? {
        guard let app else { return nil }
        let el = AXUIElementCreateApplication(app.processIdentifier)
        var w: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXFocusedWindowAttribute as CFString, &w) == .success, let w else { return nil }
        var pv: CFTypeRef?, sv: CFTypeRef?
        AXUIElementCopyAttributeValue(w as! AXUIElement, kAXPositionAttribute as CFString, &pv)
        AXUIElementCopyAttributeValue(w as! AXUIElement, kAXSizeAttribute as CFString, &sv)
        var p = CGPoint.zero, s = CGSize.zero
        if let pv { AXValueGetValue(pv as! AXValue, .cgPoint, &p) }
        if let sv { AXValueGetValue(sv as! AXValue, .cgSize, &s) }
        return CGRect(origin: p, size: s)
    }

    /// Is the front app showing a permission/security pane of System Settings?
    static func protectedPane(_ app: NSRunningApplication?) -> String? {
        guard app?.bundleIdentifier == "com.apple.systempreferences" else { return nil }
        let t = frontWindowTitle(app).lowercased()
        return protectedPanes.first { t.contains($0) }.map { _ in frontWindowTitle(app) }
    }

    /// Role of the element with keyboard focus in the front app (to spot password fields).
    static func focusedRole() -> (role: String, subrole: String) {
        let sys = AXUIElementCreateSystemWide()
        var f: CFTypeRef?
        guard AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &f) == .success, let f else { return ("", "") }
        var r: CFTypeRef?, sr: CFTypeRef?
        AXUIElementCopyAttributeValue(f as! AXUIElement, kAXRoleAttribute as CFString, &r)
        AXUIElementCopyAttributeValue(f as! AXUIElement, kAXSubroleAttribute as CFString, &sr)
        return ((r as? String) ?? "", (sr as? String) ?? "")
    }

    /// Which process owns the topmost window under a point.
    static func windowOwnerPID(at p: CGPoint) -> pid_t? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        for w in list {
            guard (w[kCGWindowLayer as String] as? Int ?? 0) == 0, (w[kCGWindowAlpha as String] as? CGFloat ?? 1) > 0.05,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
            let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            if r.contains(p) { return w[kCGWindowOwnerPID as String] as? pid_t }
        }
        return nil
    }

    /// One spelling for a shortcut, used before any of the checks below: no spaces or underscores, and every
    /// name Input.key accepts for a modifier folded to cmd / alt / ctrl ("Meta + Shift + Q" -> "cmd+shift+q").
    /// Without this an alias the checks don't know ("meta", "super", "win") still pressed Command.
    static func canonicalKeys(_ keys: String) -> String {
        keys.lowercased().replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "_", with: "")
            .split(separator: "+").map { part -> String in
                switch String(part) {
                case "command", "meta", "super", "win": return "cmd"
                case "option", "opt": return "alt"
                case "control": return "ctrl"
                default: return String(part)
                }
            }.joined(separator: "+")
    }

    /// Links and files that macOS opens by running something in Terminal (a .command script, an ssh: link).
    /// Opening one is running a command, which Glide never does.
    static func opensTerminal(_ url: URL) -> Bool {
        if url.isFileURL { return ["command", "tool", "terminal"].contains(url.pathExtension.lowercased()) }
        return ["ssh", "telnet", "x-man-page"].contains((url.scheme ?? "").lowercased())
    }

    /// System-wide combos Glide never presses: log out, force quit, lock, shut down/restart shortcuts.
    static func neverKeys(_ keys: String) -> Bool {
        let k = Set(keys.lowercased().replacingOccurrences(of: " ", with: "").split(separator: "+").map { $0 == "command" ? "cmd" : $0 == "option" || $0 == "opt" ? "alt" : $0 == "control" ? "ctrl" : String($0) })
        if k.contains("cmd") && k.contains("shift") && k.contains("q") { return true }            // log out
        if k.contains("cmd") && k.contains("alt") && (k.contains("escape") || k.contains("esc")) { return true } // force quit
        if k.contains("ctrl") && k.contains("cmd") && (k.contains("q") || k.contains("power") || k.contains("eject")) { return true }
        if k.contains("power") || k.contains("eject") { return true }
        return false
    }
    /// ⌘Q quits an app (unsaved work may be asked about or lost).
    static func quitsApp(_ keys: String) -> Bool {
        let k = Set(keys.lowercased().replacingOccurrences(of: " ", with: "").split(separator: "+").map(String.init))
        return (k.contains("cmd") || k.contains("command")) && k.contains("q") && k.count == 2
    }

    /// Keys that delete: ⌘⌫ (move to Trash), ⌥⌘⌫ (delete immediately), ⇧⌘⌫ (empty Trash).
    static func keyKind(_ keys: String) -> (deletes: Bool, permanent: Bool) {
        let k = keys.lowercased().replacingOccurrences(of: " ", with: "")
        let del = k.hasSuffix("delete") || k.hasSuffix("backspace") || k.hasSuffix("forward_delete")
        let cmd = k.contains("cmd") || k.contains("command")
        guard del && cmd else { return (false, false) }
        return (true, k.contains("shift") || k.contains("alt") || k.contains("opt"))
    }
}
