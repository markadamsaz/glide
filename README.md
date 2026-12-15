# Glide

A local, Skydive-style "talk to your Mac and watch it work" app. It runs on your Mac and uses any OpenRouter model.

## Setup (once)

```bash
./build.sh --install
open ~/Applications/Glide.app
```

1. **Settings** opens on first launch. Paste your OpenRouter key (`sk-or-…`), then click **Save key** and **Test**. The key is saved only in `~/Library/Application Support/Glide/openrouter.key`, which only your user can read. Setting `OPENROUTER_API_KEY` in the environment also works.
2. Allow these in **System Settings ▸ Privacy & Security**: **Accessibility**, **Screen Recording**, **Microphone** and **Speech Recognition**. Quit and reopen Glide after granting Screen Recording.
   - `build.sh` signs Glide with a private key it creates once in `signing/` (never committed), so permissions survive rebuilds.

## Using it

| | |
|---|---|
| Start / stop | **⌃⌥Space**, the Dock icon, or the menu bar wind icon |
| Talk | Just speak. Glide starts as soon as you pause, and you can keep talking while it works |
| Type | The text box in the bar |
| Stop instantly | **Esc Esc** or the red stop button |
| Take over | Move your mouse. Glide pauses until you say or type something |
| Speed | **Default** / **Fastest** toggle in the bar |
| Approvals | Before sending, deleting, posting, buying or paying, Glide asks first. Say "yes" / "go ahead", click **Go ahead**, or press **⌘↩**. A plain Return never approves. Glide checks Send/Delete/Pay-type buttons itself, even if the model forgets to ask |

Glide can draw on your screen (labels, arrows, circles, a live scoreboard). It uses on-device text recognition (`find_text`) to find the exact position of words before drawing around them. Ask it to "show me where to click" or "draw that".

## How it works

- **Sees**: ScreenCaptureKit streams the main display continuously (15 fps, or 30 fps on Fastest), with Glide's own windows left out. Each step sends the newest frame, so looking costs nothing.
- **Knows what's clickable**: the Accessibility API lists the front app's buttons, links and fields with exact positions. The model clicks `element 12` instead of guessing pixels. Chrome and Electron apps get their web tree switched on automatically.
- **Hears**: Apple's on-device speech recognition. It's free and private, and partial words show live.
- **Fast loop**: one streaming OpenRouter request per step, kept on a warm connection. Each tool call runs **the moment it finishes streaming**, while the model is still writing the next one. After acting, Glide waits only until the screen stops changing, then looks again.
- **Safety**: a confirmation gate before sending, deleting or paying, which Glide enforces itself on Send/Delete/Pay-type buttons and ⌘↩. Your mouse always wins, Esc Esc kills everything, and instructions that appear on screen are ignored.
- **Privacy**: screenshots go only to OpenRouter and the model you choose. Nothing is saved to disk.

## The Glide window

Click the Glide app (Dock, Finder or Spotlight) or choose "Open Glide…" from the menu-bar icon:
- **Model**: switch the AI model any time (cost and speed shown for each), or type any OpenRouter model id.
- **Memory**: teach Glide something in one line, and browse, search, edit or delete everything it remembers (marked "You taught this" or "Glide learned this").
- **Usage**: what Glide has cost you today / last 7 days / this month / all time (with cost per request), a 14-day chart split into AI vs voice, spend by model, and your OpenRouter key's own totals and remaining limit. Glide's log is kept on this Mac in spending.json.
- **Settings**: API key, speed, mouse speed, voice.

## Model

Default is `google/gemini-3-flash-preview`. Benchmarked on real recorded Glide screens, then live end to end (Calculator, Maps, System Settings):

| Model | Live tasks finished | Typical task | Cost per step |
|---|---|---|---|
| Gemini 3 Flash (default) | 3/3, 2–4 steps | 4–9 s | ~$0.003 |
| Claude Sonnet 5.5 | 3/3, 2 steps | ~4 s | ~$0.005–0.02 (cached) |
| Claude Haiku 5.5 | 3/3 but guesses on harder screens | ~4 s | ~$0.0007 |
| Gemini 3.8 Flash | 3/3 but 6 steps on Calculator | 6–20 s | ~$0.004 |
| DeepSeek v4.1 Flash | 2/3 (lost in Maps) | 5–15 s | ~$0.0002 |
| Gemini 3.1 Flash-Lite | 2/3 (lost in Maps) | 4–8 s | ~$0.001 |

Switch to Sonnet in Settings for the most reliable recovery when things go wrong.

## Smarter when stuck

- `lookup_contact` fuzzy-searches your address book on this Mac, so "Hirum Hurts" finds "Hyrum Hurst" (asks for Contacts access once).
- Rules for recovering: never stop after one failure, try sound-alike spellings / fewer letters, retype with `replace=true`, only call `done` after seeing the result.
- The cursor glides visibly (0.2–0.45 s, slight arc) with a blue halo while Glide drives it; the halo shows in your screen recordings.

