import AppKit
import AVFoundation
import IOKit.pwr_mgt

/// The brain: watches the screen, listens, and drives the computer through OpenRouter.
final class Agent: NSObject, AVSpeechSynthesizerDelegate {
    let hud = HUDController()
    var m: HUDModel { hud.model }
    let capture = ScreenCapture()
    let ax = AXScanner()
    let overlay = OverlayController()
    let client = OpenRouterClient()
    let settings = Settings.shared
    let monitor = UserInputMonitor()
    private let tts = AVSpeechSynthesizer()
    private var voice: Voice?

    private(set) var sessionActive = false
    /// Keeps the display (and so the Mac) awake while a session is on; released when it ends.
    private var displayAssertion: IOPMAssertionID = 0
    private var history: [[String: Any]] = []
    private var requests: [String] = []          // everything the user asked this session
    private var inbox: [String] = []             // main thread only
    // Acting while the user is still talking (main thread only, except stepIsPartial).
    private var livePending: String?             // newest unfinished words, not yet shown to the model
    private var liveDelivered: String?           // unfinished words the model has already seen this utterance
    private var finalAfterLive = false           // the next finished request follows live words the model saw
    private var liveAt: CFAbsoluteTime = 0       // when live words were last handed over
    // No repeating itself: one spoken message per request, and nothing said twice.
    private var saidSinceUser: [String] = []     // messages shown since the user last spoke (main thread)
    private var lastSaid: (text: String, at: CFAbsoluteTime) = ("", 0)
    private var _stepIsPartial = false
    /// True while the model is acting on unfinished speech: `done` and `confirm` are refused then.
    private var stepIsPartial: Bool {
        get { flagLock.lock(); defer { flagLock.unlock() }; return _stepIsPartial }
        set { flagLock.lock(); _stepIsPartial = newValue; flagLock.unlock() }
    }
    private var loopTask: Task<Void, Never>?
    /// The step running now was planned while the user was still talking (stays true if they finish mid-step).
    private var stepPlannedPartial: Bool {
        get { flagLock.lock(); defer { flagLock.unlock() }; return _stepPlannedPartial }
        set { flagLock.lock(); _stepPlannedPartial = newValue; flagLock.unlock() }
    }
    private var _stepPlannedPartial = false
    /// Text was typed since the last click: a "Reply" button now sends it (with nothing typed, Reply only opens a draft).
    private var typedSinceClick = false
    private var loopGen = 0                      // counts loops started, so a finished old loop can tell it is old (main thread)
    private var streamTask: Task<Void, Error>?
    private let flagLock = NSLock()
    private var _interrupt = false
    private var interrupt: Bool {
        get { flagLock.lock(); defer { flagLock.unlock() }; return _interrupt }
        set { flagLock.lock(); _interrupt = newValue; flagLock.unlock() }
    }
    private var confirmResolver: ((Bool) -> Void)?
    /// An OK/No was just taken from live words: its finished transcript must not count as a new request (main thread).
    private var answeredLiveUntil: CFAbsoluteTime = 0
    /// The last finished request, so the same words heard by two mics (Mac and phone) run only once (main thread).
    private var lastRequest: (text: String, at: CFAbsoluteTime) = ("", 0)
    /// After Stop: hear nothing as a request until the user resumes (taps the mic/cloud, types, or says "Glide…").
    private(set) var heldByStop = false
    /// The paired phone's mic is on: it is the one listening, so the Mac mic stays quiet (main thread).
    private var phoneMicOn = false
    // Each time the user says send / submit / press enter, one message may be sent with Return (flagLock).
    private var _sendAllowance = 0
    /// Times Return was held back in this request: twice means stop and tell the user, not retry.
    var sendHolds: Int {
        get { flagLock.lock(); defer { flagLock.unlock() }; return _sendHolds }
        set { flagLock.lock(); _sendHolds = newValue; flagLock.unlock() }
    }
    private var _sendHolds = 0
    /// Screen actions taken for the current request: a "done" that claims work with none taken is refused once.
    var actionsThisRequest: Int {
        get { flagLock.lock(); defer { flagLock.unlock() }; return _actions }
        set { flagLock.lock(); _actions = newValue; flagLock.unlock() }
    }
    private var _actions = 0
    private var doneClaimRefused = false
    /// The app in front at the last look (website host or app name): where `learn` notes go.
    private var appKey: String {
        get { flagLock.lock(); defer { flagLock.unlock() }; return _appKey }
        set { flagLock.lock(); _appKey = newValue; flagLock.unlock() }
    }
    private var _appKey = ""
    var sendAllowance: Int {
        get { flagLock.lock(); defer { flagLock.unlock() }; return _sendAllowance }
        set { flagLock.lock(); _sendAllowance = newValue; flagLock.unlock() }
    }
    private var approvedUntil: CFAbsoluteTime = 0
    // Commit gate: each time the user asks to save/submit/create, one commit button may be pressed (flagLock).
    /// Opening another app for a request that only named a kind of thing was put off once (look on screen first).
    var openDeferred = false
    /// The latest live words (flagLock): compared with the finished transcript to catch a misheard request.
    private var lastLiveText = "", lastLiveAt: CFAbsoluteTime = 0
    /// Title of the front window at the last look, and its web address (runner queue).
    var lastWindowTitle = "", lastURL: String?
    private var _commitAllowance = 0
    /// The last Save/Create-type button clicked for this request, and whether its one retry was used.
    private var _lastCommitLabel: String?, _commitRetried = false
    var lastCommitLabel: String? {
        get { flagLock.lock(); defer { flagLock.unlock() }; return _lastCommitLabel }
        set { flagLock.lock(); _lastCommitLabel = newValue; flagLock.unlock() }
    }
    var commitRetried: Bool {
        get { flagLock.lock(); defer { flagLock.unlock() }; return _commitRetried }
        set { flagLock.lock(); _commitRetried = newValue; flagLock.unlock() }
    }
    var commitAllowance: Int {
        get { flagLock.lock(); defer { flagLock.unlock() }; return _commitAllowance }
        set { flagLock.lock(); _commitAllowance = newValue; flagLock.unlock() }
    }
    // Chat or a plain question: answer in the bubble, don't touch the screen (flagLock).
    private var _talkOnly = false
    /// A question about the screen: Glide may look and point, never click, type or open.
    var lookOnly: Bool {
        get { flagLock.lock(); defer { flagLock.unlock() }; return _lookOnly }
        set { flagLock.lock(); _lookOnly = newValue; flagLock.unlock() }
    }
    private var _lookOnly = false
    var talkOnly: Bool {
        get { flagLock.lock(); defer { flagLock.unlock() }; return _talkOnly }
        set { flagLock.lock(); _talkOnly = newValue; flagLock.unlock() }
    }
    // The user's recent finished requests, newest last, for the "only open what they named" rule (flagLock).
    private var _recentAsks: [(text: String, at: CFAbsoluteTime)] = []
    var recentAsks: [String] {
        flagLock.lock(); defer { flagLock.unlock() }
        let now = CFAbsoluteTimeGetCurrent()
        return _recentAsks.filter { now - $0.at < 300 }.map(\.text)
    }
    func noteAsk(_ t: String) { flagLock.lock(); _recentAsks.append((t, CFAbsoluteTimeGetCurrent())); if _recentAsks.count > 6 { _recentAsks.removeFirst() }; flagLock.unlock() }
    // Live dictation (runner queue), plus a flag the main thread can read (flagLock).
    var dictation: Dictation?
    var lastTyped = LastTyped()
    private var _dictating = false
    var dictating: Bool {
        get { flagLock.lock(); defer { flagLock.unlock() }; return _dictating }
        set { flagLock.lock(); _dictating = newValue; flagLock.unlock() }
    }
    private var tookOver = false
    private var drawings: [String: Drawing] = [:]  // runner queue only
    private var drawCounter = 0
    private var _lastRealApp: NSRunningApplication?
    private var lastRealApp: NSRunningApplication? {
        get { flagLock.lock(); defer { flagLock.unlock() }; return _lastRealApp }
        set { flagLock.lock(); _lastRealApp = newValue; flagLock.unlock() }
    }
    private func setLastRealApp(_ a: NSRunningApplication) { lastRealApp = a }

    // MARK: focus safety (runner queue)
    /// The app the model is looking at. Keystrokes only go to it; clicks only land on its windows.
    private var expectedPID: pid_t = 0
    private var expectedName = ""
    /// Set when the screen changed under us mid-batch: skip the rest and look again.
    private(set) var batchAbort = false
    func resetBatch() { batchAbort = false; screenMoved = false; popupOpened = false; idsStale = false }
    /// The last click opened a menu, dialog or page: the rest of the turn may carry on only by naming what to click.
    private(set) var popupOpened = false
    /// The element ids from the last look no longer match the screen (Glide re-read it mid-turn).
    private(set) var idsStale = false
    /// Set once open_app/open_url ran in this batch: the screenshot no longer matches, so don't draw by position.
    private var screenMoved = false
    private var lastSettleMs = 0
    private var repeatSigs: [String] = []
    /// Told to the model with the next request after Stop, so it doesn't resume what was stopped.
    private var stopNote: String? {
        get { flagLock.lock(); defer { flagLock.unlock() }; return _stopNote }
        set { flagLock.lock(); _stopNote = newValue; flagLock.unlock() }
    }
    private var _stopNote: String?
    /// An app or page was opened since the last look: its controls may still be loading.
    private var openedSinceLook = false

    private var frontPID: pid_t { NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0 }

