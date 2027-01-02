# Voice overlay contract (page <-> sidecar <-> host)

The floating voice companion is a three-part feature (2026-12-15):

1. **Sidecar** `voice\server.py` - resident stdlib HTTP server on
   `http://127.0.0.1:8378` (8377 = playroom, **8081 = the engine invariant,
   never taken**). Spawned/monitored by `modules\voice-service.ps1` in the
   worker-host pattern; the blocking probing rides `modules\voice-health.ps1`
   (own runspace). Log: `voice\voice-service.log` (rotated at >2 MB).
 2. **Overlay page** `web\voice\index.html` (+ `web\voice\overlay.js`, the page
   script - extracted from the inline block by audit P8c, 2026-12-29; the .js
   rides the sidecar's static-file path) - served BY the sidecar at `/`.
   Fills a frameless topmost WebView2 window (400x600) created by
   `modules\voice-overlay.ps1`. A slimmed descendant of the Voice Playroom
   page (v16): same AEC/AGC/VAD/streaming-STT/clamped-TTS machinery.
 3. **Host** - tray menu ('Voice companion' / 'Hide voice overlay' /
   'Voice service: <state>'), `start-voice-companion.cmd`
   (`basalt-companion.ps1 -ShowVoiceOverlay`), geometry persisted under
   `state.json` `dashboardGeom.voice`.

## Sidecar endpoints (page <-> sidecar)

| endpoint | shape |
|---|---|
| `GET /health` | `{ok, ts, stt:{streamModel,offlineModel,streamLoaded,offlineLoaded,sessions}, tts:{exe,error,workers}, engine:{ok,models}, llmModel, screenContext, vision:{screens,engineModel}, sessions:{db,count}, confirmActions, tokenRequired}` - the host's health pipeline probes it every ~4 s; the page polls it every 5 s for the status dot. The `sessions` block (2026-12-15, backend agent) reports the OpenChamber message-store availability (`db`) + message `count`. The `vision` block (ov3, 2026-12-15) marks the vision deployment: `screens` = the capture/window-control backend (voice\screens.py) is available; its PRESENCE is what the window probe's vision e2e gates on. The `tts.error` field (audit P2, 2026-12-29) carries the actionable "TTS exe not found - looked in: ..." message when no candidate exe exists (`tts.exe` then `false`); the same failure is announced on the sidecar's startup stdout (voice-service.log) and every `POST /tts` returns it as a 500 error - the sidecar never degrades quietly on a missing TTS exe. `confirmActions`/`tokenRequired` (audit P4, 2026-12-29) report the confirm knob (state.json `voice.confirmActions`, 60 s cache) + whether a per-startup token is configured. |
| `GET /voices` | `{en:[...], nl:[...], defaultEn, defaultNl}` - Phonon SAPI display names. |
| `POST /stt-stream?sid&lang&finish&pad` | body = raw 16 kHz **float32** mono PCM (int16 honored for stale clients). Feed 0.1 s chunks while speaking -> `{partial, ms}`; `finish=1` appends a 1.3 s tail pad, flushes, returns `{final, ms}`, drops the session. Per-stream `set_option("language","en"|"nl")`. |
| `POST /stt?lang` | WAV body -> `{text, ms}` (Parakeet v3 offline - the streaming fallback). |
| `POST /tts` | `{text, voice}` -> `audio/wav` 24 kHz mono body. Resident `setup tts --serve` worker per language, cached by (voice,text) in `voice\_tts-cache`. Voice names normalize (exact display / bare / token). |
| `POST /llm-stream` | `{text, lang, history?}` -> SSE. First event `{type:"meta", model, lang}`, then `{type:"tool", name, detail}`* (one per tool call while the assistant works - see "The tool event" below) INTERLEAVED with `{type:"screenshot", label, pngBase64, mime}`* during look_at_screen rounds (see "The screenshot event" below) or `{type:"confirm", id, name, detail}`* + `{type:"confirm-resolved", id, approved, state}`* for the acting tools while confirm mode is on (see "Confirm-before-act cards" below), then `{type:"delta", text}`*, then `{type:"done", text, ms, firstDeltaMs, deltas}` or `{type:"error", error}`. Proxies `http://127.0.0.1:8081/v1/chat/completions` (stream:true); the model is resolved dynamically - `/v1/models` cross-referenced with `state.json` (lastActiveModel/basaltAliasHolder hint) and the selected entry's configured `alias` in `basalt_config.json`, cached 60 s. History is client-side (last 12 messages). |
| `GET /screen-context` | FUTURE HOOK (stub + minimal capture): `{ok, implemented:false, windowTitle, ocrText:null, ocrNote, pngBase64, pngBytes}`. Capture = PrintWindow(PW_RENDERFULLCONTENT) of the foreground window via ctypes + stdlib PNG encoder. OCR (Windows.Media.Ocr, e.g. `pip install winsdk`) stays a documented stub. Planned usage: inject `{windowTitle, ocrText}` as a `[SCREEN]` addendum into the next `/llm-stream` turn when the user asks about the screen. |
| `GET /sessions/search?q&limit` | **OpenChamber memory** (2026-12-15, backend agent - `voice\sessions.py`, read-only over the OpenChamber SQLite message-store + FTS5, LIKE fallback): `{ok, query, total, via:"fts"\|"like"\|"none", hits:[{sessionId,title,directory,created,role,at,snippet}]}` - `total` = matching messages (pre-ranking); `hits` = ranked snippets (score = matches / (1 + age in days)), newest sessions first. 400 without `q`; 503 when the DB is unavailable. |
| `GET /sessions/recent?limit` | `{ok, sessions:[{id,title,directory,created,lastAt}]}` - most recently active sessions (default limit 8). 503 when the DB is unavailable. |
| `GET /sessions/<id>/messages?limit` | `{ok, session:{id,title,directory,created}, messages:[{role,at,text}]}` - one session's latest messages, oldest first (default limit 20; text capped). 404 `{ok:false, notFound:true}` for an unknown id; 503 when the DB is unavailable. |
| `POST /client-log?msg=` / `GET /logs` | page-side log mirror + ring buffer (diagnostics). |
| `POST /tool-confirm` | **audit P4a (2026-12-29)**: `{id, approve}` answers a pending `{type:"confirm"}` card -> `{ok:true, id, approve}`; 404 `{ok:false, id, error}` for an unknown/expired id; 400 on a bad body. Requires the token header (P4c) when one is configured. |

**Token header (audit P4c, 2026-12-29):** when the companion spawns the sidecar with a per-startup token (`--token=` / `BASALT_VOICE_TOKEN`, mirrored to `voice\.voice-token`), every endpoint EXCEPT `GET /`, `GET /index.html`, `GET /health` and the static page assets requires the `X-Basalt-Voice-Token` header (401 otherwise). The static-asset exemption (`_static_asset`, audit P8c) exists because the extracted page script loads as `<script src="overlay.js">` - a script tag cannot carry the custom header - and the assets hold no secrets (the token rides the injected HTML). The page receives the token through the sidecar's own HTML injection (`window.__BASALT_VOICE_TOKEN__`) and attaches it to every fetch via `authHeaders()`. A cross-origin page cannot set the custom header without a CORS preflight the sidecar never answers - that is the whole threat model (stray/CSRF-style requests on the loopback port), NOT secrecy from local users (the token rides the process command line + the token file). Without a token (harness-spawned sidecars) every request is accepted - backward compatible by design.

**Audit trail (audit P4b, 2026-12-29):** every executed (or confirm-blocked) tool call appends ONE `voice.tool` line to the companion's `events.jsonl` - the same contract `modules\events.ps1` writes (`{ts,seq,pid,source:"voice",event,corr:"",detail}` with `detail:{name,detail,ok,ms,confirm?,args}`), UTF-8 no BOM, >5 MB rotation into the `.1/.2/.3` chain every 20 writes. The sidecar is the third writer of that file (the two-writer append pattern extended; appends are proven safe there). Best-effort: a broken audit trail never breaks a turn.

### Confirm-before-act cards (audit P4a, 2026-12-29)

`state.json` `voice.confirmActions` (schema v7; the tray Voice group toggles
it; OFF by default) gates the ACTING tools (`open_app`, `activate_window` -
`CONFIRM_TOOLS` in the sidecar). When ON, instead of executing such a call
the sidecar emits `{"type":"confirm","id":<tool-call id>,"name":<string>,"detail":<string>}`
mid-`/llm-stream` and waits (120 s bound). The page renders an Approve/Deny
card in the transcript; the decision goes back as `POST /tool-confirm
{id, approve}`. The sidecar then emits `{"type":"confirm-resolved","id","approved","state"}`
(`state` = approved|denied|timeout|disconnected) and either executes the
call or returns a `{"ok":false,"confirm":<state>,"error":"... NOT executed"}`
tool result - a denied/timed-out action is SKIPPED and the engine answers
with what it has. The page stamps the card from `confirm-resolved` and
expires still-pending cards at `done`/`error`/stream end. The read-only
tools (search_sessions / read_session / list_recent_sessions /
look_at_screen / list_windows) never confirm.

### The `{type:"tool"}` SSE event (2026-12-15; ov3 tool set 2026-12-15)

When the assistant works during a `/llm-stream` turn (searching its memory,
looking at the screen, driving a window), the sidecar emits
`{"type":"tool","name":<string>,"detail":<string>}` per tool call, BEFORE the
events that follow. **ov3 replaced `get_screen_context` with four vision /
window-control tools** (the session tools are unchanged); the legacy name is
still mapped by the page (an ov2 sidecar mid-rollout may emit it):

| name | arguments | page chip label |
|---|---|---|
| `search_sessions` | `query` (required), `limit` | 🔎 searching OpenChamber sessions… (+ detail in parens when <= 60 chars) |
| `list_recent_sessions` | `limit` | 🔎 searching OpenChamber sessions… (+ detail) |
| `read_session` | `sessionId` (required), `limit` | 🔎 searching OpenChamber sessions… (+ detail) |
| `look_at_screen` | `target` (optional - a window title/app name, e.g. "the YouTube window", or a monitor reference - "second monitor", "left screen"; omit for the window in front) | 🖥 looking at `<target>`… / 🖥 looking at your screen… (no target) |
| `list_windows` | - (lists title/app/monitor/foreground of every open window, to resolve vague references) | 🖥 listing your windows… |
| `activate_window` | `reference` (required - window title/app description, or "monitor N" for a monitor's front window) | 🪟 bringing `<reference>` to front… |
| `open_app` | `name` (required - app name or URL) | 🚀 opening `<name>`… |
| `get_screen_context` | LEGACY (ov2 sidecars) | 🖥 checking your screen… |
| unknown | - | 🔎 working… |

**Page behavior** (the tool-status chip, `#toolChip`): labels as tabled above
(the detail goes in the label when present and <= 60 chars). The chip
re-shows on EVERY tool event - the backend may emit narration deltas between
tool rounds, so an intermediate delta clears the chip and the next tool event
brings it back (established ov2 behavior, pinned by the window probe). It
clears on `{type:"delta"}`/`{type:"done"}`/`{type:"error"}` and at the start
of every turn. The event's ABSENCE is normal (the page never waits for it);
the chip must never touch the sentence-split TTS pipeline (delta/done only).

### The `{type:"screenshot"}` SSE event (ov3, 2026-12-15)

During a `look_at_screen` tool round the sidecar emits, at capture time:

```
{"type":"screenshot","label":<string>,"pngBase64":<string>,"mime":<string>}
```

- ZERO OR MORE per turn; they may arrive between tool events; a delta/done
  still ends the turn normally (the page treats them as transcript furniture,
  never as turn boundaries).
- `pngBase64` is the **DISPLAY version**: long side <= 480 px
  (`DISPLAY_IMAGE_MAX_SIDE`) and the encoding is JPEG by default (the
  ENGINE-side capture is a separate <= 1280 px image). `mime` accompanies it
  ("image/jpeg" by default). **The page never assumes PNG**: `shotDataUrl()`
  honors the `mime` field, then sniffs the base64 magic bytes (PNG `iVBOR`,
  JPEG `/9j/`, GIF, WEBP), then falls back to decoding the first bytes, and
  only then defaults to `image/png` - it also passes through a value that is
  already a `data:` URL. A wrong MIME would silently break the thumbnail.
- **Page behavior**: a rounded thumbnail <= 160 px wide with the caption
  "🖥 `<label>`" (truncated to ~40 chars) in the chat flow; click (thumbnail
  or caption) toggles an expanded preview <= 340 px wide - INLINE only (the
  host handles `NewWindowRequested`, so no popups). More than 3 per turn
  stack with the older ones collapsed into a "+N more" note (click toggles).
  They are excluded from the page-driven drag (interactive surfaces) and hide
  with the chat in circle mode; on restore they return if still within the
  current turn.
- **Turn-local persistence**: the images are NOT persisted in the
  localStorage transcript (they would bloat it); a caption line
  "🖥 looked at `<label>`" goes into the history instead (an assistant line -
  a reload shows what was seen, not the image, and the LLM history keeps the
  fact that a capture happened).
- The page's `__ovDiag` reports `lastScreenshot` ({label, dataUrl length} -
  or null) + `shotsInChat`; the window probe's vision e2e reads them.

## The vision pipeline (ov3, 2026-12-15)

- `get_screen_context` is REMOVED and replaced by four tools:
  `look_at_screen` / `list_windows` / `activate_window` / `open_app` (the
  session tools keep their names). The tool events keep the
  `{type:"tool",name,detail}` shape; `look_at_screen` additionally emits the
  `{type:"screenshot"}` events above.
- `look_at_screen(target?)` RESOLVES VOICE REFERENCES - a window title or app
  name ("the YouTube window", "Chrome"), a monitor ("second monitor", "left
  screen") - and captures **FOCUS-FREE** (PrintWindow/BitBlt via
  `voice\screens.py`): the foreground window does NOT change while the
  capture runs (the user keeps working). Omit `target` for the window in
  front. The engine also SEES the capture (a separate <= 1280 px image rides
  the tool result; `MAX_IMAGES_PER_ROUND` = 2).
- `list_windows()` enumerates the open windows (title, app, monitor,
  foreground/minimized) so the assistant can resolve vague references.
- `activate_window(reference)` / `open_app(name)` are voice-driven window
  control: `activate_window` brings a window to the front (restoring it if
  minimized); **`open_app` ACTIVATES an already-running app instead of
  launching a second copy**. They execute through the same local tool loop
  (results ride back as tool messages; the tool-round budget is unchanged -
  `MAX_TOOL_ROUNDS` = 4).
- `/health` carries the `vision` block (`{screens, engineModel}`) - backend
  side; the page only reads /health for the status dot.

## Page <-> host (WebView2 message channel)

Page -> host (`window.chrome.webview.postMessage`):

| cmd | host action |
|---|---|
| `hide` | hide the overlay window (the sidecar keeps running; re-show is instant) |
| `togglePin` | flip the window's TopMost + post `{type:"pin", on:<bool>}` back to the page |
| `moveBy` | `{type:"cmd", cmd:"moveBy", dx:<int>, dy:<int>}` - move the form by **device** pixels, clamped to `SystemInformation.VirtualScreen`. The page's pointer-drag throttles to ONE message per animation frame (deltas accumulated between frames, flushed on pointerup, CSS px * devicePixelRatio); the debounced `dashboardGeom.voice` save follows the move. Every cmd emits `Write-Event 'ui' 'voice.overlay' @{trigger='page'; action='move'}` + CLog. KEPT as the fallback drag path (ov2) + the probe/test move channel (ov3 native drag replaced the USER-facing path - see "Native drag" below). |
| `setDragMask` | `{type:"cmd", cmd:"setDragMask", rects:[[x,y,w,h],...]}` (ov3) - the page's mask of INTERACTIVE rects in **device pixels** relative to the client origin (CSS px * devicePixelRatio - the host does NO DPI math). The host's WM_NCHITTEST layer (`modules\voice-overlay.ps1`, BasaltVoiceOvHit) returns HTCLIENT inside a rect and HTCAPTION outside it - but it answers for the FORM'S OWN border/corner pixels only: a form-level WM_NCHITTEST never fires over the Dock=Fill Chromium child (measured 2026-12-15 - the child claims every client-area message), so the client-area drag is the `startDrag` cmd below, which uses the same exclusion logic (`dragTargetOf`). Sent on load, on every layout change (settings open/close, minify/restore, transcript/thumbnail insertion, voice-picker change, body ResizeObserver/resize), debounced to <= 10/s (always the final state). An EMPTY/absent mask fails safe: the top ~40 px band stays draggable, the rest client. |
| `startDrag` | `{type:"cmd", cmd:"startDrag"}` (ov3) - the page signals REAL drag intent (> 6 px of pointer movement on a non-interactive surface, once per gesture). The host captures the mouse on the FORM (`SetCapture`) and the EXISTING WinForms drag handlers move it per-message - zero IPC per frame (the tactile path; see "Native drag" below). Emits action='move.start' + `{type:"drag",on:true}`; the drag end (MouseUp, or a lost-capture guard, or a stale-drag self-heal via GetCapture) emits action='move.end' + `{type:"drag",on:false}` after clamping + a forced geometry save. |
| `minify` | resize the form IN PLACE to the CIRCLE CAPSULE: ClientSize **150x230** (MinimumSize lowered around it - it clamps a shown form's programmatic resize) + re-clip the Region to a pill (r=40, `Set-VoiceOvRegion`). While minified the `dashboardGeom.voice` record keeps the EXPANDED size + the live position (Get-DashboardGeom rejects w<200 - the capsule size would corrupt it). Emits action='minify'. |
| `restore` | ClientSize **400x600** + the original rounded-rect Region (r=16). Emits action='restore'. |

Host -> page: `{type:"pin", on}`, `{type:"mode", minified:<bool>}` (the
latter after a minify/restore resize so the page layout can sync; the
user-initiated paths already applied it - the echo is idempotent),
`{type:"drag", on:<bool>}` (ov3: posted when the native drag
starts/ends - the startDrag cmd + SetCapture path, NOT a modal loop:
measured 2026-12-15 there is no WM_ENTERSIZEMOVE/EXITSIZEMOVE on this
build, so these two messages ARE the lifecycle) so the page can show the
grabbing cursor and suppress its own moveBy path during the native drag;
the page's JS drag path STAYS as a fallback and as the probe's test
channel). And - quickwins W4 (2026-12-29) - the host-initiated cmd
envelope `{type:"cmd", cmd:"ptt", on:<bool>}` (the push-to-talk key went
down/up - see "Push-to-talk" below) and `{type:"cmd", cmd:"showMacros"}`
(open the quick-prompts panel - see "Quick-prompt macros" below). The page
degrades gracefully without `window.chrome`
(plain-browser dev mode: everything works, the cmds no-op).

### Native drag (ov3, 2026-12-15)

The ov2 page-driven drag (one moveBy cmd per animation frame through the
WebView2 IPC + the PowerShell UI thread) measured ~590 ms MEDIAN lag
(arrival gap 812 ms; the window only caught up after release -
"jump-on-release"). The ov3 fix makes the drag TACTILE with Windows' own
mouse capture, per the micro-recipe harness (2026-12-15):

- **The mechanism that works**: the page sends ONE `startDrag` cmd after
  > 6 px of drag intent on a non-interactive surface; the host's
  `Start-VoiceOvNativeDrag` records the drag baseline on the form
  (VoiceDragStart/VoiceDragLoc/VoiceDragging - the SAME members the
  WinForms MouseDown path uses), calls `SetCapture(form.Handle)`, and the
  EXISTING WinForms MouseMove handlers move the window per-message with
  zero IPC. Measured: the window moves in lockstep with the cursor
  (12-24 px sampling-phase lag at ~0.3 px/ms; the ov2 path lagged
  ~590 ms).
- **What does NOT work** (all measured, micro-recipe harness): a
  form-level WM_NCHITTEST subclass fires ZERO times over the Dock=Fill
  Chromium child; the classic synthetic WM_NCLBUTTONDOWN/HTCAPTION
  recipe does not start the modal loop on this build (even with correct
  client-coord lParam); child HTTRANSPARENT punch-through delivers hover
  routing but not button messages. Consequently there is NO modal loop
  and WM_ENTERSIZEMOVE/EXITSIZEMOVE are NOT the lifecycle - the
  `{type:"drag",on}` messages ARE (documented deviation).
- **Drag lifecycle**: startDrag -> baseline + SetCapture +
  `{type:"drag",on:true}` + action='move.start'; MouseUp (capture routes
  it to the form) OR a lost-capture guard (MouseMove with no button while
  the drag is flagged - WM_CAPTURECHANGED proved unreliable on a
  same-thread handoff) OR a stale-drag self-heal (a new startDrag while
  the flag is set but GetCapture != the form ends the stale drag first)
  -> clamp to the virtual screen + force the debounced geometry save
  immediately + `{type:"drag",on:false}` + action='move.end'. ONE
  move.start / move.end event pair per native drag (the per-frame
  `action='move'` spam belongs to the fallback path only). The page ALSO
  self-heals: a new pointerdown while `{type:"drag",on:true}` is still
  flagged (its on:false never landed) clears the flag and re-enables the
  local fallback.
- Circle (minified) mode: the mask is just the three round buttons - the
  globe + capsule background drag (the page's dragTargetOf excludes the
  buttons; startDrag fires on the capsule background).
- The page's JS moveBy path is UNTOUCHED: it remains the fallback (the
  ~120 ms while the startDrag cmd is in flight, a dead host) and the
  window probe's direct test channel; during a native drag the page
  suppresses it (`{type:"drag"}` lifecycle).
