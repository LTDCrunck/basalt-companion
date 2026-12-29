"use strict";
/* Basalt voice companion overlay - a slimmed descendant of the Voice Playroom
   page (v16): the same AEC/AGC/VAD/streaming-STT/clamped-TTS machinery, retargeted
   at the companion's voice sidecar (/stt-stream, /tts, /llm-stream) with the
   cyberpunk globe + VU meter stage and the desktop conversation transcript.
   ov2: page-driven drag (moveBy), circle/minified mode, tool-status chip.
   ov3: vision tools (look_at_screen/list_windows/activate_window/open_app) +
   the {type:"screenshot"} thumbnails (turn-local, click-expand, stacked). */
const PAGE_VERSION = "ov4";

// Audit P4c (2026-12-29): the per-startup voice token. The sidecar injects
// it into the served HTML (window.__BASALT_VOICE_TOKEN__); when token mode
// is off (a harness-spawned sidecar) it stays "" and the header is inert.
// Every fetch below carries it via authHeaders().
const VOICE_TOKEN = window.__BASALT_VOICE_TOKEN__ || "";
function authHeaders(extra) {
  const h = Object.assign({}, extra || {});
  h["X-Basalt-Voice-Token"] = VOICE_TOKEN;
  return h;
}
const $ = (id) => document.getElementById(id);
const statusEl = $("statusLine"), chatEl = $("chat");
const micBtn = $("micBtn");
const HOST = (window.chrome && window.chrome.webview) || null;

// Surface uncaught page errors into the sidecar's log ring (/logs): a script
// that dies mid-load is otherwise INVISIBLE from the host (the page just
// never finishes). The probe reads this when a reload misbehaves.
window.addEventListener("error", (e) => {
  try {
    fetch("/client-log?msg=" + encodeURIComponent("PAGE ERROR: " + (e.message || "?")
      + " @" + (e.filename || "?") + ":" + (e.lineno || "?") + ":" + (e.colno || "?")),
      authHeaders({ method: "POST" })).catch(() => {});
  } catch (_) {}
});

function sendCmd(cmd, data) {
  if (HOST) { try { HOST.postMessage(Object.assign({ type: "cmd", cmd: cmd }, data || {})); } catch (_) {} }
}
function pageLog(msg) {
  fetch("/client-log?msg=" + encodeURIComponent(msg), authHeaders({ method: "POST" })).catch(() => {});
}
function setStatus(text, cls) {
  statusEl.textContent = text;
  statusEl.className = cls || "";
}

// ---------- audio context: ONE context for playback AND mic processing, so the
// AEC reference and the mic samples share the same clock (playroom pattern) ----------
const SR = 16000;                    // STT rate; playback runs at the device rate
let audioCtx = null;
function devSr() { return audioCtx ? audioCtx.sampleRate : 48000; }
function dsFactor() { return Math.max(1, Math.round(devSr() / SR)); }
function getCtx() {
  if (!audioCtx) audioCtx = new AudioContext();
  if (audioCtx.state === "suspended") audioCtx.resume();
  return audioCtx;
}
// Browsers (and WebView2) can suspend the context until a user gesture:
// one global listener is all it takes.
for (const ev of ["pointerdown", "keydown"]) {
  window.addEventListener(ev, () => { if (audioCtx && audioCtx.state === "suspended") audioCtx.resume(); });
}

const AEC_DELAY = 0.060;      // seconds of speaker->mic path (playroom-proven)
const WINDOW_TAIL = 0.4;      // s after speech ends still counted as "agent speaking"

// ---------- settings persistence ----------
let sttLang = localStorage.getItem("basalt.voice.lang") || "en";
let autoListen = localStorage.getItem("basalt.voice.auto") !== "0";
let voiceName = localStorage.getItem("basalt.voice.name") || "";
// circle (minified) mode: persisted under basalt.voice.minified ("1"/"0");
// restored from the EARLIEST script tick (see the circle-mode section below)
// so the host resizes right after navigation and the flash stays minimal.
let minified = false;
try { minified = localStorage.getItem("basalt.voice.minified") === "1"; } catch (_) {}
// State declared HERE (not down in the VU/mic sections) because the circle
// mode's earliest tick runs setMinified -> syncMicUi BEFORE those sections'
// declarations execute: a `let` still in its TDZ throws ("Cannot access
// 'micStream' before initialization" - the reload probe caught exactly that,
// and the rAF loop then threw on 'ringLevel' every frame).
let micStream = null, micSource = null, micProc = null;
let ringTarget = 0;          // circle-mode VU ring target (the VU meter's
let ringLevel = 0;           // post-gain source; smoothed in globeFrame)
let voicesByLang = { en: [], nl: [] };
let voiceDefaults = { en: "", nl: "" };
// quickwins W4 #19 (2026-12-29): the quick-prompt macros - persisted under
// basalt.voice.macros (the settings-persistence pattern; declared HERE for the
// earliest-tick TDZ rule - the settings render path may run before the later
// sections' declarations).
const MACROS_KEY = "basalt.voice.macros";
const MACROS_MAX = 6;
const MACROS_DEFAULTS = [
  { label: "Server", prompt: "How's the server?" },
  { label: "Yesterday", prompt: "What did I do yesterday?" },
  { label: "Screen", prompt: "Look at my screen." }
];
let macros = [];
let macroEditing = -1;          // the index being edited (-1 = none; macros.length = a new one)
// quickwins W4 #18 (2026-12-29): the push-to-talk state - the host holds the
// global hotkey (state.json voice.hotkey; RegisterHotKey + the WM_HOTKEY
// message filter) and rides {type:"cmd",cmd:"ptt",on} over the host channel.
// Declared HERE for the same TDZ reason.
let pttActive = false;          // the key is held
let pttStartedMic = false;      // PTT itself turned the mic on (the release restores it)
let pttPendingStart = false;    // getUserMedia is still in flight

function currentVoice() {
  if (voiceName) return voiceName;
  return voiceDefaults[sttLang] || "";
}

async function loadVoices() {
  try {
    const res = await fetch("/voices", { headers: authHeaders() });
    const j = await res.json();
    voicesByLang = { en: j.en || [], nl: j.nl || [] };
    voiceDefaults = { en: j.defaultEn || (j.en || [])[0] || "", nl: j.defaultNl || (j.nl || [])[0] || "" };
  } catch (_) { voicesByLang = { en: [], nl: [] }; }
  const sel = $("voiceSelect");
  sel.innerHTML = "";
  for (const lang of ["en", "nl"]) {
    for (const v of voicesByLang[lang]) {
      const o = document.createElement("option");
      o.value = v; o.textContent = v;
      sel.appendChild(o);
    }
  }
  const want = voiceName || voiceDefaults[sttLang];
  if (want && [...sel.options].some(o => o.value === want)) sel.value = want;
  else if (sel.options.length) sel.selectedIndex = 0;
}
$("voiceSelect").addEventListener("change", () => {
  voiceName = $("voiceSelect").value;
  localStorage.setItem("basalt.voice.name", voiceName);
});
function setLang(lang) {
  sttLang = lang;
  localStorage.setItem("basalt.voice.lang", lang);
  $("langEn").classList.toggle("active", lang === "en");
  $("langNl").classList.toggle("active", lang === "nl");
  // switch to that language's default voice unless the user picked one for it
  const want = voiceDefaults[lang];
  if (want) { voiceName = want; localStorage.setItem("basalt.voice.name", want); }
  const sel = $("voiceSelect");
  if ([...sel.options].some(o => o.value === voiceName)) sel.value = voiceName;
  setStatus(lang === "nl" ? "Taal: NL - spreek wanneer je klaar bent" : "Language: EN - speak when ready", "live");
  setTimeout(() => { if (!micStream && !speaking) setStatus(defaultStatus()); }, 2500);
}
$("langEn").addEventListener("click", () => setLang("en"));
$("langNl").addEventListener("click", () => setLang("nl"));
$("setBtn").addEventListener("click", () => $("settings").classList.add("open"));
$("setCloseBtn").addEventListener("click", () => $("settings").classList.remove("open"));
$("closeBtn").addEventListener("click", () => sendCmd("hide"));
$("pinBtn").addEventListener("click", () => sendCmd("togglePin"));
function updateAutoBtn() {
  $("autoBtn").textContent = autoListen ? "on" : "off";
  $("autoBtn").classList.toggle("active", autoListen);
}
// The auto-listen toggle (settings sheet AND the circle-mode mic button share
// it - one state variable, persisted; see syncMicUi below).
function toggleAutoListen() {
  autoListen = !autoListen;
  localStorage.setItem("basalt.voice.auto", autoListen ? "1" : "0");
  updateAutoBtn();
  if (autoListen && !micStream) startListening();
  if (!autoListen && micStream) stopListening(true);
}
$("autoBtn").addEventListener("click", toggleAutoListen);
$("minBtn").addEventListener("click", () => setMinified(true, true));
updateAutoBtn();
$("langEn").classList.toggle("active", sttLang === "en");
$("langNl").classList.toggle("active", sttLang === "nl");

// ---------- host bridge ----------
if (HOST) {
  HOST.addEventListener("message", (e) => {
    const m = e.data;
    if (!m) return;
    if (m.type === "pin") {
      $("pinBtn").classList.toggle("active", !!m.on);
      $("pinBtn").style.background = m.on ? "#24465e" : "";
    } else if (m.type === "mode") {
      // The host resized the window (minify/restore cmd). Sync the page layout
      // - idempotent: the user-initiated paths already applied it, so this only
      // acts when the two disagree (e.g. a host-driven resize or a test).
      if (!!m.minified !== minified) setMinified(!!m.minified, false);
    } else if (m.type === "drag") {
      // ov3 native drag lifecycle (the host's SetCapture drag): on -> the
      // native loop owns the window (reset the local accumulation so a stray
      // flush cannot double-apply the movement + grabbing cursor); off -> the
      // gesture ended with the loop (clear the local drag state).
      nativeDrag = !!m.on;
      document.body.classList.toggle("dragging", nativeDrag);
      if (nativeDrag) {
        dragOnAtMs = performance.now();
        if (dragState) {
          dragState.x = 0; dragState.y = 0;
          dragState.sentDevX = 0; dragState.sentDevY = 0;
        }
      } else {
        dragState = null;
        startDragSent = false;
        dragOnAtMs = 0;
      }
    } else if (m.type === "cmd") {
      // quickwins W4 (2026-12-29): host-initiated cmds - the plan's
      // {cmd:"ptt"}/{cmd:"showMacros"} shape. ptt on/off drives the EXISTING
      // mic handlers (the push-to-talk section below); showMacros opens the
      // quick-prompts panel (restoring from circle mode first - the panel
      // lives in the expanded settings sheet).
      if (m.cmd === "ptt") {
        if (m.on) pttDown(); else pttUp();
      } else if (m.cmd === "showMacros") {
        openMacrosPanel();
      }
    }
  });
}