    /// Topmost regular app window under a global point (ignores Glide, menus, Dock, system UI).
    private func appWindowOwner(at p: CGPoint) -> (pid: pid_t, name: String)? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        let me = ProcessInfo.processInfo.processIdentifier
        for w in list { // front to back
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != me,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  (w[kCGWindowAlpha as String] as? CGFloat ?? 1) > 0.05 else { continue }
            let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            guard r.contains(p) else { continue }
            let layer = w[kCGWindowLayer as String] as? Int ?? 0
            if layer != 0 {
                // The Dock and similar keep invisible full-screen windows above everything: look past them.
                let d = CGDisplayBounds(CGMainDisplayID())
                if r.width >= d.width - 2 && r.height >= d.height - 2 { continue }
                return nil // a real menu, popover or the Dock itself is on top: fine to click
            }
            let name = w[kCGWindowOwnerName as String] as? String ?? "another app"
            return (pid, name)
        }
        return nil
    }

    /// Processes that draw macOS permission, password and security prompts. Glide never answers these:
    /// only the person at the Mac may decide them (even for Glide's own permissions).
    static let systemPromptOwners: Set<String> = ["UserNotificationCenter", "SecurityAgent", "universalAccessAuthWarn",
        "CoreServicesUIAgent", "coreautha", "LocalAuthenticationRemoteService", "tccd", "TCC", "AuthenticationServicesAgent",
        "Install Command Line Developer Tools", "System Events", "screencaptureui", "Keychain Access", "loginwindow"]

    /// The name of a permission/security prompt window under the point, or anywhere on screen when `at` is nil.
    func systemPrompt(at p: CGPoint?) -> String? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        for w in list {
            let owner = w[kCGWindowOwnerName as String] as? String ?? ""
            guard Self.systemPromptOwners.contains(owner), (w[kCGWindowAlpha as String] as? CGFloat ?? 1) > 0.05,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
            let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            if r.width < 40 || r.height < 40 { continue }
            if p == nil || r.contains(p!) { return owner }
        }
        return nil
    }

    /// nil if OK to send keystrokes, otherwise the reason not to.
    private func keyboardBlocked() -> String? {
        if let prompt = systemPrompt(at: nil), NSWorkspace.shared.frontmostApplication?.localizedName == prompt
            || NSWorkspace.shared.frontmostApplication?.bundleIdentifier?.hasPrefix("com.apple.UserNotificationCenter") == true {
            batchAbort = true
            Log.write("refused keys: system prompt (\(prompt)) is in front")
            return "NOT typed: a macOS permission/security prompt is in front. Only the user may answer it. Tell them and wait."
        }
        guard expectedPID != 0 else { return nil }
        let f = frontPID
        if f == expectedPID || f == ProcessInfo.processInfo.processIdentifier { return nil }
        let name = NSWorkspace.shared.frontmostApplication?.localizedName ?? "another app"
        batchAbort = true
        return "NOT typed: keyboard focus is in \(name), not \(expectedName). Look at the new screenshot and bring \(expectedName) forward first."
    }

    /// The app Glide should look at and act on: the frontmost one, unless that is Glide itself.
    private var targetApp: NSRunningApplication? {
        let f = NSWorkspace.shared.frontmostApplication
        let me = ProcessInfo.processInfo.processIdentifier
        if let f, f.processIdentifier != me { return f }
        if let l = lastRealApp, !l.isTerminated { return l }
        // Just launched: use the app owning the topmost normal window on screen.
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for w in list where (w[kCGWindowLayer as String] as? Int) == 0 {
            if let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != me,
               let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular { return app }
        }
        return nil
    }

    /// Before clicking or typing, make sure keyboard focus is in your app, not Glide's bar.
    private func ensureTargetFocused() {
        var needed = false
        DispatchQueue.main.sync {
            if NSApp.isActive || self.hud.panel.isKeyWindow {
                needed = true
                self.hud.panel.resignKey()
                NSApp.deactivate()
                self.targetApp?.activate()
            }
        }
        if needed { usleep(150_000) }
    }

    override init() {
        super.init()
        tts.delegate = self
        m.onSubmit = { [weak self] t in self?.userInput(t, spoken: false) }
        m.onStop = { [weak self] in self?.stopSession() }
        m.onConfirm = { [weak self] ok in Log.write("confirm \(ok ? "approved" : "declined") with the bar's button"); self?.resolveConfirm(ok) }
        m.onToggleMic = { [weak self] in self?.toggleMic() }
        m.onHandBack = { [weak self] in self?.handBack() }
        m.micBlocked = !settings.macMicAllowed
        NotificationCenter.default.addObserver(forName: .glideMacMicPolicy, object: nil, queue: .main) { [weak self] _ in
            self?.applyMacMicPolicy()
        }
        monitor.onDoubleEscape = { [weak self] in DispatchQueue.main.async { self?.stopSession() } }
        monitor.onUserMouse = { [weak self] in DispatchQueue.main.async { self?.userTookOver() } }
        monitor.isOwnUI = { [weak self] p in self?.hud.interactiveGlobalFrame.contains(p) ?? false }
        // Remember the last app you were really using, so Glide's own bar is never the "target".
        let me = ProcessInfo.processInfo.processIdentifier
        if let f = NSWorkspace.shared.frontmostApplication, f.processIdentifier != me { lastRealApp = f }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                          object: nil, queue: .main) { [weak self] n in
            if let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
               app.processIdentifier != me { self?.setLastRealApp(app) }
        }
    }

    // MARK: session

    func toggleSession() { sessionActive ? stopSession() : startSession() }

    func startSession() {
        guard !sessionActive else { hud.show(); return }
        sessionActive = true
        keepDisplayAwake(true)
        overlay.homePoint = { [weak self] in self?.hud.cloudCentre ?? .zero }
        overlay.busy = { [weak self] in
            guard let self else { return false }
            return self.m.state == .acting || self.m.state == .thinking || self.m.state == .confirming
        }
        overlay.onCursorLeave = { [weak self] p in self?.hud.cursorLeft(towards: p) }
        overlay.onCursorHome = { [weak self] in self?.hud.cursorCameHome() }
        Log.write("session start model=\(settings.model) speed=\(settings.speed.rawValue) ax=\(AXScanner.hasPermission) screen=\(ScreenCapture.hasPermission) key=\(!settings.apiKey.isEmpty)")
        history = []; requests = []; inbox = []
        ActionRunner.queue.async { self.drawings.removeAll() }
        m.set { $0.reply = ""; $0.heard = ""; $0.activity = ""; $0.state = .idle; $0.confirmText = nil }
        hud.show()
        overlay.show()

        if settings.apiKey.isEmpty {
            m.set { $0.state = .error; $0.reply = "Add your OpenRouter API key in Settings (menu bar ▸ Glide ▸ Settings…)." }
            NotificationCenter.default.post(name: .glideOpenSettings, object: nil)
        } else {
            client.warmUp(key: settings.apiKey)
        }
        if !AXScanner.hasPermission {
            AXScanner.requestPermission()
            m.set { $0.reply = "Glide needs Accessibility permission to click and type. Turn it on in System Settings, then start again." }
        }
        monitor.start()
        Task {
            do {
                try await capture.start(width: settings.speed.imageWidth, fps: settings.speed.captureFPS)
            } catch {
                Log.write("capture failed: \(error.localizedDescription)")
                ScreenCapture.requestPermission()
                m.set { $0.state = .error; $0.reply = "Glide needs Screen Recording permission to see your screen. Turn it on in System Settings ▸ Privacy & Security, then restart Glide." }
            }
        }
        if settings.voiceEnabled && settings.macMicAllowed && !noMic { startVoice() } else { m.set { $0.micOn = false } }
        if !settings.macMicAllowed { Log.write("Mac microphone is off in Settings: only a paired phone can talk to Glide") }
        if m.state != .error { m.set { $0.state = self.settings.voiceEnabled ? .listening : .idle } }
    }

    /// Test runs (--no-mic): speech comes only from the test inbox, never from the room.
    var noMic = false

    /// Test runs: a clean slate between tasks without restarting capture. Like a fresh session for the model.
    func resetForTest() {
        haltTask()
        stopNote = nil; heldByStop = false; m.set { $0.userHasControl = false }
        history = []; requests = []; inbox = []
        sendAllowance = 0; commitAllowance = 0; approvedUntil = 0
        ActionRunner.queue.async { self.drawings.removeAll() }
        m.set { $0.reply = ""; $0.heard = ""; $0.activity = ""; $0.state = .idle; $0.confirmText = nil }
        Log.write("test reset")
    }

    /// Stops what Glide is doing right now but keeps listening.
    func haltTask(hold: Bool = false) {
        // Stop cancels the task: the next request must not pick it back up.
        stopNote = "(The user pressed STOP. The task before this is CANCELLED: don't continue any part of it, don't go back to it, unless they ask again. Do only what they say now.)\n"
        if hold { heldByStop = true; m.set { $0.userHasControl = true }; Log.write("stopped: ignoring speech until the user resumes") }
        interrupt = true
        // A "Go ahead?" still waiting is answered No: otherwise it stays up after Stop and a later "yes" runs the action.
        resolveConfirm(false)
        streamTask?.cancel(); loopTask?.cancel(); loopTask = nil
        inbox = []; livePending = nil; liveDelivered = nil; finalAfterLive = false
        tts.stopSpeaking(at: .immediate); CloudSpeaker.shared.stop()
        phoneSpeech?.cancel(); RemoteServer.shared.hush()
        let held = heldByStop
        m.set { $0.state = .listening; $0.reply = ""; $0.activity = held ? "Stopped · tap the mic or say “Glide…” to go on" : "Stopped" }
    }

    /// Back to normal after Stop (a tap on the mic/cloud, typing, or "Glide…").
    func resume(_ why: String) {
        guard heldByStop else { return }
        heldByStop = false
        Log.write("resumed (\(why))")
        m.set { $0.activity = ""; $0.userHasControl = false; if $0.state == .paused { $0.state = .listening } }
    }

    /// The phone's mic was switched on or off: only one mic listens at a time.
    func setPhoneMic(_ on: Bool) {
        phoneMicOn = on
        voice?.heldOff = on
        if on { startPhoneVoice() } else { stopPhoneVoice() }
        m.set { $0.phoneMic = on && self.phoneStreams }
        Log.write("phone mic \(on ? "on: Mac mic paused" : (!settings.macMicAllowed ? "off: Mac mic stays off (Settings)" : voice?.running == true ? "off: Mac mic listening" : "off: Mac mic stays off (turned off)"))")
        if on { resume("phone mic turned on") }
    }

    func stopSession() {
        guard sessionActive else { return }
        sessionActive = false
        keepDisplayAwake(false)
        interrupt = true
        streamTask?.cancel(); loopTask?.cancel(); loopTask = nil
        resolveConfirm(false)
        voice?.stop()
        tts.stopSpeaking(at: .immediate); CloudSpeaker.shared.stop()
        monitor.stop()
        overlay.hide()
        hud.hide()
        Task { await capture.stop() }
        m.set { $0.state = .idle; $0.confirmText = nil }
    }

    /// While Glide is on, the screen never dims or sleeps (it has to keep seeing it). Off again when Glide stops.
    private func keepDisplayAwake(_ on: Bool) {
        if on, displayAssertion == 0 {
            let r = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                "Glide is active and watching the screen" as CFString, &displayAssertion)
            Log.write(r == kIOReturnSuccess ? "screen kept awake while Glide is on" : "couldn't keep the screen awake (\(r))")
            if r != kIOReturnSuccess { displayAssertion = 0 }
        } else if !on, displayAssertion != 0 {
            IOPMAssertionRelease(displayAssertion)
            displayAssertion = 0
            Log.write("screen may sleep again")
        }
    }

    /// Settings ▸ "Use this Mac's microphone" changed: close the mic at once, or open it again if Glide is on.
    private func applyMacMicPolicy() {
        let allowed = settings.macMicAllowed
        m.set { $0.micBlocked = !allowed }
        if !allowed {
            voice?.stop()
            m.set { $0.micOn = false; $0.heard = "" }
            Log.write("Mac microphone turned off in Settings: nothing in the room is heard; the phone still works")
        } else if sessionActive, settings.voiceEnabled, !noMic {
            Log.write("Mac microphone allowed again in Settings")
            startVoice()
        }
    }

    private func startVoice() {
        // The hard switch in Settings wins over everything that might turn the Mac mic on (cloud, menu, phone leaving).
        guard settings.macMicAllowed else { m.set { $0.micOn = false }; return }
        let whisper = settings.speechEngine != "apple"
        Voice.requestPermissions(whisper: whisper) { [weak self] ok in
            guard let self, self.sessionActive, self.settings.macMicAllowed else { return }
            guard ok else {
                self.m.set { $0.micOn = false; $0.reply = "Microphone or Speech Recognition permission is off, so type instead (or allow it in System Settings)." }
                return
            }
            let v = self.voice ?? Voice()
            v.useWhisper = whisper
            // Whisper hears each pause as the end of a request, so give natural mid-sentence pauses a little more room.
            // A natural pause mid-sentence is often 0.6–0.9 s: wait ~1 s so one long sentence stays one request.
            // On-device words arrive as they're spoken and the model already starts on settled ones, so the pause
            // that ends a request can be short; a longer sentence that pauses mid-way just re-plans with the rest.
            // Glide acts on the words while they're spoken, so ending the sentence early buys nothing: a short gap
            // only chopped sentences in half ("Can you take out the word…" sent before the word). 0.9 s keeps a
            // natural mid-sentence pause inside one request.
            v.silenceGap = whisper ? max(1.0, self.settings.speed.silenceGap) : max(0.9, self.settings.speed.silenceGap)
            Log.write("voice: \(whisper ? "Whisper (\(self.settings.whisperModel))" : "Apple on-device"), gap \(v.silenceGap)s")
            wire(v, macMic: true)
            v.heldOff = self.phoneMicOn
            self.voice = v
            v.start()
            self.m.set { $0.micOn = true }
        }
    }

    /// What the words heard do, the same for the Mac's mic and the phone's.
    private func wire(_ v: Voice, macMic: Bool) {
        v.onPartial = { [weak self] t in
            guard let self else { return }
            self.m.set { $0.heard = t }
            // "Go ahead" / "no" is two words: the live path below only sees 3+. Answer a waiting confirm at once.
            // A no counts at once; a yes only once Apple's guess has held for 0.3 s ("yeah… no" must not approve).
            guard self.confirmResolver != nil else { return }
            switch ConfirmWords.classify(t) {
            case .decline: self.livePartial(t)
            case .approve:
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    guard let self, self.confirmResolver != nil, self.m.heard == t else { return }
                    self.livePartial(t)
                }
            case .unclear: break
            }
        }
        if macMic { v.onLevel = { [weak self] l in self?.m.push(level: l) } }
        v.onUtterance = { [weak self] t in self?.userInput(t, spoken: true, macMic: macMic) }
        v.onLivePartial = { [weak self] t in self?.livePartial(t) }
        v.onError = { [weak self] e in self?.m.set { $0.reply = e } }
    }

    /// The phone's mic, heard by the same engine and pause logic as the Mac's (see Voice.startPhone).
    private(set) var phoneVoice: Voice?

    /// Whether the phone should stream its mic here (true) or send finished sentences for Whisper (false).
    /// Off unless turned on (defaults write local.glide.app phoneStream -bool true): with a real iPhone's mic Apple's
    /// engine heard stutters ("for, for, for…") where Whisper hears the same audio fine, so the phone keeps Whisper.
    var phoneStreams: Bool {
        UserDefaults.standard.bool(forKey: "phoneStream") && settings.speechEngine == "apple" && Voice.phoneStreamAvailable
    }

    private func startPhoneVoice() {
        guard phoneVoice == nil, phoneStreams else { return }
        let v = Voice()
        v.silenceGap = max(0.9, settings.speed.silenceGap)
        wire(v, macMic: false)
        phoneVoice = v
        v.startPhone { [weak self] ok in
            guard let self, self.phoneVoice === v else { return }
            if ok { RemoteServer.shared.setPhoneVoice(v); return }
            self.phoneVoice = nil
            RemoteServer.shared.setStreaming(false)   // the phone goes back to sending finished sentences
        }
    }

    private func stopPhoneVoice() {
        RemoteServer.shared.setPhoneVoice(nil)
        phoneVoice?.stop(); phoneVoice = nil
    }

    private func toggleMic() {
        if !settings.macMicAllowed {
            // Someone at the Mac can't switch it back on from the bar: only Settings can.
            Log.write("refused to turn on the Mac mic: it's off in Settings")
            m.set { $0.micOn = false; $0.reply = "This Mac's microphone is off in Settings. Talk through your phone, or turn it back on in Settings." }
            return
        }
        if voice?.running == true { voice?.stop(); settings.voiceEnabled = false; m.set { $0.micOn = false } }
        else { settings.voiceEnabled = true; resume("mic turned on"); startVoice() }
        Log.write("mic \(voice?.running == true || settings.voiceEnabled ? "on" : "off") from the cloud/menu")
    }
    func toggleMicFromUI() { toggleMic() }

    private func userTookOver() {
        guard sessionActive, m.state == .thinking || m.state == .acting else { return }
        interrupt = true
        tookOver = true
        Log.write("paused: the user clicked or scrolled (took over)")
        streamTask?.cancel()
        // The user has control until they click the cloud: this Mac's mic is ignored meanwhile (so nobody in the room
        // can start it again), the phone and typing still work.
        heldByStop = true
        livePending = nil; liveDelivered = nil
        m.set { $0.state = .paused; $0.activity = ""; $0.userHasControl = true }
    }

    /// The cloud was clicked while the user had control: Glide listens again (blue).
    func handBack() {
        guard sessionActive else { return }
        heldByStop = true   // so resume() runs its whole reset
        resume("clicked the cloud")
        if voice?.running != true, settings.macMicAllowed, !phoneMicOn { settings.voiceEnabled = true; startVoice() }
        m.set { $0.state = .listening; $0.micOn = self.voice?.running == true || self.settings.voiceEnabled && self.settings.macMicAllowed }
        Log.write("user handed control back: listening")
    }

    // MARK: input

    func userInput(_ text: String, spoken: Bool, macMic: Bool = false) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, sessionActive else { return }
        m.set { $0.heard = t }
        Log.write("user (\(spoken ? "voice" : "typed")): \(t)")
        // The finished transcript of an answer Glide already took from the live words: nothing new, drop it.
        if spoken, confirmResolver == nil, CFAbsoluteTimeGetCurrent() < answeredLiveUntil, ConfirmWords.isBareAnswer(t) {
            answeredLiveUntil = 0
            Log.write("already answered from live words: \(t)")
            return
        }
        if confirmResolver != nil {
            switch ConfirmWords.classify(t) {
            case .approve:
                Log.write("confirm approved by \(spoken ? "voice" : "typing"): \(t)")
                resolveConfirm(true); return
            case .decline:
                Log.write("confirm declined by \(spoken ? "voice" : "typing"): \(t)")
                resolveConfirm(false)
                if ConfirmWords.isBareAnswer(t) { return }   // "no, send it to Dana instead" carries on below
            case .unclear:
                // "um", "uh": keep waiting. A real sentence is a new instruction: decline and follow it.
                if ConfirmWords.isFiller(t) { Log.write("confirm still waiting (filler: \(t))"); return }
                Log.write("confirm declined: the user said something else")
                resolveConfirm(false)
            }
        }
        // Instant local commands (like Freefall's stop grammar): no model round-trip, so they work mid-action.
        let cmd = t.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        if spoken, ["stop listening", "goodbye glide", "bye glide", "glide stop listening"].contains(cmd) {
            Log.write("local command: stop listening"); stopSession(); return
        }
        if spoken, ["stop", "stop it", "stop stop", "cancel", "cancel that", "never mind", "nevermind", "hold on",
                    "wait", "wait wait", "that's enough", "pause", "glide stop"].contains(cmd) {
            Log.write("local command: stop current task")
            haltTask()
            return
        }
        if heldByStop {
            if macMic, m.userHasControl {
                // Only a click on the cloud gives control back from this Mac (anyone in the room could talk).
                Log.write("ignored while the user has control: \(t)")
                return
            }
            if !spoken { resume("typed a request") }
            else if let r = t.range(of: #"^\W*(ok(ay)?\W+)?(hey\W+)?(glide|continue|resume|go on|keep going)\b\W*"#, options: [.regularExpression, .caseInsensitive]) {
                resume("said \"\(t[r].trimmingCharacters(in: .whitespaces))\"")
                let rest = String(t[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if rest.isEmpty {
                    // "Continue" / "keep going" picks the stopped task back up; just "Glide" only listens again.
                    if t.range(of: #"\b(continue|resume|go on|keep going)\b"#, options: [.regularExpression, .caseInsensitive]) != nil {
                        stopNote = "(The user stopped the task earlier and now said to carry on: continue it from where things are now.)\n"
                    } else { return }
                }
            } else {
                Log.write("ignored while stopped: \(t)")
                return
            }
        }
        // The same words heard twice (Mac mic and phone mic, or Whisper's backup request) run once.
        let nowT = CFAbsoluteTimeGetCurrent()
        // Only speech can be heard twice: typing the same request again is the user asking again.
        if spoken, nowT - lastRequest.at < 12, Self.sameWords(t, lastRequest.text)
            || Self.overlap(Self.wordSet(t), Self.wordSet(lastRequest.text)) > 0.85 && Self.wordSet(t).count >= 3 {
            Log.write("dropped duplicate request (heard twice): \(t)")
            return
        }
        // "Mmm. Good", "okay thanks": a remark, not a task (unless Glide just asked a question).
        if spoken, !dictating, RequestWords.isAcknowledgment(t), !m.reply.hasSuffix("?") {
            Log.write("just a remark, nothing to do: \(t)")
            m.set { $0.heard = t; $0.state = .listening }
            return
        }
        lastRequest = (t, nowT)
        if spoken, dictating, finishDictation(t) { return }
        // Each request carries its own sends: a "send" that was never used can't send something later.
        sendAllowance = min(3, Guardrails.sendRequests(in: t)); sendHolds = 0
        actionsThisRequest = 0; doneClaimRefused = false; openDeferred = false
        commitAllowance = min(3, commitAllowance + Guardrails.commitRequests(in: t))
        commitRetried = false; lastCommitLabel = nil
        let intent = Intent.of(t)
        // "No, I said…", "wait, I meant…": a correction. Whatever it was doing for the misheard words is dropped.
        if t.range(of: #"^\W*(no|nope|wait|i said|that's not what|i meant|i'm asking|i mean)\b"#, options: [.regularExpression, .caseInsensitive]) != nil {
            stopNote = "(The user is CORRECTING you: what you were doing was wrong. Drop it completely, including any half-done typing or clicking, and do only what they say now.)\n"
            Log.write("correction: dropping the previous plan")
        }
        noteAsk(t)
        talkOnly = intent == .chat || intent == .question
        lookOnly = intent == .screenQuestion
        // Only a hint for the UI: the model decides whether words are a question or a task. Blocking actions on a
        // regex guess is how "Why aren't you doing anything?" left every click refused.
        if intent != .task { Log.write("intent guess: \(intent) (the model decides)") }
        if !talkOnly { DispatchQueue.main.async { NotificationCenter.default.post(name: .glideTaskStarting, object: nil) } }
        saidSinceUser = []; repeatSigs = []
        // A new request: whatever Glide said for the last one is out of date, so the pill shows what's happening now.
        m.set { $0.reply = ""; $0.activity = "" }
        m.requestStartCost = m.cost
        Spending.shared.countRequest()
        let sawLive = liveDelivered
        livePending = nil
        liveDelivered = nil
        if spoken, let seen = sawLive {
            finalAfterLive = true
            Log.write("finished speaking (model already saw: \(seen))")
        }
        var forModel = t
        if spoken {
            flagLock.lock(); let live = lastLiveText; let at = lastLiveAt; lastLiveText = ""; flagLock.unlock()
            if CFAbsoluteTimeGetCurrent() - at < 20, let note = Self.heardTwoWays(live: live, final: t) {
                Log.write("speech disagrees: live \"\(live)\" vs final \"\(t)\"")
                forModel = t + note
            }
        }
        inbox.append(forModel)
        requests.append(t)
        if !spoken { DispatchQueue.main.async { self.hud.panel.resignKey(); NSApp.deactivate(); self.targetApp?.activate() } }
        if let seen = sawLive, Self.sameWords(seen, t), loopTask != nil {
            // Nothing new since the live words it's already acting on: let it carry on uninterrupted.
            return
        }
        if let seen = sawLive, loopTask != nil, stopNote == nil, Self.continues(seen, t) {
            // The step in flight was planned on all but the last word or two ("Go to deleted" → "…items"): let it
            // finish as a whole-sentence step instead of throwing it away (cost 2–3 s a request in the test course).
            // The finished words still reach the model next step, and a correction ("no", "wait") never gets here.
            stepIsPartial = false
            Log.write("finished words continue the sentence (+\(Self.wordsAdded(seen, t))): the current step carries on")
            return
        }
        if loopTask != nil {
            // New words while working: drop whatever the model was about to do and re-plan with them.
            interrupt = true
            if m.state == .thinking { streamTask?.cancel() }
        } else {
            startLoop()
        }
    }

    /// Words so far while the user is still talking. The model may start on a clearly complete first part
    /// (open an app, go to a site) without waiting for the sentence to end. Never interrupts a step in progress.
    func livePartial(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { flagLock.lock(); lastLiveText = t; lastLiveAt = CFAbsoluteTimeGetCurrent(); flagLock.unlock() }
        if sessionActive, dictating { updateDictation(t); return }
        // Waiting for an OK: Apple's live words arrive at once, Whisper can take seconds. Answer from the live words.
        if sessionActive, confirmResolver != nil {
            let a = ConfirmWords.classify(t)
            guard a != .unclear, ConfirmWords.isBareAnswer(t) else { return }
            Log.write("confirm \(a == .approve ? "approved" : "declined") by voice (live): \(t)")
            answeredLiveUntil = CFAbsoluteTimeGetCurrent() + 8
            resolveConfirm(a == .approve)
            return
        }
        // The rest of an answer already taken ("go ahead" → "go ahead and send it") isn't a new request.
        if CFAbsoluteTimeGetCurrent() < answeredLiveUntil, ConfirmWords.isBareAnswer(t) { return }
        guard sessionActive, !heldByStop, settings.actWhileTalking, m.state != .paused else { return }
        // A question or chat ("can you hear me", "who was…") is answered once they finish, never acted on early.
        if Intent.of(t) != .task, livePending == nil, liveDelivered == nil { return }
        // Only a new request clears "just answering": more words mid-answer mustn't switch the guards off.
        if loopTask == nil { talkOnly = false; lookOnly = false }
        let words = t.split(whereSeparator: { $0.isWhitespace })
        // One or two words ("go on", "can you") say nothing yet; acting on them means guessing.
        guard words.count >= 3 else { return }
        // Only bother the model when at least two more words have settled than it has already seen.
        let seen = (livePending ?? liveDelivered)?.split(whereSeparator: { $0.isWhitespace }).count ?? 0
        guard words.count >= seen + 2 || seen == 0 else { return }
        if seen == 0 { m.set { $0.reply = ""; $0.activity = "" } }   // a new request is starting: old text is stale
        livePending = t
        Log.write("user (still speaking): \(t)")
        if loopTask == nil { startLoop() }
    }

    /// How many words `final` adds after `seen`, or 99 when it doesn't start with the same words.
    static func wordsAdded(_ seen: String, _ final: String) -> Int {
        func n(_ s: String) -> [String] {
            s.lowercased().split(whereSeparator: { $0.isWhitespace }).map { $0.trimmingCharacters(in: .punctuationCharacters) }.filter { !$0.isEmpty }
        }
        let a = n(seen), b = n(final)
        guard b.count >= a.count, Array(b.prefix(a.count)) == a else { return 99 }
        return b.count - a.count
    }

    static func sameWords(_ a: String, _ b: String) -> Bool {
        func n(_ s: String) -> [String] {
            s.lowercased().split(whereSeparator: { $0.isWhitespace }).map { $0.trimmingCharacters(in: .punctuationCharacters) }.filter { !$0.isEmpty }
        }
        return n(a) == n(b)
    }

    /// Approve / Decline from a paired phone (Glide Remote): the same resolver as the pill's buttons.
    func remoteConfirm(_ ok: Bool, device: String) {
        guard confirmResolver != nil else { return }
        Log.write("confirm \(ok ? "approved" : "declined") from phone (\(device))")
        resolveConfirm(ok)
    }

    private func resolveConfirm(_ ok: Bool) {
        guard let r = confirmResolver else { return }
        confirmResolver = nil
        if ok { approvedUntil = CFAbsoluteTimeGetCurrent() + 20 }
        // Show at once that the answer was heard.
        m.set { $0.confirmText = nil; $0.reply = ""; $0.state = .acting; $0.activity = ok ? "Going ahead" : "Cancelled" }
        r(ok)
    }

    // MARK: loop

    private func startLoop() {
        loopGen += 1
        let gen = loopGen
        loopTask = Task.detached(priority: .userInitiated) { [weak self] in
            await self?.runLoop()
            await MainActor.run { [weak self] in
                // A loop cancelled by Stop can finish after a newer one has started: it must not clear the
                // newer loop's task, reset its state or start a third loop next to it.
                guard let self, self.loopGen == gen else { return }
                self.loopTask = nil
                if self.sessionActive && self.m.state != .paused && self.m.state != .error {
                    self.m.set { $0.state = self.voice?.running == true ? .listening : .idle; $0.activity = "" }
                }
                if self.sessionActive && (!self.inbox.isEmpty || self.livePending != nil) { self.startLoop() } // words that arrived as it ended
            }
        }
    }

    private func runLoop() async {
        var steps = 0
        var retriedPlain = false
        var cutOffRetries = 0
        while sessionActive, !Task.isCancelled {
            let (newWords, wasTakeover, asked, live, afterLive, stillTalking) = await MainActor.run { () -> ([String], Bool, [String], String?, Bool, Bool) in
                let w = self.inbox; self.inbox = []
                let t = self.tookOver; self.tookOver = false
                self.interrupt = false
                var l: String? = nil
                if w.isEmpty, let p = self.livePending { l = p; self.liveDelivered = p; self.liveAt = CFAbsoluteTimeGetCurrent() }
                self.livePending = nil
                // If the finished words never come (noise, error), stop treating them as unfinished after 10 s.
                if self.liveDelivered != nil, CFAbsoluteTimeGetCurrent() - self.liveAt > 10 { self.liveDelivered = nil }
                let stillTalking = w.isEmpty && self.liveDelivered != nil
                let a = !w.isEmpty && self.finalAfterLive
                if !w.isEmpty { self.finalAfterLive = false }
                return (w, t, self.requests + (self.liveDelivered.map { ["(still speaking) " + $0] } ?? []), l, a, stillTalking)
            }
            if steps == 0 && newWords.isEmpty && live == nil { return }
            stepIsPartial = stillTalking
            stepPlannedPartial = stillTalking
            let speed = settings.speed

            // 1. Look.
            let tLook = CFAbsoluteTimeGetCurrent()
            let obs = observe(speed: speed, asked: asked)
            let lookMs = Int((CFAbsoluteTimeGetCurrent() - tLook) * 1000)
            var text = ""
            if wasTakeover { text += "(The user grabbed the mouse for a moment, so things may have changed.)\n" }
            if !newWords.isEmpty, let note = stopNote { text += note; stopNote = nil }
            if !newWords.isEmpty {
                if afterLive {
                    text += "USER FINISHED SPEAKING. Whole request: \(newWords.joined(separator: " … "))\n"
                    text += "(You already saw the start of this while they were talking and may have acted on it. Don't redo anything already done; do what's left.)\n\n"
                } else {
                    text += "USER SAID: \(newWords.joined(separator: " … "))\n\n"
                }
            } else if let live {
                text += "USER IS STILL SPEAKING (unfinished, more words are coming and these may still change): \(live)\n\n"
            } else if stillTalking {
                text += "(The user is still speaking; no new words yet. Only continue harmless first steps, otherwise wait.)\n\n"
            }
            text += obs.text
            var content: [[String: Any]] = [["type": "text", "text": text]]
            if let jpg = obs.jpeg {
                content.append(["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(jpg.base64EncodedString())"]])
            }
            stripOldScreenshots()
            history.append(["role": "user", "content": content])
            trimHistory()

            // 2. Think, acting on each tool call the moment it has streamed in.
            // While they're still talking it's listening, not "Thinking": only the finished words get a real turn.
            m.set { $0.state = stillTalking ? .listening : .thinking }
            let runner = ActionRunner(agent: self)
            ActionRunner.queue.sync { self.resetBatch() }
            let parser = SSEToolParser()
            let t0 = CFAbsoluteTimeGetCurrent()
            var firstAt: CFAbsoluteTime = 0
            var replyBuf = ""
            parser.onText = { [weak self] chunk in
                if firstAt == 0 { firstAt = CFAbsoluteTimeGetCurrent() }
                replyBuf += chunk // shown at the end of the step only if it's the answer (no tools) and not a repeat
            }
            parser.onToolCall = { call in
                if firstAt == 0 { firstAt = CFAbsoluteTimeGetCurrent() }
                runner.enqueue(call)
            }
            var body = requestBody(speed: speed)
            if let dir = ProcessInfo.processInfo.environment["GLIDE_DUMP_DIR"], // replay steps against other models
               let data = try? JSONSerialization.data(withJSONObject: body) {
                try? data.write(to: URL(fileURLWithPath: dir).appendingPathComponent(String(format: "step-%.3f.json", CFAbsoluteTimeGetCurrent())))
            }
            if retriedPlain { body["reasoning"] = nil; body["parallel_tool_calls"] = nil }
            let key = settings.apiKey
            let task = Task { try await self.client.stream(body: body, key: key, parser: parser) }
            streamTask = task
            // A call that sends nothing for 8 s has stalled (test course: one sat silent past 15 s): drop it and
            // ask again, which the cut-off retry below does. A slow model still streams its thinking, so it's kept.
            let watchdog = Task {
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                if !Task.isCancelled, !parser.sawData { Log.write("model sent nothing for 8 s: asking again"); task.cancel() }
            }
            defer { watchdog.cancel() }
            var failure: Error?
            do { try await task.value } catch { failure = error }
            streamTask = nil
            parser.flushAll()
            await runner.drain()
            let res = parser.result
            if firstAt > 0 { let ms = Int((firstAt - t0) * 1000); m.set { $0.lastStepMs = ms } }
            Log.write("timing: settle \(lastSettleMs) ms, look \(lookMs) ms, model+act \(Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)) ms")
            Log.write("step \(steps): first output \(firstAt > 0 ? Int((firstAt - t0) * 1000) : -1) ms, total \(Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)) ms, tools \(res.toolCalls.map { "\($0.name)\($0.arguments)" }), text \"\(res.text.prefix(120))\", cost \(res.cost), tokens \(res.promptTokens)/\(res.completionTokens)\(failure.map { ", error: \($0.localizedDescription)" } ?? "")")
            for c in res.toolCalls { Log.write("   \(c.name) -> \(runner.result(for: c.id))") }

            // 3. Remember what happened (tool calls must be paired with results).
            if !res.text.isEmpty || !res.toolCalls.isEmpty {
                var asst: [String: Any] = ["role": "assistant", "content": res.text]
                if !res.toolCalls.isEmpty {
                    asst["tool_calls"] = res.toolCalls.map {
                        ["id": $0.id, "type": "function", "function": ["name": $0.name, "arguments": $0.arguments]] as [String: Any]
                    }
                }
                history.append(asst)
                // Loop breaker: the same actions three turns running means it isn't working.
                // Compare what the actions do, not how they're written (argument order, element ids, replace flags).
                let sig = res.toolCalls.map { c -> String in
                    var a = (try? JSONSerialization.jsonObject(with: Data(c.arguments.utf8))) as? [String: Any] ?? [:]
                    for k in ["element", "replace", "submit", "continues"] { a[k] = nil }
                    // A click two pixels off is the same click (test course: 8 clicks on one dead table cell).
                    for k in ["x", "y"] { if let v = (a[k] as? NSNumber)?.doubleValue { a[k] = Int((v / 25).rounded()) } }
                    let d = (try? JSONSerialization.data(withJSONObject: a, options: [.sortedKeys])) ?? Data()
                    return c.name + (String(data: d, encoding: .utf8) ?? "")
                }.sorted().joined(separator: "|")
                // Waits don't count: "return, wait, return, wait" is the same thing three times.
                if !sig.hasPrefix("wait") { repeatSigs.append(sig); if repeatSigs.count > 5 { repeatSigs.removeFirst() } }
                let same = repeatSigs.reversed().prefix { $0 == sig }.count
                let looping = same == 3 && !sig.isEmpty && !sig.hasPrefix("wait")
                if same >= 5 && !sig.hasPrefix("wait") {
                    // Still repeating after being told: stop rather than hammer the screen.
                    for c in res.toolCalls { history.append(["role": "tool", "tool_call_id": c.id, "content": runner.result(for: c.id)]) }
                    repeatSigs.removeAll()
                    let msg = "I kept trying the same thing and it didn't work, so I stopped. Tell me what to try."
                    Log.write("ended: same actions 5 times: \(sig.prefix(120))")
                    noteSaid(msg); m.set { $0.reply = msg; $0.state = .idle }; speak(msg)
                    return
                }
                for (i, c) in res.toolCalls.enumerated() {
                    var r = runner.result(for: c.id)
                    if looping && i == res.toolCalls.count - 1 {
                        r += "\nSTOP REPEATING: you have done exactly this 3 times and it isn't working. Look closely at what the screen shows, then try a different way (e.g. click the on-screen buttons, make sure the right app/field is focused) or tell the user what's wrong."
                        Log.write("loop breaker fired: \(sig.prefix(120))")
                    }
                    history.append(["role": "tool", "tool_call_id": c.id, "content": r])
                }
            }
            if res.cost > 0 { m.set { $0.cost += res.cost }; Spending.shared.add(res.cost, model: settings.model, kind: .ai) }
            if !res.text.isEmpty && res.toolCalls.isEmpty && !stepIsPartial {
                if let why = repeatReason(res.text) { Log.write("   text kept quiet (\(why))") }
                else { noteSaid(res.text); let t = res.text; m.set { $0.reply = t }; speak(res.text) }
            }

            // A call cut off by a race (not by the user's stop) mustn't end the task: look again with the same words.
            // The user grabbing the mouse cancels the stream too, but that is a pause, not a race: no retry then.
            let tookOverNow = await MainActor.run { self.m.state == .paused }
            if let failure, failure is CancellationError || (failure as? URLError)?.code == .cancelled,
               res.toolCalls.isEmpty, !Task.isCancelled, sessionActive, cutOffRetries < 3, !tookOverNow {
                cutOffRetries += 1
                if history.last?["role"] as? String == "user" { history.removeLast() }
                if !newWords.isEmpty { await MainActor.run { self.inbox.insert(contentsOf: newWords, at: 0) } }
                Log.write("step was cut off; looking again")
                continue
            }
            cutOffRetries = 0
            if let failure, !(failure is CancellationError), (failure as? URLError)?.code != .cancelled {
                let msg = failure.localizedDescription
                if !retriedPlain, msg.contains("400") || msg.lowercased().contains("reasoning") || msg.lowercased().contains("parameter") {
                    retriedPlain = true
                    if history.last?["role"] as? String == "user" { history.removeLast() }
                    await MainActor.run { self.inbox.insert(contentsOf: newWords, at: 0) }
                    continue
                }
                m.set { $0.state = .error; $0.reply = msg }
                return
            }
            if !sessionActive { return }
            if sendHolds >= 2 {
                // It keeps reaching for Return the user didn't allow: stop and say where things stand.
                sendHolds = 0
                let msg = "It's typed in the box. Say “send” when you want it sent."
                Log.write("ended: Return held twice")
                noteSaid(msg); m.set { $0.reply = msg; $0.state = .idle }; speak(msg)
                return
            }
            let paused = await MainActor.run { self.m.state == .paused }
            if paused { return }
            let pendingWords = await MainActor.run { !self.inbox.isEmpty || self.livePending != nil }
            if (runner.finished || res.toolCalls.isEmpty) && !pendingWords { return }

            steps += 1
            if steps >= 150 { m.set { $0.reply = "Stopped after 150 steps. Tell me how to continue." }; return }

            // 4. Let the screen settle before looking again.
            m.set { $0.state = .acting }
            let tSettle = CFAbsoluteTimeGetCurrent()
            let selfWaiting: Set<String> = ["type", "dictate", "open_app", "open_url", "say", "draw", "clear_drawings", "remember", "learn", "forget", "wait", "find_text", "lookup_contact"]
            if res.toolCalls.allSatisfy({ selfWaiting.contains($0.name) }) {
                await capture.waitForSettle(min: 0.03, quiet: 0.05, max: 0.25)   // these already waited for the screen
            } else {
                await capture.waitForSettle(min: speed.minSettle, quiet: speed.quietWindow, max: speed.maxSettle)
            }
            lastSettleMs = Int((CFAbsoluteTimeGetCurrent() - tSettle) * 1000)
        }
    }

    /// Claude models cache the (large, unchanging) instructions and tools between steps: cheaper and quicker.
    private func systemMessage() -> [String: Any] {
        let text = Prompt.system + "\n\n" + Memory.shared.promptBlock
        guard settings.model.hasPrefix("anthropic/") else { return ["role": "system", "content": text] }
        return ["role": "system", "content": [["type": "text", "text": text, "cache_control": ["type": "ephemeral"]]]]
    }

    /// Gemini: Google's Vertex route measured ~1.4 s to first action vs ~3.4 s on the default route (Dec 2026).
    private var providerPrefs: [String: Any] {
        if settings.model.hasPrefix("google/") {
            let order: [String] = ["google-vertex", "google-ai-studio"]
            return ["order": order, "allow_fallbacks": true]
        }
        return ["sort": "latency"]
    }

    private func requestBody(speed: SpeedMode) -> [String: Any] {
        [
            "model": settings.model,
            "messages": [systemMessage()] + history,
            "tools": Prompt.tools,
            "tool_choice": "auto",
            "parallel_tool_calls": true,
            "stream": true,
            "max_tokens": 2000,
            "reasoning": ["effort": speed.reasoningEffort, "exclude": true],
            "usage": ["include": true],
            "provider": providerPrefs,
        ]
    }

    private func stripOldScreenshots() {
        for i in history.indices {
            guard history[i]["role"] as? String == "user", var parts = history[i]["content"] as? [[String: Any]] else { continue }
            if parts.contains(where: { $0["type"] as? String == "image_url" }) {
                parts.removeAll { $0["type"] as? String == "image_url" }
                // Old element lists are stale and long: keep only what the user said.
                if let t = parts.first?["text"] as? String, let r = t.range(of: "\n\nSCREEN") ?? t.range(of: "SCREEN") {
                    parts[0]["text"] = String(t[..<r.lowerBound]) + "[older screen state removed]"
                }
                history[i]["content"] = parts
            }
        }
    }

    private func trimHistory() {
        let maxMessages = 40
        guard history.count > maxMessages else { return }
        var cut = history.count - maxMessages
        while cut < history.count, history[cut]["role"] as? String != "user" { cut += 1 }
        if cut < history.count { history.removeFirst(cut) }
    }

    // MARK: observing

    private struct Observation { let jpeg: Data?; let text: String }

    private func observe(speed: SpeedMode, asked requests: [String]) -> Observation {
        let target = targetApp
        var scan = ax.scan(app: target, budget: speed.axBudget, visible: capture.displayBounds)
        if openedSinceLook {
            // Just opened something: wait until its controls stop appearing, so nothing has to be guessed.
            openedSinceLook = false
            for _ in 0..<4 {
                usleep(220_000)
                let again = ax.scan(app: target, budget: speed.axBudget, visible: capture.displayBounds)
                let grew = again.elements.count > scan.elements.count
                scan = again
                if !grew { break }
            }
        }
        let jpeg = capture.latestJPEG(quality: speed.jpegQuality)
        ActionRunner.queue.sync {
            self.expectedPID = target?.processIdentifier ?? 0
            self.expectedName = target?.localizedName ?? "the app"
        }
        let key = AppMemory.key(app: scan.app, url: scan.url)
        appKey = key
        Log.write("observe: app=\(scan.app) window=\"\(scan.window)\" elements=\(scan.elements.count) roots=\(scan.roots) visited=\(scan.visited) jpeg=\((jpeg?.count ?? 0) / 1024)KB quiet=\(Int(capture.quietFor * 1000))ms")
        capture.grid = settings.model.hasPrefix("google/")
        let img = capture.imageSize
        let cur = capture.toImage(overlay.agentCursor ?? Input.cursor)
        let f = DateFormatter(); f.dateFormat = "EEE d MMM yyyy, HH:mm:ss"
        var s = "SCREEN at \(f.string(from: Date()))\n"
        if jpeg != nil {
            s += capture.grid
                ? "Screenshot attached. All positions (element centers, cursor, text boxes, and every x,y you give) use a 0–1000 grid over the screenshot: x 0 = left edge, 1000 = right edge; y 0 = top, 1000 = bottom. Sizes (width, height, radius) use the same grid.\n"
                : "Screenshot attached: \(Int(img.width))x\(Int(img.height)) px. All x,y you use are in these pixels.\n"
        } else {
            s += "No screenshot available (Screen Recording permission missing?). Rely on the element list.\n"
        }
        s += "Cursor: \(Int(cur.x)),\(Int(cur.y))\n"
        s += "Frontmost app: \(scan.app)\(scan.window.isEmpty ? "" : " — window \"\(scan.window)\"")\(scan.url.map { " — address \($0.prefix(120))" } ?? "")\n"
        lastWindowTitle = scan.window; lastURL = scan.url
        if ChromeProfiles.isChrome(scan.app) {
            let names = ChromeProfiles.list().map { "\"\($0.name)\"" }
            if names.count > 1 {
                s += "Chrome profiles (accounts): \(names.joined(separator: ", ")). The window title ends with the one in use. To use another, call open_app with name \"Google Chrome\" and that profile; never pick a profile by its picture.\n"
            }
            if scan.window == "Who's using Chrome?" {
                s += "Chrome's profile picker is open. Don't click in it: call open_app with the profile the user named. If they didn't clearly name one of the profiles above, ask which one with `say` and call `done`.\n"
            }
        }
        if scan.app != "?" { s += AppMemory.shared.block(key) }
        if scan.elements.isEmpty {
            s += "Clickable elements: none found (use x,y from the screenshot).\n"
        } else {
            s += "Clickable elements [id] role \"label\" @center x,y (w×h):\n"
            for e in scan.elements {
                let r = capture.toImage(e.frame)
                s += "[\(e.id)] \(e.role) \"\(e.label)\" @\(Int(r.midX)),\(Int(r.midY)) (\(Int(r.width))×\(Int(r.height)))\n"
            }
            if scan.truncated { s += "(list cut short; more items exist)\n" }
        }
        let ds = runnerDrawingsSummary()
        s += ds.isEmpty ? "Your drawings on screen: none\n" : "Your drawings on screen (invisible in the screenshot):\n\(ds)\n"
        if requests.count > 1 {
            s += "Earlier requests this session, oldest first (context only: they are finished unless the newest words carry on with them): " + requests.dropLast().suffix(6).map { "\"\($0)\"" }.joined(separator: "; ") + "\n"
        }
        return Observation(jpeg: jpeg, text: s)
    }

    private func runnerDrawingsSummary() -> String {
        ActionRunner.queue.sync { drawings.values.sorted { $0.id < $1.id }.map { "- " + $0.summary }.joined(separator: "\n") }
    }

    // MARK: carrying on after a pop-up

    /// A click opened a menu or dialog and the model already named the next thing to click in the same turn
    /// ("⋯ More actions" then "Assign technician…", the way an app note describes it). Instead of a whole new look
    /// (~2 s), read the new screen's controls and click the one with exactly that name, if there is just one.
    /// Every check on the click still runs. Returns the call aimed at the new element, or nil to stop and look.
    func carryOn(_ call: ToolCall) -> ToolCall? {
        guard call.name == "click", var a = Optional(call.args), let want = a["target"] as? String else { return nil }
        func norm(_ s: String) -> String {
            s.lowercased().replacingOccurrences(of: "…", with: "").replacingOccurrences(of: "...", with: "")
                .trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        }
        let w = norm(want)
        guard w.count >= 3 else { return nil }
        usleep(90_000)   // let the menu finish drawing
        let scan = ax.scan(app: targetApp, budget: settings.speed.axBudget, visible: capture.displayBounds)
        idsStale = true
        var hits = scan.elements.filter { norm($0.label) == w }
        if hits.isEmpty, w.count >= 4 { hits = scan.elements.filter { norm($0.label).hasPrefix(w + " ") } }   // "Maria Lopez 5 open jobs"
        guard hits.count == 1, let e = hits.first else {
            Log.write("   carry-on: \(hits.count) controls named “\(want.prefix(40))” on the new screen: looking again")
            return nil
        }
        a["element"] = e.id; a["x"] = nil; a["y"] = nil
        guard let d = try? JSONSerialization.data(withJSONObject: a), let json = String(data: d, encoding: .utf8) else { return nil }
        Log.write("   carry-on: clicked “\(e.label.prefix(40))” on the new screen without a new look")
        batchAbort = false; popupOpened = false
        return ToolCall(id: call.id, name: call.name, arguments: json)
    }

    // MARK: actions (run on ActionRunner.queue)

    private static let sensitive = try! NSRegularExpression(
        pattern: #"\b(send|delete|remove|erase|trash|pay|payment|buy|purchase|place order|order now|checkout|check out|transfer|submit|publish|post|tweet|empty|sign out|log out|unsubscribe|uninstall|push|deploy|merge|commit|release|ship)\b"#,
        options: [.caseInsensitive])

    private func isSensitive(_ s: String?) -> Bool {
        guard let s, !s.isEmpty else { return false }
        return Self.sensitive.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    private var recentlyApproved: Bool { CFAbsoluteTimeGetCurrent() < approvedUntil }

    /// Blocks the action queue until you approve or decline (or 60 s pass).
    func askConfirm(_ what: String) -> Bool {
        if recentlyApproved { return true }
        Log.write("confirm asked: \(what)")
        let sem = DispatchSemaphore(value: 0)
        var answer = false
        DispatchQueue.main.async {
            self.confirmResolver = { ok in answer = ok; sem.signal() }
            self.m.set { $0.state = .confirming; $0.confirmText = what; $0.reply = ""; $0.heard = "" }
            NSSound(named: "Tink")?.play()
        }
        if sem.wait(timeout: .now() + 60) == .timedOut {
            Log.write("confirm timed out: declined")
            DispatchQueue.main.async { self.resolveConfirm(false) }
            return false
        }
        return answer
    }

    var shouldSkip: Bool { interrupt || !sessionActive }

    /// True if, since the words the model is acting on, the user has started correcting themselves.
    private func correctedSinceSeen() -> Bool {
        guard stepIsPartial else { return false }
        let (seen, now) = DispatchQueue.main.sync { (self.liveDelivered ?? "", self.livePending ?? self.inbox.last ?? "") }
        guard now.count > seen.count, now.lowercased().hasPrefix(seen.lowercased().prefix(max(0, seen.count - 3))) else { return false }
        let newWords = String(now.dropFirst(seen.count)).lowercased()
        let markers = ["no ", "no,", "not ", "sorry", "actually", "wait", "instead", "i meant", "i mean", "scratch that", "never mind", "cancel"]
        return markers.contains { newWords.contains($0) } || newWords.hasSuffix(" no")
    }

    /// Live call: the finished words carry on from the live words it already acted on (no "no", "wait",
    /// "actually"...), so the step in flight stays valid and the new words simply come next.
    static func continues(_ seen: String, _ now: String) -> Bool {
        let norm = { (s: String) in s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty } }
        let a = norm(seen), b = norm(now)
        guard b.count >= a.count, !a.isEmpty else { return false }
        // The last live word is often cut off or misheard ("deleted" → "deleted items"): compare all but it.
        let keep = max(0, a.count - 1)
        guard Array(b.prefix(keep)) == Array(a.prefix(keep)) else { return false }
        let added = " " + b.dropFirst(keep).joined(separator: " ") + " "
        let markers = [" no ", " not ", " sorry ", " actually ", " wait ", " instead ", " i meant ", " i mean ", " scratch that ", " never mind ", " cancel ", " stop ", " undo "]
        return !markers.contains { added.contains($0) }
    }

    /// The thing to click was already named in what the user said ("…the Email List button…").
    static func targetSaid(_ target: String, in heard: String) -> Bool {
        let skip: Set<String> = ["the", "button", "link", "tab", "icon", "row", "card", "for", "and", "checkbox", "field", "menu", "item"]
        let words = target.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count >= 3 && !skip.contains($0) }
        guard !words.isEmpty else { return false }
        let h = heard.lowercased()
        return words.allSatisfy { h.contains($0) || ($0.count >= 5 && h.contains(String($0.prefix($0.count - 1)))) }
    }

    /// Text to type was said in full and more words came after it, so they've moved on ("search Verizon and open
    /// it" may type "Verizon"; "type holiday ice" waits: "…melt special" may follow).
    static func textFinished(_ text: String, in heard: String) -> Bool {
        let norm = { (s: String) in s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty } }
        let t = norm(text), h = norm(heard)
        guard !t.isEmpty, t.count <= h.count - 1 else { return false }
        for i in 0...(h.count - t.count) where Array(h[i..<(i + t.count)]) == t {
            if h.count - (i + t.count) >= 1 { return true }
        }
        return false
    }

    /// Shortcuts that only move around (new tab, address bar, find, arrows, Tab, Esc): fine mid-sentence. Return,
    /// delete and closing or quitting wait for the finished words.
    static func safeLiveKey(_ keys: String) -> Bool {
        let k = Guardrails.canonicalKeys(keys)
        return ["cmd+t", "cmd+l", "cmd+f", "tab", "shift+tab", "escape", "esc", "up", "down", "left", "right", "pageup", "pagedown",
                "cmd+1", "cmd+2", "cmd+3", "cmd+4", "cmd+5", "cmd+6", "cmd+7", "cmd+8", "cmd+9", "ctrl+tab", "ctrl+shift+tab"].contains(k)
    }

    func execute(_ call: ToolCall) -> (result: String, finished: Bool) {
        if ["open_app", "open_url", "click", "type", "key"].contains(call.name), correctedSinceSeen() {
            batchAbort = true
            Log.write("dropped stale \(call.name): user corrected themselves")
            return ("skipped: the user just corrected themselves; look at their newest words", false)
        }
        // While they're still talking, clicks on a listed element and scrolling may start (like Skydive): the
        // accessibility tree confirms what the element is, and Send/Delete/Save-type clicks are still held below.
        // Typing, keys, drags and clicks by raw position wait for the whole sentence: half a sentence is a guess.
        let heard = liveDelivered ?? ""
        let partialOK = call.name == "scroll" || (call.name == "click" && call.args["element"] != nil)
            || (call.name == "click" && Self.targetSaid(call.args["target"] as? String ?? "", in: heard))
            || (call.name == "type" && Self.textFinished(call.args["text"] as? String ?? "", in: heard))
            || (call.name == "key" && Self.safeLiveKey(call.args["keys"] as? String ?? ""))
        if stepIsPartial, ["click", "type", "key", "drag", "scroll", "move"].contains(call.name), !partialOK {
            Log.write("held mid-sentence: \(call.name) (the user is still speaking)")
            return ("NOT done yet: the user is still speaking and their words don't settle this yet. Click what they have named, type words only once more words came after them, and wait for the rest; their next words come in a moment.", true)
        }
        let a = call.args
        let speed = settings.speed
        Input.glideSpeed = settings.mouseSpeed
        let glide = -1.0 // distance-based, always visible
        func num(_ k: String) -> CGFloat? {
            var raw: Double?
            if let x = a[k] as? Double { raw = x }
            else if let i = a[k] as? Int { raw = Double(i) }
            else if let s = a[k] as? String { raw = Double(s) }
            // "nan", "inf" or 1e300 from the model would trap in the Int(...) conversions below: treat it as missing.
            guard let v = raw, v.isFinite, abs(v) <= 1_000_000 else { return nil }
            return CGFloat(v)
        }
        func point(_ xk: String = "x", _ yk: String = "y") -> CGPoint? {
            guard let x = num(xk), let y = num(yk) else { return nil }
            return capture.toGlobal(CGPoint(x: x, y: y))
        }
        func target() -> (CGPoint, String?)? {
            if let id = num("element").map({ Int($0) }), let e = ax.lastElements[id] {
                return (CGPoint(x: e.frame.midX, y: e.frame.midY), e.label)
            }
            if let p = point() { return (p, nil) }
            return nil
        }
        func act(_ label: String) { m.set { $0.state = .acting; $0.activity = label } }
        func avoidHUD(_ p: CGPoint) { if hud.globalFrame.insetBy(dx: -6, dy: -6).contains(p) { hud.setClickThrough(true); usleep(20_000) } }
        /// Glide's own cursor flies there, rings, and the click happens (your pointer is only borrowed for that instant).
        @discardableResult
        func pointAndClick(_ p: CGPoint, button: CGMouseButton = .left, count: Int = 1, flags: CGEventFlags = []) -> Bool {
            overlay.flyCursor(to: p)
            // Stop pressed while the cursor was flying there: don't press.
            if interrupt { return false }
            overlay.clickRing(at: p)
            Input.click(at: p, button: button, count: count, flags: flags, glide: glide)
            return true
        }

        switch call.name {
        case "click":
            ensureTargetFocused()
            guard var (p, label0) = target() else { return ("error: give element or x,y", false) }
            let want = (a["target"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let byElement = num("element").flatMap { ax.lastElements[Int($0)] } != nil
            if !byElement, !want.isEmpty, let snap = snapToElement(want, near: p) {
                // Clicking by position: land on the centre of the control that carries the words it meant.
                if hypot(snap.point.x - p.x, snap.point.y - p.y) > 2 { Log.write("   click snapped to element “\(snap.label)”") }
                p = snap.point; label0 = snap.label
            }
            var label = label0 ?? ax.labelAt(p)
            var readOffScreen = false
            if label == nil, let img = capture.latestCGImage() {
                // No accessibility label (web apps often have none): read the button's words off the screen,
                // so a Send or Save button can never slip past the checks below.
                let px = CGPoint(x: (p.x - capture.displayBounds.minX) * capture.scale, y: (p.y - capture.displayBounds.minY) * capture.scale)
                label = TextFinder.near(px, in: img, scale: capture.scale)
                readOffScreen = label != nil
                if let l = label { Log.write("   click label read from screen: \"\(l)\"") }
            }
            // Only words read off the screen at that very spot are trusted here: accessibility often reports a
            // parent (the page title) for empty fields, which would refuse a perfectly good click.
            if !byElement, readOffScreen, !want.isEmpty, TargetMatch.matches(target: want, label: label) == false {
                // The spot shows other words than the ones it meant: find them on screen instead of misclicking.
                switch locateText(want, near: p) {
                case .near(let q, let text):
                    Log.write("   click moved to the words “\(text.prefix(40))” (spot showed “\(label ?? "")”)")
                    p = q; label = text
                case .far(let q):
                    let ip = capture.toImage(q)
                    batchAbort = true
                    Log.write("MISCLICK avoided: aimed at “\(want)” but the spot shows “\(label ?? "")”")
                    return ("NOT clicked: that spot shows \"\(label ?? "")\", not \"\(want)\". \"\(want)\" is at \(Int(ip.x)),\(Int(ip.y)). Look again and click the right place (use the element id when it's listed).", false)
                case .none:
                    break   // an icon or unlabelled control: trust the position
                }
            }
            if let why = clickForbidden(at: p, label: label) {
                batchAbort = true
                Log.write("GUARD refused click “\(label ?? "")”: \(why)")
                return ("NOT clicked: \(why)", false)
            }
            let sendWords = typedSinceClick ? #"^\W*(send|send now|send message|reply|post|tweet)\W*$"# : #"^\W*(send|send now|send message|post|tweet)\W*$"#
            if let l = label, l.count <= 30, l.range(of: sendWords, options: [.regularExpression, .caseInsensitive]) != nil,
               sendAllowance <= 0 {
                // A Send button sends just like Return: only after the user says "send".
                sendHolds += 1
                Log.write("GUARD held Send click “\(l)”: the user hasn't said to send")
                return ("NOT clicked: \"\(l)\" sends the message, and the user hasn't said to send. Leave it and wait for them to say \"send\".", true)
            }
            if let l = label, l.range(of: sendWords, options: [.regularExpression, .caseInsensitive]) != nil, sendAllowance > 0, !stepIsPartial {
                if !askConfirm("Send it?") { return ("The user said NO. Do not send it.", true) }
                sendAllowance -= 1
            } else if isSensitive(label) && !recentlyApproved {
                if stepIsPartial {
                    Log.write("refused mid-sentence: click “\(label ?? "")”")
                    return ("NOT clicked: \"\(label ?? "")\" needs the user's OK, and they are still speaking. Wait until they finish.", true)
                }
                if !askConfirm("Click “\(label ?? "this")”?") { return ("The user said NO to clicking \"\(label ?? "")\". Do not do it; ask what they want instead.", true) }
            } else if Guardrails.matches(Guardrails.commitLabels, label), (label?.count ?? 99) <= 40, !recentlyApproved {
                // Save / Submit / Create / Add: filling a form is fine, committing it is the user's call.
                let retry = !stepIsPartial && commitAllowance <= 0 && !commitRetried && lastCommitLabel != nil
                    && lastCommitLabel == label && ax.lastElements.values.contains { $0.label == label }
                if retry {
                    // The last click on this same button didn't go through (the form is still open, e.g. a field was
                    // missing): one more try, once per request.
                    commitRetried = true; commitAllowance += 1
                    Log.write("   “\(label ?? "")” is still on screen, so the last click on it didn't go through: one more try")
                }
                if stepIsPartial || commitAllowance <= 0 {
                    Log.write("GUARD held commit click “\(label ?? "")” (user hasn't asked to save/submit)")
                    return ("NOT clicked: \"\(label ?? "")\" saves/submits/creates, and the user hasn't told you to do that yet. They are probably still giving details. Leave the form open exactly as it is, say nothing, and wait. Click it only after they say save / submit / create / done.", true)
                }
                commitAllowance -= 1
                lastCommitLabel = label
            }
            if shouldSkip { return ("skipped: interrupted by the user", false) }
            if let prompt = systemPrompt(at: p) {
                batchAbort = true
                Log.write("refused click on system prompt (\(prompt)) “\(label ?? "")”")
                return ("NOT clicked: that's a macOS permission/security prompt. Glide never answers those; only the user may. Tell them in a few words and carry on without it.", false)
            }
            if let owner = appWindowOwner(at: p), owner.pid != expectedPID, expectedPID != 0 {
                batchAbort = true
                return ("NOT clicked: that spot is covered by a \(owner.name) window, not \(expectedName). Bring \(expectedName) forward (open_app) or pick a visible spot.", false)
            }
            let button: CGMouseButton = (a["button"] as? String) == "right" ? .right : .left
            let count = Int(num("clicks") ?? 1)
            var flags: CGEventFlags = []
            for mod in (a["modifiers"] as? [String]) ?? [] {
                switch mod.lowercased() {
                case "cmd", "command": flags.insert(.maskCommand)
                case "shift": flags.insert(.maskShift)
                case "alt", "option": flags.insert(.maskAlternate)
                case "ctrl", "control": flags.insert(.maskControl)
                default: break
                }
            }
            act("Clicking \(label.map { "“\($0.prefix(30))”" } ?? "")")
            if ax.coveredByPopup(p, pid: expectedPID) {
                // Esc closes only the pop-up (autofill, suggestions); the page underneath doesn't get it.
                Input.key("escape")
                usleep(120_000)
                Log.write("   a pop-up covered the click spot: pressed Esc to close it first")
                // Still there: click anyway (never block a click on a guess).
            }
            avoidHUD(p)
            let before = capture.signature()
            guard pointAndClick(p, button: button, count: count, flags: flags) else { return ("skipped: interrupted by the user", false) }
            hud.setClickThrough(false)
            var changeNote = ""
            if let before {
                // A new page, window, menu or pop-up: anything else queued in this turn was planned for the old
                // screen, so stop here and look (this is what made it click blind after Send).
                let t0 = CFAbsoluteTimeGetCurrent()
                var changed = 0.0
                while CFAbsoluteTimeGetCurrent() - t0 < 0.3 {
                    usleep(50_000)
                    if let now = capture.signature() { changed = max(changed, ScreenCapture.change(before, now)) }
                    if changed > 0.1 { break }
                }
                let role = num("element").flatMap { ax.lastElements[Int($0)]?.role } ?? ""
                if changed < 0.002, !["TextField", "TextArea", "ComboBox", "SearchField", "CheckBox", "RadioButton", "PopUpButton"].contains(role) {
                    // Nothing on screen moved: probably not clickable (a plain table cell, a label).
                    changeNote = ". Nothing on screen changed after this click: it may not be clickable. Don't click it again; find another way (a search box, a menu, the item's own page or button)"
                }
                if changed > 0.01, changed <= 0.1 { idsStale = true }   // something moved: go by names from here
                if changed > 0.1 {
                    batchAbort = true; popupOpened = true
                    changeNote = ". The screen changed (new page, window or pop-up), so Glide stopped this turn here: look at the new screen before doing anything else"
                }
            }
            if expectedPID != 0, frontPID != expectedPID, frontPID != ProcessInfo.processInfo.processIdentifier {
                // The click switched apps (Dock, another window...): stop and look before typing anywhere.
                usleep(120_000)
                batchAbort = true
                expectedPID = frontPID
                expectedName = NSWorkspace.shared.frontmostApplication?.localizedName ?? "the app"
            }
            let ip = capture.toImage(p)
            typedSinceClick = false
            return ("clicked \(Int(ip.x)),\(Int(ip.y))\(label.map { " on \"\($0.prefix(40))\"" } ?? "")" + changeNote, false)

        case "move":
            guard let (p, _) = target() else { return ("error: give element or x,y", false) }
            overlay.flyCursor(to: p)
            Input.move(to: p, duration: 0)   // hovering needs the real pointer to stay there
            return ("moved", false)

        case "drag":
            ensureTargetFocused()
            guard let p1 = point("x", "y"), let p2 = point("to_x", "to_y") else { return ("error: need x,y,to_x,to_y", false) }
            let dropOn = ax.labelAt(p2) ?? ""
            if dropOn.lowercased().contains("trash") || dropOn.lowercased().contains("bin") {
                batchAbort = true
                return ("NOT dragged: dropping onto the Trash deletes. Ask the user to do it.", false)
            }
            if let why = clickForbidden(at: p1, label: ax.labelAt(p1)) ?? clickForbidden(at: p2, label: dropOn) {
                batchAbort = true
                return ("NOT dragged: \(why)", false)
            }
            act("Dragging")
            avoidHUD(p1); avoidHUD(p2)
            overlay.flyCursor(to: p1)
            overlay.glideCursor(to: p2, duration: Input.dragTime(from: p1, to: p2) + 0.07)
            Input.drag(from: p1, to: p2, glide: glide)
            hud.setClickThrough(false)
            return ("dragged", false)

        case "scroll":
            ensureTargetFocused()
            let p = target()?.0 ?? capture.toGlobal(CGPoint(x: capture.unitSize.width / 2, y: capture.unitSize.height / 2))
            let dy = Int(num("dy") ?? 0), dx = Int(num("dx") ?? 0)
            act("Scrolling")
            overlay.flyCursor(to: p)
            Input.scroll(at: p, dx: dx, dy: dy, glide: glide)
            return ("scrolled dx=\(dx) dy=\(dy)", false)

        case "type":
            ensureTargetFocused()
            if let why = typingTheRequest(a["text"] as? String ?? "") {
                batchAbort = true
                Log.write("GUARD refused typing the request into a web search: \(why)")
                return ("NOT typed: \(why)", false)
            }
            if let id = num("element").map({ Int($0) }), let e = ax.lastElements[id], e.role == "PopUpButton" {
                // A dropdown: open it, find the option in its menu and move to it with the arrow keys (or type its name).
                let want = (a["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !want.isEmpty, want.count <= 60, !want.contains("\n") else { return ("error: give the option's name as text", false) }
                let p = CGPoint(x: e.frame.midX, y: e.frame.midY)
                avoidHUD(p)
                let popEl = ax.popUpAt(p)
                pointAndClick(p)
                hud.setClickThrough(false)
                var pick = AXScanner.MenuPick.noMenu
                for _ in 0..<8 {   // the menu takes a moment to open
                    usleep(100_000)
                    pick = ax.pickMenuItem(pid: expectedPID, popup: popEl, want: want)
                    if case .noMenu = pick { continue }
                    break
                }
                switch pick {
                case .found(let title, let move):
                    for _ in 0..<min(abs(move), 60) { Input.key(move > 0 ? "down" : "up"); usleep(25_000) }
                    Input.key("return")
                    Log.write("   dropdown: moved \(move) to “\(title)”")
                case .noMatch(let options):
                    Input.key("escape")   // leave it as it was
                    Log.write("   dropdown: no option matches “\(want)”")
                    batchAbort = true   // never go on to Save/Create with a field left wrong
                    return ("NOT picked: the \"\(e.label)\" dropdown has no option like \"\(want)\". Its options are: \(options.prefix(30).map { "\"\($0)\"" }.joined(separator: ", ")). Pick the one that means what the user said (type its exact text), or ask if none does.", false)
                case .noMenu:
                    // No readable menu: type the name, the menu jumps to it.
                    Input.type(String(want.prefix(20)), fast: false)
                    usleep(120_000)
                    Input.key("return")
                    Log.write("   dropdown: typed the name")
                }
                var now = ""
                for _ in 0..<6 {   // the page takes a moment to show the new value
                    usleep(100_000)
                    now = popEl.flatMap { ax.value(of: $0) } ?? ax.labelAt(p) ?? ""
                    if case .found(let title, _) = pick, now.lowercased().contains(title.lowercased()) { break }
                    if case .noMenu = pick { break }
                }
                if case .found(let title, _) = pick, !now.isEmpty, !now.lowercased().contains(title.lowercased()) { batchAbort = true }
                Log.write("   picked “\(want.prefix(40))” in dropdown “\(e.label.prefix(30))”: now shows “\(now.prefix(40))”")
                return ("picked \"\(want)\" in the \"\(e.label)\" dropdown; it now shows \"\(now.prefix(60))\". If that isn't the option you wanted, look and pick again", false)
            }
            if let id = num("element").map({ Int($0) }), let e = ax.lastElements[id],
               !["Button", "Link", "MenuItem", "CheckBox", "RadioButton", "Image", "Row", "Cell", "Tab"].contains(e.role) {
                // "Type into field 30": click that field first, so the text can't land in whatever had focus
                // (test course: typing into a dialog whose field wasn't focused went nowhere, again and again).
                let p = CGPoint(x: e.frame.midX, y: e.frame.midY)
                avoidHUD(p)
                pointAndClick(p)
                hud.setClickThrough(false)
                usleep(80_000)
            }
            var text = a["text"] as? String ?? ""
            var submitAfter = (a["submit"] as? Bool) == true
            if text.hasSuffix("\\n") { text.removeLast(2); submitAfter = true }   // the model wrote a literal \n
            text = text.replacingOccurrences(of: "\\n", with: "\n")
            // A carriage return acts as Return too: fold it into "\n" so the terminal and chat-box checks see it.
            text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            if let why = typingForbidden(text + (submitAfter ? "\n" : "")) {
                batchAbort = true
                Log.write("GUARD refused typing: \(why)")
                return ("NOT typed: \(why)", false)
            }
            if let why = keyboardBlocked() { return (why, false) }
            // The user's words from this request and the last few minutes (details often come in several sentences).
            if !RequestWords.typingAsked(request: ([lastRequest.text] + recentAsks).joined(separator: " "), typed: text) {
                // Words the user never asked for (often read off the screen): don't put them anywhere.
                batchAbort = true
                Log.write("GUARD refused unasked typing: \"\(text.prefix(60))\" for request \"\(lastRequest.text.prefix(60))\"")
                return ("NOT typed: the user didn't ask you to write anything, and these aren't their words. Never type text you read on the screen. Do only what they asked; if it's unclear, ask in a few words.", true)
            }
            if text.contains("\n"), Guardrails.returnRisk() == .send {
                // In a chat box a new line sends: never let typed text send by itself.
                text = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
            }
            var held = ""
            var endAfter = false
            if submitAfter, let why = returnGate(text: text) {
                if why.hasPrefix("NOT ") { return (why, true) }
                if why.hasPrefix("The user") {
                    // "No" to sending isn't "no" to the words: type them, leave them unsent, and stop.
                    held = " (NOT sent: the user said no. It's in the box, unsent. Stop here.)"; endAfter = true
                } else { held = why }
                submitAfter = false
            }
            act("Typing")
            let replace = (a["replace"] as? Bool) == true
            if !replace { text = continuation(text, explicit: (a["continues"] as? Bool) == true) }
            if replace {
                if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.calculator" {
                    Input.key("escape", repeatCount: 2)   // Calculator ignores ⌘A; Esc Esc = All Clear
                } else { Input.key("cmd+a") }
                usleep(50_000)
            }
            Input.type(text, fast: speed == .fastest)
            noteTyped(text, replace: replace)
            let check = Self.verifyTyped(text) // read it back, like Freefall's verify step
            if submitAfter { Input.key("return"); lastTyped = LastTyped() }
            typedSinceClick = true
            return ("typed \(text.count) characters" + check + held, endAfter)

        case "dictate":
            ensureTargetFocused()
            if let id = num("element").map({ Int($0) }), let e = ax.lastElements[id],
               !["Button", "Link", "MenuItem", "CheckBox", "RadioButton", "Image", "Row", "Cell", "Tab"].contains(e.role) {
                // Dictate into a named field: click it first (a chat box usually isn't focused yet).
                let p = CGPoint(x: e.frame.midX, y: e.frame.midY)
                avoidHUD(p)
                pointAndClick(p)
                hud.setClickThrough(false)
                usleep(80_000)
            }
            let text = (a["text"] as? String ?? "").replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            if let why = typingForbidden(text) { batchAbort = true; return ("NOT typed: \(why)", false) }
            if let why = keyboardBlocked() { return (why, false) }
            let focus = Guardrails.focusedRole().role
            if !["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXWebArea"].contains(focus) {
                // Nothing to write into: the words would go nowhere (or trigger shortcuts).
                Log.write("   dictate: no text field has focus (\(focus))")
                return ("NOT typed: no text field has focus. Call dictate again with the field's element id (Glide clicks it first).", false)
            }
            act("Writing what you say")
            let prefixed = continuation(text, explicit: (a["continues"] as? Bool) == true)
            if prefixed.count > text.count { Input.type(String(prefixed.dropLast(text.count)), fast: true) }
            Input.type(text, fast: speed == .fastest)
            noteTyped(text, replace: false)
            if stepIsPartial {
                let after = a["after"] as? String ?? ""
                dictation = Dictation(anchor: after, pid: frontPID, field: Dictation.focusedElement(), typed: text)
                dictating = true
                Log.write("dictation started after \"\(after)\" with \"\(text)\"")
                return ("dictating: Glide now types the rest of their words into this field itself as they speak, and fixes words and punctuation when they finish. Don't type any of it yourself. Reply with no more tools now.", true)
            }
            typedSinceClick = true
            return ("typed \(text.count) characters", false)

        case "key":
            ensureTargetFocused()
            // One spelling first, so "Meta + Shift + Q" or "return " is checked exactly like "cmd+shift+q" or "return".
            let keys = Guardrails.canonicalKeys(a["keys"] as? String ?? "")
            let low = keys.lowercased()
            if let why = keysForbidden(keys) {
                batchAbort = true
                Log.write("GUARD refused keys \(keys): \(why)")
                return ("NOT pressed: \(why)", false)
            }
            guard Input.canPress(keys) else {
                return ("error: \"\(keys)\" isn't a key Glide can press. Use names like return, tab, escape, delete, space, left, pageup, f5 or one character, with cmd/shift/alt/ctrl joined by +.", false)
            }
            if Guardrails.quitsApp(keys) && !recentlyApproved {
                if stepIsPartial { return ("NOT pressed: quitting an app needs the user's OK, and they are still speaking.", true) }
                let app = NSWorkspace.shared.frontmostApplication?.localizedName ?? "this app"
                if !askConfirm("Quit \(app)?") { return ("The user said NO to quitting. Leave the app open.", true) }
            }
            let kk = Guardrails.keyKind(keys)
            if kk.deletes && !recentlyApproved {
                if stepIsPartial { return ("NOT pressed: \(keys) deletes, and the user is still speaking.", true) }
                if !askConfirm("Move the selected item to the Trash (\(keys))?") { return ("The user said NO to deleting. Don't delete; ask what they want instead.", true) }
            }
            if (low.contains("cmd") || low.contains("ctrl")) && (low.hasSuffix("return") || low.hasSuffix("enter")) && !recentlyApproved {
                if stepIsPartial {
                    Log.write("refused mid-sentence: \(keys)")
                    return ("NOT pressed: \(keys) often sends, and the user is still speaking. Wait until they finish.", true)
                }
                if !askConfirm("Press \(keys) (this often sends)?") { return ("The user said NO. Do not send.", true) }
            }
            let bare = low.replacingOccurrences(of: "fn+", with: "")   // fn+return is still Return
            if bare == "return" || bare == "enter", let why = returnGate(text: nil) { return (why, true) }
            if low.replacingOccurrences(of: " ", with: "") == "cmd+shift+d", NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.mail", !recentlyApproved {
                if stepIsPartial { return ("NOT pressed: ⇧⌘D sends the email, and the user is still speaking.", true) }
                if !askConfirm("Send this email?") { return ("The user said NO. Do not send.", true) }
            }
            if let why = keyboardBlocked() { return (why, false) }
            act("Pressing \(keys)")
            Input.key(keys, repeatCount: Int(num("repeat") ?? 1))
            // Return/Enter sent or submitted what was typed: the next text starts fresh, not "continued".
            if ["return", "enter", "cmd+return", "cmd+enter"].contains(low.replacingOccurrences(of: " ", with: "")) { lastTyped = LastTyped() }
            if low.contains("cmd") || low.contains("ctrl") {
                // Shortcuts often open a window or tab: give it a moment before the next keystrokes.
                let before = capture.quietFor
                usleep(120_000)
                var waited = 0
                while waited < 600, capture.quietFor > before + 0.1 || capture.quietFor < 0.08 { usleep(30_000); waited += 30 }
            }
            return ("pressed \(keys)", false)

        case "open_app":
            let name = a["name"] as? String ?? ""
            if name.lowercased().trimmingCharacters(in: .whitespaces) == "glide" {
                return ("NOT opened: Glide is you. Its own windows are hidden from your screenshots and are moved out of the way when a task starts. Do what the user asked with the app they named.", false)
            }
            if let why = notNamedYet(name) { return (why, false) }
            // Chrome profiles: open the one the user named directly. Its picker shows only pictures, so picking
            // there meant guessing (it once opened "Mark" for "Mark Adams AZ").
            var openedProfile: ChromeProfiles.Profile?
            if ChromeProfiles.isChrome(name) {
                let all = ChromeProfiles.list()
                let names = all.map { "\"\($0.name)\"" }.joined(separator: ", ")
                if let ps = (a["profile"] as? String)?.trimmingCharacters(in: .whitespaces), !ps.isEmpty {
                    guard let pr = ChromeProfiles.match(ps, in: all) else {
                        return ("NOT opened: there is no Chrome profile called \"\(ps)\". The profiles are \(names). If you can't tell which one the user means, ask ONE short question with `say` and call `done`.", false)
                    }
                    openedProfile = pr
                } else if let last = recentAsks.last, let pr = ChromeProfiles.named(in: last, in: all), ChromeProfiles.norm(pr.name).count >= 5 {
                    openedProfile = pr
                }
            }
            if let pr = openedProfile {
                act("Opening Chrome (\(pr.name))")
                Log.write("   open_app: Chrome profile \(pr.name) (\(pr.dir))")
                guard ChromeProfiles.open(pr) else { return ("error: couldn't open Chrome's \(pr.name) profile", false) }
            } else {
                act("Opening \(name)")
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                p.arguments = ["-a", name]
                p.standardError = FileHandle.nullDevice
                do { try p.run(); p.waitUntilExit() } catch { return ("error: \(error.localizedDescription)", false) }
                guard p.terminationStatus == 0 else { return ("error: no app called \(name)", false) }
            }
            // Wait until it is really in front, so the next keystrokes land in it (not in the old app).
            let want = ChromeProfiles.isChrome(name) ? "google chrome" : name.lowercased().replacingOccurrences(of: ".app", with: "")
            let deadline = Date().addingTimeInterval(5)
            var ready = false
            while Date() < deadline {
                if let f = NSWorkspace.shared.frontmostApplication,
                   (f.localizedName ?? "").lowercased() == want
                    || f.bundleURL?.deletingPathExtension().lastPathComponent.lowercased() == want {
                    ready = true; break
                }
                usleep(50_000)
            }
            usleep(250_000) // let its first window appear
            if ready, let f = NSWorkspace.shared.frontmostApplication {
                expectedPID = f.processIdentifier; expectedName = f.localizedName ?? name
            }
            screenMoved = true; openedSinceLook = true
            if let pr = openedProfile {
                return (ready ? "opened Google Chrome in the \"\(pr.name)\" profile; it is now in front (the window title ends with the profile in use)" : "asked Chrome to open the \"\(pr.name)\" profile but it is not in front yet; check the screen", false)
            }
            return (ready ? "opened \(name); it is now in front" : "asked macOS to open \(name) but it is not in front yet; check the screen", false)

        case "open_url":
            let raw = (a["url"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if let why = notNamedYet(raw) { return (why, false) }
            guard let url = Self.makeURL(raw) else { return ("error: \"\(raw)\" isn't a web address, app link or folder path", false) }
            if Guardrails.opensTerminal(url) {
                batchAbort = true
                Log.write("GUARD refused open \(raw): it would run in Terminal")
                return ("NOT opened: that would run a command in Terminal. Glide never runs terminal commands; tell the user what to open instead.", false)
            }
            // No existence check here: touching ~/Documents or ~/Downloads would make macOS ask the user to give Glide
            // access to them. Finder opens the folder itself; NSWorkspace reports failure if it can't.
            var appName = (a["app"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
            // The user named a browser ("open Safari and go to…"): use it even if the model left it out.
            if appName.isEmpty, url.scheme?.hasPrefix("http") == true {
                let said = lastRequest.text.lowercased()
                for (word, app) in [("safari", "Safari"), ("chrome", "Google Chrome"), ("firefox", "Firefox"), ("arc", "Arc"), ("edge", "Microsoft Edge"), ("brave", "Brave Browser")]
                where said.range(of: "\\b\(word)\\b", options: .regularExpression) != nil {
                    if Self.appInstalled(app) { appName = app; break }
                }
            }
            act("Opening \(url.host ?? url.lastPathComponent)")
            let before = NSWorkspace.shared.frontmostApplication?.processIdentifier
            if !appName.isEmpty {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                p.arguments = ["-a", appName, url.absoluteString]
                p.standardError = FileHandle.nullDevice
                do { try p.run(); p.waitUntilExit() } catch { return ("error: \(error.localizedDescription)", false) }
                if p.terminationStatus != 0 { return ("error: no app called \(appName)", false) }
            } else if !NSWorkspace.shared.open(url) {
                return ("error: nothing on this Mac can open \(url.absoluteString)", false)
            }
            // Wait for the app that opens it to come forward and draw, so no separate wait step is needed.
            let handler = appName.isEmpty ? NSWorkspace.shared.urlForApplication(toOpen: url)?.standardizedFileURL : nil
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline, let f = NSWorkspace.shared.frontmostApplication, f.processIdentifier == before {
                if let handler, f.bundleURL?.standardizedFileURL == handler { break } // it was already in front
                if !appName.isEmpty, f.localizedName?.lowercased() == appName.lowercased() { break }
                usleep(50_000)
            }
            usleep(url.scheme?.hasPrefix("http") == true ? 600_000 : 350_000)
            let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
            if let f = NSWorkspace.shared.frontmostApplication, f.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                expectedPID = f.processIdentifier; expectedName = f.localizedName ?? "the app"
            }
            screenMoved = true; openedSinceLook = true
            return ("opened \(url.absoluteString) in \(front); it is in front now (no need to wait or press return)", false)

        case "wait":
            let ms = min(5000, max(0, Int(num("ms") ?? 500)))
            usleep(useconds_t(ms * 1000))
            return ("waited \(ms) ms", false)

        case "draw":
            return (draw(a, num: num), false)

        case "find_text":
            let q = a["text"] as? String ?? ""
            guard !q.isEmpty, let img = capture.latestCGImage() else { return ("error: nothing to search", false) }
            act("Reading the screen")
            let hits = TextFinder.find(q, in: img)
            if hits.isEmpty { return ("no visible text matching \"\(q)\"", false) }
            return (hits.map { h in
                let b = capture.pixelsToModel(h.box)
                return "\"\(h.text.prefix(60))\" box x=\(Int(b.minX)) y=\(Int(b.minY)) w=\(Int(b.width)) h=\(Int(b.height)) center=\(Int(b.midX)),\(Int(b.midY))"
            }.joined(separator: "\n"), false)

        case "clear_drawings":
            let id = a["id"] as? String
            if let id { drawings[id] = nil } else { drawings.removeAll() }
            overlay.clear(id)
            return ("cleared \(id ?? "all")", false)

        case "lookup_contact":
            let name = a["name"] as? String ?? ""
            act("Looking up \(name)")
            let r = ContactLookup.find(name)
            Log.write("   lookup_contact \(name): \(r.replacingOccurrences(of: "\n", with: " | ").prefix(200))")
            return (r, false)

        case "say":
            let text = a["text"] as? String ?? ""
            if let why = repeatReason(text) {
                Log.write("   say skipped (\(why))")
                return ("NOT said: \(why). Don't repeat yourself; carry on or call done with an empty summary.", false)
            }
            noteSaid(text)
            m.set { $0.reply = text }
            speak(text)
            // Asked the user something: wait for the answer instead of carrying on with a guess.
            if text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?") {
                Log.write("   asked the user a question: waiting for the answer")
                return ("said it. You asked the user a question, so stop here and wait for their answer.", true)
            }
            return ("said it", false)

        case "remember":
            let r = (a["replaces"] as? NSNumber)?.intValue
            return (Memory.shared.remember(a["note"] as? String ?? "", replaces: r), false)

        case "forget":
            return (Memory.shared.forget((a["id"] as? NSNumber)?.intValue ?? -1), false)

        case "learn":
            let key = appKey
            guard !key.isEmpty else { return ("NOT saved: no app is in front.", false) }
            return (AppMemory.shared.learn(a["note"] as? String ?? "", key: key, replaces: (a["replaces"] as? NSNumber)?.intValue), false)

        case "confirm" where stepIsPartial:
            return ("not yet: the user is still speaking. Wait until they finish before asking.", true)

        case "done" where stepIsPartial || stepPlannedPartial:
            // While talking the model says `done` to mean "waiting". If the sentence finished during that step, the
            // `done` still only meant waiting: the finished words come next step (test course: 4 tasks did nothing).
            return ("ignored: the user is still speaking, so the request isn't complete yet. Wait for the rest.", true)

        case "confirm":
            let what = a["action"] as? String ?? "Continue?"
            return askConfirm(what) ? ("APPROVED by the user. Go ahead now.", false) : ("DECLINED by the user. Do not do it.", true)

        case "done":
            let summary = a["summary"] as? String ?? ""
            // Claiming work that wasn't done ("Opened apple.com…" with nothing opened) is refused, once per request.
            if !summary.isEmpty, actionsThisRequest == 0, !doneClaimRefused,
               summary.range(of: #"^\W*(already|it'?s already|nothing|no |not |couldn'?t|can'?t|i can'?t|i couldn'?t)"#, options: [.regularExpression, .caseInsensitive]) == nil {
                doneClaimRefused = true
                Log.write("   done refused: claims \"\(summary.prefix(80))\" but nothing was done for this request")
                return ("NOT finished: you haven't done anything for this request yet, so you can't report it done. Look at the screen and do it now. If it truly is already done as asked, call done with a summary starting \"Already\".", false)
            }
            if !summary.isEmpty {
                if let why = repeatReason(summary) {
                    Log.write("   done summary kept quiet (\(why))") // the pill already shows what it said
                } else {
                    noteSaid(summary)
                    m.set { $0.reply = summary }
                    speak(summary)
                }
            }
            return ("ok", true)

        default:
            return ("error: unknown tool \(call.name)", false)
        }
    }

    /// Fits a mark to an element's frame (global points): ellipse around it, box on it, arrow pointing at it.
    private func drawAround(_ f: CGRect, label: String?, shape: Drawing.Kind, d base: Drawing, text: String?) -> String {
        var d = base
        let screen = NSScreen.screens.first?.frame ?? .zero
        let pad: CGFloat = 8
        var extra: Drawing?
        switch shape {
        case .circle:
            d.points = [CGPoint(x: f.midX, y: f.midY)]
            d.size = CGSize(width: f.width * 1.18 + pad * 2, height: f.height * 1.35 + pad * 2)
        case .rect, .highlight:
            d.points = [CGPoint(x: f.minX - pad / 2, y: f.minY - pad / 2)]
            d.size = CGSize(width: f.width + pad, height: f.height + pad)
        case .line:
            // Underline it.
            d.points = [CGPoint(x: f.minX - 4, y: f.maxY + 4), CGPoint(x: f.maxX + 4, y: f.maxY + 3)]
        case .arrow:
            // Come from below-right if there's room, otherwise from whichever side has space.
            let dx: CGFloat = f.maxX + 140 < screen.maxX ? 1 : -1
            let dy: CGFloat = f.maxY + 110 < screen.maxY ? 1 : -1
            // Small things: aim at a corner. Wide fields/bars: aim at the middle of the bottom (or top) edge.
            let wide = f.width > 160
            let tipX = wide ? f.midX + dx * min(60, f.width * 0.2) : (dx > 0 ? f.maxX + 6 : f.minX - 6)
            let tip = CGPoint(x: tipX, y: dy > 0 ? f.maxY + 6 : f.minY - 6)
            let tail = CGPoint(x: tip.x + dx * 110, y: tip.y + dy * 80)
            d.points = [tail, tip]
            if let text, !text.isEmpty {
                var t = Drawing(id: d.id + "-label", kind: .text, points: [])
                t.text = text; t.color = d.color; t.fontSize = 26
                let w = NSAttributedString(string: text, attributes: [.font: Hand.font(26)]).size().width + 8
                t.points = [CGPoint(x: dx > 0 ? tail.x - 8 : tail.x - w + 8, y: dy > 0 ? tail.y + 4 : tail.y - 40)]
                extra = t
            }
        case .text, .note:
            d.points = [CGPoint(x: f.minX, y: f.maxY + 10)]
        case .freehand:
            return "error: freehand needs points, not an element"
        }
        drawings[d.id] = d
        overlay.add(d)
        if let extra { drawings[extra.id] = extra; overlay.add(extra) }
        m.set { $0.state = .acting; $0.activity = "Drawing" }
        return "drew \(shape.rawValue) id=\(d.id) fitted to \"\(label ?? "element")\"" + (extra != nil ? " with its label" : "")
    }

    private func draw(_ a: [String: Any], num: (String) -> CGFloat?) -> String {
        guard let shape = Drawing.Kind(rawValue: (a["shape"] as? String ?? "").lowercased()) else { return "error: unknown shape" }
        drawCounter += 1
        let id = (a["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "d\(drawCounter)"
        func g(_ x: CGFloat, _ y: CGFloat) -> CGPoint { capture.toGlobal(CGPoint(x: x, y: y)) }
        let s = 1 / capture.sx, sY = 1 / capture.sy   // points per model unit
        var d = Drawing(id: id, kind: shape, points: [])
        d.color = NSColor.named(a["color"] as? String)
        d.text = a["text"] as? String ?? ""
        d.fontSize = (num("size") ?? 30) * max(1, s * 0.75)
        d.lineWidth = num("line_width") ?? 4
        if screenMoved && shape != .note {
            batchAbort = true   // and don't let a "done" in the same turn claim it was drawn
            return "skipped: you opened something new in this turn, so the screen has changed. Look at the new screen, then draw"
        }
        // Aim at an on-screen element by its [id]: Glide uses its exact outline, so marks fit perfectly.
        if let eid = num("element").map({ Int($0) }) {
            guard let e = ax.lastElements[eid] else { return "error: no element [\(eid)] on the current screen" }
            return drawAround(e.frame, label: e.label, shape: shape, d: d, text: a["text"] as? String)
        }
        switch shape {
        case .note:
            guard !d.text.isEmpty else { return "error: a note needs text" }
            d.fontSize = (num("size") ?? 22) * max(1, s * 0.75)
            if let w = num("width") { d.size = CGSize(width: w * s, height: 0) }   // note width
            if let x = num("x"), let y = num("y") { d.points = [g(x, y)] }
            else {
                // No spot given: pin it top right, below any notes already there.
                let scr = NSScreen.screens.first?.frame ?? .zero
                let below = drawings.values.filter { $0.kind == .note && $0.id != id }.compactMap { $0.points.first?.y }.max()
                d.points = [CGPoint(x: scr.maxX - 420, y: below.map { $0 + 40 + CGFloat(d.text.count / 30 + 1) * 30 } ?? 110)]
            }
        case .text:
            guard let x = num("x"), let y = num("y") else { return "error: need x,y" }
            d.points = [g(x, y)]
        case .arrow, .line:
            guard let x = num("x"), let y = num("y"), let x2 = num("to_x"), let y2 = num("to_y") else { return "error: need x,y,to_x,to_y" }
            d.points = [g(x, y), g(x2, y2)]
        case .circle:
            guard let x = num("x"), let y = num("y") else { return "error: need x,y" }
            d.points = [g(x, y)]
            d.radius = (num("radius") ?? 40) * s
            // A circle aimed by position at a control (switch, button, field)? Fit it to that control's outline.
            if num("width") == nil, let hit = ax.lastElements.values
                .filter({ $0.frame.insetBy(dx: -12, dy: -12).contains(d.points[0]) && $0.frame.width < 460 && $0.frame.height < 120 })
                .min(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) {
                return drawAround(hit.frame, label: hit.label, shape: .circle, d: d, text: nil)
            }
            if let w = num("width"), let h = num("height") { d.size = CGSize(width: w * s, height: h * sY) }
        case .rect, .highlight:
            guard let x = num("x"), let y = num("y"), let w = num("width"), let h = num("height") else { return "error: need x,y,width,height" }
            d.points = [g(x, y)]
            d.size = CGSize(width: w * s, height: h * sY)
        case .freehand:
            let pts = (a["points"] as? [[Any]]) ?? []
            d.points = pts.compactMap { p in
                guard p.count >= 2, let x = (p[0] as? Double) ?? (p[0] as? Int).map(Double.init),
                      let y = (p[1] as? Double) ?? (p[1] as? Int).map(Double.init) else { return nil }
                return g(CGFloat(x), CGFloat(y))
            }
            if d.points.count < 2 { return "error: need points [[x,y],...]" }
        }
        drawings[id] = d
        overlay.add(d)
        m.set { $0.state = .acting; $0.activity = "Drawing" }
        return "drew \(shape.rawValue) id=\(id)"
    }

    /// Why a message shouldn't be shown/spoken: it was already said for this request, or very recently.
    private func repeatReason(_ text: String) -> String? {
        let words = Self.wordSet(text)
        guard !words.isEmpty else { return "empty" }
        let recent = DispatchQueue.main.sync { (saidSinceUser, lastSaid) }
        if !recent.0.isEmpty { return "you already told the user something for this request" }
        if CFAbsoluteTimeGetCurrent() - recent.1.at < 45, Self.overlap(words, Self.wordSet(recent.1.text)) > 0.6 {
            return "you said nearly the same thing a moment ago"
        }
        return nil
    }

    private func noteSaid(_ text: String) {
        DispatchQueue.main.async {
            self.saidSinceUser.append(text)
            self.lastSaid = (text, CFAbsoluteTimeGetCurrent())
        }
    }

    static func wordSet(_ s: String) -> Set<String> {
        Set(s.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init).filter { $0.count > 2 || $0.contains(where: \.isNumber) })
    }

    static func overlap(_ a: Set<String>, _ b: Set<String>) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        return Double(a.intersection(b).count) / Double(min(a.count, b.count))
    }

    private var phoneSpeech: Task<Void, Never>?

    private func speak(_ text: String) {
        guard !text.isEmpty else { return }
        let model = settings.ttsModel, voiceName = settings.ttsVoice, key = settings.apiKey
        // Talking through the phone: it answers there whatever the Mac's own "speak replies" says
        // (the phone has its own switch for that).
        if !phoneMicOn && !settings.speakReplies { return }
        if phoneMicOn {
            // You're talking into the phone: the answer comes out of the phone, not the Mac's speakers.
            phoneSpeech?.cancel()
            guard model != "apple", !model.isEmpty, !key.isEmpty else { RemoteServer.shared.sendSpeech(audio: nil, text: text); return }
            phoneSpeech = Task {
                do {
                    let t0 = CFAbsoluteTimeGetCurrent()
                    let audio = try await CloudSpeaker.fetch(text: text, model: model, voice: voiceName, key: key)
                    if Task.isCancelled { return }
                    Log.write("voice reply to phone: \(audio.count / 1024) KB in \(Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)) ms")
                    RemoteServer.shared.sendSpeech(audio: audio, text: text)
                } catch {
                    if Task.isCancelled { return }
                    Log.write("voice reply to phone failed (\(error.localizedDescription)): phone speaks it itself")
                    RemoteServer.shared.sendSpeech(audio: nil, text: text)
                }
            }
            return
        }
        DispatchQueue.main.async {
            self.voice?.muted = true   // don't hear itself
            let apple = {
                let u = AVSpeechUtterance(string: text)
                u.rate = 0.55
                self.tts.speak(u)
            }
            guard model != "apple", !model.isEmpty, !key.isEmpty else { apple(); return }
            CloudSpeaker.shared.speak(text, model: model, voice: voiceName, key: key) { ok in
                if ok { self.voice?.muted = false } else { apple() }
            }
        }
    }

    func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) { voice?.muted = false }
    func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) { voice?.muted = false }
}