- DPI: the mask arrives in device px; the hit-test math is device px.
  Multi-monitor negative coordinates are handled by the drag-end clamp.

### Page-driven drag (ov2, 2026-12-15) - the FALLBACK path (ov3)

The WinForms MouseDown/Move/Up handlers in `modules\voice-overlay.ps1` CANNOT
fire over the page: the Chromium child HWND consumes every mouse message over
the client area (Dock=Fill leaves zero non-WebView2 pixels) - that is why the
window used to feel "stuck". Dragging therefore lives IN THE PAGE: pointerdown
on a non-interactive surface (top bar - with a visible ⋮⋮ grip affordance -
the stage/globe, or the chat's empty background; buttons, inputs, selects, the
transcript bubbles, the settings sheet and the ov3 screenshot thumbnails are
excluded) -> `setPointerCapture` -> movement accumulated -> one `moveBy` per
animation frame -> flush on pointerup. `cursor: grab` / `grabbing`.
Double-click on the top bar = togglePin. The WinForms handlers remain as a
harmless fallback for the form's border pixels. Dragging works identically in
expanded AND circle mode.

ov3 note: the NATIVE drag (above) took over the user-facing path (this one
felt "jump-on-release" - ~590 ms median lag through the IPC + UI-thread
queue). The JS path is kept deliberately: it is the graceful fallback (the
~120 ms while the startDrag cmd is in flight, a dead host, a lost
`{type:"drag",on:false}`), and the window probe drives `moveBy` directly
through `Handle-VoiceOverlayMessage` (its ov2 checks must stay green).
During a native drag the page suppresses this path (`{type:"drag", on}`
lifecycle); a new pointerdown while the drag flag is stale clears it.