// =====================================================================
//  Page-driven drag (ov2). WHY it lives in the page: the host window is
//  frameless with a Dock=Fill WebView2 - the Chromium child HWND consumes
//  EVERY mouse message over the client area, so the WinForms MouseDown/
//  Move/Up handlers in modules\voice-overlay.ps1 only ever fire over the
//  (zero) non-WebView2 pixels; that is why the window felt "stuck". The
//  page therefore owns the drag: pointerdown on a NON-interactive surface
//  (top bar with its ⋮⋮ grip, the stage/globe, the chat's empty background)
//  -> setPointerCapture -> accumulate movement
//  -> ONE moveBy cmd per animation frame (device pixels; the host clamps
//  to the virtual screen and persists the new place) -> flush on pointerup.
//  Excluded: buttons, inputs, selects, the transcript bubbles (text selection
//  stays allowed there) and the settings sheet. The WinForms handlers remain as a
//  harmless fallback for the form's border pixels. Works identically in
//  expanded AND circle mode (in circle mode the whole capsule is the
//  drag surface; a double-click / double-tap on it restores instead).
// =====================================================================
let dragState = null;
// ov3 native drag: the page signals real drag intent with ONE startDrag cmd
// (the host captures the mouse on the form; the existing WinForms handlers
// move the window per-message with zero IPC). nativeDrag = the host's native
// drag loop owns the window ({type:"drag", on} lifecycle from the host);
// startDragSent = this gesture already asked for it. The local moveBy
// accumulation STAYS as the fallback (no host / startDrag lost) until
// {type:"drag",on:true} resets it. Declared HERE (top of the drag section):
// the circle mode's earliest tick runs before the later sections, and the
// drag section itself is early (TDZ-safe - AGENTS.md Pitfalls).
let nativeDrag = false;
let startDragSent = false;
let dragOnAtMs = 0;             // performance.now() when {type:"drag",on:true} landed (probe timing diag)
const START_DRAG_THRESHOLD = 6;   // CSS px of movement before handing over
function dragTargetOf(el) {
  if (!el || typeof el.closest !== "function") return null;
  if (el.closest("#settings")) return null;                    // settings sheet
  if (el.closest("button, input, select, textarea, a")) return null;
  if (el.closest(".msg")) return null;                         // transcript text: selection stays
  if (el.closest(".shot, .shotMore")) return null;             // screenshot thumbnails: click-to-expand, NOT drag (ov3)
  if (el.closest("#topbar")) return $("topbar");
  if (el.closest("#stage")) return $("stage");
  if (el.closest("#chat")) return $("chat");                   // the chat's empty background
  return null;
}
// Send the movement accumulated since the LAST flush, in device pixels
// (CSS px * devicePixelRatio - the form's Location is device pixels under
// PerMonitorV2). Rounding happens on the cumulative total, never per frame,
// so the window tracks the cursor exactly.
function flushDragState(ds) {
  if (nativeDrag) return;                       // the native loop owns the window
  const dpr = window.devicePixelRatio || 1;
  const dxDev = Math.round(ds.x * dpr) - ds.sentDevX;
  const dyDev = Math.round(ds.y * dpr) - ds.sentDevY;
  if (!dxDev && !dyDev) return;
  ds.sentDevX += dxDev;
  ds.sentDevY += dyDev;
  sendCmd("moveBy", { dx: dxDev, dy: dyDev });
}
document.addEventListener("pointerdown", (e) => {
  if (e.pointerType === "mouse" && e.button !== 0) return;
  const t = dragTargetOf(e.target);
  if (!t) return;
  startDragSent = false;                        // a fresh gesture
  if (nativeDrag) {
    // stale: the previous gesture's {type:"drag",on:false} never landed (the
    // host's End ran without the post reaching us). The host's startDrag
    // self-heal re-inits its side (GetCapture check); re-enable the local
    // moveBy fallback so this gesture can never freeze.
    nativeDrag = false;
    dragOnAtMs = 0;
  }
  dragState = {
    id: e.pointerId, el: t, x0: e.clientX, y0: e.clientY,
    x: 0, y: 0, sentDevX: 0, sentDevY: 0, raf: 0,
  };
  try { t.setPointerCapture(e.pointerId); } catch (_) {}
  document.body.classList.add("dragging");
  e.preventDefault();
});
document.addEventListener("pointermove", (e) => {
  const ds = dragState;
  if (!ds || e.pointerId !== ds.id) return;
  if (nativeDrag) return;                       // the native loop owns the window
  ds.x = e.clientX - ds.x0;
  ds.y = e.clientY - ds.y0;
  // ov3: real drag intent (> 6 px) on a NON-interactive surface -> hand the
  // gesture to Windows via ONE startDrag cmd; the host captures the mouse and
  // the WinForms handlers move the window (tactile, zero per-frame IPC). The
  // local accumulation continues until {type:"drag",on:true} lands (it is the
  // fallback while the cmd is in flight).
  if (!startDragSent && HOST &&
      Math.abs(ds.x) + Math.abs(ds.y) > START_DRAG_THRESHOLD) {
    startDragSent = true;
    sendCmd("startDrag");
  }
  // throttle: at most ONE moveBy per animation frame
  if (!ds.raf) ds.raf = requestAnimationFrame(() => { if (dragState) flushDragState(dragState); });
});
function endDrag(e) {
  const ds = dragState;
  if (!ds) return;
  if (e && e.pointerId !== undefined && e.pointerId !== ds.id) return;
  dragState = null;
  startDragSent = false;
  if (ds.raf) { cancelAnimationFrame(ds.raf); ds.raf = 0; }
  flushDragState(ds);                       // final flush on pointerup
  document.body.classList.remove("dragging");
}
document.addEventListener("pointerup", endDrag);
document.addEventListener("pointercancel", endDrag);
// double-click on the top bar = toggle pin (the existing cmd; the host posts
// {type:"pin"} back and the pin button reflects it). Circle-mode double-click
// (restore) is handled on the stage in the circle-mode section below.
$("topbar").addEventListener("dblclick", (e) => {
  if (e.target.closest("button")) return;
  sendCmd("togglePin");
});

// ---------- drag mask (ov3): the page's declaration of INTERACTIVE rects ----------
// Sent to the host as {type:"cmd",cmd:"setDragMask",rects:[[x,y,w,h],...]} in
// DEVICE px relative to the client origin (CSS px * devicePixelRatio - the
// host does NO DPI math). The host stores them in its window-proc hit-test
// layer; they drive the form-level hit-test over the form's own border/corner
// pixels (empirical finding 2026-12-15: a form-level WM_NCHITTEST never fires
// over the Dock=Fill Chromium child - the client-area drag is the page's
// startDrag trigger, which uses the SAME exclusion logic as dragTargetOf).
// Sent on load + on every layout change (settings open/close, minify/restore,
// transcript/thumbnail insertion, voice-picker change, ResizeObserver/resize),
// debounced to <= 10/s - the trailing send always carries the final state.
let dragMaskTimer = 0;
function dragMaskRects() {
  const dpr = window.devicePixelRatio || 1;
  const rects = [];
  const sheetOpen = $("settings").classList.contains("open");
  const interactive = document.querySelectorAll(
    "button, input, select, textarea, a, .msg, .shot, .shotMore");
  for (const el of interactive) {
    if (!sheetOpen && el.closest("#settings")) continue;   // closed sheet's children
    const r = el.getBoundingClientRect();
    if (r.width <= 1 || r.height <= 1) continue;           // display:none / zero-size
    if (r.bottom < 0 || r.right < 0 ||
        r.top > window.innerHeight || r.left > window.innerWidth) continue;
    rects.push([
      Math.round(r.left * dpr), Math.round(r.top * dpr),
      Math.round(r.width * dpr), Math.round(r.height * dpr),
    ]);
  }
  if (sheetOpen) {
    const r = $("settings").getBoundingClientRect();
    rects.push([
      Math.round(r.left * dpr), Math.round(r.top * dpr),
      Math.round(r.width * dpr), Math.round(r.height * dpr),
    ]);
  }
  return rects;
}
function sendDragMask() { sendCmd("setDragMask", { rects: dragMaskRects() }); }
function scheduleDragMask() {
  if (dragMaskTimer) return;                 // the trailing send carries the final state
  dragMaskTimer = setTimeout(() => { dragMaskTimer = 0; sendDragMask(); }, 100);
}
// layout-change triggers (the mask must track the page, never lag it)
$("setBtn").addEventListener("click", scheduleDragMask);
$("setCloseBtn").addEventListener("click", scheduleDragMask);
$("voiceSelect").addEventListener("change", scheduleDragMask);
window.addEventListener("resize", scheduleDragMask);
try {
  const maskRO = new ResizeObserver(() => scheduleDragMask());
  maskRO.observe(document.body);
} catch (_) {}

// ---------- health polling (service + engine status line) ----------
let engineModel = null;
async function pollHealth() {
  try {
    const res = await fetch("/health", { headers: authHeaders() });
    const h = await res.json();
    $("dot").className = h.engine && h.engine.ok ? "ok" : "warn";
    engineModel = h.llmModel || null;
    $("engineLine").textContent = (engineModel || "engine?") + (h.engine && h.engine.ok ? "" : " (down)");
    if (!micStream && !speaking && !busy) setStatus(defaultStatus());
  } catch (_) {
    $("dot").className = "err";
    $("engineLine").textContent = "service down";
    setStatus("voice service not answering - is the companion running?", "err");
  }
}
setInterval(pollHealth, 5000);
pollHealth();

function defaultStatus() {
  if (micStream) return sttLang === "nl" ? "luisteren..." : "listening...";
  return sttLang === "nl" ? "microfoon uit" : "mic off";
}

// =====================================================================
//  Playback: echo-reference timeline + clamped sentence scheduling
//  (playroom v15/v16 pattern, verbatim where it matters)
// =====================================================================
let refTimeline = [];    // {start, data: Float32Array, len} - exactly what played, when
let liveSources = [];
let windows = [];        // {start, end} agent-speech windows in context time
let speaking = false;
let bargeInFired = false;
let lastWindowEnd = 0;
let playGen = 0;
let spokenLog = [];      // {start, end, words} - echo content gate
let busy = false;        // an agent turn is in flight

function normWords(text) {
  return (text.toLowerCase().match(/[^\W\d_]+|[0-9]+/gu) || []);
}
function overlapWithRecent(words, now) {
  let best = 0;
  for (const entry of spokenLog) {
    if (now - entry.end > 10) continue;
    const set = new Set(entry.words);
    let hit = 0;
    for (const w of words) if (set.has(w)) hit++;
    const score = words.length ? hit / words.length : 0;
    if (score > best) best = score;
  }
  return best;
}
function splitSentences(text) {
  const raw = (text.match(/[^.!?…\n]+[.!?…]*|[^.!?…\n]+$/g) || [text])
    .map(s => s.trim()).filter(Boolean);
  const out = [];
  for (const s of raw) {
    if (!/[\p{L}\p{N}]/u.test(s)) {
      if (out.length) out[out.length - 1] += " " + s;
      continue;
    }
    out.push(s);
  }
  return out;
}

async function fetchTts(text, voice) {
  const res = await fetch("/tts", {
    method: "POST", headers: authHeaders({ "Content-Type": "application/json" }),
    body: JSON.stringify({ text, voice }),
  });
  if (!res.ok) {
    let msg = "tts HTTP " + res.status;
    try { msg = (await res.json()).error || msg; } catch (_) {}
    throw new Error(msg);
  }
  return res.arrayBuffer();
}

function inWindow(now) {
  return windows.some(w => now >= w.start - 0.05 && now <= w.end + WINDOW_TAIL);
}

// ---------- streaming speak chain: sentence-split TTS overlapped with LLM
// generation, clamped so consecutive sentences never pile on each other ----------
let speakNextSlot = 0;
let speakLastEnd = 0;
let speakChain = Promise.resolve();
let speakGenCur = 0;

function addLiveMsg() {
  const div = document.createElement("div");
  div.className = "msg agent";
  const who = document.createElement("div");
  who.className = "who";
  who.textContent = "Basalt";
  const txt = document.createElement("span");
  div.append(who, txt);
  chatEl.appendChild(div);
  chatEl.scrollTop = chatEl.scrollHeight;
  return txt;
}

function startSpeakStream() {
  stopPlayback();
  const gen = ++playGen;
  speakNextSlot = getCtx().currentTime + 0.08;
  speakLastEnd = getCtx().currentTime;
  speakChain = Promise.resolve();
  speaking = true;
  return gen;
}

function feedSentence(gen, text) {
  text = (text || "").trim();
  if (!text || !/[\p{L}\p{N}]/u.test(text)) return;
  speakChain = speakChain.then(async () => {
    const c = getCtx();
    if (gen !== playGen) return;
    let buf;
    try {
      buf = await c.decodeAudioData(await fetchTts(text, currentVoice()));
    } catch (e) {
      if (gen === playGen) setStatus("speech synthesis: " + (e.message || e), "err");
      return;
    }
    if (gen !== playGen) return;
    // clamp: never schedule into the past; chain from the real end
    const startAt = Math.max(speakNextSlot, c.currentTime + 0.02);
    const src = c.createBufferSource();
    const gain = c.createGain();
    src.buffer = buf;
    src.connect(gain);
    gain.connect(c.destination);
    src.start(startAt);
    refTimeline.push({ start: startAt, data: buf.getChannelData(0), len: buf.length });
    const end = startAt + buf.duration;
    windows.push({ start: startAt, end });
    lastWindowEnd = end;
    spokenLog.push({ start: startAt, end, words: normWords(text) });
    while (spokenLog.length > 8) spokenLog.shift();
    liveSources.push({ src, gain });
    speakNextSlot = end + 0.15;
    speakLastEnd = end;
    globePushEnvelope(startAt, end, buf.getChannelData(0), c.sampleRate);
    trimRefTimeline();
  }).catch(() => {});
}

function endSpeakStream(gen) {
  speakChain = speakChain.then(() => {
    if (gen !== playGen) return;
    const c = getCtx();
    setTimeout(() => {
      if (gen === playGen) {
        speaking = false;
        if (!micStream) setStatus(defaultStatus());
      }
    }, Math.max(0, (speakLastEnd + WINDOW_TAIL - c.currentTime) * 1000));
  });
}

function stopPlayback() {
  const c = audioCtx;
  for (const { src, gain } of liveSources) {
    try {
      const now = c ? c.currentTime : 0;
      gain.gain.cancelScheduledValues(now);
      gain.gain.setValueAtTime(gain.gain.value, now);
      gain.gain.linearRampToValueAtTime(0, now + 0.02);
      src.stop(now + 0.03);
    } catch (_) {}
  }
  liveSources = [];
  windows = [];
  speaking = false;
  playGen++;
  if (c) lastWindowEnd = Math.max(lastWindowEnd, c.currentTime);
}

// Keep the AEC reference timeline bounded: drop entries that ended > 8 s ago.
function trimRefTimeline() {
  if (refTimeline.length < 24) return;
  const now = getCtx().currentTime;
  refTimeline = refTimeline.filter(r => now - (r.start + r.len / devSr()) < 8);
}

// Incremental sentence splitter: emits complete sentences as deltas arrive.
function makeSplitter(gen) {
  let buf = "", emitted = 0;
  const re = /[.!?…]+(?=\s|$)|\n/g;
  return {
    push(text) {
      buf += text;
      const region = buf.slice(emitted);
      re.lastIndex = 0;
      let m, lastEnd = -1;
      while ((m = re.exec(region))) lastEnd = m.index + m[0].length;
      if (lastEnd > 0) {
        const s = region.slice(0, lastEnd);
        emitted += lastEnd;
        feedSentence(gen, s);
      }
    },
    flush() {
      const s = buf.slice(emitted);
      buf = "";
      emitted = 0;
      feedSentence(gen, s);
    },
  };
}

