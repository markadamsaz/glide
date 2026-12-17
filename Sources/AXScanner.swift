import AppKit
import ApplicationServices

struct UIElementInfo {
    let id: Int
    let role: String
    let label: String
    let frame: CGRect   // global points
}

/// Reads the frontmost app's clickable controls through the Accessibility API, so the model can
/// click "element 12" precisely instead of guessing pixels.
final class AXScanner {
    private static let interactive: Set<String> = [
        "AXButton", "AXLink", "AXTextField", "AXTextArea", "AXSearchField", "AXCheckBox", "AXRadioButton",
        "AXPopUpButton", "AXMenuButton", "AXComboBox", "AXSlider", "AXTab", "AXMenuItem", "AXDisclosureTriangle",
        "AXIncrementor", "AXColorWell", "AXSegmentedControl", "AXCell", "AXRow", "AXHeading", "AXImage",
    ]
    private static let attrs = ["AXRole", "AXTitle", "AXDescription", "AXValue", "AXPlaceholderValue",
                                "AXPosition", "AXSize", "AXChildren", "AXSubrole", "AXHelp"] as CFArray
    private var enabledWebAX = Set<pid_t>()

    private(set) var lastElements: [Int: UIElementInfo] = [:]

    static var hasPermission: Bool { AXIsProcessTrusted() }
    static func requestPermission() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    struct Scan { let app: String; let window: String; let elements: [UIElementInfo]; let truncated: Bool; var roots = 0; var visited = 0; var url: String? = nil }

    func scan(app target: NSRunningApplication?, budget: Double, maxCount: Int = 180, visible: CGRect) -> Scan {
        guard let front = target ?? NSWorkspace.shared.frontmostApplication else {
            return Scan(app: "?", window: "", elements: [], truncated: false)
        }
        let pid = front.processIdentifier
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.08)
        if !enabledWebAX.contains(pid) {
            // Chrome / Electron only build their web accessibility tree when asked.
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            enabledWebAX.insert(pid)
        }
        var windowTitle = ""
        var roots: [AXUIElement] = []
        if let w: AXUIElement = copy(app, "AXFocusedWindow") {
            roots.append(w)
            windowTitle = (copy(w, "AXTitle") as String?) ?? ""
        } else if let ws: [AXUIElement] = copy(app, "AXWindows") {
            roots.append(contentsOf: ws.prefix(2))
        }
        // Open menus / sheets show up as extra windows; include the menu bar's open menu if any.
        if let ws: [AXUIElement] = copy(app, "AXWindows") {
            for w in ws.prefix(4) where !roots.contains(where: { CFEqual($0, w) }) {
                if let sub: String = copy(w, "AXSubrole"), sub == "AXDialog" || sub == "AXSystemDialog" { roots.append(w) }
            }
        }

        let deadline = CFAbsoluteTimeGetCurrent() + budget
        // The web page first, Chrome's own tabs/toolbar/bookmarks after: on a busy page the time ran out after ~100
        // controls of browser chrome and the page's own icons were never listed (it then guessed pixels and missed).
        var queue = roots[...]
        var webQueue: [AXUIElement] = [], webHead = 0
        var out: [UIElementInfo] = []
        var truncated = false
        var visited = 0
        var pageURL: String?
        var dialogs: [CGRect] = []   // a web page's open dialog (role="dialog"): everything behind it is unreachable
        while true {
            let el: AXUIElement, inWeb: Bool
            if webHead < webQueue.count { el = webQueue[webHead]; webHead += 1; inWeb = true }
            else if let q = queue.popFirst() { el = q; inWeb = false }
            else { break }
            if CFAbsoluteTimeGetCurrent() > deadline || out.count >= maxCount || visited > 4000 { truncated = true; break }
            visited += 1
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(el, Self.attrs, [], &values) == .success,
                  let v = values as? [AnyObject], v.count == 10 else { continue }
            let role = v[0] as? String ?? ""
            if role == "AXWebArea", pageURL == nil {   // the page's address: which website this is (app memory)
                var u: CFTypeRef?
                if AXUIElementCopyAttributeValue(el, "AXURL" as CFString, &u) == .success, let u {
                    if CFGetTypeID(u) == CFURLGetTypeID() { pageURL = (u as! URL).absoluteString } else if let s = u as? String { pageURL = s }
                }
            }
            if let kids = Self.elements(v[7]) {
                if inWeb || role == "AXWebArea" { webQueue.append(contentsOf: kids) } else { queue.append(contentsOf: kids) }
            }
            if let sub = v[8] as? String, sub == "AXApplicationDialog" || sub == "AXApplicationAlertDialog",
               let f = Self.frame(pos: v[5], size: v[6]), f.width >= 120, f.height >= 60,
               f.contains(CGPoint(x: visible.midX, y: visible.midY)) || f.contains(CGPoint(x: visible.midX, y: visible.midY - visible.height * 0.15)) {
                dialogs.append(f)   // only a centered dialog (a modal), not a chat bubble in a corner
            }
            guard Self.interactive.contains(role) else { continue }
            guard let frame = Self.frame(pos: v[5], size: v[6]), frame.width >= 3, frame.height >= 3,
                  frame.intersects(visible) else { continue }
            var label = [v[1], v[2], v[3], v[4], v[9]].compactMap { Self.text($0) }.first(where: { !$0.isEmpty }) ?? ""
            if role == "AXImage" && label.isEmpty { continue }
            if role == "AXRow" || role == "AXCell" { if label.isEmpty { continue } }
            label = String(label.replacingOccurrences(of: "\n", with: " ").prefix(60))
            out.append(UIElementInfo(id: out.count + 1, role: String(role.dropFirst(2)), label: label, frame: frame))
        }
        if let d = dialogs.last, !truncated {
            // Only the dialog's own controls: the page behind it can't be clicked anyway, and listing it cost
            // ~60–100 controls (and tokens, and wrong clicks) per step on the test course.
            let inside = out.filter { d.insetBy(dx: -4, dy: -4).contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
            if !inside.isEmpty {
                out = inside.enumerated().map { UIElementInfo(id: $0.offset + 1, role: $0.element.role, label: $0.element.label, frame: $0.element.frame) }
            }
        }
        lastElements = Dictionary(uniqueKeysWithValues: out.map { ($0.id, $0) })
        return Scan(app: front.localizedName ?? "?", window: windowTitle, elements: out, truncated: truncated, roots: roots.count, visited: visited, url: pageURL)
    }