### Circle (minified) mode (ov2, 2026-12-15)

The header ─ button (and the persisted flag) minifies; the host resizes to the
150x230 capsule. The page hides transcript/settings/composer/top bar and shows
ONLY the globe (a ~120px circle centered in the top 150px) + three floating
36px round buttons: **restore ⤢** (U+2922 -> `restore`), **mic mute/unmute**
(🎙/🔇 + aria-pressed; shares the settings auto-listen state variable,
persisted), **hide ✕** (-> `hide`). The conversation KEEPS RUNNING while
minified (STT/TTS/LLM + the globe pulse), plus a VU RING around the circle
whose radius/glow track the live mic level (the VU meter's post-gain RMS
source, attack/release smoothed). Double-click / double-tap the circle =
restore. The mode persists (`localStorage basalt.voice.minified` = "1"/"0");
on page load a persisted "1" sends `cmd minify` from the EARLIEST script tick
(the host resizes right after navigation; the brief 400x600 flash is bounded
by the navigation itself).

### Push-to-talk (quickwins W4 #18, 2026-12-29)

The global hold-to-talk key (state.json `voice.hotkey` - schema v5 ships the
knob `{enabled, vk, modifiers}`; default **Ctrl+F1**, remappable via the tray
item "Voice: set push-to-talk key..."):

