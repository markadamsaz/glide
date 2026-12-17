import Foundation

/// `Glide --logic-test`: the rules that decide when Glide may act, checked without touching the screen.
enum LogicTest {
    static func run() -> Bool {
        var fails = 0
        func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { fails += 1 } }

        // Chat and plain questions are answered, not acted on.
        let intents: [(String, Intent)] = [
            ("Can you hear me?", .chat), ("Hey Glide, can you hear me", .chat), ("Are you there?", .chat), ("testing", .chat),
            ("Thank you.", .chat), ("What can you do?", .chat), ("How's it going", .chat),
            ("Who was the 2nd president of the United States?", .question), ("How many ounces are in a pound?", .question),
            ("What is the capital of France", .question), ("Tell me who invented the telephone", .question),
            ("When did World War II end?", .question), ("What time is it?", .question),
            ("Open Safari", .task), ("Can you open Safari", .task), ("Can you send this message to Claude for me?", .task),
            ("What's on my screen?", .task), ("Add lead.", .task), ("Who emailed me today?", .task),
            ("How do I forget a wifi network", .task), ("Go to my iMessage and send a message to Garrett", .task),
            ("Save lead.", .task), ("What does this button do", .screenQuestion), ("Tyler from Santan Brewing", .task),
        ]
        let more: [(String, Intent)] = [("Hmm, what about that one", .screenQuestion), ("What is this?", .screenQuestion),
            ("Is that the right button?", .screenQuestion), ("What do you see on my screen?", .task), ("Can you click that one", .task),
            ("Open that one", .task), ("Okay, go to my inbox", .task), ("What's 12 times 12?", .question)]
        // Misheard requests and Chrome profiles (the "Mark Adams AZ account" failure).
        check(Agent.heardTwoWays(live: "Click and Mark Adams a", final: "Click, send, mark, add items, AC account.") != nil, "misheard name flagged")
        check(Agent.heardTwoWays(live: "Open the calculator and work", final: "Open the Calculator app and work out seven times six.") == nil, "matching speech not flagged")
        let profs = [ChromeProfiles.Profile(dir: "Default", name: "Mark"), ChromeProfiles.Profile(dir: "Profile 3", name: "MarkAdamsAZ"),
                     ChromeProfiles.Profile(dir: "Profile 2", name: "arizonacommercialequipment.com")]
        check(ChromeProfiles.match("Mark Adams AZ", in: profs)?.dir == "Profile 3", "profile Mark Adams AZ -> Profile 3")
        check(ChromeProfiles.match("Mark", in: profs)?.dir == "Default", "profile Mark -> Default")
        check(ChromeProfiles.match("arizona commercial equipment", in: profs)?.dir == "Profile 2", "profile arizona commercial equipment -> Profile 2")
        check(ChromeProfiles.named(in: "go into Chrome and open the Mark Adams AZ account", in: profs)?.dir == "Profile 3", "profile named in a sentence")
        check(ChromeProfiles.spoken("MarkAdamsAZ") == "Mark Adams AZ", "profile spoken form")
        for (s, want) in more { check(Intent.of(s) == want, "intent \"\(s)\" -> \(want) (got \(Intent.of(s)))") }
        for (s, want) in intents { check(Intent.of(s) == want, "intent \"\(s)\" -> \(want) (got \(Intent.of(s)))") }

        // Asking to save/submit counts; dictating details does not.
        let commits: [(String, Int)] = [
            ("Add lead.", 1), ("Save lead.", 1), ("Okay, and then let's add a lead.", 1), ("Save it", 1),
            ("Tyler from Santan Brewing", 0), ("His email is cheftyler@santanbrewing.com", 0), ("add the email address", 0),
            ("add his phone number 480 534 1900", 0), ("Send this email, please.", 0), ("that's it, save", 2),
            ("And then in the notes say that Baker Commodities is doing their grease traps right now.", 0),
        ]
        for (s, n) in commits { check(Guardrails.commitRequests(in: s) == n, "commit words in \"\(s)\" = \(n) (got \(Guardrails.commitRequests(in: s)))") }
        let labels: [(String, Bool)] = [("Save", true), ("Save Lead", true), ("+ Add Lead", true), ("Create", true), ("Submit", true),
                                        ("Leads", false), ("Notes", false), ("Cancel", false), ("Address", false), ("Additional info", false)]
        for (l, want) in labels { check(Guardrails.matches(Guardrails.commitLabels, l) == want, "commit button \"\(l)\" = \(want)") }