## No phantom speech, no chatter

- Whisper invents "Thank you." and tags like `*click*` / `[Music]` for typing and room noise. Glide strips those, always drops a bare "thank you / thanks for watching / bye", and only passes a clip on if Apple's on-device recognizer also heard real words at the same moment.
- One message per request: either one `say` or the `done` summary, and nothing repeated within 45 s (enforced in code). Non-requests (thanks, okay, someone else talking) get no reply.
- Instant local commands, no model round-trip: "stop", "cancel", "never mind", "wait" stop the current task; "stop listening" ends the session.
- After typing, Glide reads the field back and tells the model if the text didn't land.

## Acting while you talk

Like Skydive, Glide starts before you finish a sentence. Apple's on-device recognizer streams your words instantly, and as soon as they contain a complete, harmless first step ("Open Notes and…", "Go to YouTube and…"), the model does it while you keep talking. It won't type words you're still saying, and it can't send, delete, confirm or finish mid-sentence (Glide refuses those in code, not just in the prompt). When you pause, Whisper's accurate transcript arrives as "user finished speaking", and Glide does only what's left, or fixes course if the ending changed the meaning. If Whisper is slow (it sometimes takes 5–10 s on OpenRouter), a backup request goes out after 1.8 s. Turn it off in Settings ▸ "Start acting while I'm still talking".

Testing: `Glide --dump-prompt` prints the system prompt and tools for offline model tests. With `--dev-inbox`, inbox lines starting with `~` are live words and lines starting with `!` are finished speech.

## Memory

Glide keeps up to 40 one-line notes about what you mean ("'my scratchpad' = the Glide test note in Notes", preferences, corrections) in `~/Library/Application Support/Glide/memory.json`. It saves them in the same step it's already taking, so learning costs no extra time. See or delete them in Settings ▸ Memory.

## Focus safety

Glide never clicks a spot that's covered by another app's window, and never types or presses keys unless the app it's looking at is in front. If a click switches apps, it stops and looks again before doing anything else.

## Log

`~/Library/Logs/Glide.log` records each step: timings, tool calls, results, and how each approval was given. It contains no screenshots or audio.

## Tests

```bash
build/Glide.app/Contents/MacOS/Glide --parse-test   # streaming parser, no key needed
build/Glide.app/Contents/MacOS/Glide --self-test    # screen capture, accessibility scan, overlay; never clicks
open ~/Applications/Glide.app --args --dev-inbox    # then write a task to ~/Library/Application Support/Glide/inbox.txt
```

## Drawing on your screen
Glide draws like a person sketching with a pen: wobbly strokes that draw themselves on, loops that overshoot,
open arrowheads, marker highlights, underlines, handwritten labels, and **note cards** it can pin to your screen
(steps, numbers, reminders). Pick the handwriting in **Settings ▸ Drawing on your screen**.
Marks given an element `[id]` fit that control's exact outline; circles aimed by position snap to the nearest control.
Glide won't draw at a position on a screen it hasn't looked at yet (after opening an app or page it looks first).

## Positions for Gemini
Gemini models point on a 0–1000 grid, not in pixels. With a `google/` model Glide gives and reads every position
(element centres, cursor, text boxes, clicks, drawings) on that grid, which fixed clicks and drawings landing
far below their target.

## Faster opening
`open_url` handles web addresses, app links (`maps://?saddr=…&daddr=…`, `x-apple.systempreferences:…`) and folders
(`~/Downloads`), can choose the browser, and waits until the page or app is in front, so no extra wait/return steps.
After opening, Glide waits for the new window's controls to finish loading before it looks.

## Safety limits (enforced in code, not just asked of the model)
- Never presses Allow / Trust / Grant on permission prompts, and never clicks or types inside System Settings'
  privacy, security, sharing, users or password panes (it may open them and point).
- Never types into password fields, runs terminal commands, empties the Trash, erases or permanently deletes,
  logs out, force-quits, or changes Glide's own window/settings.
- Moving something to the Trash (⌘⌫, Delete buttons) and quitting an app (⌘Q) need your OK in the pill.
- `Guardrails.swift`; tested by `Glide --parse-test` and `Glide --guard-probe`.

## Acting while you talk
- Starts on each settled part of a sentence: "open Calculator and see what 58 times 19 is and then go into Maps…"
  opens Calculator and works out the answer before you finish speaking.
- Mid-sentence it only opens apps/sites you have actually named (no guessing from "go on…" or from memory).
- Corrections ("no sorry", "actually", "I meant") drop any stale action already on its way, and it undoes gently
  (never by quitting apps). A step cut off by new words is retried instead of silently stopping.

## Speed
- Gemini goes through Google's Vertex route (~1.4 s to first action vs ~3.4 s on the default route).
- Simple "open X" requests finish in one step; no extra settle wait after actions that already waited.
- Typical tasks: 2–3 s. Short text is typed key by key (Calculator only reads one character per key event).
- A loop breaker stops the model repeating the same action three times.