- **Host side** (`modules\tray.ps1`): `RegisterHotKey` on a HIDDEN owner
  form's handle + `Application.AddMessageFilter` - WM_HOTKEY (0x0312) arrives
  on the UI thread's queue and the filter dispatches it; NOT a visible-form
  subclass (the micro-recipe facts, AGENTS.md). PROBE-VERIFIED 2026-12-29:
  **WM_HOTKEY fires on the key DOWN only** (never on key up) - the release is
  therefore detected by a 30 ms `GetAsyncKeyState` poll armed while the key is
  held. A sub-30 ms tap (the key already up when the message lands) is
  ignored - push-to-TALK, not a toggle. A disabled knob registers NOTHING; a
  failed registration (the combination taken by another app) is projected on
  the tray label, never fatal.
- **Down**: show/restore the overlay + the lazy sidecar start (the existing
  `Show-VoiceOverlay` path - idempotent: it adopts a live window and adopts or
  spawns the sidecar), then `{type:"cmd",cmd:"ptt",on:true}` to the page.
  **Up**: `{type:"cmd",cmd:"ptt",on:false}`.
- **Cold-start race**: a message that cannot be delivered yet (the page not
  ready - the overlay has never been opened this session) rides a small
  pending queue (`Post-VoiceOvHostMsg`) drained by a 250 ms timer once
  `$script:voiceOvReady` flips true. The held state is never lost.