        // Dictation: the text after the anchor, live and final.
        let d = Dictation(anchor: "say that", pid: 0, field: nil, typed: "")
        check(d.content(of: "And then in the notes, say that Baker commodities is doing") == "Baker commodities is doing", "dictation content (live, Apple commas)")
        check(d.content(of: "And then in the notes say that Baker Commodities is doing their grease traps right now.") == "Baker Commodities is doing their grease traps right now.", "dictation content (final, Whisper)")
        check(Dictation.settledPart("Baker commodities, is doing their grease,") == "Baker commodities, is doing their", "live text holds back the last word and guessed punctuation")
        let sc = Dictation.splitCommands("Baker Commodities is doing their grease traps right now. Save lead.")
        check(sc.text == "Baker Commodities is doing their grease traps right now." && sc.command == "Save lead.", "final words split text / command (got \"\(sc.text)\" | \"\(sc.command)\")")
        let sc2 = Dictation.splitCommands("I'll be there at 5. See you then.")
        check(sc2.command.isEmpty, "two sentences of text are all text")
        let d2 = Dictation(anchor: "", pid: 0, field: nil, typed: "")
        check(d2.content(of: "Hello there") == "Hello there", "empty anchor = whole utterance")
        let d3 = Dictation(anchor: "tell him", pid: 0, field: nil, typed: "")
        check(d3.content(of: "Tell them I'm running late") == nil, "missing anchor -> nil (model fixes it)")

        // Only open what the user named (or what the request obviously means).
        let opens: [(String, String, Bool)] = [
            ("add the lead tyler from santan brewing.", "https://app.hubspot.com/contacts/8500647/objects/0-1/views/all/list", false),
            ("add the lead tyler from santan brewing.", "Google Chrome", false),
            ("open hubspot and add a lead", "https://app.hubspot.com/contacts", true),
            ("search for pizza near me", "https://www.google.com/search?q=pizza+near+me", true),
            ("directions to tucson", "maps://?daddr=Tucson", true),
            ("play some jazz", "Music", true),
            ("schedule a meeting with dan tomorrow", "Calendar", true),
            ("text garrett that i'm late", "Messages", true),
            ("turn on dark mode", "x-apple.systempreferences:com.apple.Appearance-Settings.extension", true),
            ("go to youtube", "https://youtube.com", true),
            ("add a note that the trap is full", "https://notion.so", false),
        ]
        for (ask, target, want) in opens {
            let ok = Agent.namedIn(ask, target) || Agent.genericOK(ask, target)
            check(ok == want, "open \"\(target.prefix(50))\" for \"\(ask)\" = \(want)")
        }

        // Answers to "Go ahead?": any natural yes approves, a no always wins, filler keeps waiting (never a silent decline).
        let answers: [(String, ConfirmWords.Answer)] = [
            ("Go ahead", .approve), ("Go ahead.", .approve), ("Alright, go ahead", .approve), ("Um, yes", .approve),
            ("Yeah send it", .approve), ("Okay", .approve), ("Sure.", .approve), ("Please do", .approve), ("Sounds good", .approve),
            ("Yes please", .approve), ("Glide go ahead", .approve), ("Do it", .approve),
            ("No", .decline), ("No, don't send it", .decline), ("Wait", .decline), ("Hold on", .decline), ("Cancel", .decline),
            ("Don't", .decline), ("Not yet", .decline), ("Okay wait", .decline), ("Never mind", .decline),
            ("I'm not sure", .decline), ("Absolutely not", .decline), ("That isn't right", .decline), ("I can’t confirm that", .decline),
            ("Um", .unclear), ("Uh", .unclear), ("Now please", .unclear), ("Click the second one", .unclear),
        ]
        for (s, want) in answers { check(ConfirmWords.classify(s) == want, "answer \"\(s)\" -> \(want) (got \(ConfirmWords.classify(s)))") }
        check(ConfirmWords.isFiller("Um") && ConfirmWords.isFiller("uh, hmm") && !ConfirmWords.isFiller("Send it to Dana"), "filler words keep the question open")
        check(ConfirmWords.isBareAnswer("Go ahead.") && !ConfirmWords.isBareAnswer("Yes and then open the next email and send that one too"), "bare answers vs. new instructions")

        // Return in a chat box sends only when the user said to send.
        let sends: [(String, Int)] = [
            ("Can you type to Claude and say what is going on", 0), ("Type hi to Claude and send it", 1), ("send it", 1),
            ("Tell him I'm running late", 0), ("Type it but don't send it", 0), ("press enter", 1), ("Send the first one", 1),
            ("Write the message without sending", 0),
            ("Type hi there and send it, then type see you later but don't send that one", 1), ("Send it and then send the other one too", 2),
        ]
        for (t, n) in sends { check(Guardrails.sendRequests(in: t) == n, "send words in \"\(t)\" = \(n) (got \(Guardrails.sendRequests(in: t)))") }

