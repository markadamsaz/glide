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
            ("Save lead.", .task), ("What does this button do", .task), ("Tyler from Santan Brewing", .task),
        ]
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

        print(fails == 0 ? "ALL PASS" : "\(fails) FAILED")
        return fails == 0
    }
}