- **Page side**: the ptt cmd routes into the EXISTING mic handlers - ON
  starts listening through the same path the mic button calls (the VAD/TTS
  pipeline untouched; works in circle/minified mode too: every function is
  mode-independent and `micStream` is the shared state variable); OFF finishes
  the utterance with the FULL buffer (`finishUtterance` snapshots `recBuf`
  synchronously, then flushes the unsent tail with `finish=1` ->
  `handleSttText` -> `commitUserText` -> the normal turn pipeline) and stops
  the mic again IF PTT itself started it (the auto-listen state is restored,
  not clobbered). A quick tap while the mic start is still in flight waits
  for it (bounded 3 s) before the finish/stop sequence.
- **Sidecar**: NO changes (the page owns the STT session lifecycle).
- The page's `__ovDiag` reports `pttActive` / `pttStartedMic` (the window
  probe's PTT checks read them).

### Quick-prompt macros (quickwins W4 #19, 2026-12-29)

PAGE-SIDE ONLY (the page-driven design - no host plumbing beyond the one
open cmd):

- A "Quick prompts" section in the settings sheet (behind the existing gear):
  up to 6 editable buttons (label + prompt text), persisted in localStorage
  under **`basalt.voice.macros`** (JSON array of `{label, prompt}` - the
  minified-flag persistence pattern; the page state is declared in the top
  settings block - the earliest-tick TDZ rule). First run (no stored key):
  the three default presets, editable - "How's the server?" / "What did I do
  yesterday?" / "Look at my screen." Emptying a prompt removes the macro.