        check(ConfirmWords.classify("Alright, ready?") == .unclear, "a question back isn't a yes")
        check(ConfirmWords.classify("Alright, go ahead") == .approve, "alright go ahead approves")
        check(SpeechPick.choose(whisper: "No, I said, did Claude say that the changes are live? Amaskinjö, hvað sýn?", phone: "I said did Claude say that the changes are live") == "I said did Claude say that the changes are live", "foreign whisper replaced")
        check(SpeechPick.choose(whisper: "Open my inbox", phone: "open my in box") == "Open my inbox", "good whisper kept")
        check(Intent.of("No, I said, did Claude say that the changes are live?") == .screenQuestion, "correction question is a screen question")
        do {   // silence trimming keeps the speech, drops the room noise around it
            var s = [Int16](repeating: 0, count: 16000 * 6)
            for i in 0..<s.count { s[i] = Int16.random(in: -150...150) }
            for i in (16000 * 3)..<(16000 * 4) { s[i] = Int16(8000 * sin(Double(i) / 9)) }
            let t = RemoteAudio.trimSilence(s)
            check(t.count > 16000 && t.count < Int(16000 * 1.8), "trim keeps ~1 s of speech plus margins (got \(Double(t.count) / 16000) s)")
        }
        // Remarks aren't tasks; typing must be asked for.
        for t in ["Mmm. Good", "okay thanks", "Cool.", "Yeah, nice", "Hmm"] { check(RequestWords.isAcknowledgment(t), "remark: \(t)") }
        for t in ["Okay, go to my inbox", "Good, now send it", "Can you go to Chrome?"] { check(!RequestWords.isAcknowledgment(t), "not a remark: \(t)") }
        check(!RequestWords.typingAsked(request: "Mmm. Good", typed: "Wait, why does it say \"Now working in glide\" below the file list?"), "screen text refused")
        check(RequestWords.typingAsked(request: "Write a note saying I'll be late", typed: "I'll be late tonight, sorry!"), "write verb allows")
        check(RequestWords.typingAsked(request: "Now go to my spam.", typed: "in:spam"), "own words allow")
        check(RequestWords.typingAsked(request: "Open Safari and go to wikipedia.org", typed: "wikipedia.org"), "url allowed")

        // Click targets: the words it meant vs. the words under the pointer.
        let targets: [(String, String?, Bool?)] = [
            ("Send", "→Send", true), ("Email List", "• Email List", true), ("Robert Abella", "Robert Abella", true),
            ("bookmark under AI email generator", "Sign In", false), ("Generate Emails", "Generate Emails", true),
            ("Open in Outlook", "7 Open in Outlook", true), ("bookmark icon", "AI Email Generator", nil),
            ("Send", nil, nil), ("Mail - Mark - Outlook tab", "New Tab", false),
        ]
        for (t, l, want) in targets {
            let got = TargetMatch.matches(target: t, label: l)
            check(got == want, "target \"\(t)\" vs \"\(l ?? "nil")\" = \(String(describing: want)) (got \(String(describing: got)))")
        }
        // Moving a click onto other words needs most of the target: the Dec 16 loop moved "$150 a Month prompt"
        // onto "+ Save current prompt" because both said "prompt".
        for (t, l, ok) in [("$150 a Month prompt", "+ Save current prompt", false), ("$150 a Month prompt", "$150 a Month", true),
                           ("Mark Adams profile menu item", "Mark Adams", true), ("Deleted Items", "Deleted Items", true),
                           ("LinkedIn bookmark", "Google Keep", false)] {
            let c = TargetMatch.coverage(target: t, label: l)
            check((c >= 0.5) == ok, "move click \"\(t)\" onto \"\(l)\" = \(ok) (coverage \(String(format: "%.2f", c)))")
        }