/// Runs tool calls one after another on a background queue while the model keeps streaming.
final class ActionRunner {
    static let queue = DispatchQueue(label: "glide.actions", qos: .userInteractive)
    private unowned let agent: Agent
    private var results: [String: String] = [:]
    private(set) var finished = false
    private var hadError = false
    /// A click, key, drag, scroll or submitted text ran this turn and nobody has looked at the result yet.
    private var actedUnseen: String?
    /// Clicks continued on a new screen this turn by name (see Agent.carryOn).
    private var carried = 0

    init(agent: Agent) { self.agent = agent }

    func enqueue(_ call: ToolCall) {
        Self.queue.async {
            var call = call
            if !self.finished, !self.agent.shouldSkip, self.agent.batchAbort, self.agent.popupOpened, self.carried < 3,
               let next = self.agent.carryOn(call) {
                call = next; self.carried += 1
            } else if !self.finished, !self.agent.shouldSkip, !self.agent.batchAbort, self.agent.idsStale,
                      call.args["element"] != nil || call.args["x"] != nil {
                // The screen was re-read mid-turn, so ids and positions planned for the old one are stale.
                if call.name == "click", let next = self.agent.carryOn(call) { call = next; self.carried += 1 }
                else { self.results[call.id] = "skipped: the screen changed, look again first"; return }
            }
            if self.finished || self.agent.shouldSkip || self.agent.batchAbort {
                self.results[call.id] = self.agent.batchAbort ? "skipped: the screen changed, look again first" : "skipped: interrupted by the user"
                return
            }
            if call.name == "done", self.hadError {
                self.results[call.id] = "skipped: an earlier action in this turn failed, so it isn't done. Look and fix it."
                return
            }
            // Never report before seeing it: "sent 3 emails" while the Send click is still landing, or a second
            // pop-up still waiting, is exactly what must not happen. The next look decides.
            if let what = self.actedUnseen, call.name == "done" {
                Log.write("   done held: \(what) hasn't been checked on screen yet")
                self.results[call.id] = "NOT finished yet: you did \(what) this turn and haven't seen the result. Look at the new screenshot: did it really work? A pop-up, confirmation, error or second Send/OK button may still need you. Don't repeat an action that worked. Call `done` next turn only once you can SEE it's complete, and describe only what you saw."
                return
            }
            if let what = self.actedUnseen, call.name == "say" {
                Log.write("   say held until the result of \(what) is seen")
                self.results[call.id] = "NOT said: you did \(what) this turn and haven't seen the result yet. Tell the user after you've looked, in words that match what the screen shows."
                return
            }
            let (r, fin) = self.agent.execute(call)
            self.results[call.id] = r
            let acting: Set<String> = ["open_app", "open_url", "click", "type", "key", "drag", "scroll", "move"]
            let failed = r.hasPrefix("error") || r.hasPrefix("NOT ") || r.hasPrefix("asked macOS") || r.hasPrefix("skipped")
            if acting.contains(call.name), failed { self.hadError = true }
            if !failed, acting.contains(call.name) || ["dictate", "draw"].contains(call.name) { self.agent.actionsThisRequest += 1 }
            if !failed, ActionRunner.needsLook(call) { self.actedUnseen = self.actedUnseen ?? ActionRunner.describe(call) }
            if fin { self.finished = true }
        }
    }

