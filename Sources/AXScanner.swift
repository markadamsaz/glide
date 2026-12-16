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
        var queue = roots[...]
        var out: [UIElementInfo] = []
        var truncated = false
        var visited = 0
        var pageURL: String?
        while let el = queue.popFirst() {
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
            if let kids = Self.elements(v[7]) { queue.append(contentsOf: kids) }
            guard Self.interactive.contains(role) else { continue }
            guard let frame = Self.frame(pos: v[5], size: v[6]), frame.width >= 3, frame.height >= 3,
                  frame.intersects(visible) else { continue }
            var label = [v[1], v[2], v[3], v[4], v[9]].compactMap { Self.text($0) }.first(where: { !$0.isEmpty }) ?? ""
            if role == "AXImage" && label.isEmpty { continue }
            if role == "AXRow" || role == "AXCell" { if label.isEmpty { continue } }
            label = String(label.replacingOccurrences(of: "\n", with: " ").prefix(60))
            out.append(UIElementInfo(id: out.count + 1, role: String(role.dropFirst(2)), label: label, frame: frame))
        }
        lastElements = Dictionary(uniqueKeysWithValues: out.map { ($0.id, $0) })
        return Scan(app: front.localizedName ?? "?", window: windowTitle, elements: out, truncated: truncated, roots: roots.count, visited: visited, url: pageURL)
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