// =====================================================================
//  Globe: cyberpunk wireframe sphere, canvas 2D, amplitude-driven pulse.
//  Cheap by design: ~600 projected segments batched into a handful of stroke
//  calls per frame; the rAF loop pauses when the page is hidden (the host
//  window hidden => WebView2 marks the page hidden => zero CPU).
// =====================================================================
const globe = {
  canvas: $("globe"), ctx: null, W: 0, H: 0, R: 0, cx: 0, cy: 0,
  yaw: 0.6, tilt: -0.42, t0: performance.now() / 1000,
  envs: [],            // {start, end, env: Float32Array @30Hz}
  envSmooth: 0,
  raf: 0,
};
globe.ctx = globe.canvas.getContext("2d");

// Pulse demo mode (?pulse=1 [&phase=0..1], 2026-12-29): the pulse source is the
// TTS envelope, so a headless capture (no audio anywhere) renders only the idle
// breathing and every frame looks identical. This mode feeds the SAME amplitude
// path a synthetic speech-like envelope; ?phase pins the loop position so
// per-frame captures are deterministic (the GIF recipe pins one phase per frame).
const GLOBE_PULSE = { on: false, loop: 2.0, off: 0 };
{
    const qp = new URLSearchParams(location.search);
    if (qp.has("pulse")) {
        GLOBE_PULSE.on = true;
        const ph = parseFloat(qp.get("phase") || "0");
        GLOBE_PULSE.off = (isNaN(ph) ? 0 : ph) * GLOBE_PULSE.loop;
    }
}
function globePulseEnv(u) {
    // speech-like RMS shape over one loop: one swell + syllable ripple
    const x = ((u % GLOBE_PULSE.loop) + GLOBE_PULSE.loop) % GLOBE_PULSE.loop;
    const swell = Math.max(0, Math.sin((x / GLOBE_PULSE.loop) * Math.PI * 2));
    const syll = 0.55 + 0.45 * Math.sin(x * 19.0);
    return Math.min(1, 0.05 + swell * syll * 1.2);
}

function globeResize() {
  // The canvas's OWN rect drives the sizing: identical to the stage rect in
  // expanded mode, and correct in circle mode (the stage/canvas fill the
  // 150x230 capsule there).
  const rect = globe.canvas.getBoundingClientRect();
  const dpr = Math.min(2, window.devicePixelRatio || 1);
  globe.W = Math.max(50, Math.round(rect.width));
  globe.H = Math.max(50, Math.round(rect.height));
  globe.canvas.width = Math.round(globe.W * dpr);
  globe.canvas.height = Math.round(globe.H * dpr);
  globe.ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  if (minified) {
    // Circle mode: the globe becomes a ~120px circle (sphere + VU ring)
    // centered in the TOP 150px of the capsule (center 75,75); the bottom
    // band holds the three floating buttons.
    globe.R = Math.min(globe.W, 150) * 0.32;
    globe.cx = globe.W / 2;
    globe.cy = Math.min(75, globe.H / 2);
  } else {
    globe.R = Math.min(globe.W, globe.H) * 0.34;
    globe.cx = globe.W / 2;
    globe.cy = globe.H / 2 - 6;
  }
}
window.addEventListener("resize", globeResize);
globeResize();

// wireframe geometry (unit sphere): 6 meridians + 5 parallels
const GLOBE_LINES = (() => {
  const lines = [];
  const D2R = Math.PI / 180;
  for (let k = 0; k < 6; k++) {           // meridians (open polylines)
    const lon = k * 30 * D2R;
    const pts = [];
    for (let i = 0; i <= 30; i++) {
      const lat = (-90 + i * 6) * D2R;
      pts.push([Math.cos(lat) * Math.sin(lon), Math.sin(lat), Math.cos(lat) * Math.cos(lon)]);
    }
    lines.push({ pts, color: "cyan", closed: false });
  }
  for (const latDeg of [-60, -30, 0, 30, 60]) {   // parallels (closed circles)
    const lat = latDeg * D2R;
    const n = Math.max(16, Math.round(48 * Math.cos(lat)));
    const pts = [];
    for (let i = 0; i < n; i++) {
      const lon = (i / n) * Math.PI * 2;
      pts.push([Math.cos(lat) * Math.sin(lon), Math.sin(lat), Math.cos(lat) * Math.cos(lon)]);
    }
    lines.push({ pts, color: latDeg === 0 ? "magenta" : (latDeg % 60 === 0 ? "magenta" : "cyan"), closed: true });
  }
  return lines;
})();

const CYAN = [45, 212, 240], MAGENTA = [247, 122, 190];

// 30 Hz RMS envelope of a decoded speech buffer -> the globe's pulse source
function globePushEnvelope(start, end, floats, sr) {
  try {
    const win = Math.max(1, Math.round(sr / 30));
    const n = Math.max(1, Math.floor(floats.length / win));
    const env = new Float32Array(n);
    for (let i = 0; i < n; i++) {
      let s = 0;
      const base = i * win;
      for (let k = 0; k < win; k++) { const v = floats[base + k]; s += v * v; }
      const rms = Math.sqrt(s / win);
      env[i] = Math.min(1, rms * 6);
    }
    globe.envs.push({ start, end, env });
    while (globe.envs.length > 12) globe.envs.shift();
  } catch (_) {}
}

function globeEnvelopeAt(t) {
  let v = 0;
  for (const e of globe.envs) {
    if (t < e.start || t > e.end) continue;
    const idx = Math.min(e.env.length - 1, Math.max(0, Math.floor((t - e.start) * 30)));
    if (e.env[idx] > v) v = e.env[idx];
  }
  return v;
}

function globeFrame(nowMs) {
  globe.raf = requestAnimationFrame(globeFrame);
  const t = nowMs / 1000 - globe.t0;
  const c = audioCtx;
  const ct = c ? c.currentTime : t;
  let env = globeEnvelopeAt(ct);
  if (GLOBE_PULSE.on) env = globePulseEnv(GLOBE_PULSE.off);   // demo mode: pinned synthetic pulse
  // fluid attack/release smoothing of the pulse
  globe.envSmooth += (env - globe.envSmooth) * (env > globe.envSmooth ? 0.35 : 0.12);
  // circle-mode VU ring: the same attack/release pattern on the mic level
  ringLevel += (ringTarget - ringLevel) * (ringTarget > ringLevel ? 0.35 : 0.08);
  const act = globe.envSmooth;
  const speakingNow = speaking || act > 0.02;
  const base = speakingNow ? 0.85 : (micStream ? 0.5 : 0.3);
  globe.yaw += 0.0035 + act * 0.004;
  if (GLOBE_PULSE.on) globe.yaw = 0.6 + GLOBE_PULSE.off * 0.21;   // demo mode: deterministic gentle rotation per phase

  const ctx2 = globe.ctx;
  const { W, H, cx, cy } = globe;
  ctx2.clearRect(0, 0, W, H);

  // pulse scale (speech amplitude) + idle breathing
  const scale = 1 + 0.10 * act + (speakingNow ? 0 : 0.008 * Math.sin(t * 0.9));
  const R = globe.R * scale;

  // core glow while speaking
  if (act > 0.02) {
    const g = ctx2.createRadialGradient(cx, cy, 0, cx, cy, R * 1.5);
    g.addColorStop(0, "rgba(45,212,240," + (0.16 * act).toFixed(3) + ")");
    g.addColorStop(0.55, "rgba(247,122,190," + (0.07 * act).toFixed(3) + ")");
    g.addColorStop(1, "rgba(0,0,0,0)");
    ctx2.fillStyle = g;
    ctx2.fillRect(cx - R * 1.6, cy - R * 1.6, R * 3.2, R * 3.2);
  }

  // project + bucket segments by depth-alpha (batched strokes = cheap glow)
  const cosY = Math.cos(globe.yaw), sinY = Math.sin(globe.yaw);
  const cosT = Math.cos(globe.tilt), sinT = Math.sin(globe.tilt);
  const BUCKETS = 6;
  const paths = [];
  for (let b = 0; b < BUCKETS * 2; b++) paths.push(null);   // [bucket*2 + colorIdx]

  const project = (p) => {
    const x1 = p[0] * cosY + p[2] * sinY;
    const z1 = -p[0] * sinY + p[2] * cosY;
    const y1 = p[1] * cosT - z1 * sinT;
    const z2 = p[1] * sinT + z1 * cosT;
    return [cx + x1 * R, cy - y1 * R, z2];
  };

  for (const line of GLOBE_LINES) {
    const colorIdx = line.color === "magenta" ? 1 : 0;
    let prev = null;
    for (const p of line.pts) {
      const q = project(p);
      if (prev) {
        const depth = (prev[2] + q[2]) / 2;              // -1..1
        let a = (depth + 1) / 2;                          // 0..1 (1 = front)
        a = a * a;                                        // emphasise the front
        a = Math.min(1, (0.16 + 0.84 * a) * base + act * 0.25 * a);
        const b = Math.min(BUCKETS - 1, Math.floor(a * BUCKETS));
        const key = b * 2 + colorIdx;
        if (!paths[key]) paths[key] = new Path2D();
        paths[key].moveTo(prev[0], prev[1]);
        paths[key].lineTo(q[0], q[1]);
      }
      prev = q;
    }
    if (line.closed && prev) {
      const first = project(line.pts[0]);
      const depth = (prev[2] + first[2]) / 2;
      let a = Math.min(1, (((depth + 1) / 2) ** 2) * base + act * 0.2);
      const b = Math.min(BUCKETS - 1, Math.max(0, Math.floor(a * BUCKETS)));
      const key = b * 2 + (line.color === "magenta" ? 1 : 0);
      if (!paths[key]) paths[key] = new Path2D();
      paths[key].moveTo(prev[0], prev[1]);
      paths[key].lineTo(first[0], first[1]);
    }
  }

  ctx2.lineWidth = 1;
  ctx2.lineCap = "round";
  for (let b = 0; b < BUCKETS; b++) {
    for (let ci = 0; ci < 2; ci++) {
      const path = paths[b * 2 + ci];
      if (!path) continue;
      const a = ((b + 0.5) / BUCKETS) * 0.9 + 0.06;
      const col = ci === 0 ? CYAN : MAGENTA;
      ctx2.strokeStyle = "rgba(" + col[0] + "," + col[1] + "," + col[2] + "," + a.toFixed(3) + ")";
      if (act > 0.25 && b >= BUCKETS - 2) {           // glow only on the bright front buckets
        ctx2.shadowBlur = 10 * act;
        ctx2.shadowColor = ci === 0 ? "rgba(45,212,240,.8)" : "rgba(247,122,190,.8)";
      } else {
        ctx2.shadowBlur = 0;
      }
      ctx2.stroke(path);
    }
  }
  ctx2.shadowBlur = 0;

  // scanlines: three slow horizontal bands (cyberpunk texture, ~free)
  ctx2.fillStyle = "rgba(45,212,240,0.045)";
  for (let k = 0; k < 3; k++) {
    const y = ((t * 26 + k * H / 3) % (H + 30)) - 15;
    ctx2.fillRect(0, y, W, 2);
  }

  // circle-mode VU ring: a thin ring around the globe whose radius + glow
  // track the live mic level (the VU meter's own post-gain source, smoothed
  // above). This is what makes the minified circle a LIVING presence
  // indicator while the conversation keeps running.
  if (minified) {
    const ringR = globe.R * 1.18 + ringLevel * 3.5;
    let rc = "#2dd4f0", ra = 0.30;
    if (ringLevel > 0.02) {
      // same thresholds as the VU bar (green < 55%, amber < 80%, red above)
      rc = ringLevel < 0.55 ? "#48e28c" : (ringLevel < 0.80 ? "#fbbf42" : "#f45252");
      ra = 0.35 + 0.55 * ringLevel;
    }
    ctx2.beginPath();
    ctx2.arc(cx, cy, ringR, 0, Math.PI * 2);
    ctx2.lineWidth = 1.2 + ringLevel * 1.6;
    ctx2.strokeStyle = rc;
    ctx2.globalAlpha = ra;
    ctx2.shadowBlur = ringLevel * 12;
    ctx2.shadowColor = rc;
    ctx2.stroke();
    ctx2.globalAlpha = 1;
    ctx2.shadowBlur = 0;
  }
}

let globeVisible = true;
document.addEventListener("visibilitychange", () => {
  globeVisible = !document.hidden;
  if (globeVisible && !globe.raf) globe.raf = requestAnimationFrame(globeFrame);
  else if (!globeVisible && globe.raf) { cancelAnimationFrame(globe.raf); globe.raf = 0; }
});
globe.raf = requestAnimationFrame(globeFrame);

// =====================================================================
//  Circle (minified) mode. The host window shrinks to the 150x230 capsule
//  (cmds minify/restore; the host re-clips its region to a pill, r=40). The
//  page hides everything but the globe (a ~120px circle centered in the top
//  150px, with the VU ring) and the three floating round buttons:
//  restore / mic mute-unmute / hide. The conversation KEEPS RUNNING while
//  minified (STT/TTS/LLM + the globe pulse + the ring are all mode-independent).
//  The mode persists (basalt.voice.minified) and is restored from the earliest
//  script tick. Dragging works exactly like in expanded mode; a double-click /
//  double-tap on the circle restores. Both resize paths are idempotent: the
//  user-initiated ones apply the layout + send the cmd, the host echoes
//  {type:"mode"} after its own resize and the page syncs when they disagree.
// =====================================================================
const MINIFIED_KEY = "basalt.voice.minified";
function setMinified(on, sendToHost) {
  minified = !!on;
  document.body.classList.toggle("minified", minified);
  try { localStorage.setItem(MINIFIED_KEY, minified ? "1" : "0"); } catch (_) {}
  globeResize();
  syncMicUi();
  scheduleDragMask();                 // the layout changes wholesale (ov3 mask)
  if (sendToHost) sendCmd(minified ? "minify" : "restore");
}
// Test hooks (test-voice-overlay-window.ps1 drives the page's own paths):
// these are exactly what the ⤢ / ─ buttons and the double-click call.
window.__ovMinify = () => setMinified(true, true);
window.__ovRestore = () => setMinified(false, true);

