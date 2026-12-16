import AppKit
import Carbon.HIToolbox

/// Synthetic mouse and keyboard. Every event is tagged so the monitor can tell Glide's input from yours.
enum Input {
    static let tag: Int64 = 0x611DE
    private static let src = CGEventSource(stateID: .hidSystemState)

    private static func post(_ e: CGEvent?) {
        guard let e else { return }
        e.setIntegerValueField(.eventSourceUserData, value: tag)
        e.post(tap: .cghidEventTap)
    }

    static var cursor: CGPoint { CGEvent(source: nil)?.location ?? .zero }

    /// Glides the visible cursor to `to` so you can follow what is happening.
    /// Multiplies how fast the cursor glides (Settings ▸ mouse speed).
    static var glideSpeed = 1.0
    /// Called when Glide starts moving the mouse, with how long the move takes (for the on-screen halo).
    static var onGlide: ((Double) -> Void)?

    /// A visible but quick glide: longer moves take a little longer, like a person's hand.
    static func autoDuration(from a: CGPoint, to b: CGPoint) -> Double {
        let d = hypot(b.x - a.x, b.y - a.y)
        if d < 3 { return 0 }
        return min(0.5, 0.16 + Double(d) / 2600) / max(0.5, glideSpeed.squareRoot())
    }

    /// duration < 0 means "pick one from the distance".
    static func move(to p: CGPoint, duration: Double, dragging button: CGMouseButton? = nil) {
        let from = cursor
        let duration = duration < 0 ? autoDuration(from: from, to: p) : duration
        onGlide?(duration)
        // A slight arc instead of a ruler-straight line.
        let dx = p.x - from.x, dy = p.y - from.y
        let len = max(1, hypot(dx, dy))
        let bow = min(60, len * 0.08)
        let nx = -dy / len * bow, ny = dx / len * bow
        let steps = duration < 0.01 ? 1 : max(2, Int(duration * 120))
        let type: CGEventType = button == nil ? .mouseMoved : (button == .right ? .rightMouseDragged : .leftMouseDragged)
        for i in 1...steps {
            let t = Double(i) / Double(steps)
            let e = t < 0.5 ? 2 * t * t : 1 - pow(-2 * t + 2, 2) / 2 // ease in-out
            let arc = 4 * e * (1 - e) // 0 at both ends, 1 in the middle
            let q = CGPoint(x: from.x + dx * e + nx * arc, y: from.y + dy * e + ny * arc)
            post(CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: q, mouseButton: button ?? .left))
            if steps > 1 { usleep(useconds_t(duration / Double(steps) * 1e6)) }
        }
    }

    /// Glide has its own pointer on screen, so it borrows yours only for the instant of a click, scroll or drag:
    /// your pointer goes to the spot, the click happens, and it comes straight back to where you left it.
    private static func borrow(at p: CGPoint, _ work: () -> Void) {
        let yours = cursor
        post(CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left))
        usleep(30_000)   // pages need the pointer over a thing before it's pressed (hover, then click)
        work()
        usleep(25_000)
        CGWarpMouseCursorPosition(yours)
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    static func click(at p: CGPoint, button: CGMouseButton = .left, count: Int = 1, flags: CGEventFlags = [], glide: Double) {
        borrow(at: p) { press(at: p, button: button, count: count, flags: flags) }
    }

    private static func press(at p: CGPoint, button: CGMouseButton, count: Int, flags: CGEventFlags) {
        let (down, up): (CGEventType, CGEventType) = button == .right ? (.rightMouseDown, .rightMouseUp) : (.leftMouseDown, .leftMouseUp)
        for n in 1...max(1, count) {
            for t in [down, up] {
                let e = CGEvent(mouseEventSource: src, mouseType: t, mouseCursorPosition: p, mouseButton: button)
                e?.setIntegerValueField(.mouseEventClickState, value: Int64(n))
                e?.flags = flags
                post(e)
                usleep(8_000)
            }
            if n < count { usleep(30_000) }
        }
    }

    static func dragTime(from a: CGPoint, to b: CGPoint) -> Double { max(0.25, autoDuration(from: a, to: b) * 1.5) }

    static func drag(from a: CGPoint, to b: CGPoint, glide: Double) {
        borrow(at: a) {
            post(CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: a, mouseButton: .left))
            usleep(40_000)
            move(to: b, duration: dragTime(from: a, to: b), dragging: .left)
            usleep(30_000)
            post(CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: b, mouseButton: .left))
        }
    }

    /// dy > 0 scrolls the content down (like swiping up on a trackpad). Units are lines.
    static func scroll(at p: CGPoint, dx: Int, dy: Int, glide: Double) {
        borrow(at: p) { wheel(dx: dx, dy: dy) }
    }

    private static func wheel(dx: Int, dy: Int) {
        let chunks = max(1, min(10, max(abs(dx), abs(dy)) / 3))
        for _ in 0..<chunks {
            let e = CGEvent(scrollWheelEvent2Source: src, units: .line, wheelCount: 2,
                            wheel1: Int32(-dy / chunks), wheel2: Int32(-dx / chunks), wheel3: 0)
            post(e)
            usleep(12_000)
        }
    }

    static func type(_ text: String, fast: Bool) {
        let lines = text.components(separatedBy: "\n")
        for (i, line) in lines.enumerated() {
            // Several characters per key event can land out of order in web pages ("are we stillr tomorrow on fo"),
            // so anything longer than a few words goes in by paste, in one piece. Calculator only takes keys.
            let calc = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.calculator"
            if line.count > 24 && !calc { paste(line) } else { typeChunk(line, fast: fast) }
            if i < lines.count - 1 { key("return") }
        }
    }

    private static func typeChunk(_ s: String, fast: Bool) {
        let units = Array(s.utf16)
        var i = 0
        // Several characters per key event is quicker, but some apps (Calculator, games, terminals) read only the
        // first character of each event. Short text goes one key at a time; it's still near-instant.
        let oneByOne = units.count <= 24 || NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.calculator"
        let step = oneByOne ? 1 : (fast ? 6 : 3)
        while i < units.count {
            let chunk = Array(units[i..<min(i + step, units.count)])
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: down)
                e?.flags = []
                chunk.withUnsafeBufferPointer { e?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: $0.baseAddress) }
                post(e)
            }
            i += step
            usleep(oneByOne ? (fast ? 6_000 : 9_000) : (fast ? 4_000 : 10_000))
        }
    }

    /// Long text goes in through the clipboard (much faster), then the clipboard is put back.
    private static func paste(_ s: String) {
        let pb = NSPasteboard.general
        let saved = pb.pasteboardItems?.compactMap { item -> NSPasteboardItem? in
            let n = NSPasteboardItem()
            for t in item.types { if let d = item.data(forType: t) { n.setData(d, forType: t) } }
            return n
        } ?? []
        pb.clearContents()
        pb.setString(s, forType: .string)
        key("cmd+v")
        usleep(150_000)
        pb.clearContents()
        if !saved.isEmpty { pb.writeObjects(saved) }
    }

    /// False when the last part of a combo isn't a key Glide knows ("cmd+comma", "pgdn").
    static func canPress(_ combo: String) -> Bool {
        let parts = combo.lowercased().replacingOccurrences(of: " ", with: "").split(separator: "+").map(String.init)
        guard let last = parts.last else { return false }
        return keyCodes[last] != nil
    }

    static func key(_ combo: String, repeatCount: Int = 1) {
        let parts = combo.lowercased().replacingOccurrences(of: " ", with: "").split(separator: "+").map(String.init)
        // No guessing from the first letter: that turned "cmd+comma" into ⌘C, "cmd+period" into ⌘P and "cmd+del" into ⌘D.
        guard let last = parts.last, let code = keyCodes[last] else { return }
        var flags: CGEventFlags = []
        for m in parts.dropLast() {
            switch m {
            case "cmd", "command", "meta", "super", "win": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "alt", "option", "opt": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            case "fn": flags.insert(.maskSecondaryFn)
            default: break
            }
        }
        for _ in 0..<max(1, min(repeatCount, 200)) {
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down)
                e?.flags = flags
                post(e)
            }
            usleep(6_000)
        }
    }

    static let keyCodes: [String: CGKeyCode] = {
        var m: [String: CGKeyCode] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12,
            "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23,
            "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34,
            "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46,
            ".": 47, "`": 50,
            "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51, "escape": 53, "esc": 53,
            "forwarddelete": 117, "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
            "left": 123, "right": 124, "down": 125, "up": 126,
            "arrowleft": 123, "arrowright": 124, "arrowdown": 125, "arrowup": 126,
            "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101,
            "f10": 109, "f11": 103, "f12": 111, "plus": 24, "minus": 27,
        ]
        m["capslock"] = 57
        return m
    }()
}

