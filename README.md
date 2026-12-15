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

## Models

Pick any model in Settings: any OpenRouter model id that takes images and supports tools.

- `anthropic/claude-haiku-5.5` (default): cheapest reliable option, about $0.001 per step, built for computer and browser use.
- `openai/gpt-6.1-terra`: the model OpenAI says Skydive is built on. Costs about 10× more; use it when Haiku struggles.
- `google/gemini-4-hydrogen`: very fast.

The bar shows each step's response time in ms and the session cost so far.

## Speed vs real Skydive

Skydive streams video straight into a model running on OpenAI's own servers. Glide instead goes through OpenRouter, one request per step. The first token of each step usually takes 0.4–2 s, depending on the model and provider. Glide claws back speed by acting while the model is still streaming, doing several actions per step, using Accessibility targets, and waiting only as long as the screen needs. Expect roughly 1–3 actions per second on simple UI work, not Skydive's 300 clicks a minute.

## Look

Glide sits at the top centre of the screen, like Skydive: a soft blue cloud with a pointer that ripples when you talk, a "Listening ⏹" / "Working ⏹" pill, and the pill itself grows into Glide's replies (and confirmations, and the typing box), then shrinks back. The cloud and pill never move. Click the cloud to type, right-click it for speed, mic and cost. The UI shows up in your own screen recordings, but Glide's own screenshots leave it out.

`build/Glide.app/Contents/MacOS/Glide --render-assets <dir>` exports the UI as transparent PNGs plus a 60 fps frame sequence of the cloud talking, for videos.

## Listening

Glide hears you with **Whisper** (`openai/whisper-large-v3-turbo` on OpenRouter): it detects when you start talking, cuts the clip when you pause, and transcribes it (about 0.7–1.5 s, about $0.0001 per sentence). Whisper's usual guesses on background noise ("Thank you.") are dropped. Settings ▸ Speech recognition can switch to Apple's on-device recognizer, which is live and free but less accurate. Test without a mic: `build/Glide.app/Contents/MacOS/Glide --whisper-test some.wav`.

## Model

Default is `anthropic/claude-sonnet-5.5`. In side-by-side live tests (Calculator, TextEdit, Maps, a misspelled contact) it finished every task in 2–3 steps of ~1.5 s, while Haiku guessed ("done" before looking) and GPT-6.1 Terra was slower here. The instructions and tools are prompt-cached, so after the first step a step costs about $0.005 (a typical task is 1–4¢). Pick a cheaper model in Settings.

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