// One mic UI for THREE surfaces: the top bar button, the settings auto-listen
// toggle (the shared persisted state variable) and the circle-mode mic button.
function syncMicUi() {
  const on = !!micStream;
  micBtn.classList.toggle("listening", on);
  micBtn.classList.toggle("muted", !on);
  micBtn.textContent = on ? "stop" : "mic";
  micBtn.title = on ? "Stop listening" : "Start listening";
  updateAutoBtn();
  const cm = $("circleMicBtn");
  if (cm) {
    cm.textContent = on ? "\u{1F399}" : "\u{1F507}";     // studio mic / muted speaker
    cm.setAttribute("aria-pressed", on ? "true" : "false");
    cm.title = on ? "Mute the microphone" : "Unmute the microphone";
    cm.setAttribute("aria-label", cm.title);
    cm.classList.toggle("muted", !on);
  }
}
$("circleRestoreBtn").addEventListener("click", () => setMinified(false, true));
$("circleMicBtn").addEventListener("click", toggleAutoListen);
$("circleHideBtn").addEventListener("click", () => sendCmd("hide"));

// Double-click / double-tap the circle = restore (the top bar keeps the
// double-click-to-pin behaviour instead - deliberately NOT restore there).
$("stage").addEventListener("dblclick", (e) => {
  if (!minified) return;
  if (e.target.closest("button")) return;
  setMinified(false, true);
});
let lastTapAt = 0, lastTapX = 0, lastTapY = 0;
$("stage").addEventListener("pointerup", (e) => {
  if (!minified) return;
  if (e.target.closest("button")) return;
  const now = performance.now();
  if (now - lastTapAt < 350 && Math.abs(e.clientX - lastTapX) < 10 && Math.abs(e.clientY - lastTapY) < 10) {
    lastTapAt = 0;
    setMinified(false, true);
  } else {
    lastTapAt = now; lastTapX = e.clientX; lastTapY = e.clientY;
  }
});

// EARLIEST TICK: a persisted circle mode is restored before first paint - the
// layout class applies instantly and cmd minify goes out now, so the host's
// resize (and the brief 400x600 flash) is bounded by the navigation itself.
if (minified) setMinified(true, true);

// =====================================================================
//  VU meter (playroom pattern): echo-cleaned mic level on a -60..0 dB scale;
//  the grey tick marks the current speech threshold.
// =====================================================================
const vuBarEl = $("vuBar"), vuThrEl = $("vuThr");
// Circle-mode VU ring source: the SAME post-gain RMS the VU meter uses, on the
// same -60..0 dB mapping (ringTarget 0..1 - declared up top, TDZ-safe for the
// earliest tick). globeFrame applies its own attack/release smoothing
// (ringLevel) and draws the ring around the globe.
function updateVu(rms, thr) {
  const db = 20 * Math.log10(Math.max(rms, 1e-7));
  const pct = Math.max(0, Math.min(100, (db + 60) / 60 * 100));
  vuBarEl.style.width = pct.toFixed(1) + "%";
  vuBarEl.style.background = pct < 55 ? "#48e28c" : (pct < 80 ? "#fbbf42" : "#f45252");
  const tdb = 20 * Math.log10(Math.max(thr, 1e-7));
  vuThrEl.style.left = Math.max(0, Math.min(98, (tdb + 60) / 60 * 100)).toFixed(1) + "%";
  ringTarget = Math.max(0, Math.min(1, pct / 100));
}
function vuShow(on) {
  $("vuWrap").classList.toggle("on", !!on);
  $("vuLabel").classList.toggle("on", !!on);
}

// =====================================================================
//  Mic + echo cancellation + VAD + streaming STT (playroom v16, verbatim
//  where it matters: soft AGC, 2-frame confirm, pre-roll ring, keep-dips,
//  CONSECUTIVE-silence endpoint, 100 ms FLOAT32 chunk feeds, barge-in)
//  NB: micStream/micSource/micProc + ringTarget/ringLevel are declared up in
//  the settings-persistence block (TDZ-safe for the circle mode's earliest
//  tick, which runs setMinified -> syncMicUi before this section executes).
// =====================================================================
let noiseFloor = 0.004;
let vadRun = 0;

let recBuf = [];
let recActive = false;
let recSilence = 0;
const REC_MAX_S = 30;
const REC_END_MS = 700;
const STREAM_CHUNK = 1600;   // 0.1 s @ 16 kHz
let recSid = null;
let streamChain = Promise.resolve();
let streamSent = 0;
let streamFailed = false;
let lastPartialShown = "";
let chunkCount = 0;
const PRE_ROLL = 4;
let frameRing = [];
let recPeak = 0;
let lastThr = 0.02;
let voiceyRun = 0;
let speechLevel = 0;
let gainSmooth = 1;
const AGC_TARGET = 0.08;
const AGC_MAX = 10;

function resetRec() { recBuf = []; recActive = false; recSilence = 0; }

function encodeWav16k(floats) {
  const len = floats.length;
  const buf = new ArrayBuffer(44 + len * 2);
  const dv = new DataView(buf);
  const ws = (off, s) => { for (let i = 0; i < s.length; i++) dv.setUint8(off + i, s.charCodeAt(i)); };
  ws(0, "RIFF"); dv.setUint32(4, 36 + len * 2, true); ws(8, "WAVEfmt ");
  dv.setUint32(16, 16, true); dv.setUint16(20, 1, true); dv.setUint16(22, 1, true);
  dv.setUint32(24, SR, true); dv.setUint32(28, SR * 2, true); dv.setUint16(32, 2, true);
  dv.setUint16(34, 1, true);
  ws(36, "data"); dv.setUint32(40, len * 2, true);
  for (let i = 0; i < len; i++) {
    const v = Math.max(-1, Math.min(1, floats[i]));
    dv.setInt16(44 + i * 2, v < 0 ? v * 32768 : v * 32767, true);
  }
  return buf;
}

function encodeFloat32(floats) {
  return floats.slice().buffer;   // copy: view-safe
}

async function postStreamRaw(sid, floats, finish) {
  const res = await fetch(
    `/stt-stream?sid=${encodeURIComponent(sid)}&lang=${sttLang}&finish=${finish ? 1 : 0}`,
    { method: "POST", headers: authHeaders({ "Content-Type": "application/octet-stream" }),
      body: floats.length ? encodeFloat32(floats) : new ArrayBuffer(0) });
  const j = await res.json();
  if (!res.ok) throw new Error(j.error || "stt-stream HTTP " + res.status);
  if (!finish && j.partial && recActive && j.partial !== lastPartialShown) {
    lastPartialShown = j.partial;
    showUserPartial(j.partial);
  }
  return j;
}

function queueStreamPost() {
  const sid = recSid;
  const parts = [];
  let n = 0, skip = streamSent;
  for (const b of recBuf) {
    if (skip >= b.length) { skip -= b.length; continue; }
    parts.push(skip > 0 ? b.subarray(skip) : b);
    n += b.length - skip;
    skip = 0;
  }
  if (!n) return;
  streamSent += n;
  chunkCount++;
  const merged = new Float32Array(n);
  let off = 0;
  for (const b of parts) { merged.set(b, off); off += b.length; }
  streamChain = streamChain
    .then(() => postStreamRaw(sid, merged, false))
    .catch(() => { streamFailed = true; pageLog("chunk POST failed -> /stt fallback at finish"); });
}

function abortStream() {
  if (!recSid) return;
  const sid = recSid;
  const chain = streamChain;
  recSid = null;
  streamSent = 0;
  chain.then(() => postStreamRaw(sid, new Float32Array(0), true)).catch(() => {});
}

async function offlineStt(merged) {
  setStatus("transcribing...", "live");
  try {
    const res = await fetch(`/stt?lang=${sttLang}`, {
      method: "POST", headers: authHeaders({ "Content-Type": "audio/wav" }), body: encodeWav16k(merged),
    });
    const body = await res.json();
    if (!res.ok) throw new Error(body.error || "stt HTTP " + res.status);
    handleSttText((body.text || "").trim(), body.ms);
  } catch (e) {
    setStatus("stt: " + (e.message || e), "err");
  }
}

async function finishUtterance() {
  const total = recBuf.reduce((n, b) => n + b.length, 0);
  const merged = new Float32Array(total);
  let off = 0;
  for (const b of recBuf) { merged.set(b, off); off += b.length; }
  const sid = recSid;
  const sent = streamSent;
  const stream = sid && !streamFailed;
  resetRec();
  recSid = null;
  streamSent = 0;
  hideUserPartial();
  if (!stream) {
    if (total >= SR / 2) await offlineStt(merged);
    return;
  }
  setStatus("finishing...", "live");
  try {
    await streamChain.catch(() => {});
    const j = await postStreamRaw(sid, merged.subarray(sent), true);
    const final = (j.final || "").trim();
    pageLog(`final (${j.ms} ms): ` + (final ? JSON.stringify(final.slice(0, 90)) : "EMPTY"));
    handleSttText(final);
    if (!final && total >= SR / 2) setStatus(`heard ${(total / SR).toFixed(1)}s of speech but no text`, "err");
  } catch (e) {
    streamFailed = true;
    await offlineStt(merged);
  }
}

function handleSttText(text) {
  setStatus("", "");
  if (!text) return;
  const now = getCtx().currentTime;
  const words = normWords(text);
  // Content gate: repeating what the agent just said = its own echo.
  if (overlapWithRecent(words, now) >= 0.6) {
    setStatus("ignored (echo of the assistant)", "");
    setTimeout(() => { if (!speaking) setStatus(defaultStatus()); }, 1200);
    return;
  }
  // Time gate: right after the agent stopped, treat as echo unless barge-in.
  if (now - lastWindowEnd < 1.5) {
    if (bargeInFired) { bargeInFired = false; commitUserText(text); return; }
    setStatus("ignored (assistant was speaking)", "");
    setTimeout(() => { if (!speaking) setStatus(defaultStatus()); }, 1200);
    return;
  }
  commitUserText(text);
}

function referenceAt(t0, len) {
  const D = devSr();
  const out = new Float32Array(len);
  for (const r of refTimeline) {
    const rEnd = r.start + r.len / D;
    const from = Math.max(r.start, t0);
    const to = Math.min(rEnd, t0 + len / D);
    if (to <= from) continue;
    const i0 = Math.max(0, Math.floor((from - t0) * D));
    const i1 = Math.min(len, Math.ceil((to - t0) * D));
    const r0 = Math.max(0, Math.floor((from - r.start) * D));
    for (let i = i0; i < i1; i++) out[i] += r.data[r0 + (i - i0)] || 0;
  }
  return out;
}

function downsample(x, f) {
  if (f <= 1) return x;
  const n = Math.floor(x.length / f);
  const out = new Float32Array(n);
  for (let i = 0; i < n; i++) {
    let s = 0;
    for (let k = 0; k < f; k++) s += x[i * f + k];
    out[i] = s / f;
  }
  return out;
}

function onMicFrame(ev) {
  const c = getCtx();
  const now = c.currentTime;
  const D = devSr();
  const mic = ev.inputBuffer.getChannelData(0);
  const len = mic.length;
  const t0 = now - len / D - AEC_DELAY;
  const ref = referenceAt(t0, len);
  let dotRR = 0, dotMR = 0;
  for (let i = 0; i < len; i++) { dotRR += ref[i] * ref[i]; dotMR += mic[i] * ref[i]; }
  const alpha = dotRR > 1e-9 ? Math.min(1.2, Math.max(0, dotMR / dotRR)) : 0;
  const res = new Float32Array(len);
  let rms = 0;
  for (let i = 0; i < len; i++) { const v = mic[i] - alpha * ref[i]; res[i] = v; rms += v * v; }
  rms = Math.sqrt(rms / len);

  const inW = inWindow(now);
  if (!inW && rms < noiseFloor * 3) noiseFloor = noiseFloor * 0.97 + rms * 0.03;

  // Soft AGC (detection stays on pre-gain rms - gain-invariant).
  if (!inW && rms < noiseFloor * 2) speechLevel *= 0.99;
  const gainTarget = Math.max(1, Math.min(AGC_MAX, AGC_TARGET / Math.max(speechLevel, 1e-4)));
  gainSmooth += (gainTarget - gainSmooth) * 0.15;

  const thr = Math.max(noiseFloor * 3, 0.004);
  const voicey = rms > thr;
  if (voicey && !inW && rms > noiseFloor * 2) {
    speechLevel = speechLevel < 1e-4 ? rms : speechLevel * 0.9 + rms * 0.1;
  }
  lastThr = thr;
  if (gainSmooth > 1.001) for (let i = 0; i < len; i++) res[i] *= gainSmooth;
  updateVu(rms * gainSmooth, thr * gainSmooth);

  // Barge-in needs SUSTAINED loud residual (~1 s).
  const voiceyBarge = rms > Math.max(noiseFloor * 5, 0.02);
  if (inW && voiceyBarge) {
    vadRun++;
    if (vadRun >= 4) {
      bargeInFired = true;
      stopPlayback();
      setStatus("interrupted - listening", "live");
    }
  } else if (!inW) vadRun = 0;

  const ds = downsample(res, dsFactor());
  frameRing.push(ds);
  if (frameRing.length > PRE_ROLL) frameRing.shift();

  if (!inW) {
    if (voicey) {
      voiceyRun++;
      let startedNow = false;
      if (!recActive && voiceyRun >= 2) {
        recActive = true; recSilence = 0; chunkCount = 0; recPeak = rms;
        recBuf = frameRing.slice();
        startedNow = true;
        recSid = (crypto.randomUUID ? crypto.randomUUID()
          : Date.now() + "-" + Math.random().toString(36).slice(2));
        streamChain = Promise.resolve();
        streamSent = 0;
        streamFailed = false;
        lastPartialShown = "";
        showUserPartial("", true);          // open the live user bubble
        setStatus("recording... (live)", "live");
      }
      if (recActive && !startedNow) {
        recBuf.push(ds);
        if (rms > recPeak) recPeak = rms;
      }
      if (recActive) {
        recSilence = 0;
        const total = recBuf.reduce((n, b) => n + b.length, 0);
        if (total / SR > REC_MAX_S) {
          finishUtterance();
        } else if (recSid && !streamFailed && total - streamSent >= STREAM_CHUNK) {
          queueStreamPost();
        }
      }
    } else {
      voiceyRun = 0;
      if (recActive) {
        recBuf.push(ds);                       // keep dips: hole-free audio
        recSilence += (len / D) * 1000;
        if (recSilence >= REC_END_MS) finishUtterance();
      }
    }
  } else if (recActive) {
    abortStream();
    resetRec();
    hideUserPartial();
  }
}