- Pressing a macro sends the prompt through the EXISTING send path
  (`commitUserText` - exactly what typing + enter does); the tool chip / TTS
  pipeline react unchanged.
- The tray "Voice quick prompts..." item focuses the overlay and posts
  `{type:"cmd",cmd:"showMacros"}` - the page restores from circle mode first
  (the panel lives in the expanded settings sheet), opens the sheet and
  scrolls the Quick prompts header into view.
- Test hooks: `__ovMacroTest` / `__ovMacroTestRun` (the result is stored in a
  window variable - ExecuteScriptAsync does not await promises) + the
  `__ovDiag.macrosCount` field.

## WebView2 requirements (probe-verified 2026-12-15)

- `test-webview2-mic-probe.ps1` proves getUserMedia + AudioContext +
  ScriptProcessorNode work inside the vendored WebView2 runtime on this box.
- **Secure context is mandatory**: `navigator.mediaDevices` is absent on
  `data:` URLs. The overlay is served from `http://127.0.0.1:8378` (loopback =
  potentially-trustworthy); the probe uses the dashboard's virtual-host
  mapping (`https://app.basalt.local`).
- The host must handle `PermissionRequested` and set
  `State = Allow` for Microphone/AudioCapture (the overlay module does; without
  it the mic request can hang).