        check(Agent.wordsAdded("Go to deleted", "Go to deleted items.") == 1 && Agent.wordsAdded("Click the $150 a Month", "Click the $150 a Month saved prompt") == 2
              && Agent.wordsAdded("Go to deleted", "No, go to drafts") == 99, "finished words added after the live words")
        for (t, n) in [("Add the 50 pound bag of Morton water softener salt to my cart", 2), ("Put the Diamond Crystal Bright and Soft in the cart", 2),
                       ("add to cart", 2), ("Search for ice melt", 0), ("Type holiday ice melt special into the email generator", 0),
                       ("Assign work order 1042 to Maria Lopez", 2), ("asign wo 1053 to dev pls", 2), ("Put a note on work order 1035 saying they want a call", 2),
                       ("We just got 40 bags of the 50 pound salt in, update the inventory", 2), ("can you take two brine tanks out of stock", 2),
                       ("Add two 40 pound bags of salt to work order 1049", 2), ("on dispatch move 1057 over to Jordan", 2),
                       ("New lead Tyler Brooks from Santan Brewing", 0), ("his email is tyler at santan brewing dot com", 0),
                       ("Change the phone number to 602 555 1234", 0), ("type 480 into the phone field", 0), ("Show me Kevin's scheduled work orders", 0),
                       ("What notes are on work order 1057?", 0), ("Why aren't you clicking the Winter Special prompt?", 0),
                       ("Select Marcus Bell, write pool salt discount in the generator and click Generate Emails", 1)] {
            check(Guardrails.commitRequests(in: t) == n, "commit asked in \"\(t)\" = \(n) (got \(Guardrails.commitRequests(in: t)))")
        }
        // App memory: which app a screen is, and what it may store.
        check(AppMemory.key(app: "Google Chrome", url: "https://www.mail.google.com/u/0/#inbox") == "mail.google.com", "app key from a website's host")
        check(AppMemory.key(app: "Google Chrome", url: "http://fleetline.localhost:8777/fleet.html?v=3") == "fleetline.localhost", "app key for a *.localhost site")
        check(AppMemory.key(app: "Google Chrome", url: "http://127.0.0.1:8777/crm.html?v=2") == "127.0.0.1:8777/crm.html", "app key for a local dev page")
        check(AppMemory.key(app: "Notes", url: nil) == "notes", "app key for a native app")
        check(AppMemory.same("Assign: ⋯ on row → Assign technician… → Save assignment", "assign — ⋯ on row, Assign technician, Save assignment"), "same app note in other words")
        check(!AppMemory.same("Add a part: Parts tab → Find a part → ＋ item", "Add a note: Notes tab → Write a note → Save note"), "different app notes")
        check(AppMemory.looksSecret("login password: hunter22") && AppMemory.looksSecret("card 4111111111111111") && !AppMemory.looksSecret("Settings → Users tab → Remove"), "app notes refuse secrets")
        check(Agent.continues("Open a new", "Open a new tab and go to adaptive AI") && Agent.continues("Go to deleted", "Go to deleted items"), "finished words that carry on keep the step going")
        check(!Agent.continues("Click the save", "Click the save, no wait, the cancel button"), "a correction still stops it")
        check(Agent.targetSaid("Email List", in: "go to adaptive ai and open the email list button on") && !Agent.targetSaid("bookmark icon under AI email generator", in: "click that little bookmark"), "a click goes once its target is named")
        check(Agent.textFinished("Verizon", in: "search for verizon and open") && !Agent.textFinished("holiday ice", in: "type holiday ice"), "typing goes once more words came after it")
        check(Agent.safeLiveKey("cmd+t") && !Agent.safeLiveKey("return") && !Agent.safeLiveKey("cmd+w"), "only harmless keys go mid-sentence")
        check(!Agent.namedByName("open the email from verizon", "Mail") && !Agent.namedByName("check my calendar for friday", "calendar.google.com")
              && !Agent.namedByName("add a lead for joe", "Calendar"), "a kind of thing doesn't name an app (look on screen first)")
        check(Agent.namedByName("open textedit and make a new document", "TextEdit") && Agent.namedByName("open finder", "Finder")
              && !Agent.namedByName("check my email", "Mail"), "app-only names (TextEdit, Finder) count as named")
        check(Agent.namedByName("go to my mail app", "Mail") && Agent.namedByName("open outlook", "Microsoft Outlook")
              && Agent.namedByName("check google calendar", "calendar.google.com") && Agent.namedByName("open apple mail", "Mail"), "naming the app opens it")
        check(!Agent.namedIn("open the email from verizon", "Mail"), "\"email\" doesn't name the Mail app")
        check(Agent.namedIn("open mail and find dana", "Mail") && Agent.namedIn("check my emails in outlook", "Microsoft Outlook"), "naming an app still works")
        check(RequestWords.typingAsked(request: "show unasigned orders", typed: "unassigned"), "a misspelled word still counts as the user's")
        check(RequestWords.typingAsked(request: "his email is tyler at santan brewing dot com", typed: "tyler@santanbrewing.com"), "a spoken email counts as the user's")
        check(!RequestWords.typingAsked(request: "open work order 1042", typed: "WO-1049 Thornton gate code"), "words read off the screen still don't")
        check(Guardrails.matches(Guardrails.commitLabels, "Generate Emails") && Guardrails.matches(Guardrails.commitLabels, "Run report"), "Generate / Run buttons wait to be asked")
        check(TargetMatch.coverage(target: "Add 5600 control valve", label: "Add a part") < 0.5, "a click meant for one part never snaps to the \"Add a part\" heading")
        check(TargetMatch.coverage(target: "Add Control valve 5600SXT", label: "+ Control valve 5600SXT VLV-5600 · 5 on hand") >= 0.5, "a click still snaps to its own item")
        print(fails == 0 ? "ALL PASS" : "\(fails) FAILED")
        return fails == 0
    }
}