async function startListening() {
  try {
    const c = getCtx();
    micStream = await navigator.mediaDevices.getUserMedia({
      audio: { echoCancellation: false, noiseSuppression: true, autoGainControl: false, channelCount: 1 },
    });
    micSource = c.createMediaStreamSource(micStream);
    micProc = c.createScriptProcessor(4096, 1, 1);
    micProc.onaudioprocess = onMicFrame;
    micSource.connect(micProc);
    micProc.connect(c.destination);
    syncMicUi();
    vuShow(true);
    setStatus(defaultStatus(), "live");
    pageLog("listening started (device " + c.sampleRate + " Hz)");
  } catch (e) {
    setStatus("mic: " + (e.message || e), "err");
    pageLog("getUserMedia failed: " + ((e && e.message) || e));
  }
}

function stopListening(silent) {
  if (micProc) { try { micProc.disconnect(); } catch (_) {} micProc.onaudioprocess = null; micProc = null; }
  if (micSource) { try { micSource.disconnect(); } catch (_) {} micSource = null; }
  if (micStream) { micStream.getTracks().forEach(t => t.stop()); micStream = null; }
  abortStream();
  resetRec();
  hideUserPartial();
  vuBarEl.style.width = "0%";
  vuShow(false);
  ringTarget = 0;                       // the circle's VU ring decays to idle
  syncMicUi();
  if (!silent) setStatus("mic off", "");
}

micBtn.addEventListener("click", () => {
  if (micStream) stopListening();
  else startListening();
});

// =====================================================================
//  Push-to-talk (quickwins W4 #18, 2026-12-29). The host holds a global
//  hotkey (state.json voice.hotkey - RegisterHotKey on a hidden owner form +
//  the WM_HOTKEY message filter; WM_HOTKEY fires on the key DOWN only, so the
//  host detects the release with a key-state poll). {type:"cmd",cmd:"ptt",
//  on} rides the host channel: ON = the key went down -> start listening
//  through the EXISTING mic path (the same handlers the mic button calls; the
//  VAD/TTS pipeline is untouched; works in circle mode too - every function
//  here is mode-independent and micStream is the shared state variable).
//  OFF = the key came up -> finish the utterance with the FULL buffer
//  (finishUtterance snapshots recBuf synchronously, then flushes the unsent
//  tail with finish=1 -> handleSttText -> commitUserText -> the normal turn
//  pipeline) and stop the mic again IF PTT itself started it (the auto-listen
//  state is restored, not clobbered).
// =====================================================================
function pttDown() {
  if (pttActive) return;                    // auto-repeat: idempotent
  pttActive = true;
  if (!micStream && !pttPendingStart) {
    pttStartedMic = true;
    pttPendingStart = true;
    startListening().then(() => { pttPendingStart = false; });
  }
  setStatus("push-to-talk - speaking", "live");
}
async function pttUp() {
  if (!pttActive) return;
  pttActive = false;
  const wasStarted = pttStartedMic;
  pttStartedMic = false;
  if (pttPendingStart) {
    // A sub-second tap: the mic start is still in flight - wait for it to
    // land (bounded), then run the normal finish/stop sequence.
    const dl = performance.now() + 3000;
    while (pttPendingStart && performance.now() < dl) {
      await new Promise((r) => setTimeout(r, 25));
    }
  }
  if (recActive) finishUtterance();
  if (wasStarted) stopListening(true);
}

// =====================================================================
//  Quick-prompt macros (quickwins W4 #19, 2026-12-29) - PAGE-SIDE ONLY:
//  up to 6 editable buttons (label + prompt text), persisted in localStorage
//  under basalt.voice.macros (the minified-flag persistence pattern; the
//  state is declared in the top settings block - TDZ rule). Pressing a macro
//  sends the prompt through the EXISTING send path (commitUserText - exactly
//  what typing + enter does); the tool chip / TTS pipeline react unchanged.
//  First run (no stored key): the three default presets, editable. The tray
//  'Voice quick prompts...' item posts {type:"cmd",cmd:"showMacros"} which
//  opens this panel (restoring from circle mode first).
// =====================================================================
function loadMacros() {
  try {
    const raw = localStorage.getItem(MACROS_KEY);
    if (raw != null) {
      const arr = JSON.parse(raw);
      if (Array.isArray(arr)) {
        macros = arr
          .filter((m) => m && typeof m === "object")
          .map((m) => ({
            label: String(m.label == null ? "" : m.label).slice(0, 40),
            prompt: String(m.prompt == null ? "" : m.prompt).slice(0, 500),
          }))
          .filter((m) => m.label || m.prompt)
          .slice(0, MACROS_MAX);
        return;
      }
    }
  } catch (_) {}
  // first run (or a corrupt store): the default presets
  macros = MACROS_DEFAULTS.map((m) => ({ label: m.label, prompt: m.prompt }));
}
function saveMacros() {
  try { localStorage.setItem(MACROS_KEY, JSON.stringify(macros)); } catch (_) {}
}
function renderMacros() {
  const wrap = $("macroList");
  if (!wrap) return;
  wrap.innerHTML = "";
  macroEditing = -1;
  $("macroEditRow").style.display = "none";
  macros.forEach((m, i) => {
    const row = document.createElement("div");
    row.className = "row macroRow";
    const btn = document.createElement("button");
    btn.className = "macroBtn";
    btn.textContent = m.label || m.prompt.slice(0, 24);
    btn.title = m.prompt;
    btn.addEventListener("click", () => fireMacro(i));
    const ed = document.createElement("button");
    ed.className = "macroEditBtn iconbtn";
    ed.textContent = "\u270E";                       // pencil
    ed.title = "Edit this prompt";
    ed.addEventListener("click", () => editMacro(i));
    row.append(btn, ed);
    wrap.appendChild(row);
  });
  if (macros.length < MACROS_MAX) {
    const add = document.createElement("button");
    add.className = "macroAdd";
    add.textContent = "+ add prompt";
    add.addEventListener("click", () => editMacro(macros.length));
    wrap.appendChild(add);
  }
  scheduleDragMask();                 // the panel's rects changed (ov3 mask)
}
function fireMacro(i) {
  const m = macros[i];
  if (!m || !m.prompt) return;
  commitUserText(m.prompt);           // exactly the typing + enter path
}
function editMacro(i) {
  macroEditing = i;
  const isNew = i >= macros.length;
  const m = isNew ? { label: "", prompt: "" } : macros[i];
  $("macroLabelInput").value = m.label;
  $("macroPromptInput").value = m.prompt;
  $("macroDeleteBtn").style.display = isNew ? "none" : "";
  $("macroEditRow").style.display = "flex";
  $("macroLabelInput").focus();
  scheduleDragMask();
}
function saveMacroEdit() {
  if (macroEditing < 0) return;
  const label = $("macroLabelInput").value.trim().slice(0, 40);
  const prompt = $("macroPromptInput").value.trim().slice(0, 500);
  if (!label && !prompt) {
    if (macroEditing < macros.length) macros.splice(macroEditing, 1);   // emptied = removed
  } else if (macroEditing < macros.length) {
    macros[macroEditing] = { label: label || prompt.slice(0, 24), prompt: prompt || label };
  } else {
    macros.push({ label: label || prompt.slice(0, 24), prompt: prompt || label });
  }
  saveMacros();
  renderMacros();
}
function cancelMacroEdit() {
  macroEditing = -1;
  $("macroEditRow").style.display = "none";
  scheduleDragMask();
}
function deleteMacroEdit() {
  if (macroEditing < 0 || macroEditing >= macros.length) { cancelMacroEdit(); return; }
  macros.splice(macroEditing, 1);
  saveMacros();
  renderMacros();
}
function openMacrosPanel() {
  // The tray 'Voice quick prompts...' path: the panel lives in the expanded
  // settings sheet - restore from circle mode first, open the sheet, scroll
  // the Quick prompts header into view.
  if (minified) setMinified(false, true);
  $("settings").classList.add("open");
  const hdr = $("macroHead");
  if (hdr) {
    try { hdr.scrollIntoView({ block: "start" }); } catch (_) { try { hdr.scrollIntoView(); } catch (_) {} }
  }
  scheduleDragMask();
}
$("macroSaveBtn").addEventListener("click", saveMacroEdit);
$("macroCancelBtn").addEventListener("click", cancelMacroEdit);
$("macroDeleteBtn").addEventListener("click", deleteMacroEdit);
$("macroLabelInput").addEventListener("keydown", (e) => {
  if (e.key === "Enter") { e.preventDefault(); $("macroPromptInput").focus(); }
});
$("macroPromptInput").addEventListener("keydown", (e) => {
  if (e.key === "Enter") { e.preventDefault(); saveMacroEdit(); }
});

// =====================================================================
//  Conversation transcript + LLM streaming turn
// =====================================================================
const HISTORY_KEY = "basalt.voice.history";
let history = [];   // [{role:'user'|'assistant', content}]

function loadHistory() {
  try {
    const h = JSON.parse(localStorage.getItem(HISTORY_KEY) || "[]");
    if (Array.isArray(h)) {
      for (const m of h.slice(-30)) {
        if (m && (m.role === "user" || m.role === "assistant") && typeof m.content === "string") {
          addMsg(m.role === "user" ? "user" : "agent", m.content);
          history.push({ role: m.role, content: m.content });
        }
      }
    }
  } catch (_) {}
  scheduleDragMask();                 // the transcript was rebuilt (ov3 mask)
}
function saveHistory() {
  try { localStorage.setItem(HISTORY_KEY, JSON.stringify(history.slice(-30))); } catch (_) {}
}
function pushHistory(role, content) {
  if (!content) return;
  history.push({ role, content });
  while (history.length > 24) history.shift();
  saveHistory();
}

function addMsg(who, text) {
  const div = document.createElement("div");
  div.className = "msg " + who;
  const whoEl = document.createElement("div");
  whoEl.className = "who";
  whoEl.textContent = who === "user" ? "You" : "Basalt";
  div.appendChild(whoEl);
  div.appendChild(document.createTextNode(text));
  chatEl.appendChild(div);
  trimChat();
  chatEl.scrollTop = chatEl.scrollHeight;
  scheduleDragMask();                 // the transcript grew/shrank (ov3 mask)
  return div;
}
function trimChat() {
  while (chatEl.childElementCount > 40) chatEl.removeChild(chatEl.firstChild);
}

// live user bubble (partials while speaking)
let userPartialEl = null;
function showUserPartial(text, open) {
  if (!userPartialEl || userPartialEl.parentElement == null) {
    const div = document.createElement("div");
    div.className = "msg user partial";
    const who = document.createElement("div");
    who.className = "who";
    who.textContent = "You";
    const txt = document.createElement("span");
    div.append(who, txt);
    chatEl.appendChild(div);
    userPartialEl = txt;
    scheduleDragMask();               // a new interactive rect (ov3 mask)
  }
  userPartialEl.textContent = text || "...";
  chatEl.scrollTop = chatEl.scrollHeight;
}
function hideUserPartial() {
  if (userPartialEl && userPartialEl.parentElement) {
    const div = userPartialEl.parentElement;
    // the final text is re-added as a proper bubble by commitUserText
    div.remove();
    scheduleDragMask();               // the rect is gone (ov3 mask)
  }
  userPartialEl = null;
}

