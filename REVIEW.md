# Glide review (branch `hyrum/review-fixes`)

Reviewed at `4bcc0ee` by reading every file in `Sources/` and `Remote/`, plus `README.md`, `build.sh` and `Info.plist`.

**Nothing here was compiled or run.** The review was done on a Windows PC with no Swift toolchain. Every fix was written by reading the code, so treat each one as unverified until it builds and passes on a Mac. The only check that ran: `node --check` on `Remote/app.js`, `Remote/sw.js` and `Remote/audio-worklet.js` (all pass, and none of them were changed).

Line numbers are for this branch.

## What to run first

```bash
./build.sh                                   # it only prints lines with "error", so any output is a failure
build/Glide.app/Contents/MacOS/Glide --parse-test
build/Glide.app/Contents/MacOS/Glide --logic-test
build/Glide.app/Contents/MacOS/Glide --self-test
build/Glide.app/Contents/MacOS/Glide --guard-probe
```

New test cases were added to `SelfTest.swift` (run by `--parse-test`) and `LogicTest.swift` (run by `--logic-test`). If a new case fails, the fix beside it is wrong, not the test.

Each fix is its own commit, so a bad one can be reverted alone with `git revert <hash>`.

## Fixed (most serious first)

### Safety gates

1. **Stop did not cancel a pending "Go ahead?"** `Agent.swift:291` (`haltTask`). The phone's Stop button and `#stop` left the question up. The action queue stayed blocked for up to 60 s, a later "yes" approved it, and the key paths (quit, Cmd+Delete, Cmd+Return, `Agent.swift:1211-1235`) pressed the key after Stop. Now Stop answers No.
   Test: ask for something that triggers a confirm, press Stop on the phone, then say "yes". Nothing should happen.

2. **Answers with "not" approved.** `Precision.swift:9`. "I'm not sure", "absolutely not", "not okay" and "I can't confirm that" each contain a yes word and no listed no word, so they approved a send or delete. `not` and any word ending in `n't` now decline.
   Test: `--logic-test`, then say "I'm not sure" at a confirm. Side effect: "why not" now declines.

3. **Modifier aliases and spacing went around the key guards.** `Guardrails.swift:159` (new `canonicalKeys`), `Agent.swift:1198`. `Input.key` treats `meta`, `super` and `win` as Command, but the guards only knew `cmd` and `command`. So `meta+shift+q` logged out, `super+q` quit with no question and `win+delete` trashed with no question. `"return "` (with a space) and `fn+return` skipped the Return send gate. `ctrl+m` and `ctrl+j` ran a command in a terminal (`Agent.swift:1781`). Keys are now put into one spelling before every check.
   Test: `--parse-test`. By hand, hard to trigger without a model that sends those spellings.

4. **Unknown key names pressed their first letter.** `Input.swift:136-146`. `cmd+comma` pressed Cmd+C, `cmd+period` pressed Cmd+P (print), `cmd+del` pressed Cmd+D, and the model was told "pressed". Unknown names now return an error to the model.
   Check: any key name you rely on that is not in `Input.keyCodes` (`Input.swift:167`) will now be refused. Add it to the table if so.

5. **A carriage return was typed as Return without tripping the newline guards.** `Agent.swift:1137` and the `dictate` case. `\r` in model text ran the line in Terminal and sent in chat boxes. `\r` and `\r\n` are now folded into `\n` before the checks.

6. **`open_url` could run things in Terminal.** `Guardrails.swift:173` (new `opensTerminal`), `Agent.swift:1280`. A `.command`, `.tool` or `.terminal` file, or an `ssh:`, `telnet:` or `x-man-page:` link, opens Terminal. The README says Glide never runs terminal commands. These are now refused. Not covered: an executable file with no extension.

7. **Phone Approve worked while the Mac was locked.** `RemoteServer.swift:284`. Every other phone command checks `allowCommand`. Now Approve does too. Decline still works.

### Crashes

8. **Negative `Content-Length` crashed the app.** `RemoteServer.swift:530`. `Content-Length: -5` passed the size check and trapped on the slice. Any local process could send it, before the identity check.

9. **WebSocket frame with a 64-bit length whose top bit is set crashed the app.** `RemoteServer.swift:618`. Same shape of bug, from a paired phone. Fragmented messages also had no total size limit (`RemoteServer.swift:628`). Both fixed.

10. **A huge `view` width crashed the app.** `RemoteServer.swift:247`. `Int(w * dpr)` traps on infinity or `1e300`. The value is clamped first.

11. **A non-finite number in a tool call crashed the action queue.** `Agent.swift:955` (`num`). `"nan"`, `"inf"` or `1e300` reached `Int(...)`. Such values now count as missing.

12. **A failed mic start crashed the next attempt.** `Voice.swift:90`. The tap stayed installed after `engine.start()` threw, so the retry installed a second tap on bus 0 (an exception). The tap is removed on failure.

### Logic and threading

13. **Moving the mouse during "Thinking" did not pause.** `Agent.swift:722-727`. The takeover cancels the stream, the loop read that as a "step cut off" race and retried before the paused check, and set the state back to Thinking. The retry is now skipped when paused. (Two commits: the fix and a small follow-up.)
    Test: give a task, move the mouse while the pill says Thinking. It should stay paused.

14. **A cancelled loop finishing late broke the loop that replaced it.** `Agent.swift:569` (`startLoop`). Its completion block cleared the new loop's handle, reset the HUD and could start a third loop. Loops are now numbered and only the newest runs the block.
    Test: Stop, then give a new request at once, a few times. Watch the log for two loops interleaving.