    /// Actions whose effect has to be seen before claiming success. open_app/open_url check themselves,
    /// plain typing is read back from the field.
    static func needsLook(_ c: ToolCall) -> Bool {
        switch c.name {
        case "click", "key", "drag", "scroll": return true
        case "type": return (c.args["submit"] as? Bool) == true || ((c.args["text"] as? String) ?? "").hasSuffix("\\n")
        default: return false
        }
    }

    static func describe(_ c: ToolCall) -> String {
        switch c.name {
        case "click": return "a click"
        case "key": return "a key press (\(c.args["keys"] as? String ?? ""))"
        case "type": return "a submit"
        default: return "a \(c.name)"
        }
    }

    func drain() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in Self.queue.async { c.resume() } }
    }

    func result(for id: String) -> String { Self.queue.sync { results[id] ?? "skipped" } }
}

extension Notification.Name {
    static let glideOpenSettings = Notification.Name("glideOpenSettings")
}

extension Agent {
    /// Reads the focused field back after typing. Empty when the app doesn't expose its text (that's fine).
    static func appInstalled(_ name: String) -> Bool {
        ["/Applications", "/System/Applications", NSHomeDirectory() + "/Applications", "/System/Volumes/Preboot/Cryptexes/App/System/Applications"]
            .contains { FileManager.default.fileExists(atPath: "\($0)/\(name).app") }
    }