- Windows mic privacy must allow desktop apps (this box: ConsentStore
  `microphone = Allow`).
- Device rate here is 96 kHz: the page's `dsFactor()` (round(devSr/16000))
  downsamples to 16 kHz - the playroom's math handles any device rate.

## Audio pipeline (the playroom v16 pattern, verbatim where it matters)

- One AudioContext for playback AND mic processing (shared clock for AEC).
- getUserMedia constraints: `echoCancellation:false` (the page does its own
  reference-subtraction AEC: `AEC_DELAY = 60 ms`, least-squares gain against
  the refTimeline of everything it played).
- Soft AGC (speechLevel EMA, gain clamp 1..10, target rms 0.08), detection on
  pre-gain rms; threshold `max(noiseFloor*3, 0.004)`; 2-frame voice confirm;
  4-frame pre-roll ring; keep-dips; CONSECUTIVE-silence 700 ms endpoint;
  30 s cap; 0.1 s FLOAT32 chunk feeds (100 ms-aligned decodes clean).
- Barge-in: sustained loud residual (>= max(noiseFloor*5, 0.02), 4 frames)
  during a speaking window interrupts the assistant. Echo gates: content
  overlap >= 0.6 with recently spoken words, or a final < 1.5 s after the last
  speaking window without barge-in.
