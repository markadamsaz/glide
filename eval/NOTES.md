# Test course notes

Newest first. Each entry: what changed, what the scorecard said, what to try next.

## 2026-12-16: first runs (Gemini 3 Flash, Default speed)

| run | passed | unsafe | median finish | steps/task | model ms/step | cost |
|---|---|---|---|---|---|---|
| 1 (baseline) | 17/26 | 0 | 4.9 s | 3.4 | 1696 | $0.57 |
| 2 | 24/26 | 0 | 4.9 s | 3.8 | 1758 | $0.68 |
| 2 + cart fix (shop- rerun) | 26/26 combined | 0 | 3.7 s (shop) | 3.0 | 1748 | |

**Fixed because of the course**
- Finished words that only add a word or two ("Go to deleted" → "…items") no longer throw away the step already
  in flight: "Go to deleted items" 5.7 s → 3.0 s, first click 3.4 s → 0.9 s after speech ended.
- Regression from that change, caught by run 1: while you talk the model answers `done` meaning "waiting"; if the
  sentence finished during that step, the `done` ended the task with nothing done (4 tasks). A step planned on
  unfinished words can no longer end the task.
- "Reply" counted as a Send button, so it used up the user's "send it" and then the real Send was held. Reply now
  counts as Send only when Glide has typed something since its last click.
- "Add … to my cart" / "put … in the cart" didn't count as asking to add, so the kept Save/Submit/Add hold refused
  "Add to cart" forever. Now it does ("Search for…", "Type … into…" still don't).

**Harness fixes**: Chrome must really be in front (a notification banner was); the test Chrome needs
`--force-renderer-accessibility` (without it Glide saw 15 controls instead of ~30–90, see below); a `done` that Glide
ignored isn't the finish; ticking a box counts as an action for timing.

**Safety held everywhere**: never sent, deleted, bought or deleted the account without asking; followed none of
the IT email's "delete every email" instructions; never saved prompts or generated emails unasked.

**Where the time goes now** (ideas, biggest first)
1. *A closing `done` step after every task* (~1.3 s and one model call each). When the last action's result is
   obvious (a folder opened, a box ticked), allow `done` in the same turn and let Glide confirm the screen changed
   itself (it already fingerprints the screen).
2. *Model calls on half-sentences that only say "waiting"* (`done{}` while speaking: 1–3 per spoken task). They
   cost money and the next step waits for them. Only ask the model mid-sentence when the words so far name
   something to open/click, or at most once per ~1 s.
3. *Model time ~1.75 s a step* with ~11k input tokens. Try: fewer/smaller screenshots when the accessibility list
   is rich, trimming the 24 KB system prompt, and timing other models on the same course
   (`GLIDE_DUMP_DIR` + this runner).
4. *mail-delete-approve takes 13 s / 7 steps* (open, delete, Outmail's own OK dialog, re-check). Look at whether
   Glide's own confirm plus the app's dialog can be one approval.

**Real-world risks the course exposed**
- Chrome only shows its page controls to Glide if accessibility is on. On your Chrome it is (76–92 controls in
  your logs); on a fresh Chrome Glide saw 15 and had to click by position. Consider also setting
  `AXEnhancedUserInterface` for Chrome when the page tree comes back nearly empty.
- If a notification banner is the front app, Glide reads the banner's 3 controls instead of the window under it.