// ---------- tool-status chip (ov2): the /llm-stream {type:"tool"} events ----------
// The backend emits {"type":"tool","name":<string>,"detail":<string>} when the
// assistant works (memory search, screen capture, window control). The chip
// renders in its own floating element (it must NOT touch the status line - the
// sentence-split TTS pipeline consumes delta/done only, and setStatus has its
// own lifecycle). It re-shows on EVERY tool event (the backend may emit
// narration deltas between tool rounds - an intermediate delta clears the chip
// and the next tool event brings it back); it clears on the first delta /
// done / error and at the start of every turn. The event's ABSENCE is normal
// (an older sidecar): nothing breaks, nothing shows.
// ov3 tool set: look_at_screen / list_windows / activate_window / open_app
// replace get_screen_context (the legacy name stays mapped - an ov2 sidecar
// mid-rollout may still emit it).
function showToolChip(name, detail) {
  const el = $("toolChip");
  if (!el) return;
  const n = String(name == null ? "" : name);
  const d = String(detail == null ? "" : detail).trim();
  const dOk = d && d.length <= 60;
  let txt;
  if (n === "search_sessions" || n === "list_recent_sessions" || n === "read_session") {
    txt = "\u{1F50E} searching OpenChamber sessions\u2026";
    if (dOk) txt += " (" + d + ")";
  } else if (n === "look_at_screen") {
    txt = dOk ? "\u{1F5A5} looking at " + d + "\u2026"
              : "\u{1F5A5} looking at your screen\u2026";
  } else if (n === "list_windows") {
    txt = "\u{1F5A5} listing your windows\u2026";
  } else if (n === "activate_window") {
    txt = dOk ? "\u{1FA9F} bringing " + d + " to front\u2026"
              : "\u{1FA9F} bringing your window to front\u2026";
  } else if (n === "open_app") {
    txt = dOk ? "\u{1F680} opening " + d + "\u2026"
              : "\u{1F680} opening an app\u2026";
  } else if (n === "get_screen_context") {
    txt = "\u{1F5A5} checking your screen\u2026";          // legacy (ov2 sidecar)
    if (dOk) txt += " (" + d + ")";
  } else {
    txt = "\u{1F50E} working\u2026";
  }
  el.textContent = txt;
  el.hidden = false;
}
function hideToolChip() {
  const el = $("toolChip");
  if (el) el.hidden = true;
}

// =====================================================================
//  Confirm-before-act cards (audit P4a, 2026-12-29)
//  state.json voice.confirmActions ON (the tray Voice group toggles it):
//  the sidecar emits {"type":"confirm","id","name","detail"} for the ACTING
//  tools (open_app / activate_window) instead of executing them outright.
//  The card below carries the decision back as POST /tool-confirm
//  {id, approve}; the {"type":"confirm-resolved"} event stamps the outcome.
//  A stream that ends with the card unanswered marks it expired (the
//  sidecar's own 120 s timeout skips the action either way - the decision
//  is only about NOT letting a misheard command act without a yes).
// =====================================================================
const confirmCards = new Map();   // id -> {el, ok, no, done}
function onConfirmEvent(ev) {
  try {
    const div = document.createElement("div");
    div.className = "msg assistant confirm-card";
    div.dataset.cid = String(ev.id || "");
    const who = document.createElement("div");
    who.className = "who";
    who.textContent = "Basalt";
    const text = document.createElement("div");
    text.className = "confirm-text";
    const pretty = (ev.name === "activate_window") ? "Bring to front" : "Open";
    text.textContent = pretty + ": " + (ev.detail || ev.name || "an app") + " - run it?";
    const row = document.createElement("div");
    row.style.cssText = "margin-top:6px;";
    const bOk = document.createElement("button");
    bOk.textContent = "Approve";
    bOk.style.cssText = "margin-right:8px;padding:4px 14px;border-radius:8px;border:1px solid #2e7d32;background:#1b3a1b;color:#c8e6c9;cursor:pointer;font-size:12px;";
    const bNo = document.createElement("button");
    bNo.textContent = "Deny";
    bNo.style.cssText = "padding:4px 14px;border-radius:8px;border:1px solid #7d3a3a;background:#3a1b1b;color:#e6c9c9;cursor:pointer;font-size:12px;";
    row.appendChild(bOk); row.appendChild(bNo);
    div.appendChild(who); div.appendChild(text); div.appendChild(row);
    chatEl.appendChild(div);
    trimChat();
    chatEl.scrollTop = chatEl.scrollHeight;
    scheduleDragMask();
    const card = { el: div, ok: bOk, no: bNo, done: false };
    confirmCards.set(String(ev.id || ""), card);
    const answer = (approve) => {
      if (card.done) return;
      card.done = true;                 // one answer per card (the click stamps it)
      bOk.disabled = true; bNo.disabled = true;
      stampConfirmText(card, approve ? "approved" : "denied");
      fetch("/tool-confirm", {
        method: "POST",
        headers: authHeaders({ "Content-Type": "application/json" }),
        body: JSON.stringify({ id: ev.id, approve: approve }),
      }).catch(() => {});
    };
    bOk.addEventListener("click", () => answer(true));
    bNo.addEventListener("click", () => answer(false));
    window.__ovLastConfirm = String(ev.id || "");
  } catch (_) { /* a card failure never breaks the turn */ }
}
function stampConfirmText(card, state) {
  try {
    const t = card.el.querySelector(".confirm-text");
    if (t) t.textContent = t.textContent.replace(" - run it?", " - " + state + ".");
  } catch (_) {}
}
function onConfirmResolved(ev) {
  try {
    const card = confirmCards.get(String(ev.id || ""));
    if (!card || card.done) return;
    card.done = true;
    card.ok.disabled = true; card.no.disabled = true;
    const st = String(ev.state || (ev.approved ? "approved" : "denied"));
    stampConfirmText(card, st);
  } catch (_) {}
}
function expirePendingConfirms() {
  for (const card of confirmCards.values()) {
    if (!card.done) {
      card.done = true;
      card.ok.disabled = true; card.no.disabled = true;
      stampConfirmText(card, "expired (the turn ended)");
    }
  }
}

// =====================================================================
//  Screenshot thumbnails (ov3): the /llm-stream {type:"screenshot"} events.
//  The backend emits {"type":"screenshot","label":<string>,"pngBase64":<string>}
//  at capture time during a look_at_screen tool round - zero or more per
//  turn, possibly between tool events; a delta/done still ends the turn
//  normally. pngBase64 is the DISPLAY version (long side <= 480 px) and may
//  be PNG or JPEG: shotDataUrl() sniffs the magic bytes (or honors a mime
//  field / an existing data: URL) before prefixing data:image/...;base64, -
//  it never assumes PNG.
//  TURN-LOCAL: the images are NOT persisted in the localStorage transcript
//  (they would bloat it); a caption line "🖥 looked at <label>" goes into
//  the history instead (so a reload shows what was seen, not the image).
//  Click toggles an expanded preview (<= 340 px, inline only - the host
//  handles NewWindowRequested, so no popups). More than SHOT_MAX_SHOW per
//  turn collapse into a "+N more" note (click toggles). Thumbnails are
//  excluded from the page-driven drag (interactive surfaces) and hide with
//  the chat in circle mode.
// =====================================================================
const SHOT_MAX_SHOW = 3;
let turnShots = [];            // this turn's thumbnails: [{el, label}]
let turnShotNote = null;       // this turn's "+N more" note element (or null)
let lastScreenshot = null;     // __ovDiag: {label, len} of the last screenshot event

function shotDataUrl(pngBase64, mime) {
  let s = String(pngBase64 == null ? "" : pngBase64).trim();
  if (!s) return null;
  if (s.slice(0, 5) === "data:") return s;              // already a data URL
  s = s.replace(/\s+/g, "");
  let type = "";
  const m = String(mime == null ? "" : mime).toLowerCase();
  if (m.indexOf("jpeg") >= 0 || m.indexOf("jpg") >= 0) type = "image/jpeg";
  else if (m.indexOf("png") >= 0) type = "image/png";
  else if (m.indexOf("webp") >= 0) type = "image/webp";
  if (!type) {
    // Magic-byte sniffing: PNG 89 50 4E -> "iVBOR", JPEG FF D8 FF -> "/9j/",
    // GIF -> "R0lGOD", WEBP (RIFF..WEBP) -> "UklGR". Fall back to decoding
    // the first bytes when a prefix match is inconclusive.
    if (s.indexOf("iVBOR") === 0) type = "image/png";
    else if (s.indexOf("/9j/") === 0) type = "image/jpeg";
    else if (s.indexOf("R0lGOD") === 0) type = "image/gif";
    else if (s.indexOf("UklGR") === 0) type = "image/webp";
    else {
      try {
        const bin = atob(s.slice(0, 8));
        if (bin.charCodeAt(0) === 0x89 && bin.charCodeAt(1) === 0x50) type = "image/png";
        else if (bin.charCodeAt(0) === 0xFF && bin.charCodeAt(1) === 0xD8) type = "image/jpeg";
        else if (bin.slice(0, 4) === "RIFF" && bin.slice(8, 12) === "WEBP") type = "image/webp";
      } catch (_) {}
    }
  }
  if (!type) type = "image/png";                        // best-effort default
  return "data:" + type + ";base64," + s;
}

function shotTrunc(s, n) {
  s = String(s == null ? "" : s).trim();
  return s.length > n ? s.slice(0, n - 1) + "\u2026" : s;
}

function addShotThumbnail(label, dataUrl) {
  const wrap = document.createElement("div");
  wrap.className = "shot";
  const img = document.createElement("img");
  img.className = "shotImg";
  img.src = dataUrl;
  img.alt = "screenshot: " + label;
  const cap = document.createElement("div");
  cap.className = "shotCap";
  cap.textContent = "\u{1F5A5} " + shotTrunc(label, 40);
  const toggle = () => { wrap.classList.toggle("expanded"); scheduleDragMask(); };   // the rect changes size (ov3 mask)
  img.addEventListener("click", toggle);
  cap.addEventListener("click", toggle);
  wrap.append(img, cap);
  chatEl.appendChild(wrap);
  chatEl.scrollTop = chatEl.scrollHeight;
  scheduleDragMask();                 // a new thumbnail is an interactive rect (ov3)
  return wrap;
}

function applyShotStacking() {
  if (turnShotNote) { try { turnShotNote.remove(); } catch (_) {} turnShotNote = null; }
  const n = turnShots.length;
  for (const s of turnShots) s.el.style.display = "";
  if (n <= SHOT_MAX_SHOW) return;
  const older = turnShots.slice(0, n - SHOT_MAX_SHOW);
  let revealed = false;
  const note = document.createElement("div");
  note.className = "shotMore";
  const setNoteText = () => {
    note.textContent = revealed ? "show fewer" : "+" + older.length + " more";
  };
  setNoteText();
  note.addEventListener("click", () => {
    revealed = !revealed;
    for (const s of older) s.el.style.display = revealed ? "" : "none";
    setNoteText();
    scheduleDragMask();               // the visible-rect set changed (ov3 mask)
  });
  chatEl.insertBefore(note, older[0].el);
  for (const s of older) s.el.style.display = "none";
  turnShotNote = note;
}

function onScreenshotEvent(ev) {
  const label = String(ev.label == null ? "" : ev.label).trim() || "your screen";
  const dataUrl = shotDataUrl(ev.pngBase64, ev.mime);
  if (!dataUrl) return;                       // malformed/empty payload: ignore
  const el = addShotThumbnail(label, dataUrl);
  turnShots.push({ el: el, label: label });
  applyShotStacking();
  lastScreenshot = { label: label, len: dataUrl.length };
  // Turn-local persistence: the image itself is NOT stored; a caption line
  // goes into the transcript history (a reload shows what was seen).
  pushHistory("assistant", "\u{1F5A5} looked at " + label);
}