    static func verifyTyped(_ text: String) -> String {
        // Web fields update a beat after the keys: re-read for up to ~0.4 s before calling it wrong.
        var out = ""
        for i in 0..<7 {
            usleep(60_000)
            out = readTyped(text, log: i == 6)
            if !out.hasPrefix(". WARNING") { return out }
        }
        return out
    }

    private static func readTyped(_ text: String, log: Bool) -> String {
        let sys = AXUIElementCreateSystemWide()
        var f: CFTypeRef?
        guard AXUIElementCopyAttributeValue(sys, "AXFocusedUIElement" as CFString, &f) == .success, let f else { return "" }
        let el = f as! AXUIElement
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(el, "AXRole" as CFString, &role)
        var sub: CFTypeRef?
        AXUIElementCopyAttributeValue(el, "AXSubrole" as CFString, &sub)
        if (sub as? String) == "AXSecureTextField" { return "" }
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, "AXValue" as CFString, &v) == .success, let value = v as? String else { return "" }
        func norm(_ s: String) -> String { s.lowercased().filter { !$0.isWhitespace } }
        let want = norm(text), have = norm(value)
        guard !want.isEmpty, want.count <= 2000 else { return "" }
        if have == want { return " (checked: the field now says exactly that)" }
        if have.contains(want) {
            // Fine in a document, but in a short field it usually means old text is still there.
            if value.count <= 120 && !value.contains("\n") { return ". The field now says \"\(value)\": check that's what you want (use replace=true to overwrite)." }
            return " (checked: it's in the field)"
        }
        let shown = value.count > 80 ? String(value.suffix(80)) : value
        if log { Log.write("   type check FAILED: field shows \"\(shown)\"") }
        return ". WARNING: the focused field now shows \"\(shown)\", which doesn't contain what you typed. Look and fix it."
    }
}