    /// A small pop-up window of the app itself (Chrome's autofill list, a suggestion menu) lies over `p`, on top of
    /// the window the click is meant for (test course: an autofill list hid the Add button and every click chose a
    /// suggestion). Judged from the windows on screen, not the accessibility tree: the tree's idea of "the focused
    /// window" was wrong in a real Chrome with extensions and blocked every click.
    func coveredByPopup(_ p: CGPoint, pid: pid_t) -> Bool {
        guard pid > 0, let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return false }
        func rect(_ w: [String: Any]) -> CGRect? {
            guard let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { return nil }
            return CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
        }
        // Front to back: the first visible window under the point, and the app's big window under it.
        var top: (r: CGRect, pid: pid_t)?
        var main: CGRect?
        for w in list {
            guard (w[kCGWindowAlpha as String] as? CGFloat ?? 1) > 0.05, let r = rect(w), r.contains(p),
                  let owner = w[kCGWindowOwnerPID as String] as? pid_t else { continue }
            if top == nil { top = (r, owner); continue }
            if owner == pid, (w[kCGWindowLayer as String] as? Int ?? 0) == 0, r.width * r.height > 200_000 { main = r; break }
        }
        guard let top, top.pid == pid, let main, top.r != main else { return false }
        // A pop-up list is small and sits inside the window it belongs to.
        return top.r.width * top.r.height < main.width * main.height * 0.25 && top.r.height < 500 && main.insetBy(dx: -40, dy: -40).contains(top.r)
    }

    /// While a dropdown's menu is open: find the item that best matches `want`. Returns its title and how many rows to
    /// move from the highlighted one (arrow keys + Return pick it and close the menu; pressing the item through
    /// accessibility left Chrome's menu open over the Save button). nil when no menu is open or nothing matches well
    /// (the caller falls back to typing). Reading the menu beats typing the name:
    /// typing jumps by first letters only, so "Dec 22" landed on "Dec 2…" and "1–4 pm" (en dash) on nothing.
    /// The dropdown (AXPopUpButton) under a global point, if there is one.
    func popUpAt(_ p: CGPoint) -> AXUIElement? {
        var el: AXUIElement?
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 0.1)
        guard AXUIElementCopyElementAtPosition(sys, Float(p.x), Float(p.y), &el) == .success else { return nil }
        var cur = el
        for _ in 0..<4 {
            guard let c = cur else { return nil }
            if (copy(c, "AXRole") as String?) == "AXPopUpButton" { return c }
            cur = copy(c, "AXParent")
        }
        return nil
    }

    enum MenuPick { case found(title: String, move: Int), noMatch([String]), noMenu }

    func pickMenuItem(pid: pid_t, popup: AXUIElement?, want: String) -> MenuPick {
        guard pid > 0 else { return .noMenu }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        func menus(_ el: AXUIElement, depth: Int) -> [AXUIElement] {
            guard depth < 4, let kids: [AXUIElement] = copy(el, "AXChildren") else { return [] }
            var out: [AXUIElement] = []
            for k in kids {
                let role: String = copy(k, "AXRole") ?? ""
                if role == "AXMenuBar" { continue }
                if role == "AXMenu" { out.append(k) } else if role != "AXWindow" || depth == 0 { out += menus(k, depth: depth + 1) }
            }
            return out
        }
        var items: [(sel: Bool, title: String)] = []
        // A web page's dropdown keeps its menu as its own child (items named by AXValue); a Mac app's opens at the top.
        let own = popup.map { p in ((copy(p, "AXChildren") as [AXUIElement]?) ?? []).filter { (copy($0, "AXRole") as String?) == "AXMenu" } } ?? []
        for m in own + menus(app, depth: 0) {
            for it in (copy(m, "AXChildren") as [AXUIElement]?) ?? [] {
                let title: String = copy(it, "AXTitle") ?? ""
                let t = title.isEmpty ? (copy(it, "AXValue") as String? ?? "") : title
                if !t.isEmpty { items.append(((copy(it, "AXSelected") as Bool?) == true, t)) }
            }
            if !items.isEmpty { break }
        }
        guard !items.isEmpty else { return .noMenu }
        let norm = { (s: String) in s.lowercased().replacingOccurrences(of: "–", with: "-").replacingOccurrences(of: "—", with: "-") }
        let w = norm(want)
        // Every word asked for must be a whole word of the option ("Received" → "Received shipment"); close isn't
        // enough: "1–4 pm" must not land on "11 am–2 pm".
        let toks = { (s: String) in Set(norm(s).components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }) }
        let wt = toks(want)
        let idx = items.firstIndex(where: { norm($0.title) == w })
            ?? items.indices.filter { !wt.isEmpty && wt.isSubset(of: toks(items[$0].title)) }
                .min(by: { toks(items[$0].title).count < toks(items[$1].title).count })
        guard let idx else { return .noMatch(items.map(\.title)) }
        let from = items.firstIndex(where: { $0.sel }) ?? 0
        return .found(title: items[idx].title, move: idx - from)
    }

    /// A dropdown's current value, read from the element itself (a hit-test right after picking can return stale text).
    func value(of el: AXUIElement) -> String? {
        (copy(el, "AXValue") as String?) ?? (copy(el, "AXTitle") as String?)
    }

    /// Label of whatever control is under a global point (used for the send/delete safety check).
    func labelAt(_ p: CGPoint) -> String? {
        var el: AXUIElement?
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 0.05)
        guard AXUIElementCopyElementAtPosition(sys, Float(p.x), Float(p.y), &el) == .success, let el else { return nil }
        var parts: [String] = []
        var cur: AXUIElement? = el
        for _ in 0..<3 { // the label is often on the parent button
            guard let c = cur else { break }
            for a in ["AXTitle", "AXDescription", "AXValue", "AXHelp"] {
                if let s: String = copy(c, a), !s.isEmpty, s.count < 80 { parts.append(s) }
            }
            if !parts.isEmpty { break }
            cur = copy(c, "AXParent")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// The name of the browser bookmark at p (a button in Chrome's "Bookmarks" toolbar), or nil.
    func bookmarkAt(_ p: CGPoint) -> String? {
        var el: AXUIElement?
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 0.05)
        guard AXUIElementCopyElementAtPosition(sys, Float(p.x), Float(p.y), &el) == .success, let el else { return nil }
        var cur: AXUIElement? = el
        var name: String?
        for _ in 0..<4 {
            guard let c = cur else { break }
            let role: String? = copy(c, "AXRole")
            if role == "AXToolbar" {
                let d: String? = copy(c, "AXDescription")
                return d == "Bookmarks" ? (name ?? "a bookmark") : nil
            }
            if name == nil, let t: String = copy(c, "AXTitle"), !t.isEmpty { name = t }
            else if name == nil, let t: String = copy(c, "AXDescription"), !t.isEmpty { name = t }
            cur = copy(c, "AXParent")
        }
        return nil
    }

    /// Reads one attribute. Accessibility objects are type-checked by hand: Swift's `as?` can't
    /// tell CF types apart and would happily treat a string as an element.
    private func copy<T>(_ el: AXUIElement, _ attr: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success, let v else { return nil }
        if T.self == AXUIElement.self {
            return CFGetTypeID(v) == AXUIElementGetTypeID() ? (v as! T) : nil
        }
        if T.self == [AXUIElement].self {
            return Self.elements(v) as? T
        }
        return v as? T
    }

    static func elements(_ v: AnyObject) -> [AXUIElement]? {
        guard CFGetTypeID(v) == CFArrayGetTypeID(), let arr = v as? [AnyObject] else { return nil }
        return arr.filter { CFGetTypeID($0) == AXUIElementGetTypeID() }.map { $0 as! AXUIElement }
    }

    private static func text(_ o: AnyObject) -> String? {
        if let s = o as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let a = o as? NSAttributedString { return a.string.trimmingCharacters(in: .whitespacesAndNewlines) }
        return nil
    }

    private static func frame(pos: AnyObject, size: AnyObject) -> CGRect? {
        guard CFGetTypeID(pos) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        guard AXValueGetValue(pos as! AXValue, .cgPoint, &p), AXValueGetValue(size as! AXValue, .cgSize, &s) else { return nil }
        return CGRect(origin: p, size: s)
    }
}