// Test hooks (test-voice-overlay-window.ps1):
// 1) A SIMULATED SSE driven through the page's REAL parser (consumeAgentStream):
//    every tool name renders its chip label (ov3 set + the legacy
//    get_screen_context + the unknown fallback); an intermediate delta clears
//    the chip and the NEXT tool event RE-SHOWS it (the backend may emit
//    narration deltas between tool rounds); done leaves it cleared; the
//    sentence pipeline keeps working (the deltas' text reaches the TTS chain).
//    Deterministic - no engine needed.
// 2) An END-TO-END hook: a real recall turn through the real /llm-stream (the
//    backend emits {type:"tool"} when the assistant searches its memory), with
//    the conversation history backed up + restored around it (the probe shares
//    this UDF's localStorage with the user's live overlay).
window.__ovToolChipTest = async () => {
  let ctrl = null;
  const stream = new ReadableStream({ start(c) { ctrl = c; } });
  const res = new Response(stream);
  const gen = startSpeakStream();
  speakGenCur = gen;
  const p = consumeAgentStream(res, gen);
  const enc = (s) => new TextEncoder().encode(s);
  const wait = () => new Promise((r) => setTimeout(r, 80));
  const chip = () => ({ hidden: $("toolChip").hidden, text: $("toolChip").textContent });
  ctrl.enqueue(enc('data: {"type":"meta","model":"probe","lang":"en"}\n\n'));
  await wait();
  ctrl.enqueue(enc('data: {"type":"tool","name":"search_sessions","detail":"q: TTS voice"}\n\n'));
  await wait();
  const afterTool = chip();
  ctrl.enqueue(enc('data: {"type":"tool","name":"get_screen_context"}\n\n'));
  await wait();
  const afterScreen = chip();
  ctrl.enqueue(enc('data: {"type":"tool","name":"look_at_screen","detail":"the second monitor"}\n\n'));
  await wait();
  const afterLook = chip();
  ctrl.enqueue(enc('data: {"type":"tool","name":"look_at_screen"}\n\n'));
  await wait();
  const afterLookPlain = chip();
  ctrl.enqueue(enc('data: {"type":"tool","name":"list_windows"}\n\n'));
  await wait();
  const afterList = chip();
  ctrl.enqueue(enc('data: {"type":"tool","name":"activate_window","detail":"Chrome"}\n\n'));
  await wait();
  const afterActivate = chip();
  ctrl.enqueue(enc('data: {"type":"tool","name":"open_app","detail":"Notepad"}\n\n'));
  await wait();
  const afterOpen = chip();
  ctrl.enqueue(enc('data: {"type":"tool","name":"some_unknown_tool","detail":"x"}\n\n'));
  await wait();
  const afterUnknown = chip();
  // An intermediate narration delta clears the chip; the next tool event must
  // RE-SHOW it (established ov2 behaviour - the backend emits deltas between
  // tool rounds).
  ctrl.enqueue(enc('data: {"type":"delta","text":"Looking now."}\n\n'));
  await wait();
  const afterDelta = chip();
  ctrl.enqueue(enc('data: {"type":"tool","name":"list_windows"}\n\n'));
  await wait();
  const afterReshow = chip();
  ctrl.enqueue(enc('data: {"type":"delta","text":"Yes we did."}\n\n'));
  await wait();
  const afterDelta2 = chip();
  ctrl.enqueue(enc('data: {"type":"done","text":"Yes we did.","ms":10,"firstDeltaMs":5,"deltas":2}\n\n'));
  ctrl.close();
  const out = await p;
  return {
    afterTool: afterTool, afterScreen: afterScreen,
    afterLook: afterLook, afterLookPlain: afterLookPlain,
    afterList: afterList, afterActivate: afterActivate, afterOpen: afterOpen,
    afterUnknown: afterUnknown,
    afterDelta: afterDelta, afterReshow: afterReshow, afterDelta2: afterDelta2,
    afterDone: { hidden: $("toolChip").hidden },
    turn: { full: out.full || "" },
  };
};
window.__ovToolChipE2E = async (question) => {
  hideToolChip();
  await commitUserText(question || "Have we talked about TTS voice options before? Answer in one short sentence.");
  return { chipHidden: $("toolChip").hidden };
};
// ExecuteScriptAsync does NOT await promises (it JSON-serializes the promise
// object itself), so the parser test stores its result in a window variable
// and the probe polls for it.
window.__ovToolChipTestRun = () => {
  window.__ovToolChipTestResult = null;
  window.__ovToolChipTest()
    .then((r) => { window.__ovToolChipTestResult = r; })
    .catch((e) => { window.__ovToolChipTestResult = { error: String((e && e.message) || e) }; });
  return "started";
};
// Audit P4a: the same poll-pattern hook for the confirm-before-act cards -
// a {type:"confirm"} event renders the Approve/Deny card, the approve click
// stamps it + posts the decision, {type:"confirm-resolved"} stamps an
// unanswered card, and the end-of-turn sweep expires whatever is pending.
window.__ovConfirmTest = async () => {
  const out = { ok: false, steps: [] };
  try {
    confirmCards.clear();
    onConfirmEvent({ id: "test-c1", name: "open_app", detail: "notepad" });
    const c1 = confirmCards.get("test-c1");
    out.steps.push("card rendered: " + (!!c1 && !!c1.el.parentElement));
    if (c1) { c1.ok.click(); out.steps.push("approve stamped: " + (c1.done === true)); }
    confirmCards.clear();
    onConfirmEvent({ id: "test-c2", name: "activate_window", detail: "the browser" });
    onConfirmResolved({ id: "test-c2", approved: false, state: "denied" });
    const c2 = confirmCards.get("test-c2");
    out.steps.push("resolved stamped: " + (!!c2 && c2.done === true));
    confirmCards.clear();
    onConfirmEvent({ id: "test-c3", name: "open_app", detail: "steam" });
    expirePendingConfirms();
    const c3 = confirmCards.get("test-c3");
    out.steps.push("expired stamped: " + (!!c3 && c3.done === true));
    for (const c of confirmCards.values()) { try { c.el.remove(); } catch (_) {} }
    confirmCards.clear();
    out.ok = out.steps.every((s) => s.endsWith(": true"));
  } catch (e) { out.error = String((e && e.message) || e); }
  return out;
};
window.__ovConfirmTestRun = () => {
  window.__ovConfirmTestResult = null;
  window.__ovConfirmTest()
    .then((r) => { window.__ovConfirmTestResult = r; })
    .catch((e) => { window.__ovConfirmTestResult = { error: String((e && e.message) || e) }; });
  return "started";
};
window.__ovToolChipE2EBackup = () => {
  try { window.__ovHistBackup = localStorage.getItem(HISTORY_KEY); } catch (_) { window.__ovHistBackup = "[]"; }
  return true;
};
window.__ovToolChipERestore = () => {
  try {
    history = [];
    chatEl.innerHTML = "";
    localStorage.setItem(HISTORY_KEY, window.__ovHistBackup || "[]");
    loadHistory();
  } catch (_) {}
  hideToolChip();
  return true;
};

// 3) The {type:"screenshot"} contract (ov3), driven through the page's REAL
//    parser with a simulated SSE: 4 screenshot events in ONE turn (between
//    tool events + after a delta) -> 4 thumbnails render, the stacking cap
//    shows 3 + a "+1 more" note (click toggles), click-expand toggles, a
//    synthetic pointerdown on a thumbnail must NOT start a drag, minify hides
//    the thumbnails and restore brings them back (turn-local), and the images
//    are NOT persisted in localStorage while the caption lines are. The
//    conversation is backed up + restored around it (self-contained, like the
//    chip hooks). The tiny test image is a 4-color quadrant PNG built via
//    canvas (no external deps).
window.__ovScreenshotTest = async () => {
  const cv = document.createElement("canvas");
  cv.width = 64; cv.height = 64;
  const cx2 = cv.getContext("2d");
  cx2.fillStyle = "#d94f4f"; cx2.fillRect(0, 0, 32, 32);
  cx2.fillStyle = "#4fd96a"; cx2.fillRect(32, 0, 32, 32);
  cx2.fillStyle = "#4f6ad9"; cx2.fillRect(0, 32, 32, 32);
  cx2.fillStyle = "#d9c94f"; cx2.fillRect(32, 32, 32, 32);
  const dataUrl = cv.toDataURL("image/png");
  const b64 = dataUrl.slice(dataUrl.indexOf(",") + 1);

  let histBackup = "[]";
  try { histBackup = localStorage.getItem(HISTORY_KEY) || "[]"; } catch (_) {}

  let ctrl = null;
  const stream = new ReadableStream({ start(c) { ctrl = c; } });
  const res = new Response(stream);
  const gen = startSpeakStream();
  speakGenCur = gen;
  const p = consumeAgentStream(res, gen);
  const enc = (s) => new TextEncoder().encode(s);
  const wait = () => new Promise((r) => setTimeout(r, 70));
  const shot = (label) =>
    "data: " + JSON.stringify({ type: "screenshot", label: label, pngBase64: b64 }) + "\n\n";

  ctrl.enqueue(enc('data: {"type":"meta","model":"probe","lang":"en"}\n\n'));
  await wait();
  ctrl.enqueue(enc('data: {"type":"tool","name":"look_at_screen","detail":"your desktop"}\n\n'));
  await wait();
  ctrl.enqueue(enc(shot("your desktop")));
  await wait();
  ctrl.enqueue(enc(shot("the second monitor")));
  await wait();
  ctrl.enqueue(enc('data: {"type":"tool","name":"list_windows"}\n\n'));
  await wait();
  ctrl.enqueue(enc(shot("the left screen")));
  await wait();
  ctrl.enqueue(enc('data: {"type":"delta","text":"I can see your desktop."}\n\n'));
  await wait();
  ctrl.enqueue(enc(shot("an older one")));
  await wait();
  ctrl.enqueue(enc('data: {"type":"done","text":"I can see your desktop.","ms":9,"firstDeltaMs":4,"deltas":1}\n\n'));
  ctrl.close();
  const out = await p;

  // ---- assertions, all through the page's own DOM ----
  const shots = Array.from(chatEl.querySelectorAll(".shot"));
  const rendered = shots.length;                                   // expect 4
  const visibleShots = () => shots.filter((s) => s.style.display !== "none").length;
  const MON = String.fromCodePoint(0x1F5A5);
  const cap0 = rendered > 0 ? shots[0].querySelector(".shotCap").textContent : "";
  const capOk = cap0.indexOf(MON + " ") === 0 && cap0.indexOf("your desktop") >= 0;
  // Click-expand toggles (and toggles back).
  const firstImg = rendered > 0 ? shots[0].querySelector("img") : null;
  const wasExpanded = rendered > 0 && shots[0].classList.contains("expanded");
  if (firstImg) firstImg.click();
  const nowExpanded = rendered > 0 && shots[0].classList.contains("expanded");
  if (nowExpanded && firstImg) firstImg.click();
  const expandToggled = !wasExpanded && nowExpanded;
  // Stacking cap: 4 shots -> 3 shown + a "+1 more" note; the note toggles.
  const moreNote = chatEl.querySelector(".shotMore");
  const stackingOk = rendered === 4 && visibleShots() === 3 &&
    !!moreNote && /\+1 more/.test(moreNote.textContent || "");
  let noteToggleOk = false;
  if (moreNote) {
    moreNote.click();
    const visAfter = visibleShots();
    const txtAfter = moreNote.textContent || "";
    moreNote.click();
    noteToggleOk = visAfter === 4 && txtAfter === "show fewer" && visibleShots() === 3;
  }
  // Minify hides the thumbnails (circle mode shows only the globe + buttons);
  // restore brings them back (still the current turn). NB: test a VISIBLE
  // shot - a collapsed one (display:none) has offsetParent === null even when
  // the chat is visible (the first probe run caught exactly that).
  const visShot = shots.find((s) => s.style.display !== "none");
  setMinified(true, true);
  await wait();
  const hiddenWhileMin = !!visShot && visShot.offsetParent === null;
  setMinified(false, true);
  await wait();
  const backAfterRestore = !!visShot && visShot.offsetParent !== null;
  // Turn-local persistence: NO image data in localStorage; caption lines YES.
  let histHasData = false, histHasCaption = false;
  try {
    const hRaw = localStorage.getItem(HISTORY_KEY) || "[]";
    histHasData = hRaw.indexOf("data:image") >= 0;
    histHasCaption = hRaw.indexOf("looked at") >= 0;
  } catch (_) {}
  // Drag-surface exclusion: a synthetic pointerdown on a thumbnail must NOT
  // start a drag (dragState stays null); the synthetic pointerup cleans up.
  let dragExcluded = false;
  try {
    const t0 = shots.find((s) => s.style.display !== "none") || shots[0];
    const imgEl = t0 && t0.querySelector("img");
    if (imgEl) {
      imgEl.dispatchEvent(new PointerEvent("pointerdown", {
        pointerId: 77, pointerType: "mouse", button: 0,
        bubbles: true, cancelable: true, clientX: 5, clientY: 5,
      }));
      dragExcluded = (dragState === null);
      imgEl.dispatchEvent(new PointerEvent("pointerup", {
        pointerId: 77, pointerType: "mouse", button: 0,
        bubbles: true, cancelable: true, clientX: 5, clientY: 5,
      }));
    }
  } catch (_) {}

  // cleanup: put the conversation back exactly as it was (the injected turn
  // touched the chat + the history; the probe shares this origin's storage).
  try {
    history = [];
    chatEl.innerHTML = "";
    localStorage.setItem(HISTORY_KEY, histBackup);
    loadHistory();
  } catch (_) {}
  hideToolChip();
  turnShots = [];
  turnShotNote = null;
  return {
    rendered: rendered, visibleCount: visibleShots(),
    moreNote: moreNote ? moreNote.textContent : null,
    stackingOk: stackingOk, noteToggleOk: noteToggleOk, capOk: capOk,
    expandToggled: expandToggled,
    hiddenWhileMin: hiddenWhileMin, backAfterRestore: backAfterRestore,
    histHasData: histHasData, histHasCaption: histHasCaption,
    dragExcluded: dragExcluded,
    turn: { full: out.full || "" },
  };
};
window.__ovScreenshotTestRun = () => {
  window.__ovScreenshotTestResult = null;
  window.__ovScreenshotTest()
    .then((r) => { window.__ovScreenshotTestResult = r; })
    .catch((e) => { window.__ovScreenshotTestResult = { error: String((e && e.message) || e) }; });
  return "started";
};