extension Agent {
    /// Web addresses, app links (maps:, x-apple.systempreferences:, mailto:) and folder/file paths (~/Downloads).
    static func makeURL(_ raw: String) -> URL? {
        guard !raw.isEmpty else { return nil }
        if raw.hasPrefix("/") || raw.hasPrefix("~") {
            return URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)
        }
        // Has its own scheme ("maps:", "x-apple.systempreferences:", "https:")? Use it as is.
        if raw.range(of: #"^[a-zA-Z][a-zA-Z0-9+.\-]*:"#, options: .regularExpression) != nil,
           !raw.contains(" "), let u = URL(string: raw), let scheme = u.scheme, !scheme.contains(".") || scheme.hasPrefix("x-apple") {
            // "localhost:3000" or "example.com:8080" have no real scheme: treat those as web addresses.
            if !(raw.range(of: #"^[^:/]+:\d+"#, options: .regularExpression) != nil) { return u }
        }
        let fixed = raw.replacingOccurrences(of: " ", with: "%20")
        return URL(string: "https://" + fixed)
    }
}

// MARK: hard guardrails (see Guardrails.swift)
extension Agent {
    /// A reason this click must never happen, whatever the model or the request says.
    func clickForbidden(at p: CGPoint, label: String?) -> String? {
        let front = NSWorkspace.shared.frontmostApplication
        if let owner = Guardrails.windowOwnerPID(at: p), owner == ProcessInfo.processInfo.processIdentifier,
           !hud.globalFrame.insetBy(dx: -6, dy: -6).contains(p) {
            return "that is Glide's own window (its settings, memory or model). Only the user changes Glide."
        }
        if let pane = Guardrails.protectedPane(front) {
            // Navigating the sidebar is fine; switches and buttons in a permission/security pane are not.
            let win = Guardrails.frontWindowFrame(front) ?? .zero
            if !(p.x < win.minX + 225 && p.y > win.minY + 50) {
                return "\"\(pane)\" in System Settings controls permissions and security. Glide never changes these: tell the user what to click and point to it with draw instead."
            }
        }
        if Guardrails.matches(Guardrails.grantLabels, label) {
            return "\"\(label ?? "")\" grants a permission or trust. Only the user may press it: point to it with draw and tell them."
        }
        if Guardrails.matches(Guardrails.permanentLabels, label) {
            return "\"\(label ?? "")\" permanently deletes or erases. Glide never does that; the user can do it themselves."
        }
        if let b = front?.bundleIdentifier, b == "com.apple.keychainaccess" || b == "com.apple.Passwords" {
            return "Glide doesn't operate password apps."
        }
        // Only what the user asked for. It once opened a random bookmark, pressed Sign In and searched a CRM
        // after mishearing "Mark Adams AZ account": none of that was asked.
        if ChromeProfiles.isChrome(front?.localizedName ?? ""), lastWindowTitle == "Who's using Chrome?" {
            let names = ChromeProfiles.list().map { "\"\($0.name)\"" }.joined(separator: ", ")
            return "this is Chrome's profile picker, which shows only pictures. Call open_app with name \"Google Chrome\" and the profile the user named (\(names)). If they didn't clearly name one, ask which with `say` and call `done`."
        }
        let asks = recentAsks.joined(separator: " ").lowercased()
        if let l = label, l.range(of: #"^\W*(sign ?in|log ?in|sign in with .{1,30}|continue with .{1,30})\W*$"#, options: [.regularExpression, .caseInsensitive]) != nil,
           asks.range(of: #"\b(sign|log|login|logged|signed)\b"#, options: .regularExpression) == nil {
            return "\"\(l)\" signs in to an account, and the user didn't ask to sign in. Don't explore: if you're unsure what they want, ask ONE short question with `say` and call `done`."
        }
        if let bm = ax.bookmarkAt(p), notNamedYet(bm) != nil {
            return "\"\(bm)\" is a bookmark the user never named. Only open what they asked for; if their words don't clearly say what they want, ask ONE short question with `say` and call `done`."
        }
        return nil
    }

    func keysForbidden(_ keys: String) -> String? {
        let kk = Guardrails.keyKind(keys)
        let front = NSWorkspace.shared.frontmostApplication
        if kk.permanent { return "\(keys) deletes permanently (or empties the Trash). Glide never does that." }
        if Guardrails.neverKeys(keys) { return "\(keys) logs out, locks, force-quits or shuts down. Glide never presses it." }
        if let pane = Guardrails.protectedPane(front) {
            return "\"\(pane)\" in System Settings controls permissions and security. Glide never changes these."
        }
        if let b = front?.bundleIdentifier, Guardrails.terminals.contains(b) {
            let k = keys.lowercased()
            // ctrl+m and ctrl+j are Return to a shell.
            if k.hasSuffix("return") || k.hasSuffix("enter") || k == "ctrl+m" || k == "ctrl+j" {
                return "Glide doesn't run commands in a terminal. Type nothing there; tell the user the command instead."
            }
        }
        return nil
    }

    func typingForbidden(_ text: String) -> String? {
        let front = NSWorkspace.shared.frontmostApplication
        if let pane = Guardrails.protectedPane(front) {
            return "\"\(pane)\" in System Settings controls permissions and security. Glide never changes these."
        }
        let r = Guardrails.focusedRole()
        if r.subrole == "AXSecureTextField" || r.role == "AXSecureTextField" {
            return "that is a password field. Glide never types passwords; the user does."
        }
        if let b = front?.bundleIdentifier, Guardrails.terminals.contains(b) {
            if Guardrails.matches(Guardrails.dangerousShell, text) || text.contains("\n") {
                return "Glide doesn't run commands in a terminal (especially ones that delete or change permissions)."
            }
        }
        return nil
    }
}

extension Agent {
    /// While the user is still talking, only open things they have actually named (no guessing from 2 words or memory).
    func notNamedYet(_ target: String) -> String? {
        if stepIsPartial, let heard = liveDelivered?.lowercased() {
            if Self.namedIn(heard, target) { return nil }
            Log.write("refused mid-sentence: open \(target) (not named yet)")
            return "NOT opened: the user hasn't named \"\(target)\" yet and is still talking. Wait for more words."
        }
        // Finished words: only open an app or site the user asked for (now or in the last few minutes), or one a
        // memory note ties to their words. Anything else is a guess (it once invented a HubSpot link).
        let asks = recentAsks.map { $0.lowercased() }
        if asks.isEmpty || asks.contains(where: { Self.namedByName($0, target) }) { return nil }
        if asks.contains(where: { Self.namedIn($0, target) || Self.genericOK($0, target) }) {
            // Only a kind of thing was said ("email", "calendar", "leads"): that usually means the app already on
            // screen (a CRM's calendar tab, a web mail page). Look there first; open another app only once that was tried.
            let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
            let nothingOpen = ["com.apple.finder", "com.apple.loginwindow", Bundle.main.bundleIdentifier ?? "-"].contains(front)
            if nothingOpen || actionsThisRequest > 0 || openDeferred { return nil }
            openDeferred = true
            Log.write("GUARD deferred open \(target): try the app on screen first")
            return "NOT opened yet: the user didn't name \"\(target)\", only what they want. First do it in the app that's already on screen: look at its sidebar, tabs, menus and search box for it. Open \"\(target)\" only if it really isn't in this app."
        }
        let askWords = Set(asks.flatMap { $0.components(separatedBy: CharacterSet.letters.inverted) }.filter { $0.count >= 4 })
        for note in Memory.shared.notes.map({ $0.text.lowercased() }) where Self.namedIn(note, target) {
            let nw = Set(note.components(separatedBy: CharacterSet.letters.inverted).filter { $0.count >= 4 })
            if !nw.intersection(askWords).isEmpty { return nil }
        }
        Log.write("GUARD refused open \(target): the user never named it")
        return "NOT opened: the user never mentioned \"\(target)\". Don't guess apps, websites or addresses. Do it in what's already on screen; if that isn't possible or you're unsure where they mean, ask ONE short question with `say` (e.g. \"Where should I add the lead?\") and call `done`. They'll answer."
    }

    /// Typing the user's own words into a web search when they never asked to search: that is acting out a guess
    /// (it once googled "mark add items ac account", a misheard "Mark Adams AZ account").
    func typingTheRequest(_ text: String) -> String? {
        let browsers: Set<String> = ["com.google.Chrome", "com.apple.Safari", "company.thebrowser.Browser", "org.mozilla.firefox", "com.microsoft.edgemac", "com.brave.Browser"]
        guard let b = NSWorkspace.shared.frontmostApplication?.bundleIdentifier, browsers.contains(b) else { return nil }
        let url = (lastURL ?? "").lowercased()
        let searchPage = url.isEmpty || url.contains("google.") || url.contains("bing.com") || url.contains("duckduckgo") || url.contains("newtab")
            || lastWindowTitle.hasPrefix("New Tab") || lastWindowTitle.contains("Google Search")
        guard searchPage else { return nil }
        let asks = recentAsks.joined(separator: " ").lowercased()
        if asks.isEmpty || asks.range(of: #"\b(search|google|look ?up|find|type|write|enter|put|look for|go to)\b"#, options: .regularExpression) != nil { return nil }
        func words(_ s: String) -> [String] { s.lowercased().components(separatedBy: CharacterSet.letters.inverted).filter { $0.count >= 2 } }
        let tw = words(text), aw = Set(words(asks))
        guard tw.count >= 3 else { return nil }
        let same = tw.filter { aw.contains($0) }.count
        guard Double(same) / Double(tw.count) >= 0.6 else { return nil }
        return "the user didn't ask to search the web; that is their request typed into a search box, which means you didn't understand it. Ask ONE short question with `say` about what they meant and call `done`."
    }

    /// The live words and the finished transcript disagree on a word that matters (often a name: live "Mark Adams",
    /// final "mark, add items"): tell the model both, so it uses the one that makes sense or asks instead of guessing.
    static func heardTwoWays(live: String, final: String) -> String? {
        func words(_ s: String) -> [String] { s.lowercased().components(separatedBy: CharacterSet.letters.inverted).filter { !$0.isEmpty } }
        let stop: Set<String> = ["the", "and", "that", "this", "with", "into", "then", "just", "okay", "please", "can", "you", "for", "from", "what", "have", "there"]
        let lw = words(live), fw = words(final)
        guard lw.count >= 3, !fw.isEmpty else { return nil }
        let missing = lw.filter { w in w.count >= 4 && !stop.contains(w) && !fw.contains { $0.hasPrefix(String(w.prefix(4))) || w.hasPrefix($0) && $0.count >= 4 } }
        guard !missing.isEmpty else { return nil }
        return " [Speech heard this two ways. Live: \"\(live)\". Final: \"\(final)\". One of them misheard (often a name). Use the version that makes sense for this screen; if neither clearly does, ask ONE short question with `say` (e.g. \"Which account did you mean?\") and call `done`. Never act out a guess.]"
    }

    /// Opening something generic the request clearly calls for: a web search, a map, a new email, a settings pane.
    static func genericOK(_ ask: String, _ target: String) -> Bool {
        let t = target.lowercased()
        func has(_ p: String) -> Bool { ask.range(of: p, options: .regularExpression) != nil }
        if t.range(of: #"^(https?://)?(www\.)?(google|bing|duckduckgo)\.com/search|^(https?://)?(www\.)?google\.com/?$"#, options: .regularExpression) != nil {
            return has(#"\b(search|look up|lookup|google|find|what|who|when|where|how|why|weather|news|price|score)\b"#)
        }
        if t.hasPrefix("maps:") || t.contains("maps.apple") || t.contains("google.com/maps") { return has(#"\b(map|maps|directions?|route|drive|navigate|how far|where is|near me|nearby)\b"#) }
        if t.hasPrefix("mailto:") { return has(#"\b(email|e-mail|mail)\b"#) }
        if t.contains("systempreferences") || t.contains("settings") { return has(#"\b(setting|settings|wi-?fi|bluetooth|display|sound|battery|volume|brightness|network|wallpaper|dark mode|notifications?)\b"#) }
        // Built-in apps a request obviously means even without naming them.
        let apps: [(String, String)] = [("music", #"\b(play|song|music|album|playlist|artist)\b"#), ("calendar", #"\b(meeting|event|schedule|appointment|calendar)\b"#),
            ("messages", #"\b(text|message|imessage)\b"#), ("mail", #"\b(email|e-mail|mail|inbox)\b"#), ("notes", #"\b(note|notes|jot)\b"#),
            ("reminders", #"\b(remind|reminder|to-?do)\b"#), ("calculator", #"\b(calculate|calculator|times|plus|minus|divided|percent|tip)\b"#),
            ("weather", #"\bweather|forecast|temperature\b"#), ("facetime", #"\b(facetime|video call)\b"#), ("contacts", #"\b(contact|phone number)\b"#),
            ("photos", #"\b(photo|photos|picture|pictures)\b"#), ("finder", #"\b(file|files|folder|finder)\b"#), ("textedit", #"\b(document|write|type up)\b"#)]
        if let a = apps.first(where: { $0.0 == t.replacingOccurrences(of: ".app", with: "") }) { return has(a.1) }
        if t.hasPrefix("~") || t.hasPrefix("/") || t.hasPrefix("file:") { return has(#"\b(folder|file|downloads?|desktop|documents?|finder)\b"#) }
        return false
    }

    /// The user named this app or site itself ("Outlook", "Google Calendar", "my mail app"), not just a kind of
    /// thing ("email", "calendar") that the app on screen may well have.
    static func namedByName(_ heard: String, _ target: String) -> Bool {
        let generic: Set<String> = ["mail", "email", "calendar", "contacts", "contact", "notes", "note", "messages", "message", "reminders",
                                    "phone", "photos", "music", "maps", "map", "weather",   // not TextEdit, FaceTime, Finder, Calculator: those words only ever mean the app
                                    "leads", "inbox", "settings", "system", "preferences", "app", "apple", "http", "https", "www", "com", "net", "org"]
        let t = target.lowercased()
        if t.hasPrefix("mailto:") || t.hasPrefix("maps:") || t.hasPrefix("~") || t.hasPrefix("/") || t.hasPrefix("file:") || t.contains("/search") { return false }
        let hw = heard.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        let keys = t.components(separatedBy: CharacterSet.letters.inverted).filter { $0.count >= 3 }
        if keys.contains(where: { k in !generic.contains(k) && hw.contains { $0.hasPrefix(k) || (k.count > 4 && $0.hasPrefix(String(k.prefix(4)))) } }) { return true }
        // A built-in app named as an app: "my mail app", "the calendar app", "apple mail".
        let h = hw.joined(separator: " ")
        return keys.contains { k in h.contains("\(k) app") || h.contains("apple \(k)") }
    }

    static func namedIn(_ heard: String, _ target: String) -> Bool {
        let t = target.lowercased()
        // Words the user might say for this target.
        var keys = t.components(separatedBy: CharacterSet.letters.inverted).filter { $0.count >= 3 }
        let skip: Set<String> = ["http", "https", "www", "com", "org", "net", "app", "apple", "extension", "preference", "settings", "html", "search", "the", "and"]
        if t.hasPrefix("maps:") { keys = ["map", "direction"] }
        if t.contains("systempreferences") || t.contains("settings") { keys += ["setting", "preference"] }
        if t.hasPrefix("mailto:") { keys = ["mail", "email"] }
        if t.hasPrefix("~") || t.hasPrefix("/") { keys += ["folder", "download", "desktop", "document"] }
        let words = keys.filter { !skip.contains($0) || $0 == "settings" }
        // Whole words only, from their start: "mail" is not in "email" (it opened the Mail app for "open the email
        // from Verizon" while a web mail page was on screen).
        let hw = heard.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        let h = hw.joined()
        return words.contains { k in
            hw.contains { $0.hasPrefix(k) || (k.count > 4 && $0.hasPrefix(String(k.prefix(4)))) }
                || (k.count >= 6 && h.contains(k))   // "santan brewing" said for santanbrewing.com
        }
    }
}


// MARK: live dictation (see Dictation.swift)
extension Agent {
    /// New words while dictating: type the settled part straight into the field, no model call.
    func updateDictation(_ partial: String) {
        let fast = settings.speed == .fastest
        ActionRunner.queue.async {
            guard let d = self.dictation else { return }
            guard d.stillFocused() else { self.endDictation("the field lost focus"); return }
            guard let c = d.content(of: partial) else { return }
            let target = Dictation.settledPart(c)
            // Only move forward while they talk (no flicker from the recogniser changing its mind on old words);
            // the finished words fix everything at the end.
            guard target.count > d.typed.count else { return }
            d.reconcile(to: target, fast: fast)
            self.lastTyped = LastTyped(text: d.typed, pid: d.pid, field: d.field, at: CFAbsoluteTimeGetCurrent())
        }
    }

    /// The finished words for a dictation: fix the field to match them exactly, then hand anything left
    /// (a command said after the text) to the model. Returns true when the words were fully handled here.
    func finishDictation(_ final: String) -> Bool {
        guard dictating else { return false }
        let fast = settings.speed == .fastest
        // Never block the main thread on the action queue (actions call back to main): finish there, then come back.
        ActionRunner.queue.async {
            var note: String?
            var handled = false
            if let d = self.dictation {
                if !d.stillFocused() {
                    note = "(Live dictation stopped because the field lost focus. Glide had typed: \"\(d.typed)\". Check the field and finish it.)"
                } else if let c = d.content(of: final) {
                    let (text, command) = Dictation.splitCommands(c)
                    d.reconcile(to: text, fast: fast)
                    self.lastTyped = LastTyped(text: text, pid: d.pid, field: d.field, at: CFAbsoluteTimeGetCurrent())
                    Log.write("dictation finished: typed \"\(text)\"\(command.isEmpty ? "" : ", left for the model: \"\(command)\"")")
                    if command.isEmpty { handled = true }
                    else { note = "(Glide already typed the dictated text into the field exactly as: \"\(text)\". Don't type it again. Only do the rest: \"\(command)\".)" }
                } else {
                    note = "(Glide typed this live while they talked: \"\(d.typed)\". Compare it with their finished words and fix it with type replace=true if it's wrong.)"
                }
                self.endDictation(nil)
            }
            DispatchQueue.main.async {
                if handled {
                    self.liveDelivered = nil; self.livePending = nil; self.finalAfterLive = false
                    self.requests.append(final)
                    if self.loopTask == nil { self.m.set { $0.state = self.voice?.running == true ? .listening : .idle; $0.activity = "" } }
                    return
                }
                guard let note else { self.userInput(final, spoken: true); return } // dictation had already ended
                self.commitAllowance = min(3, self.commitAllowance + Guardrails.commitRequests(in: final))
                self.commitRetried = false; self.lastCommitLabel = nil
                self.talkOnly = false; self.lookOnly = Intent.of(final) == .screenQuestion
                self.liveDelivered = nil; self.livePending = nil
                self.finalAfterLive = true
                self.inbox.append(final + "\n" + note)
                self.requests.append(final)
                if self.loopTask == nil { self.startLoop() } else { self.interrupt = true }
            }
        }
        return true
    }

    /// Runner queue.
    func endDictation(_ why: String?) {
        if dictation != nil, let why { Log.write("dictation ended: \(why)") }
        dictation = nil
        dictating = false
        m.set { $0.activity = "" }
    }
}

// MARK: Return key, continuing text
extension Agent {
    /// nil if pressing Return here is fine. A "NOT…/The user…" string refuses; anything else is a note to add
    /// after typing without pressing Return. Runner queue.
    func returnGate(text: String?) -> String? {
        let risk = Guardrails.returnRisk()
        // An earlier OK never covers sending another message: each send needs its own "send".
        if risk != .send, recentlyApproved { return nil }
        switch risk {
        case .none: return nil
        case .send:
            if stepIsPartial { return "NOT pressed Return: here it sends the message, and the user is still speaking." }
            // Never send on its own: only after the user says send / submit / press enter, and then ask once first.
            guard sendAllowance > 0 else {
                Log.write("GUARD held Return: it would send and the user hasn't said to send")
                sendHolds += 1
                return text == nil
                    ? "NOT pressed: Return here sends the message, and the user hasn't said to send it. Leave the text in the box and wait for them to say \"send\"."
                    : " (did NOT press Return: it would send the message, and the user hasn't said to send. Leave it in the box and wait.)"
            }
            let what = text.map { "Send “\($0.prefix(60))”?" } ?? "Send this message?"
            guard askConfirm(what) else { return "The user said NO. Do not send it." }
            sendAllowance -= 1
            return nil
        case .commit:
            if !stepIsPartial && commitAllowance > 0 { commitAllowance -= 1; return nil }
            Log.write("GUARD held Return in a web form field (would submit)")
            return text == nil
                ? "NOT pressed: Return here would submit the form, and the user hasn't said to. Leave it and wait for them."
                : " (did NOT press Return: it would submit the form and the user hasn't said to. Wait for them.)"
        }
    }

    /// Text that carries on from what Glide just typed in the same field: drop a sentence end the speech
    /// recogniser guessed at a pause ("…right now. And" → "…right now and") and keep one space between.
    func continuation(_ text: String, explicit: Bool) -> String {
        guard lastTyped.continuable(), let first = text.first else { return text }
        let prev = lastTyped.text
        // Automatic only when Glide can tell it's the same field; otherwise the model must say so.
        let auto = (first.isLowercase || first == " ") && lastTyped.field != nil
        guard explicit || auto else { return text }
        var out = text
        var tail = prev
        var trailingSpace = false
        if tail.hasSuffix(" ") { tail.removeLast(); trailingSpace = true }
        if let end = tail.last, ".!?".contains(end) {
            Input.key("backspace", repeatCount: trailingSpace ? 2 : 1)
            usleep(15_000)
            lastTyped.text = String(tail.dropLast())
            trailingSpace = false
            Log.write("   continuing previous text: removed a guessed “\(end)”")
        }
        if !trailingSpace && !out.hasPrefix(" ") && !(lastTyped.text.last?.isWhitespace ?? true) { out = " " + out }
        return out
    }

    func noteTyped(_ text: String, replace: Bool) {
        let base = replace || !lastTyped.continuable() ? "" : lastTyped.text
        lastTyped = LastTyped(text: base + text, pid: frontPID, field: Dictation.focusedElement(), at: CFAbsoluteTimeGetCurrent())
    }
}

// MARK: click precision
extension Agent {
    /// The listed control whose words match `want`, nearest to `p` (within ~140 pt). Runner queue.
    func snapToElement(_ want: String, near p: CGPoint) -> (point: CGPoint, label: String)? {
        // Same rule as moving a click by on-screen text: the control must carry most of what was meant (numbers
        // weigh most), and never a Save/Add/Send-type control it didn't name (test course: "Add 5600 control valve"
        // was moved 85 px onto the "Add a part" heading).
        let hits = ax.lastElements.values.filter { e in
            guard TargetMatch.matches(target: want, label: e.label) == true, e.frame.width < 700, e.frame.height < 200,
                  TargetMatch.coverage(target: want, label: e.label) >= 0.5 else { return false }
            let risky = Guardrails.matches(Guardrails.commitLabels, e.label) || isSensitive(e.label)
            return !risky || TargetMatch.coverage(target: want, label: e.label) >= 0.99
        }
        // Already inside a matching control: keep the exact spot.
        if let inside = hits.first(where: { $0.frame.insetBy(dx: -3, dy: -3).contains(p) }) { return (p, inside.label) }
        guard let best = hits.min(by: { hypot($0.frame.midX - p.x, $0.frame.midY - p.y) < hypot($1.frame.midX - p.x, $1.frame.midY - p.y) }),
              hypot(best.frame.midX - p.x, best.frame.midY - p.y) < 140 else { return nil }
        return (CGPoint(x: best.frame.midX, y: best.frame.midY), best.label)
    }

    enum TextSpot { case near(CGPoint, String), far(CGPoint), none }

    /// Where the words `want` are on screen (on-device text recognition), relative to the spot the model chose.
    func locateText(_ want: String, near p: CGPoint) -> TextSpot {
        guard let img = capture.latestCGImage() else { return .none }
        var hits = TextFinder.find(want, in: img)
        if hits.isEmpty {
            // Not found as a phrase: look for its most telling word (numbers first: "150" beats "prompt").
            let ws = TargetMatch.words(want).sorted { TargetMatch.weight($0) > TargetMatch.weight($1) }
            for w in ws.prefix(2) where w.count >= 3 || w.contains(where: \.isNumber) {
                hits = TextFinder.find(w, in: img)
                if !hits.isEmpty { break }
            }
        }
        // Only words that are clearly the target count: "$150 a Month prompt" must never land on "+ Save current
        // prompt" because both say "prompt". And never move a click onto a Save/Send/Delete-type button it didn't name.
        hits = hits.filter { TargetMatch.coverage(target: want, label: $0.text) >= 0.5 }
        hits = hits.filter { h in
            let risky = Guardrails.matches(Guardrails.commitLabels, h.text) || isSensitive(h.text)
            return !risky || TargetMatch.coverage(target: want, label: h.text) >= 0.99
        }
        func global(_ h: TextFinder.Hit) -> CGPoint {
            CGPoint(x: capture.displayBounds.minX + h.box.midX / capture.scale, y: capture.displayBounds.minY + h.box.midY / capture.scale)
        }
        // Distance to the words' box (not its centre): a click anywhere in a wide field next to its text is fine.
        func box(_ h: TextFinder.Hit) -> CGRect {
            CGRect(x: capture.displayBounds.minX + h.box.minX / capture.scale, y: capture.displayBounds.minY + h.box.minY / capture.scale,
                   width: h.box.width / capture.scale, height: h.box.height / capture.scale)
        }
        func dist(_ h: TextFinder.Hit) -> CGFloat {
            let r = box(h)
            return hypot(max(r.minX - p.x, 0, p.x - r.maxX), max(r.minY - p.y, 0, p.y - r.maxY))
        }
        guard let best = hits.min(by: { dist($0) < dist($1) }) else { return .none }
        let q = global(best)
        if dist(best) < 40 { return .none }   // already on (or right next to) those words: click where it aimed
        return dist(best) < 160 ? .near(q, best.text) : .far(q)
    }
}