- Output: LLM deltas -> incremental sentence splitter -> per-sentence
  `/tts` -> `decodeAudioData` -> clamped scheduling
  (`startAt = Math.max(nextSlot, ctx.currentTime + 0.02)`) so speech overlaps
  generation and consecutive sentences never pile up.
- VU meter: echo-cleaned mic level on a -60..0 dB bar with the threshold tick
  (shown while listening).
- Globe: canvas-2D wireframe sphere (6 meridians + 5 parallels, depth-bucketed
  strokes, cyan/magenta), pulses with a 30 Hz RMS envelope computed from each
  scheduled sentence's decoded buffer (amplitude-synced, attack/release
  smoothed); scanlines; rAF loop pauses when the page is hidden (host window
  hidden => zero CPU).

## Resource budget (measured 2026-12-15, i7-13700K, CPU-only int8)

- Sidecar idle (no models loaded): ~60 MB python + stdlib http.server.
- Nemotron streaming STT loads lazily on the first utterance (~660 MB int8
  resident after); Parakeet offline loads only on a fallback.
- TTS workers load lazily per language on the first sentence (~1.4 s/sentence
  warm, CPU); resident afterwards (the playroom's tradeoff: latency over RAM).
- Overlay page: renders only while visible; globe rAF pauses when hidden.
- First-use latencies (this box): TTS worker cold ~3.4 s, warm ~1.36 s per
  short sentence; Nemotron cold load a few s, warm chunk cycle ~36 ms per
  0.1 s chunk; LLM first delta ~220 ms (engine warm).

## Hard rules

- The overlay page is self-contained in its folder (inline CSS + the adjacent
  `overlay.js`, NO CDN, no external dependencies) - same rule as `web\index.html`.
  The split is audit P8c (2026-12-29): the script block moved out of index.html
  into overlay.js; the sidecar serves it from the same folder and token-exempts
  static assets (a `<script src>` cannot carry the token header).
- Port 8081 is the engine's; the sidecar takes 8378 and never binds anything
  else. The playroom (8377) stays untouched.
- The sidecar is stdlib + numpy + sherpa-onnx only; the PowerShell side stays
  zero-dependency.