15. **Two notes saved in one turn lost the first.** `Memory.swift`. `remember` read `notes`, which only updates later on the main thread. There is now a lock-guarded copy.
    Test: "remember that X and also remember that Y", then check Settings and `memory.json`.

16. **Tailscale CLI output over about 64 KB stalled.** `Tailscale.swift:26` (`run`). Output was read only after exit, so `status --json` on a large tailnet blocked until the 8 s timeout and came back cut short. Glide showed "not connected" and every phone request got 401. Pipes are now drained while the command runs. **This is the largest change. Please test pairing, Publish and Unpublish, and the first-time "enable Serve" link.**

17. **A dead capture stream kept serving its last frame.** `ScreenCapture.swift:67`. Glide went on acting on an old screenshot. The frame is now cleared (the model is told there is no screenshot) and the stop is logged. Capture is still not restarted: see below.

18. **Dictation corrections over 200 characters left old text.** `Dictation.swift:106`. `Input.key` caps repeat at 200. It now backspaces in runs.

19. **Typing the same request twice within 12 s did nothing.** `Agent.swift:454`. The "heard twice" filter now applies to speech only.

20. **The Phone pane read the device list with no lock.** `PhonePane.swift:184`, `RemoteAuth.swift` (new `deviceList`). The server queue writes it on every authenticated request.

### README

21. **"Hears: Apple's on-device speech recognition. It's free and private" is not the default.** `README.md:35`. The default engine is `whisper` (`Settings.swift:71`), which uploads each utterance to OpenRouter (`assemblyai/universal-3-6-pro`). The line now says so. Still wrong and not changed: the Privacy line (`README.md:38`) only mentions screenshots, and `Info.plist:18` says speech is handled "on this Mac".

## Not fixed (your call)

Listed because they are design choices, or too risky to change without running the app.

**Safety**

- **One approval opens everything for 20 s.** `Agent.swift:899`, used at `903`, `1031`, `1037`, `1211-1230`. After you approve "Send it?", a Delete click or Cmd+Q in the next 20 s goes through with no question. Suggest tying the approval to the action that asked.
- **"Only open what the user named" is loose.** `Agent.swift:1848` (`namedIn`). Any 3+ letter part of the URL found inside the recent request passes, so `https://evil.example/open` passes for "open Safari". Any file path passes when the request mentions a folder, file or download.
- **Live words can approve before you finish.** `Agent.swift:513` (`livePartial`). "Okay, but change the subject first" approves on "Okay".
- **Stop can lose a race with a confirm that is just being put up.** `Agent.swift:907`. `askConfirm` sets the resolver in a `main.async` block. If Stop lands first, the question still appears. Small window. A `shouldSkip` check after `askConfirm` in the `key` case would close it.
- **Confirm timeout race.** `Agent.swift:912`. An approval at the 60 s mark sets `approvedUntil` although the action was already declined, so the next sensitive action in 20 s is auto-approved.
- **`commitAllowance` carries over between requests** (`Agent.swift:470`), while `sendAllowance` resets (`468`). Unsure if intended.
- **Return with `repeat`** uses one send allowance but can press several times.
- **The terminal list is fixed.** `Guardrails.swift:25`. The VS Code terminal, Ghostty and others are not on it.

**Phone remote**

- **The Tailscale identity check does not stop local processes.** The server listens on `127.0.0.1:8765`, so anything on the Mac can send its own `Tailscale-User-Login` header. Pairing codes and tokens still protect the live data. The README wording reads stronger than this.
- **`HTTPConnection` retain cycle.** `RemoteServer.swift:120`. `conn.onRequest` captures `conn`, so each request leaks one small object. The cycle is also what keeps the connection alive, so the fix needs care (clear `onRequest` when the connection finishes).
- **`upgrade` can send an empty `hello`** (`RemoteServer.swift:228`) if no snapshot has run yet.
- **`RemoteAuth.onChange` is never set** (`RemoteAuth.swift`), so the Phone pane only updates when it reloads itself. "Connected" is matched by device name (`PhonePane.swift:155`), so two phones with one name both show connected.
- **Unpublish removes the whole `:443` serve config**, not just Glide's rule.

**Threading**

- `history` and `streamTask` are touched from both the main thread and the loop task with no lock (`Agent.swift`).
- A quick stop then start can leave capture running after the session ends (`Agent.swift:279`, `334`).
- `Agent.swift:375` sets `micOn = true` even when `voice.start()` failed.

**Voice**

- A second reply that starts while the first is still playing calls `CloudSpeaker.stop()` (`SpeechVoices.swift:76`), which fires the first reply's completion and unmutes the mic early.
- No handler for `AVAudioEngineConfigurationChange`. Switching input device (AirPods in or out) likely leaves Glide deaf until the mic is toggled.
- Capture is not restarted after `didStopWithError` (`ScreenCapture.swift:67`).
- Spoken repeats inside 12 s ("scroll down", "scroll down") are still dropped as duplicates (`Agent.swift:454`).

## Unsure about

- **Swift details I could not compile-check.** The local class inside `Tailscale.run`, the tuple comparison in the new `keyKind` self-test, and `guard stream === self.stream` in `ScreenCapture.swift`. All look right by reading.
- **Whether `didStopWithError` also fires on a normal stop.** If it does, the new log line will appear on every session end. Harmless.
- **Whether CRLF matched `contains("\n")` before fix 5.** Swift treats `\r\n` as one Character, so it may not have. The fix covers both cases.
- **Approving the model's `confirm` tool does not grant a send allowance** (`Agent.swift:1389`), so a Send click right after may be held again unless the user said "send". This looks intended, so it was left alone.