// 4) The quick-prompt macros contract (quickwins W4 #19), driven through the
//    page's REAL paths: first-run presets render, pressing a button sends the
//    prompt EXACTLY through the existing send path (commitUserText), an edit
//    persists to localStorage + re-renders, the list caps at 6, and emptying
//    a prompt removes it. The conversation + the macros store are backed up
//    and restored around it (the probe shares this origin's storage). The
//    RELOAD persistence is the window probe's job (the real Navigate +
//    earliest-tick pattern, like the minified flag). ExecuteScriptAsync does
//    NOT await promises - the result is stored in a window variable.
window.__ovMacroTest = async () => {
  const wait = () => new Promise((r) => setTimeout(r, 60));
  let macrosBackup = null, histBackup = "[]";
  try {
    macrosBackup = localStorage.getItem(MACROS_KEY);
    histBackup = localStorage.getItem(HISTORY_KEY) || "[]";
  } catch (_) {}
  const out = {};
  // (a) FIRST RUN: no stored key -> the three default presets render
  try { localStorage.removeItem(MACROS_KEY); } catch (_) {}
  loadMacros();
  renderMacros();
  await wait();
  const presetBtns = Array.from($("macroList").querySelectorAll(".macroBtn"));
  out.presetCount = presetBtns.length;
  out.presetLabels = presetBtns.map((b) => b.textContent);
  out.presetPrompts = presetBtns.map((b) => b.title);
  out.addButton = !!$("macroList").querySelector(".macroAdd");
  // (b) SEND EXACTLY: click the first preset button -> the prompt goes through
  //     commitUserText (a user bubble with the EXACT text + the history).
  //     DRAIN any turn still in flight from the previous tests first (the
  //     accidental-commit race the second probe run caught), then let THIS
  //     turn settle - an agentic turn (tool rounds) can take a while.
  const dlDrain = performance.now() + 30000;
  while (busy && performance.now() < dlDrain) await wait();
  const histBefore = history.length;
  if (presetBtns[0]) presetBtns[0].click();
  await wait();
  const userMsgs = Array.from(chatEl.querySelectorAll(".msg.user"));
  const lastUser = userMsgs[userMsgs.length - 1];
  out.sentExact = !!lastUser && lastUser.textContent.indexOf("How's the server?") >= 0;
  out.sentHistory = history.length === histBefore + 1 &&
    history.length > 0 &&
    history[history.length - 1].role === "user" &&
    history[history.length - 1].content === "How's the server?";
  const dlBusy = performance.now() + 45000;
  while (busy && performance.now() < dlBusy) await wait();
  out.busySettled = !busy;
  // (c) EDIT: open the edit row on preset 0, change label+prompt, save ->
  //     localStorage carries the edit + the button re-renders.
  const editBtns = Array.from($("macroList").querySelectorAll(".macroEditBtn"));
  if (editBtns[0]) editBtns[0].click();
  out.editRowOpen = $("macroEditRow").style.display !== "none";
  $("macroLabelInput").value = "Server check";
  $("macroPromptInput").value = "Give me the server status.";
  saveMacroEdit();
  await wait();
  let stored = null;
  try { stored = JSON.parse(localStorage.getItem(MACROS_KEY) || "null"); } catch (_) {}
  out.editStored = Array.isArray(stored) && stored.length === 3 &&
    stored[0].label === "Server check" && stored[0].prompt === "Give me the server status.";
  const afterBtns = Array.from($("macroList").querySelectorAll(".macroBtn"));
  out.editRendered = afterBtns.length === 3 && afterBtns[0].textContent === "Server check";
  // (d) CAP AT 6: add until the list is full -> the "+ add" button disappears
  //     and the list never exceeds 6.
  for (let i = macros.length; i < MACROS_MAX; i++) {
    editMacro(i);
    $("macroLabelInput").value = "M" + i;
    $("macroPromptInput").value = "prompt " + i;
    saveMacroEdit();
  }
  out.capped = macros.length === MACROS_MAX &&
    !$("macroList").querySelector(".macroAdd") &&
    $("macroList").querySelectorAll(".macroBtn").length === MACROS_MAX;
  // (e) DELETE: emptying a prompt removes the macro
  editMacro(0);
  $("macroLabelInput").value = "";
  $("macroPromptInput").value = "";
  saveMacroEdit();
  await wait();
  out.deleted = macros.length === MACROS_MAX - 1;
  // restore the origin exactly (the probe shares this UDF's localStorage)
  try {
    if (macrosBackup != null) localStorage.setItem(MACROS_KEY, macrosBackup);
    else localStorage.removeItem(MACROS_KEY);
    history = [];
    chatEl.innerHTML = "";
    localStorage.setItem(HISTORY_KEY, histBackup);
    loadHistory();
  } catch (_) {}
  loadMacros();
  renderMacros();
  return out;
};
window.__ovMacroTestRun = () => {
  window.__ovMacroTestResult = null;
  window.__ovMacroTest()
    .then((r) => { window.__ovMacroTestResult = r; })
    .catch((e) => { window.__ovMacroTestResult = { error: String((e && e.message) || e) }; });
  return "started";
};

// Consume the /llm-stream SSE: live bubble + sentence-split TTS pipeline +
// the {type:"screenshot"} thumbnails (ov3). The TTS pipeline consumes
// delta/done ONLY (unchanged); screenshots/tool events ride beside it.
async function consumeAgentStream(res, gen) {
  const reader = res.body.getReader();
  const dec = new TextDecoder();
  let sseBuf = "";
  let bubble = null, full = "";
  let firstDelta = false;
  const splitter = makeSplitter(gen);
  turnShots = [];                 // thumbnails are TURN-LOCAL (ov3)
  turnShotNote = null;
  while (true) {
    const chunk = await reader.read();
    if (chunk.done) break;
    sseBuf += dec.decode(chunk.value, { stream: true });
    let idx;
    while ((idx = sseBuf.indexOf("\n\n")) >= 0) {
      const raw = sseBuf.slice(0, idx);
      sseBuf = sseBuf.slice(idx + 2);
      for (const line of raw.split("\n")) {
        if (!line.startsWith("data:")) continue;
        let ev;
        try { ev = JSON.parse(line.slice(5).trim()); } catch (_) { continue; }
        if (ev.type === "meta") {
          engineModel = ev.model || engineModel;
          $("engineLine").textContent = engineModel || "-";
        } else if (ev.type === "tool") {
          showToolChip(ev.name, ev.detail);
        } else if (ev.type === "confirm") {
          onConfirmEvent(ev);            // audit P4a: the Approve/Deny card
        } else if (ev.type === "confirm-resolved") {
          onConfirmResolved(ev);         // audit P4a: stamp the outcome
        } else if (ev.type === "screenshot") {
          onScreenshotEvent(ev);    // turn-local thumbnail; does NOT touch the chip or the TTS chain
        } else if (ev.type === "delta") {
          if (!firstDelta) {
            firstDelta = true;
            hideToolChip();                 // the answer started: clear the chip
            setStatus("writing - speaking as sentences complete", "live");
          }
          full += ev.text || "";
          if (!bubble) bubble = addLiveMsg();
          bubble.textContent = full;
          chatEl.scrollTop = chatEl.scrollHeight;
          splitter.push(ev.text || "");
        } else if (ev.type === "done") {
          hideToolChip();
          expirePendingConfirms();      // audit P4a: no card left unanswered
          if (typeof ev.text === "string" && ev.text) full = ev.text;
          splitter.flush();
          if (bubble) bubble.textContent = full;
          chatEl.scrollTop = chatEl.scrollHeight;
          endSpeakStream(gen);
          return { full, ms: ev.ms, firstDeltaMs: ev.firstDeltaMs };
        } else if (ev.type === "error") {
          hideToolChip();
          expirePendingConfirms();      // audit P4a
          setStatus("engine: " + (ev.error || "stream error"), "err");
          splitter.flush();
          endSpeakStream(gen);
          return { full, error: ev.error };
        }
      }
    }
  }
  splitter.flush();
  if (bubble) bubble.textContent = full;
  hideToolChip();
  expirePendingConfirms();              // audit P4a
  endSpeakStream(gen);
  return { full };
}

async function commitUserText(text) {
  addMsg("user", text);
  pushHistory("user", text);
  await sendMessage(text);
}

async function sendMessage(text) {
  if (busy) return;
  busy = true;
  hideToolChip();                         // no stale chip from a previous turn
  setStatus("thinking...", "live");
  const gen = startSpeakStream();
  speakGenCur = gen;
  let full = "";
  try {
    const res = await fetch("/llm-stream", {
      method: "POST", headers: authHeaders({ "Content-Type": "application/json" }),
      body: JSON.stringify({ text, lang: sttLang, history: history.slice(-12) }),
    });
    if (!res.ok || !res.body) {
      let msg = "llm HTTP " + res.status;
      try { msg = (await res.json()).error || msg; } catch (_) {}
      throw new Error(msg);
    }
    const out = await consumeAgentStream(res, gen);
    full = out.full || "";
    if (out.error) { /* status already set */ }
    else if (full) {
      pushHistory("assistant", full);
      if (out.ms != null) {
        setStatus(`replied in ${(out.ms / 1000).toFixed(1)}s - speaking`, "");
      }
    }
  } catch (e) {
    setStatus("engine: " + (e.message || e), "err");
  }
  busy = false;
  setTimeout(() => { if (!speaking && !busy) setStatus(defaultStatus()); }, 400);
}

$("sendBtn").addEventListener("click", () => {
  const t = $("textInput").value.trim();
  if (t) { $("textInput").value = ""; commitUserText(t); }
});
$("textInput").addEventListener("keydown", (e) => {
  if (e.key === "Enter" && e.target.value.trim()) {
    const t = e.target.value; e.target.value = "";
    commitUserText(t);
  }
});
$("clearBtn").addEventListener("click", () => {
  history = [];
  saveHistory();
  chatEl.innerHTML = "";
  $("settings").classList.remove("open");
  setStatus("conversation cleared", "");
  scheduleDragMask();
});
window.addEventListener("keydown", (e) => {
  if (e.key === "Escape") { stopPlayback(); $("settings").classList.remove("open"); scheduleDragMask(); }
});

// ---------- boot ----------
loadHistory();
loadMacros();
renderMacros();                         // quickwins W4 #19: the presets/edits render on every load
loadVoices().then(() => {
  const sel = $("voiceSelect");
  if (!voiceName && sel.options.length) {
    voiceName = [...sel.options].find(o => o.value === voiceDefaults[sttLang])?.value
      || sel.options[0].value;
  }
  sel.value = voiceName;
});
setStatus(defaultStatus());
// the first mask goes out immediately (the host's fail-safe default covers
// the page-load race until it lands)
sendDragMask();
if (autoListen) {
  // The mic needs the PermissionRequested allow (the host grants it); starting
  // automatically gives the "conversations directly on the desktop" feel.
  startListening();
}
// ---------- self-diagnostic for the host probes ----------
// The shell's screen DC can be black in headless contexts, so a screen
// capture proves nothing; the page proves its OWN render instead: the globe
// canvas pixel sample (lit = a wireframe stroke actually drew), the transcript
// count, the mic/speaking state. test-voice-overlay-window.ps1 reads this via
// ExecuteScriptAsync and the verify harness pins it.
window.__ovDiag = () => {
  try {
    const c = document.getElementById('globe');
    const ctx = c.getContext('2d');
    const d = ctx.getImageData(0, 0, c.width, c.height).data;
    let lit = 0;
    for (let i = 0; i < d.length; i += 40) {
      if (d[i] + d[i + 1] + d[i + 2] > 120) lit++;   // background sums to ~50
    }
    const out = {
      page: PAGE_VERSION,
      globeLitSamples: lit,
      chatMessages: chatEl.childElementCount,
      micOn: !!micStream,
      speaking: speaking,
      voice: currentVoice(),
      lang: sttLang,
      dot: document.getElementById('dot').className || '',
      minified: !!minified,
      toolChipHidden: $('toolChip').hidden,
      expandedUi: (!minified) && ($('topbar').offsetParent !== null),
      // ov3: the last {type:"screenshot"} event this page instance saw
      // ({label, dataUrl length} - or null). The vision e2e probes read it.
      lastScreenshot: lastScreenshot
        ? { label: lastScreenshot.label, len: lastScreenshot.len } : null,
      shotsInChat: chatEl.querySelectorAll(".shot").length,
      // ov3 native drag state (the window probe's synthetic-drag test reads
      // these): the host's native loop owns the window / this gesture asked
      // for it / the last drag-mask rect count.
      dragNative: !!nativeDrag,
      dragStartSent: !!startDragSent,
      dragOnAtMs: dragOnAtMs ? Math.round(dragOnAtMs) : null,
      dragMaskRects: dragMaskRects().length,
      // quickwins W4: the push-to-talk + macros state (the window probe's
      // PTT/macros checks read these).
      pttActive: !!pttActive,
      pttStartedMic: !!pttStartedMic,
      macrosCount: macros.length,
    };
    if (minified) {
      // Circle mode: sample the CIRCLE zone specifically (the globe's ~120px
      // circle centered in the top 150px of the capsule) and report the three
      // floating buttons (visibility + icon + aria state).
      const dpr = Math.min(2, window.devicePixelRatio || 1);
      const x0 = Math.max(0, Math.round((globe.cx - 62) * dpr));
      const y0 = Math.max(0, Math.round((globe.cy - 62) * dpr));
      const x1 = Math.min(c.width, Math.round((globe.cx + 62) * dpr));
      const y1 = Math.min(c.height, Math.round((globe.cy + 62) * dpr));
      let clit = 0;
      for (let y = y0; y < y1; y += 3) {
        for (let x = x0; x < x1; x += 3) {
          const i = (y * c.width + x) * 4;
          if (d[i] + d[i + 1] + d[i + 2] > 120) clit++;
        }
      }
      out.circleLitSamples = clit;
      out.circleButtons = ['circleRestoreBtn', 'circleMicBtn', 'circleHideBtn'].map((id) => {
        const b = document.getElementById(id);
        if (!b) return { id: id, visible: false };
        return {
          id: id,
          visible: b.offsetParent !== null,
          icon: (b.textContent || '').trim(),
          pressed: b.getAttribute('aria-pressed'),
          label: b.getAttribute('aria-label'),
        };
      });
    }
    return out;
  } catch (e) {
    return { error: String((e && e.message) || e) };
  }
};

pageLog("overlay page " + PAGE_VERSION + " loaded (host=" + (HOST ? "yes" : "no") + ")");