/// Watches *your* mouse and keyboard (not Glide's) so you can always take over or stop it.
final class UserInputMonitor {
    var onUserMouse: (() -> Void)?
    var onDoubleEscape: (() -> Void)?
    var isOwnUI: ((CGPoint) -> Bool)?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var lastEsc: CFAbsoluteTime = 0
    private var moveAccum: Double = 0
    private var moveWindowStart: CFAbsoluteTime = 0
    fileprivate static weak var current: UserInputMonitor?

    func start() {
        guard tap == nil else { return }
        UserInputMonitor.current = self
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .rightMouseDown, .leftMouseDragged, .scrollWheel, .keyDown]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << CGEventMask($1.rawValue)) }
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                eventsOfInterest: mask, callback: { _, type, event, _ in
            UserInputMonitor.current?.handle(type, event)
            return Unmanaged.passUnretained(event)
        }, userInfo: nil)
        guard let tap else { NSLog("Glide: event tap failed (Accessibility permission?)"); return }
        source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    func stop() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil; source = nil
    }

    private func handle(_ type: CGEventType, _ e: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        if e.getIntegerValueField(.eventSourceUserData) == Input.tag { return }
        let now = CFAbsoluteTimeGetCurrent()
        if type != .keyDown, isOwnUI?(e.location) == true { return } // clicks on Glide's own bar
        switch type {
        case .keyDown:
            if e.getIntegerValueField(.keyboardEventKeycode) == 53 {
                if now - lastEsc < 0.7 { lastEsc = 0; onDoubleEscape?() } else { lastEsc = now }
            }
        case .mouseMoved:
            // Glide has its own pointer now: you can move yours around freely while it works.
            // Clicking or scrolling is what takes over.
            break
        case .leftMouseDragged:
            if now - moveWindowStart > 0.3 { moveWindowStart = now; moveAccum = 0 }
            moveAccum += abs(e.getDoubleValueField(.mouseEventDeltaX)) + abs(e.getDoubleValueField(.mouseEventDeltaY))
            if moveAccum > 30 { moveAccum = 0; onUserMouse?() }
        default:
            onUserMouse?()
        }
    }
}
