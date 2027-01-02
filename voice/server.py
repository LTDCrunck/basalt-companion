#!/usr/bin/env python3
"""Basalt companion voice sidecar (the floating voice companion's brain).

A small resident stdlib-HTTP server (the Voice Playroom's proven shape) that the
companion app spawns/monitors via modules\\voice-service.ps1. Port 8378 by
default (8377 = the playroom, 8081 = the Basalt engine invariant - never taken).

Endpoints
---------
GET  /                  -> web\\voice\\index.html (the floating overlay page)
GET  /health            -> {ok, sttLoaded, ttsWorkers, engine:{ok,model}, ...}
GET  /voices            -> {en:[...], nl:[...], defaultEn, defaultNl}
POST /stt-stream        -> raw 16 kHz float32 mono PCM body (?sid&lang&finish&pad)
                           Nemotron 3.5 streaming: feed 0.1 s chunks while the
                           user speaks; finish=1 flushes a 1.3 s tail and returns
                           the final transcript, then drops the session.
POST /stt?lang&model    -> WAV body -> offline Parakeet v3 transcript (the
                           streaming fallback / accuracy final-pass).
POST /tts               -> {text,voice} -> 24 kHz mono WAV body (resident
                           `setup tts --serve` worker per language, cached).
POST /llm-stream        -> {text,lang,history?} -> SSE {type:meta|tool|
                           screenshot|delta|done|error}
                           proxies the Basalt engine on 127.0.0.1:8081
                           /v1/chat/completions (stream:true) and NORMALIZES the
                           OpenAI deltas into the playroom's event shape, so the
                           overlay can stream text + sentence-split TTS. The
                           tool loop carries the OpenChamber memory tools
                           (search_sessions / read_session /
                           list_recent_sessions) AND the vision/desktop tools
                           (look_at_screen / list_windows / activate_window /
                           open_app - screens.py). look_at_screen captures a
                           window/monitor WITHOUT focusing it, emits a
                           {type:"screenshot"} SSE event (display thumbnail) at
                           capture time and feeds the FULL image to the engine
                           as a user multimodal message after the tool results
                           (ordering probed 2026-12-15: tool message -> user
                           [text+image_url] works with stream:true; a
                           tool-content-array variant is the runtime fallback).
GET  /screen-context    -> FUTURE HOOK (stub + minimal capture): the active
                           window title + a PrintWindow PNG; OCR is a documented
                           stub until a Windows.Media.Ocr binding is installed.
GET  /sessions/search   -> ?q=&limit= OpenChamber message-store search (the
                           read-only sessions.py module): {ok, query, total,
                           via, hits:[{sessionId,title,directory,created,role,
                           at,snippet}]}.
GET  /sessions/recent   -> ?limit= sessions by recency: {ok, sessions:[...]}.
GET  /sessions/<id>/messages -> ?limit= one session's latest messages, oldest
                           first: {ok, session:{...}, messages:[{role,at,text}]}.
POST /client-log?msg=   -> page-side log mirror into the service ring buffer.
GET  /logs              -> the ring buffer (diagnostics).

/llm-stream carries a TOOL LOOP: the engine request includes the OpenChamber
memory tools (search_sessions / read_session / list_recent_sessions) and the
vision/desktop tools (look_at_screen / list_windows / activate_window /
open_app), executed locally via sessions.py + screens.py. Streamed tool_calls
are accumulated per index; each call emits an SSE {type:"tool", name, detail}
status event (look_at_screen additionally emits {type:"screenshot"} with a
display thumbnail at capture time), the results ride back as tool messages and
the captured image rides back as a user multimodal message, up to
MAX_TOOL_ROUNDS rounds (then an answer-now note). The final round's
deltas/done are the unchanged playroom event shape.

The LLM model id is resolved dynamically: /v1/models is queried and cross-referenced
with state.json (lastActiveModel / basaltAliasHolder) and the configured alias in
basalt_config.json; results cached 60 s.

Stdlib only + numpy + sherpa-onnx (both already installed). The TTS engine is
the kokoro-sapi `setup.exe` (assets shared at %LOCALAPPDATA%\\KokoroSapi - it is
referenced by absolute path, never reinstalled).

Run:  python server.py [port]     (the companion spawns it hidden; the log
      rides stdout, captured to voice\\voice-service.log by voice-service.ps1)
"""

import base64
import collections
import ctypes
import ctypes.wintypes as wt
import hashlib
import http.server
import io
import json
import os
import queue
import struct
import subprocess
import sys
import threading
import time
import urllib.parse
import urllib.request
import wave as wavemod
import zlib

import screens
import sessions

ROOT = os.path.dirname(os.path.abspath(__file__))            # C:\Basalt\companion\voice
COMPANION = os.path.normpath(os.path.join(ROOT, ".."))       # C:\Basalt\companion
WEB_DIR = os.path.join(COMPANION, "web", "voice")
STATE_FILE = os.path.join(COMPANION, "state.json")
CONFIG_FILE = os.path.join(os.path.dirname(COMPANION), "basalt_config.json")
MODELS_DIR = os.path.join(COMPANION, "models", "stt")
PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 8378


def _argv_token():
    # Audit P4c: --token=<tok> (the companion spawns the sidecar with it).
    for a in sys.argv[1:]:
        if a.startswith("--token="):
            return a[len("--token="):] or None
    return None


# Audit P4c (2026-12-29): the per-startup token header. When set, every
# endpoint EXCEPT GET /, GET /index.html, GET /health and the static page
# assets requires the X-Basalt-Voice-Token header (the overlay page receives
# the token through the sidecar's own HTML injection; selftest/manual clients
# read voice\.voice-token). When unset (harness-spawned sidecars) token mode
# is OFF and every request is accepted - backward compatible by design.
# Threat model (voice\README.md): a loopback guard against stray/cross-origin
# requests (a custom header forces a CORS preflight this server never
# answers), NOT a secret from local users.
VOICE_TOKEN = os.environ.get("BASALT_VOICE_TOKEN") or _argv_token() or None
# The token-free GET surface: the page itself (its injection carries the
# token to the page) + /health (the host's health pipeline and the adopt
# probe must work without knowing the token). The static-asset exemption
# (P8c, _static_asset below) covers the extracted page JS - a <script src>
# cannot carry the custom header.
TOKEN_FREE_GET = ("/", "/index.html", "/health")
ENGINE = "http://127.0.0.1:8081"

NEMO_MODEL_DIR = os.path.join(
    MODELS_DIR, "sherpa-onnx-nemotron-3.5-asr-streaming-0.6b-1120ms-int8-2026-06-11")
PARAKEET_MODEL_DIR = os.path.join(
    MODELS_DIR, "sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8")

# kokoro-sapi `setup tts --serve` worker. Candidate order: the OpenChamber
# session build first (assets are shared under %LOCALAPPDATA%\KokoroSapi),
# then the COMMITTED in-repo fallback voice\setup.exe (audit P2, 2026-12-29 -
# the session folder can be cleaned up without breaking TTS; the exe's SHA256
# is pinned in voice\setup.exe.sha256, provenance in voice\README.md).
# When NEITHER candidate exists the sidecar fails LOUDLY (audit P2 acceptance:
# a startup ERROR line + /health tts.error + an explicit /tts error) instead
# of degrading quietly.
TTS_EXE_CANDIDATES = (
    os.path.join(os.path.expanduser("~"), ".config", "openchamber", "chats",
                 "2026-11-25",
                 "session-80e9cb2a-649d-4c9c-92b5-7c4ad0c3dc0e",
                 "kokoro-sapi-src", "kokoro-sapi-0.1.0", "target", "release",
                 "setup.exe"),
    os.path.join(ROOT, "setup.exe"),
)


def _resolve_tts_exe():
    """First EXISTING candidate wins. Returns (exe_path | None, error | None).

    The error message names every candidate it looked in, so a missing exe is
    actionable from the service log alone (audit P2).
    """
    for p in TTS_EXE_CANDIDATES:
        if os.path.isfile(p):
            return p, None
    return None, ("TTS exe not found - looked in:\n  "
                  + "\n  ".join(TTS_EXE_CANDIDATES)
                  + "\nThe kokoro-sapi setup.exe is missing: TTS will fail "
                    "until one is restored (STT/LLM/vision are unaffected). "
                    "Rebuild it from the OpenChamber session's kokoro-sapi-src "
                    "or re-copy the committed voice\\setup.exe - see "
                    "voice\\README.md.")


TTS_EXE, TTS_EXE_ERROR = _resolve_tts_exe()
TTS_CACHE = os.path.join(ROOT, "_tts-cache")

# Phonon voices installed as SAPI voices (registry HKLM\...\Speech\Voices\Tokens;
# `setup tts` matches the exact display name or token). Keep this list small and
# curated; extend by adding the registry's exact "(xx-YY)" display names.
VOICES = {
    "en": ["Phonon Zoey (en-US)", "Phonon The Snow Queen (en-US)"],
    "nl": ["Phonon Annemiek (nl-NL)", "Phonon Maarten (nl-NL)",
           "Phonon Thijs (nl-NL)"],
}
VOICE_DEFAULTS = {"en": VOICES["en"][0], "nl": VOICES["nl"][0]}

# End-of-utterance flush padding (measured in the playroom, bench_pad.py):
# 1.3 s ~450 ms flush with near-complete words.
TAIL_PAD_S = 1.3

SYSTEM_PROMPT = (
    "You are Basalt, the user's local desktop voice companion. Your replies are "
    "read aloud by a speech synthesizer, so: answer in the language the user "
    "speaks, keep replies short and natural (1-3 sentences unless asked for "
    "detail), plain spoken language only - no markdown, no bullet lists, no "
    "emoji. You can SEE the user's screens: look_at_screen captures a window "
    "(by title/app name), a monitor ('second monitor', 'left screen') or the "
    "window in front and attaches the actual image - use it for ANY question "
    "about what is on the screen, resolving references naturally without "
    "asking the user to click anything first. list_windows resolves vague "
    "window references. activate_window and open_app act on explicit voice "
    "requests - when the user has confirm mode on, the overlay asks them to "
    "approve the action first; a denied or unanswered request means the "
    "action did NOT run (say so and offer to retry). Prefer activating a "
    "running app over launching a second copy. search_sessions, "
    "list_recent_sessions and read_session cover the user's OpenChamber chat "
    "history. Answer from tool results; when a screenshot is attached, "
    "describe what is ACTUALLY visible - never guess beyond it, never invent "
    "session content."
)

# ---------- service log bus (ring buffer; the playroom's slog) ----------
LOG = collections.deque(maxlen=500)
LOG_SEQ = [0]


def slog(level: str, source: str, msg: str):
    LOG_SEQ[0] += 1
    LOG.append({"seq": LOG_SEQ[0], "ts": time.strftime("%H:%M:%S"),
                "level": level, "source": source, "msg": str(msg)[:600]})


# ---------- audit trail: the companion's events.jsonl (audit P4b) ----------
# Every executed tool call is appended to the SAME events.jsonl the companion
# writes (modules\events.ps1 contract: {ts,seq,pid,source,event,corr,detail},
# UTF-8 no BOM, >5 MB rotation every 20 writes into the .1/.2/.3 chain). The
# sidecar becomes the THIRD writer - the two-writer append pattern that file
# already proves safe. Best-effort: a broken audit trail never breaks a turn.
EVENTS_FILE = os.path.join(COMPANION, "events.jsonl")
_EV_LOCK = threading.Lock()
_EV_STATE = {"seq": 0, "count": 0}


def write_voice_event(event: str, detail: dict):
    """Append one voice-side event line to events.jsonl (never throws)."""
    try:
        with _EV_LOCK:
            _EV_STATE["count"] += 1
            if _EV_STATE["count"] % 20 == 0:
                try:
                    if os.path.isfile(EVENTS_FILE) and \
                            os.path.getsize(EVENTS_FILE) > 5 * 1024 * 1024:
                        e1 = EVENTS_FILE + ".1"
                        e2 = EVENTS_FILE + ".2"
                        e3 = EVENTS_FILE + ".3"
                        if os.path.isfile(e3):
                            os.remove(e3)
                        if os.path.isfile(e2):
                            os.replace(e2, e3)
                        if os.path.isfile(e1):
                            os.replace(e1, e2)
                        os.replace(EVENTS_FILE, e1)
                except Exception:
                    pass
            _EV_STATE["seq"] += 1
            obj = {"ts": time.strftime("%Y-%m-%d %H:%M:%S"),
                   "seq": _EV_STATE["seq"], "pid": os.getpid(),
                   "source": "voice", "event": event, "corr": "",
                   "detail": detail}
            with open(EVENTS_FILE, "a", encoding="utf-8", newline="") as f:
                f.write(json.dumps(obj, ensure_ascii=False) + "\n")
    except Exception:
        pass


def _audit_tool(name, detail, args, result, confirm_state, ms):
    """One voice.tool audit line per executed (or confirm-blocked) call."""
    try:
        d = {"name": str(name)[:60], "detail": str(detail or "")[:120],
             "ok": (bool(result.get("ok")) if isinstance(result, dict) else None),
             "ms": int(ms)}
        if confirm_state:
            d["confirm"] = confirm_state
        try:
            d["args"] = json.dumps(args, ensure_ascii=False)[:300]
        except Exception:
            d["args"] = None
        write_voice_event("voice.tool", d)
    except Exception:
        pass


# ---------- confirm-before-act (audit P4a) ----------
# state.json's voice.confirmActions (schema v7) gates a confirmation step for
# the ACTING tools (open_app / activate_window): the sidecar emits a
# {type:"confirm"} SSE event, the overlay page renders Approve/Deny, and the
# decision comes back as POST /tool-confirm. OFF by default - the owner opts
# in (the tray Voice group toggles the knob; the sidecar reads state.json
# live with a 60 s cache, the engine_model pattern).
CONFIRM_TOOLS = ("open_app", "activate_window")
CONFIRM_TIMEOUT_S = 120.0          # no answer in time = the action is SKIPPED
CONFIRMS_LOCK = threading.Lock()
CONFIRMS = {}                      # cid -> {"event", "approve", "name", "detail"}
CONFIRM_KNOB_CACHE = {"at": 0.0, "on": False}


def confirm_actions_enabled() -> bool:
    """state.json voice.confirmActions, cached 60 s. Absent/invalid = False."""
    now = time.monotonic()
    if now - CONFIRM_KNOB_CACHE["at"] < 60.0:
        return CONFIRM_KNOB_CACHE["on"]
    on = False
    try:
        with open(STATE_FILE, "r", encoding="utf-8") as f:
            st = json.load(f)
        v = (st.get("voice") or {}).get("confirmActions")
        on = v if isinstance(v, bool) else False
    except Exception:
        on = False
    CONFIRM_KNOB_CACHE["at"] = now
    CONFIRM_KNOB_CACHE["on"] = on
    return on


def _request_confirm(cid: str, name: str, detail: str, send) -> str:
    """Emit the confirm card and wait for the page decision.

    Returns "approved" | "denied" | "timeout" | "disconnected".
    """
    ev = threading.Event()
    entry = {"event": ev, "approve": None, "name": name, "detail": detail}
    with CONFIRMS_LOCK:
        CONFIRMS[cid] = entry
    try:
        send({"type": "confirm", "id": cid, "name": name, "detail": detail})
    except (BrokenPipeError, ConnectionResetError):
        with CONFIRMS_LOCK:
            CONFIRMS.pop(cid, None)
        return "disconnected"
    answered = ev.wait(CONFIRM_TIMEOUT_S)
    with CONFIRMS_LOCK:
        CONFIRMS.pop(cid, None)
        approve = entry["approve"]
    if not answered or approve is None:
        return "timeout"
    return "approved" if approve else "denied"


def resolve_confirm(cid: str, approve: bool) -> bool:
    """Answer a pending confirm (POST /tool-confirm). False = unknown id."""
    with CONFIRMS_LOCK:
        e = CONFIRMS.get(cid)
        if not e:
            return False
        e["approve"] = bool(approve)
        e["event"].set()
    return True


# ---------- resident TTS workers (kokoro-sapi `setup tts --serve`) ----------
class TtsWorker:
    def __init__(self, lang: str):
        self.lang = lang
        self.lock = threading.Lock()
        self.proc = subprocess.Popen(
            [TTS_EXE, "tts", "--serve"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, encoding="utf-8", errors="replace", cwd=ROOT,
        )
        slog("INFO", "tts-worker", f"worker {lang} started (pid {self.proc.pid})")
        self.responses = queue.Queue()
        threading.Thread(target=self._read, daemon=True).start()
        threading.Thread(target=self._read_err, daemon=True).start()
        self.next_id = 0

    def _read_err(self):
        for line in self.proc.stderr:
            line = line.strip()
            if line:
                slog("WARN", f"tts-worker/{self.lang}", line)

    def _read(self):
        for line in self.proc.stdout:
            line = line.strip()
            if not line:
                continue
            try:
                self.responses.put(json.loads(line))
            except Exception:
                pass

    def request(self, text: str, voice: str, out_path: str) -> dict:
        with self.lock:
            if self.proc.poll() is not None:
                raise RuntimeError("worker exited")
            self.next_id += 1
            rid = self.next_id
            self.proc.stdin.write(
                json.dumps({"id": rid, "voice": voice, "text": text,
                            "out": out_path}) + "\n")
            self.proc.stdin.flush()
            resp = self.responses.get(timeout=180)
            if resp.get("id") != rid:
                raise RuntimeError("worker response id mismatch")
            return resp


WORKERS = {}
WORKERS_LOCK = threading.Lock()


def worker_for(lang: str) -> TtsWorker:
    with WORKERS_LOCK:
        w = WORKERS.get(lang)
        if w is None or w.proc.poll() is not None:
            if w is not None:
                slog("WARN", "tts-worker",
                     f"worker {lang} had exited (rc {w.proc.returncode}); restarting")
            w = TtsWorker(lang)
            WORKERS[lang] = w
        return w


def resolve_voice(voice: str):
    """Map a requested voice to the exact registry display name.

    Accepts the exact display ("Phonon Zoey (en-US)"), the bare name
    ("Phonon Zoey") or a token ("Zoey"); case-insensitive. Returns
    (display_name, lang) or raises ValueError.
    """
    v = (voice or "").strip().lower()
    if not v:
        raise ValueError("voice required")
    for lang, names in VOICES.items():
        for n in names:
            ln = n.lower()
            if v == ln or v == ln.split(" (")[0] or v == ln.split("(")[0].split()[-1]:
                return n, lang
    # prefix match against display names without locale ("phonon zoey")
    for lang, names in VOICES.items():
        for n in names:
            base = n.lower().split(" (")[0]
            if base.startswith(v) or v.startswith(base):
                return n, lang
    raise ValueError(f"unknown voice {voice!r} (known: "
                     + ", ".join(sum(VOICES.values(), [])) + ")")


def synth_wav(text: str, voice: str) -> str:
    """One sentence -> 24 kHz mono WAV, cached by (voice, text)."""
    if TTS_EXE is None:
        # Audit P2: fail loudly with the actionable message, never quietly.
        raise RuntimeError(TTS_EXE_ERROR)
    os.makedirs(TTS_CACHE, exist_ok=True)
    key = hashlib.sha1((voice + "\x00" + text).encode("utf-8")).hexdigest()[:20]
    path = os.path.join(TTS_CACHE, key + ".wav")
    if os.path.exists(path) and os.path.getsize(path) > 1000:
        return path
    tmp = path + ".part"
    display, lang = resolve_voice(voice)
    slog("INFO", "tts", f"synth {display}: {text[:60]!r}")
    t0 = time.monotonic()
    try:
        resp = worker_for(lang).request(text, display, tmp.replace("\\", "/"))
        if not resp.get("ok"):
            raise RuntimeError(resp.get("error") or "worker synthesis failed")
        slog("INFO", "tts", f"synthesized in {resp.get('ms')} ms")
    except Exception as exc:
        slog("WARN", "tts", f"worker path failed ({exc}); one-shot fallback")
        WORKERS.pop(lang, None)
        proc = subprocess.run(
            [TTS_EXE, "tts", "--voice", display, "--text", text, "--out", tmp],
            capture_output=True, text=True, encoding="utf-8", errors="replace",
            timeout=180,
        )
        if proc.stderr.strip():
            slog("WARN", "tts-oneshot", proc.stderr.strip()[:400])
        if proc.returncode != 0 or not os.path.exists(tmp):
            raise RuntimeError((proc.stderr or proc.stdout or str(exc)).strip()[:400])
    if not os.path.exists(tmp):
        raise RuntimeError("synthesis produced no file")
    os.replace(tmp, path)
    slog("INFO", "tts", f"total {(time.monotonic() - t0) * 1000:.0f} ms")
    return path


# ---------- streaming STT: Nemotron 3.5 (sherpa-onnx online, CPU int8) ----------
NEMO_REC = {}
NEMO_LOCK = threading.Lock()
STREAM_SESS = {}
STREAM_LOCK = threading.Lock()
STREAM_TTL_S = 120.0


def nemotron_rec():
    with NEMO_LOCK:
        r = NEMO_REC.get("rec")
        if r is None:
            import sherpa_onnx
            slog("INFO", "stt", "loading Nemotron 3.5 streaming (sherpa-onnx)")
            r = sherpa_onnx.OnlineRecognizer.from_transducer(
                tokens=os.path.join(NEMO_MODEL_DIR, "tokens.txt"),
                encoder=os.path.join(NEMO_MODEL_DIR, "encoder.int8.onnx"),
                decoder=os.path.join(NEMO_MODEL_DIR, "decoder.int8.onnx"),
                joiner=os.path.join(NEMO_MODEL_DIR, "joiner.int8.onnx"),
                num_threads=4,
                model_type="nemo_transducer",
            )
            NEMO_REC["rec"] = r
            slog("INFO", "stt", "Nemotron 3.5 streaming ready")
        return r


def _sweep_streams(now: float):
    for sid in [k for k, v in STREAM_SESS.items() if now - v["t"] > STREAM_TTL_S]:
        STREAM_SESS.pop(sid, None)
        slog("INFO", "stt", f"stream session {sid[:8]} swept (idle)")


def stt_stream(pcm: bytes, sid: str, lang: str, finish: bool,
               pad_s: float = TAIL_PAD_S):
    """Feed one chunk of raw float32/int16 16 kHz mono PCM to a live session.

    Returns {"partial": str, "ms": int} while speaking; on finish also
    "final" and the session is dropped. (Playroom-verified wire handling:
    float32 preferred, int16 honored for stale clients.)
    """
    import numpy as np
    t0 = time.monotonic()
    wire = "empty"
    data = np.zeros(0, dtype=np.float32)
    if len(pcm) >= 4:
        n4 = len(pcm) - len(pcm) % 4
        probe = np.frombuffer(pcm[:n4], dtype=np.float32)
        mx = float(np.abs(probe).max()) if probe.size else 0.0
        if bool(np.isfinite(probe).all()) and (mx >= 1e-6 or mx == 0.0):
            wire = "f32"
            data = probe.astype(np.float32)
        else:
            wire = "i16"
            m2 = len(pcm) - len(pcm) % 2
            data = (np.frombuffer(pcm[:m2], dtype=np.int16).astype(np.float32)
                    / 32768.0)
    with STREAM_LOCK:
        now = time.monotonic()
        _sweep_streams(now)
        sess = STREAM_SESS.get(sid)
        if sess is None:
            rec = nemotron_rec()
            stream = rec.create_stream()
            if lang in ("en", "nl"):
                try:
                    stream.set_option("language", lang)
                except Exception as exc:
                    slog("WARN", "stt", f"language option failed: {exc}")
            sess = {"rec": rec, "stream": stream, "t": now}
            STREAM_SESS[sid] = sess
            slog("INFO", "stt",
                 f"stream session {sid[:8]} started (wire={wire}, lang={lang})")
        rec, stream = sess["rec"], sess["stream"]
        sess["t"] = now
        if len(data):
            stream.accept_waveform(16000, data)
        if finish:
            stream.accept_waveform(
                16000, np.zeros(int(pad_s * 16000), dtype=np.float32))
            stream.input_finished()
            while rec.is_ready(stream):
                rec.decode_stream(stream)
            final = rec.get_result(stream).strip()
            STREAM_SESS.pop(sid, None)
            return {"final": final, "ms": int((time.monotonic() - t0) * 1000)}
        while rec.is_ready(stream):
            rec.decode_stream(stream)
        return {"partial": rec.get_result(stream).strip(),
                "ms": int((time.monotonic() - t0) * 1000)}


# ---------- offline STT: Parakeet TDT v3 (fallback / final-pass) ----------
SHERPA_REC = {}
SHERPA_LOCK = threading.Lock()


def parakeet_rec():
    with SHERPA_LOCK:
        r = SHERPA_REC.get("rec")
        if r is None:
            import sherpa_onnx
            slog("INFO", "stt", "loading Parakeet v3 (sherpa-onnx)")
            r = sherpa_onnx.OfflineRecognizer.from_transducer(
                tokens=os.path.join(PARAKEET_MODEL_DIR, "tokens.txt"),
                encoder=os.path.join(PARAKEET_MODEL_DIR, "encoder.int8.onnx"),
                decoder=os.path.join(PARAKEET_MODEL_DIR, "decoder.int8.onnx"),
                joiner=os.path.join(PARAKEET_MODEL_DIR, "joiner.int8.onnx"),
                num_threads=4,
                model_type="nemo_transducer",
            )
            SHERPA_REC["rec"] = r
            slog("INFO", "stt", "Parakeet v3 ready")
        return r


def transcribe_wav(wav_bytes: bytes, lang: str):
    """WAV (16 kHz mono PCM) -> (text, ms). Resamples if needed (numpy)."""
    import numpy as np
    t0 = time.monotonic()
    with wavemod.open(io.BytesIO(wav_bytes)) as w:
        rate = w.getframerate()
        channels = w.getnchannels()
        raw = w.readframes(w.getnframes())
    data = np.frombuffer(raw, dtype=np.int16).astype(np.float32) / 32768.0
    if channels > 1:
        data = data.reshape(-1, channels).mean(axis=1)
    if rate != 16000:
        n_out = int(round(len(data) * 16000.0 / rate))
        data = np.interp(
            np.linspace(0, len(data) - 1, n_out),
            np.arange(len(data)), data).astype(np.float32)
    rec = parakeet_rec()
    stream = rec.create_stream()
    stream.accept_waveform(16000, data)
    rec.decode_stream(stream)
    return stream.result.text.strip(), int((time.monotonic() - t0) * 1000)


# ---------- LLM proxy: Basalt engine on 8081, normalized SSE ----------
ENGINE_MODEL_CACHE = {"at": 0.0, "model": None, "ids": []}
ENGINE_LOCK = threading.Lock()


def _state_hint_model():
    """Resolve state.json's preferred entry to an engine id, or return None.

    state.json names basalt_config.json entries ("models/X.basalt"), while the
    engine exposes aliases. Map the selected entry to its configured alias so
    differing filenames and engine ids still resolve. This is a PREFERENCE
    HINT only - /v1/models decides what actually exists. If the config is
    unavailable, retain the historical basename hint.
    """
    selected = ""
    try:
        with open(STATE_FILE, "r", encoding="utf-8") as f:
            st = json.load(f)
        for key in ("lastActiveModel", "basaltAliasHolder"):
            value = str(st.get(key) or "").strip()
            if value:
                selected = value
                break
    except Exception:
        pass
    if not selected:
        return None

    normalized = os.path.normcase(os.path.normpath(selected.replace("\\", "/")))
    try:
        with open(CONFIG_FILE, "r", encoding="utf-8") as f:
            cfg = json.load(f)
        for entry in cfg.get("models") or []:
            if not isinstance(entry, dict):
                continue
            candidate = str(entry.get("model") or "").strip()
            if not candidate:
                continue
            candidate = os.path.normcase(os.path.normpath(candidate.replace("\\", "/")))
            if candidate == normalized:
                alias = str(entry.get("alias") or "").strip()
                return alias or selected.rsplit("/", 1)[-1]
    except Exception:
        pass

    name = selected.rsplit("/", 1)[-1]
    if name.endswith(".basalt"):
        name = name[:-len(".basalt")]
    return name


def engine_model():
    """Resolve the chat model id: query /v1/models, cross-reference
    state.json. Cached 60 s. Never hardcoded."""
    with ENGINE_LOCK:
        now = time.monotonic()
        if ENGINE_MODEL_CACHE["model"] and now - ENGINE_MODEL_CACHE["at"] < 60:
            return ENGINE_MODEL_CACHE["model"]
        ids = []
        try:
            with urllib.request.urlopen(ENGINE + "/v1/models", timeout=3) as r:
                ids = [m.get("id") for m in
                       (json.loads(r.read()).get("data") or []) if m.get("id")]
        except Exception as exc:
            slog("WARN", "llm", f"/v1/models failed: {exc}")
        hint = _state_hint_model()
        pick = None
        if hint and hint in ids:
            pick = hint
        elif "Qwen4-35B-A3B" in ids:
            pick = "Qwen4-35B-A3B"
        elif ids:
            pick = ids[0]
        ENGINE_MODEL_CACHE.update(at=now, model=pick, ids=ids)
        slog("INFO", "llm", f"engine model -> {pick!r} (hint {hint!r}, {len(ids)} ids)")
        return pick


def engine_probe():
    """Cheap liveness probe for /health (0.4 s budget)."""
    try:
        with urllib.request.urlopen(ENGINE + "/v1/models", timeout=0.4) as r:
            ids = [m.get("id") for m in
                   (json.loads(r.read()).get("data") or []) if m.get("id")]
        return {"ok": True, "models": len(ids)}
    except Exception:
        return {"ok": False}


def _vision_health():
    """/health vision block: screens module importable + resolved engine model.

    engine_model() is cached 60 s and never raises (localhost /v1/models).
    """
    try:
        return {"screens": True, "engineModel": engine_model()}
    except Exception:
        return {"screens": True, "engineModel": None}


# ---------- OpenChamber memory tools (executed locally in the sidecar) ----------
TOOLS_SPEC = [
    {"type": "function", "function": {
        "name": "search_sessions",
        "description": "Search the user's past OpenChamber chat sessions by "
                       "keywords. Returns session titles and matching message "
                       "snippets.",
        "parameters": {"type": "object", "properties": {
            "query": {"type": "string", "description": "Keywords to search for"},
            "limit": {"type": "integer", "description": "Max results (default 5)"}},
            "required": ["query"]}}},
    {"type": "function", "function": {
        "name": "read_session",
        "description": "Read the most recent messages of one OpenChamber "
                       "session by id.",
        "parameters": {"type": "object", "properties": {
            "sessionId": {"type": "string", "description": "Session id "
                            "(e.g. ses_...) from a search or list result"},
            "limit": {"type": "integer", "description": "Max messages (default 12)"}},
            "required": ["sessionId"]}}},
    {"type": "function", "function": {
        "name": "list_recent_sessions",
        "description": "List the user's most recent OpenChamber sessions "
                       "(title, directory, time).",
        "parameters": {"type": "object", "properties": {
            "limit": {"type": "integer", "description": "Max sessions (default 8)"}}}}},
    {"type": "function", "function": {
        "name": "look_at_screen",
        "description": "Capture and LOOK at part of the user's screen: a window "
                       "(by title/app name, e.g. 'the YouTube window'), a "
                       "monitor ('second monitor', 'left screen'), or omit "
                       "target for the window in front. Works WITHOUT "
                       "focusing/activating anything. Returns a description of "
                       "what was captured; you will SEE the image.",
        "parameters": {"type": "object", "properties": {
            "target": {"type": "string", "description": "Optional: a window "
                            "title/app name or a monitor reference ('second "
                            "monitor', 'left screen'). Omit for the window in "
                            "front."}},
            "required": []}}},
    {"type": "function", "function": {
        "name": "list_windows",
        "description": "List the user's open windows (title, app, monitor, "
                       "foreground/minimized). Use to resolve references like "
                       "'that window I mentioned'.",
        "parameters": {"type": "object", "properties": {}}}},
    {"type": "function", "function": {
        "name": "activate_window",
        "description": "Bring a window to the front (restores it if minimized). "
                       "reference = title/app description, or 'monitor N' for "
                       "the front window of a monitor.",
        "parameters": {"type": "object", "properties": {
            "reference": {"type": "string", "description": "Window title/app "
                            "description or a monitor reference"}},
            "required": ["reference"]}}},
    {"type": "function", "function": {
        "name": "open_app",
        "description": "Open an application by name ('Discord', 'notepad', "
                       "'steam') or a URL; activates it instead if already "
                       "running.",
        "parameters": {"type": "object", "properties": {
            "name": {"type": "string", "description": "App name or URL"}},
            "required": ["name"]}}},
]

MAX_TOOL_ROUNDS = 4             # tool-call rounds per /llm-stream request
MAX_IMAGES_PER_ROUND = 2        # vision: images fed to the engine per round
TOTAL_BUDGET_S = 300.0          # the whole bridge stays inside 300 s
MODEL_IMAGE_MAX_SIDE = 1280     # engine-side capture long side (expert-cache
                                # borrowing stays cheap; engine vision is
                                # dynamic, probed 2026-12-15)
DISPLAY_IMAGE_MAX_SIDE = 480    # SSE thumbnail long side (the overlay page)


def _tool_detail(name: str, args: dict) -> str:
    """Short human string for the SSE {type:"tool"} status chip (pinned)."""
    if name == "search_sessions":
        return str(args.get("query") or "")[:80]
    if name == "read_session":
        return str(args.get("sessionId") or "")[:48]
    if name == "list_recent_sessions":
        return "recent sessions"
    if name == "look_at_screen":
        t = str(args.get("target") or "").strip()
        return (t[:80] if t else "foreground window")
    if name == "list_windows":
        return "window list"
    if name == "activate_window":
        return str(args.get("reference") or "")[:60]
    if name == "open_app":
        return str(args.get("name") or "")[:60]
    if name == "get_screen_context":
        return "screen"
    return name[:40]


def _exec_tool(name: str, args: dict, ctx: dict = None):
    """Execute one tool call locally; always returns a JSON-serializable result.

    ctx (optional, per tool round): {"send": callable, "images": [...],
    "seen": set()} - look_at_screen uses it to emit the SSE screenshot event
    at capture time and to collect/dedupe the images fed to the engine.
    """
    if name == "search_sessions":
        q = str(args.get("query") or "").strip()
        if not q:
            return {"ok": False, "error": "empty query"}
        try:
            limit = int(args.get("limit") or 5)
        except (TypeError, ValueError):
            limit = 5
        return sessions.search(q, limit=limit)
    if name == "read_session":
        sid = str(args.get("sessionId") or "").strip()
        if not sid:
            return {"ok": False, "error": "sessionId required"}
        try:
            limit = int(args.get("limit") or 12)
        except (TypeError, ValueError):
            limit = 12
        res = sessions.transcript(sid, limit=limit)
        if res.get("ok"):
            # keep the NEWEST messages inside the tool-result budget: cap
            # each message text, then drop from the OLDEST end until it fits
            # (a truncated transcript must not cut the recent end).
            budget = sessions.TOOL_RESULT_BUDGET - 500
            msgs = res.get("messages") or []
            for m in msgs:
                if len(m.get("text") or "") > 300:
                    m["text"] = (m["text"][:297]).rstrip() + "..."
            while msgs and len(json.dumps(res, ensure_ascii=False)) > budget:
                msgs.pop(0)
        return res
    if name == "list_recent_sessions":
        try:
            limit = int(args.get("limit") or 8)
        except (TypeError, ValueError):
            limit = 8
        return sessions.recent(limit=limit)
    if name == "list_windows":
        try:
            wins = screens.enumerate_windows()
        except Exception as exc:
            return {"ok": False, "error": f"{type(exc).__name__}: {exc}"}
        if not isinstance(wins, list):
            return {"ok": False, "error": str(wins.get("error"))[:200]}
        return {"ok": True, "count": len(wins),
                "windows": [{"title": w["title"][:80], "process": w["process"],
                             "monitor": w["monitorIndex"],
                             "foreground": w["foreground"],
                             "minimized": w["minimized"]}
                            for w in wins[:screens.WINDOW_LIST_CAP]]}
    if name == "activate_window":
        ref = str(args.get("reference") or "").strip() or None
        return screens.activate(ref)
    if name == "open_app":
        return screens.open_app(str(args.get("name") or ""))
    if name == "look_at_screen":
        return _exec_look(args, ctx or {})
    if name == "get_screen_context":
        # legacy name (the /screen-context endpoint still answers it): the
        # foreground window title only - the image path is look_at_screen.
        try:
            _hwnd, title, _pid, _h = _get_foreground_window_info()
        except Exception:
            title = None
        return {"ok": True, "windowTitle": title, "ocrText": None,
                "implemented": False, "screenshotAvailable": True}
    return {"ok": False, "error": f"unknown tool {name!r}"}


# ---------- vision: capture -> SSE thumbnail -> image fed to the engine ----
IMAGE_FEED_LOCK = threading.Lock()
IMAGE_FEED_MODE = {"mode": None}      # "user_message" | "tool_content" (probed)


def _probe_image_ordering():
    """Probe the engine's acceptance of the vision message ordering ONCE.

    Ordering A (pinned by the 2026-12-15 design): after the tool messages,
    one USER multimodal message {role:"user", content:[{type:"text",
    marker}, {type:"image_url", ...}]}. Verified working with stream:true
    (probe 2026-12-15: first delta 2.4 s, real-content description). If the
    engine ever rejects it, ordering B (image parts INSIDE the tool message
    content array) is the fallback; this probe decides which the running
    engine accepts and caches the verdict for the process lifetime.
    """
    with IMAGE_FEED_LOCK:
        if IMAGE_FEED_MODE["mode"]:
            return IMAGE_FEED_MODE["mode"]
        mode = "user_message"
        try:
            tiny = _tiny_jpeg()
            if tiny:
                msgs = [
                    {"role": "system", "content": "Reply with one word."},
                    {"role": "user", "content": "what color is this?"},
                    {"role": "assistant", "content": None, "tool_calls": [
                        {"id": "probe_call", "type": "function",
                         "function": {"name": "look_at_screen",
                                      "arguments": "{}"}}]},
                    {"role": "tool", "tool_call_id": "probe_call",
                     "content": "{\"ok\": true, \"note\": \"probe\"}"},
                    {"role": "user", "content": [
                        {"type": "text", "text": "[SCREENSHOT: probe] answer."},
                        {"type": "image_url",
                         "image_url": {"url": "data:image/jpeg;base64," + tiny}}]},
                ]
                ok = _engine_round_ok(msgs, max_tokens=16)
                if not ok:
                    msgs_b = msgs[:4] + [
                        {"role": "tool", "tool_call_id": "probe_call",
                         "content": [
                             {"type": "text",
                              "text": "{\"ok\": true, \"note\": \"probe\"}"},
                             {"type": "text", "text": "[SCREENSHOT: probe] answer."},
                             {"type": "image_url",
                              "image_url": {"url":
                                            "data:image/jpeg;base64," + tiny}}]}]
                    ok_b = _engine_round_ok(msgs_b, max_tokens=16)
                    mode = "tool_content" if ok_b else "user_message"
        except Exception as exc:
            slog("WARN", "vision", f"ordering probe failed ({exc}); "
                                   "defaulting to user_message")
        IMAGE_FEED_MODE["mode"] = mode
        slog("INFO", "vision", f"image-feed ordering -> {mode}")
        return mode


def _tiny_jpeg():
    """A small valid JPEG base64 for the ordering probe (or None)."""
    try:
        from PIL import Image
        img = Image.new("RGB", (32, 32), (200, 40, 40))
        bio = io.BytesIO()
        img.save(bio, "JPEG", quality=60)
        return base64.b64encode(bio.getvalue()).decode()
    except Exception:
        return None


def _engine_round_ok(msgs, max_tokens=16, timeout=60) -> bool:
    """One non-streamed engine round; True when it answers without error."""
    body = json.dumps({"model": engine_model(), "messages": msgs,
                       "stream": False, "max_tokens": max_tokens,
                       "temperature": 0.0}).encode()
    req = urllib.request.Request(ENGINE + "/v1/chat/completions", data=body,
                                 headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            obj = json.loads(r.read())
        return bool(obj) and not obj.get("error")
    except Exception as exc:
        slog("WARN", "vision", f"ordering probe round failed: {exc}")
        return False


def _display_variant(cap: dict) -> dict:
    """The SSE thumbnail variant of a capture (long side <= 480)."""
    disp = screens.image_base64(cap, max_side=DISPLAY_IMAGE_MAX_SIDE)
    if disp.get("ok"):
        return disp
    return {"ok": True,
            "b64": base64.b64encode(cap.get("data", b"")).decode(),
            "mime": cap.get("mime", "image/jpeg"),
            "w": cap.get("width"), "h": cap.get("height")}


def _exec_look(args: dict, ctx: dict) -> dict:
    """look_at_screen: resolve -> capture (no focus change) -> SSE thumbnail
    event at capture time -> collect the image for the engine feed."""
    t0 = time.monotonic()
    target = args.get("target")
    target = str(target).strip() if target is not None else None
    res = screens.resolve_target(target)
    if not res.get("ok"):
        # ambiguous / unknown: hand the candidates or the window list back so
        # the model can pick or ask the user (pinned behaviour).
        return res
    kind = res.get("kind")
    if kind == "window":
        key = ("window", res.get("hwnd"))
    elif res.get("all"):
        key = ("monitors", "all")
    else:
        key = ("monitor", res.get("monitorIndex"))
    seen = ctx.setdefault("seen", set())
    images = ctx.setdefault("images", [])
    if key in seen:
        return {"ok": True, "label": res.get("label"), "kind": kind,
                "note": "already captured this round - the earlier screenshot "
                        "is attached; do not capture it again"}
    if len(images) >= MAX_IMAGES_PER_ROUND:
        return {"ok": True, "label": res.get("label"), "kind": kind,
                "note": f"image cap reached this round (max "
                        f"{MAX_IMAGES_PER_ROUND}); not captured again"}
    # probe the engine's ordering acceptance once (cheap, cached)
    _probe_image_ordering()
    caps = []
    if kind == "window":
        cap = screens.capture_window(res.get("hwnd"),
                                     max_side=MODEL_IMAGE_MAX_SIDE)
        if cap.get("ok"):
            caps.append(cap)
    else:
        mons = (screens.enumerate_monitors() if res.get("all")
                else [{"index": res.get("monitorIndex"),
                       "label": res.get("label")}])
        room = MAX_IMAGES_PER_ROUND - len(images)
        for m in (mons if isinstance(mons, list) else []):
            if len(caps) >= room:
                break
            c = screens.capture_monitor(m.get("index"),
                                        max_side=MODEL_IMAGE_MAX_SIDE)
            if c.get("ok"):
                caps.append(c)
    if not caps:
        return {"ok": False, "label": res.get("label"),
                "error": res.get("error") or "capture failed"}
    capture_ms = int((time.monotonic() - t0) * 1000)
    for cap in caps:
        if res.get("all"):
            seen.add(("mon", cap.get("monitorIndex")))
            seen.add(key)
        else:
            seen.add(key)          # ("window", hwnd) or ("monitor", idx)
        disp = _display_variant(cap)
        # SSE thumbnail event AT CAPTURE TIME (the page renders it while the
        # model works); a client disconnect here is not fatal - the next send
        # in the loop reports it.
        try:
            send = ctx.get("send")
            if send:
                send({"type": "screenshot", "label": cap.get("label")
                      or res.get("label"),
                      "pngBase64": disp.get("b64"),
                      "mime": disp.get("mime", "image/jpeg"),
                      "w": disp.get("w"), "h": disp.get("h")})
        except Exception as exc:
            slog("WARN", "vision", f"screenshot event failed: {exc}")
        images.append({"label": cap.get("label") or res.get("label"),
                       "mime": cap.get("mime", "image/jpeg"),
                       "tc_id": ctx.get("tc_id"),
                       "b64": base64.b64encode(cap["data"]).decode()})
    if len(caps) == 1:
        captured = f"{caps[0]['width']}x{caps[0]['height']}"
        label = caps[0].get("label") or res.get("label")
    else:
        captured = " + ".join(f"{c['width']}x{c['height']}" for c in caps)
        label = res.get("label")
    slog("INFO", "vision",
         f"look_at_screen({target or 'foreground'}) -> {kind} {captured} in "
         f"{capture_ms} ms ({len(caps)} image(s) queued)")
    return {"ok": True, "label": label, "kind": kind, "captured": captured,
            "captureMs": capture_ms,
            "note": "screenshot attached for your vision"}


def _stream_completion(model: str, msgs, send, state):
    """ONE streamed engine round -> (tool_calls, finish_reason, err_sent, round_text).

    Content deltas are forwarded to send() as they arrive (the unchanged
    playroom shape) and accumulated in state["full"]; streamed tool_calls are
    accumulated per delta index (id+name in the first chunk, arguments
    fragments after - the engine's exact wire shape, probed 2026-12-15) and
    returned in OpenAI assistant-message form. send() may raise when the
    client disconnects - that propagates (fatal for this bridge).
    """
    body = json.dumps({
        "model": model, "messages": msgs, "stream": True,
        "temperature": 0.7, "max_tokens": 1024,
        "tools": TOOLS_SPEC,
    }).encode()
    req = urllib.request.Request(
        ENGINE + "/v1/chat/completions", data=body, method="POST",
        headers={"Content-Type": "application/json", "Accept": "text/event-stream"})
    t0 = time.monotonic()
    acc = {}
    round_full = []
    finish = None
    resp = urllib.request.urlopen(req, timeout=300)
    slog("INFO", "llm", f"engine stream opened (model {model})")
    try:
        while True:
            line = resp.readline()
            if not line:
                break
            line = line.decode("utf-8", "replace").strip()
            if not line.startswith("data:"):
                continue
            payload = line[5:].strip()
            if payload == "[DONE]":
                break
            try:
                obj = json.loads(payload)
            except Exception:
                continue
            if obj.get("error"):
                send({"type": "error",
                      "error": json.dumps(obj["error"])[:300]})
                return None, None, True, ""
            for ch in (obj.get("choices") or []):
                delta = ch.get("delta") or {}
                txt = delta.get("content") or ""
                if txt:
                    state["n_deltas"] += 1
                    if state["first_delta"] is None:
                        state["first_delta"] = time.monotonic() - state["t0"]
                    state["full"].append(txt)
                    round_full.append(txt)
                    send({"type": "delta", "text": txt})
                for tc in (delta.get("tool_calls") or []):
                    idx = tc.get("index") or 0
                    slot = acc.setdefault(idx, {"id": None, "name": None,
                                                "args": []})
                    if tc.get("id"):
                        slot["id"] = tc["id"]
                    fn = tc.get("function") or {}
                    if fn.get("name"):
                        slot["name"] = fn["name"]
                    if fn.get("arguments"):
                        slot["args"].append(fn["arguments"])
                if ch.get("finish_reason"):
                    finish = ch["finish_reason"]
                    break
    finally:
        try:
            resp.close()
        except Exception:
            pass
    tool_calls = []
    for idx in sorted(acc):
        slot = acc[idx]
        if slot["name"]:
            tool_calls.append({
                "id": slot["id"] or f"call_{idx}",
                "type": "function",
                "function": {"name": slot["name"],
                             "arguments": "".join(slot["args"]) or "{}"},
            })
    slog("INFO", "llm",
         f"round finished: finish={finish!r}, {len(tool_calls)} tool calls, "
         f"{len(round_full)} content deltas, {int((time.monotonic() - t0) * 1000)} ms")
    return tool_calls, finish, False, "".join(round_full)


def llm_stream(text: str, lang: str, history, send) -> None:
    """Prompt the Basalt engine and forward normalized deltas via send(obj).

    SSE event shapes (pinned, web\\voice\\CONTRACT.md): {type:"meta"} (sent by
    the caller), {type:"delta", text}*, {type:"tool", name, detail} per tool
    call, {type:"screenshot", label, pngBase64, mime, w, h} per capture
    (look_at_screen only), {type:"done", text, ms, firstDeltaMs, deltas},
    {type:"error"}.

    Tool loop: the engine request carries TOOLS_SPEC; when a round finishes
    with finish_reason "tool_calls" the streamed calls are accumulated, a
    status chip is emitted per call, each executes locally (sessions.py /
    screens.py), results ride back as tool messages; captured screenshots
    ride back as a user multimodal message (the pinned ordering, probed
    2026-12-15) - up to MAX_TOOL_ROUNDS rounds, then an answer-now system
    note. A round with no tool calls is the unchanged playroom path (zero
    behavior change).

    send() writes one SSE event to the overlay page; it may raise when the
    client disconnects - treated as fatal for this bridge (the engine
    connection is then closed and generation stops).
    """
    model = engine_model()
    if not model:
        send({"type": "error", "error": "no model on the Basalt engine (8081 down?)"})
        return
    msgs = [{"role": "system", "content": SYSTEM_PROMPT}]
    for h in (history or [])[-12:]:
        role = h.get("role")
        content = (h.get("content") or "").strip()
        if role in ("user", "assistant") and content:
            msgs.append({"role": role, "content": content[:3000]})
    msgs.append({"role": "user", "content": text})
    state = {"full": [], "n_deltas": 0, "first_delta": None,
             "t0": time.monotonic()}
    n_rounds = 0
    note_added = False
    while True:
        if time.monotonic() - state["t0"] > TOTAL_BUDGET_S:
            slog("WARN", "llm", f"{TOTAL_BUDGET_S:.0f} s budget exhausted; "
                                "answering with what we have")
            break
        try:
            tool_calls, _finish, err_sent, round_text = _stream_completion(
                model, msgs, send, state)
        except (BrokenPipeError, ConnectionResetError):
            slog("INFO", "llm",
                 "overlay disconnected mid-stream; closing engine connection")
            return
        if err_sent:
            return
        if not tool_calls:
            break                       # final answer streamed (or empty)
        if n_rounds >= MAX_TOOL_ROUNDS:
            if not note_added:
                note_added = True
                msgs.append({"role": "system",
                             "content": "You have used your tool rounds; "
                                        "answer with what you have."})
                slog("INFO", "llm",
                     f"tool-round budget ({MAX_TOOL_ROUNDS}) reached; "
                     "answer-now note added")
                continue
            slog("INFO", "llm",
                 "model still requesting tools after the answer-now note; "
                 "answering with what we have")
            break
        # ---- execute one tool round ----
        n_rounds += 1
        r_t0 = time.monotonic()
        msgs.append({"role": "assistant",
                     "content": round_text or None,
                     "tool_calls": tool_calls})
        used = 0
        round_ctx = {"send": send, "images": [], "seen": set()}
        for tc in tool_calls:
            name = tc["function"]["name"]
            try:
                args = json.loads(tc["function"]["arguments"] or "{}") or {}
                if not isinstance(args, dict):
                    args = {}
            except Exception:
                args = {}
                slog("WARN", "llm", f"tool {name}: unparsable arguments "
                                    f"{tc['function']['arguments'][:120]!r}")
            detail = _tool_detail(name, args)
            try:
                send({"type": "tool", "name": name, "detail": detail})
            except (BrokenPipeError, ConnectionResetError):
                slog("INFO", "llm",
                     "overlay disconnected mid-stream; closing engine connection")
                return
            t1 = time.monotonic()
            round_ctx["tc_id"] = tc["id"]
            # Audit P4a: the ACTING tools ask the user first when the confirm
            # knob is on (off by default). A denied/timed-out action is SKIPPED
            # and reported back as a tool result - the engine then answers with
            # what it has.
            confirm_state = ""
            if name in CONFIRM_TOOLS and confirm_actions_enabled():
                confirm_state = _request_confirm(tc["id"], name, detail, send)
                try:
                    send({"type": "confirm-resolved", "id": tc["id"],
                          "approved": confirm_state == "approved",
                          "state": confirm_state})
                except (BrokenPipeError, ConnectionResetError):
                    pass
                slog("INFO", "llm",
                      f"confirm {name}({detail[:60]}) -> {confirm_state}")
            if confirm_state in ("denied", "timeout", "disconnected"):
                result = {"ok": False, "confirm": confirm_state,
                          "error": ("the user %s this %s - the action was "
                                    "NOT executed" % (
                                        {"denied": "denied",
                                         "timeout": "did not answer in time (timeout)",
                                         "disconnected": "disconnected"}[confirm_state],
                                        name.replace("_", " ")))}
            else:
                try:
                    result = _exec_tool(name, args, round_ctx)
                except Exception as exc:
                    result = {"ok": False,
                              "error": f"{type(exc).__name__}: {exc}"}
                if confirm_state == "approved" and isinstance(result, dict):
                    result["confirm"] = "approved"
            # Audit P4b: every executed (or confirm-blocked) tool call lands
            # in events.jsonl as ONE voice.tool line (best-effort).
            _audit_tool(name, detail, args, result, confirm_state,
                        int((time.monotonic() - t1) * 1000))
            try:
                payload = json.dumps(result, ensure_ascii=False)
            except Exception:
                payload = str(result)[:2000]
            room = sessions.TOOL_RESULT_BUDGET - used
            if len(payload) > room:
                payload = payload[:max(0, room - 16)].rstrip() + "...(truncated)"
            used += len(payload)
            cap_note = ""
            if isinstance(result, dict):
                if result.get("captured"):
                    cap_note = (f" [{result.get('kind')} {result['captured']} "
                                f"capture {result.get('captureMs')} ms]")
                elif "verified" in result:
                    cap_note = (f" verified={result.get('verified')} "
                                f"method={result.get('method')}")
                elif result.get("how"):
                    cap_note = (f" how={result.get('how')} "
                                f"pid={result.get('pid')}")
            slog("INFO", "llm",
                 f"tool round {n_rounds}: {name}({detail[:60]}) -> "
                 f"{len(payload)} chars{cap_note} in "
                 f"{int((time.monotonic() - t1) * 1000)} ms")
            msgs.append({"role": "tool", "tool_call_id": tc["id"],
                         "content": payload})
        # ---- vision feed (pinned ordering, probed 2026-12-15) ----
        feed_ms = None
        if round_ctx["images"]:
            feed_t0 = time.monotonic()
            mode = IMAGE_FEED_MODE.get("mode") or "user_message"
            marker = ("[SCREENSHOT: %s] The user asked about this. Analyze "
                      "what you see; do not repeat this marker.")
            if mode == "tool_content":
                # fallback ordering: image parts INSIDE the tool message
                for m in msgs:
                    if m.get("role") != "tool":
                        continue
                    parts = [im for im in round_ctx["images"]
                             if im.get("tc_id") == m.get("tool_call_id")]
                    if not parts:
                        continue
                    content = m["content"]
                    if isinstance(content, str):
                        content = [{"type": "text", "text": content}]
                    for im in parts:
                        content.append({"type": "text",
                                        "text": marker % im["label"]})
                        content.append({"type": "image_url", "image_url": {
                            "url": "data:%s;base64,%s" % (im["mime"], im["b64"])}})
                    m["content"] = content
            else:
                content = []
                for im in round_ctx["images"]:
                    content.append({"type": "text", "text": marker % im["label"]})
                    content.append({"type": "image_url", "image_url": {
                        "url": "data:%s;base64,%s" % (im["mime"], im["b64"])}})
                msgs.append({"role": "user", "content": content})
            feed_ms = int((time.monotonic() - feed_t0) * 1000)
            slog("INFO", "vision",
                 f"fed {len(round_ctx['images'])} image(s) to the engine via "
                 f"{mode} in {feed_ms} ms")
        slog("INFO", "llm",
             f"tool round {n_rounds} done: {len(tool_calls)} calls, {used} "
             f"chars, feed {feed_ms if feed_ms is not None else '-'} ms, "
             f"{int((time.monotonic() - r_t0) * 1000)} ms")
        if n_rounds >= MAX_TOOL_ROUNDS and not note_added:
            note_added = True
            msgs.append({"role": "system",
                         "content": "You have used your tool rounds; "
                                    "answer with what you have."})
    text_out = "".join(state["full"])
    if not text_out and n_rounds > 0:
        # pathological: tool rounds but no spoken answer - say something
        text_out = ("I looked, but I could not pull that together - "
                    "could you ask again?")
        send({"type": "delta", "text": text_out})
    ms = int((time.monotonic() - state["t0"]) * 1000)
    fd = state["first_delta"]
    slog("INFO", "llm",
         f"bridge done: {n_rounds} tool rounds, {state['n_deltas']} deltas, "
         f"{len(text_out)} chars, {ms} ms "
         f"(first delta {fd and round(fd * 1000)} ms)")
    try:
        send({"type": "done", "text": text_out, "ms": ms,
              "firstDeltaMs": int(fd * 1000) if fd is not None else None,
              "deltas": state["n_deltas"]})
    except (BrokenPipeError, ConnectionResetError):
        slog("INFO", "llm", "overlay disconnected before the done event")


# ---------- screen context (FUTURE HOOK: stub + minimal capture) ----------
# Interface (to be completed when a Windows.Media.Ocr binding is available,
# e.g. `pip install winsdk`):
#   capture : GetForegroundWindow + PrintWindow(PW_RENDERFULLCONTENT=2) via
#             ctypes user32 -> PNG bytes (implemented below, stdlib-only PNG
#             encoder - no Pillow).
#   ocr     : Windows.Media.Ocr.OcrEngine over the captured bitmap -> text.
#             STUB until winsdk is installed; ocrText stays None.
#   usage   : the overlay calls GET /screen-context when the user asks about
#             the screen and injects {windowTitle, ocrText} into the next
#             /llm-stream turn (as a [SCREEN] system addendum).
def _get_foreground_window_info():
    user32 = ctypes.windll.user32
    hwnd = user32.GetForegroundWindow()
    if not hwnd:
        return None, None, None, None
    buf = ctypes.create_unicode_buffer(512)
    user32.GetWindowTextW(hwnd, buf, 512)
    n = user32.GetWindowTextLengthW(hwnd)
    pid = wt.DWORD()
    user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
    return hwnd, buf.value[:n or 512], int(pid.value), hwnd


def capture_screen_png(max_w=1600):
    """PrintWindow the foreground window -> PNG bytes (or None).

    Renders the window into a compatible DC at full size, then (optionally)
    stretch-blits it down, reads the DIB back and encodes a PNG with numpy +
    zlib only (no Pillow).
    """
    try:
        user32 = ctypes.windll.user32
        gdi32 = ctypes.windll.gdi32
        hwnd, title, pid, _ = _get_foreground_window_info()
        if not hwnd:
            return None, title
        rect = wt.RECT()
        user32.GetClientRect(hwnd, ctypes.byref(rect))
        w = rect.right - rect.left
        h = rect.bottom - rect.top
        if w <= 0 or h <= 0:
            return None, title
        scale = min(1.0, max_w / float(w))
        cw, ch = max(1, int(w * scale)), max(1, int(h * scale))
        hdc_win = user32.GetWindowDC(hwnd)
        hdc_full = gdi32.CreateCompatibleDC(hdc_win)
        hbmp_full = gdi32.CreateCompatibleBitmap(hdc_win, w, h)
        gdi32.SelectObject(hdc_full, hbmp_full)
        # PW_RENDERFULLCONTENT = 2 (captures DWM-composed windows too)
        user32.PrintWindow(hwnd, hdc_full, 2)
        if scale != 1.0:
            hdc_small = gdi32.CreateCompatibleDC(hdc_win)
            hbmp_small = gdi32.CreateCompatibleBitmap(hdc_win, cw, ch)
            gdi32.SelectObject(hdc_small, hbmp_small)
            gdi32.SetStretchBltMode(hdc_small, 4)  # HALFTONE
            gdi32.StretchBlt(hdc_small, 0, 0, cw, ch, hdc_full, 0, 0, w, h, 0x00CC0020)
            src_dc, src_bmp = hdc_small, hbmp_small
        else:
            src_dc, src_bmp = hdc_full, hbmp_full
        # read the DIB back (top-down 32-bit BGRA)
        class BITMAPINFOHEADER(ctypes.Structure):
            _fields_ = [("biSize", wt.UINT), ("biWidth", wt.LONG),
                        ("biHeight", wt.LONG), ("biPlanes", wt.USHORT),
                        ("biBitCount", wt.USHORT), ("biCompression", wt.UINT),
                        ("biSizeImage", wt.UINT), ("biXPelsPerMeter", wt.LONG),
                        ("biYPelsPerMeter", wt.LONG), ("biClrUsed", wt.UINT),
                        ("biClrImportant", wt.UINT)]
        bmi = BITMAPINFOHEADER()
        bmi.biSize = ctypes.sizeof(bmi)
        bmi.biWidth = cw
        bmi.biHeight = -ch          # top-down
        bmi.biPlanes = 1            # MUST be 1 or GetDIBits silently fails
        bmi.biBitCount = 32
        bmi.biCompression = 0
        buf = ctypes.create_string_buffer(cw * ch * 4)
        n = gdi32.GetDIBits(src_dc, src_bmp, 0, ch, buf, ctypes.byref(bmi), 0)
        if n <= 0:
            raise OSError(f"GetDIBits failed (n={n})")
        gdi32.DeleteObject(src_bmp)
        gdi32.DeleteDC(src_dc)
        gdi32.DeleteObject(hbmp_full)
        gdi32.DeleteDC(hdc_full)
        user32.ReleaseDC(hwnd, hdc_win)
        import numpy as np
        arr = np.frombuffer(buf.raw, dtype=np.uint8).reshape(ch, cw, 4)
        rgb = arr[:, :, [2, 1, 0]]                       # BGRA -> RGB
        out = np.zeros((ch, 1 + cw * 3), dtype=np.uint8)  # PNG filter byte 0
        out[:, 1:] = rgb.reshape(ch, cw * 3)
        return _png_encode(cw, ch, out), title
    except Exception as exc:
        slog("WARN", "screen-context", f"capture failed: {exc}")
        return None, None


def _png_encode(w: int, h: int, rows) -> bytes:
    """Minimal stdlib PNG encoder (RGB8, pre-filtered rows, zlib)."""
    def chunk(tag: bytes, data: bytes) -> bytes:
        c = tag + data
        return struct.pack(">I", len(data)) + c + struct.pack(">I", zlib.crc32(c) & 0xFFFFFFFF)
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
    raw = rows.tobytes() if hasattr(rows, "tobytes") else b"".join(b"\x00" + r for r in rows)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr)
            + chunk(b"IDAT", zlib.compress(raw, 6)) + chunk(b"IEND", b""))


def screen_context():
    png, title = capture_screen_png()
    return {
        "ok": True,
        "implemented": False,
        "windowTitle": title,
        "ocrText": None,
        "ocrNote": "OCR stub: install a Windows.Media.Ocr binding (pip install winsdk) to fill ocrText",
        "pngBase64": (__import__("base64").b64encode(png).decode() if png else None),
        "pngBytes": (len(png) if png else 0),
    }


# ---------- HTTP handler ----------
STATIC_TYPES = {".html": "text/html; charset=utf-8", ".js": "text/javascript; charset=utf-8",
                ".css": "text/css; charset=utf-8", ".json": "application/json",
                ".png": "image/png"}


def _static_asset(path: str) -> bool:
    """P8c (2026-12-29): a GET path mapping to an existing static file under
    WEB_DIR is token-EXEMPT - <script src>/<img>/<link> tags cannot carry the
    custom token header, and the assets hold no secrets (the token rides the
    injected index.html). The API endpoints dispatch BEFORE the static path,
    so this only ever exempts real page files (the overlay page's JS was
    extracted to overlay.js by the same audit item)."""
    if not path or path in ("/", "/index.html"):
        return False
    ext = os.path.splitext(path)[1].lower()
    if ext not in STATIC_TYPES or ext == ".html":
        return False
    full = os.path.normpath(os.path.join(WEB_DIR, path.lstrip("/")))
    return full.startswith(WEB_DIR) and os.path.isfile(full)


class Handler(http.server.ThreadingHTTPServer and http.server.SimpleHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def do_GET(self):
        path = self.path.split("?", 1)[0]
        # Audit P4c: with a per-startup token configured, every endpoint
        # except TOKEN_FREE_GET requires the header (a cross-origin page
        # cannot set it without a preflight this server never answers).
        # P8c (2026-12-29): static page assets (_static_asset) are exempt -
        # <script src> cannot carry the custom header and the assets hold no
        # secrets; the API surface keeps the gate.
        if VOICE_TOKEN and path not in TOKEN_FREE_GET and not _static_asset(path) and \
                (self.headers.get("X-Basalt-Voice-Token") or "") != VOICE_TOKEN:
            self._json(401, {"ok": False,
                             "error": "voice token required (X-Basalt-Voice-Token header)"})
            return
        if path == "/health":
            self._json(200, {
                "ok": True,
                "ts": time.strftime("%Y-%m-%d %H:%M:%S"),
                "stt": {
                    "streamModel": os.path.isfile(os.path.join(NEMO_MODEL_DIR, "tokens.txt")),
                    "offlineModel": os.path.isfile(os.path.join(PARAKEET_MODEL_DIR, "tokens.txt")),
                    "streamLoaded": bool(NEMO_REC.get("rec")),
                    "offlineLoaded": bool(SHERPA_REC.get("rec")),
                    "sessions": len(STREAM_SESS),
                },
                "tts": {"exe": bool(TTS_EXE),
                        "error": TTS_EXE_ERROR,
                        "workers": sorted(k for k, v in WORKERS.items()
                                          if v.proc.poll() is None)},
                "engine": engine_probe(),
                "llmModel": ENGINE_MODEL_CACHE.get("model"),
                "screenContext": True,
                "vision": _vision_health(),
                "sessions": sessions.db_status(),
                # Audit P4: the confirm knob (state.json voice.confirmActions,
                # 60 s cache) + whether a per-startup token is required.
                "confirmActions": confirm_actions_enabled(),
                "tokenRequired": bool(VOICE_TOKEN),
            })
            return
        if path == "/voices":
            self._json(200, {"en": VOICES["en"], "nl": VOICES["nl"],
                             "defaultEn": VOICE_DEFAULTS["en"],
                             "defaultNl": VOICE_DEFAULTS["nl"]})
            return
        if path == "/screen-context":
            try:
                self._json(200, screen_context())
            except Exception as exc:
                self._json(500, {"ok": False, "error": f"{type(exc).__name__}: {exc}"})
            return
        if path == "/logs":
            self._json(200, {"entries": list(LOG), "seq": LOG_SEQ[0]})
            return
        # ---- OpenChamber memory endpoints (read-only sessions.py) ----
        if path == "/sessions/search":
            qs = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
            q = (qs.get("q") or [""])[0]
            try:
                limit = int((qs.get("limit") or ["5"])[0])
            except ValueError:
                limit = 5
            if not q.strip():
                self._json(400, {"ok": False, "error": "q required"})
                return
            res = sessions.search(q, limit=limit)
            self._json(200 if res.get("ok") else 503, res)
            return
        if path == "/sessions/recent":
            qs = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
            try:
                limit = int((qs.get("limit") or ["8"])[0])
            except ValueError:
                limit = 8
            res = sessions.recent(limit=limit)
            self._json(200 if res.get("ok") else 503, res)
            return
        if path.startswith("/sessions/") and path.endswith("/messages"):
            sid = urllib.parse.unquote(path[len("/sessions/"):-len("/messages")])
            if not sid or "/" in sid:
                self._json(404, {"ok": False, "error": "not found"})
                return
            qs = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
            try:
                limit = int((qs.get("limit") or ["20"])[0])
            except ValueError:
                limit = 20
            res = sessions.transcript(sid, limit=limit)
            if res.get("ok"):
                self._json(200, res)
            elif res.get("notFound"):
                self._json(404, res)
            else:
                self._json(503, res)
            return
        if path in ("/", "/index.html"):
            full = os.path.join(WEB_DIR, "index.html")
            if VOICE_TOKEN:
                # Audit P4c: inject the per-startup token so the page can
                # attach it to every fetch (the page stays self-contained;
                # no extra round-trip, no query-string leak in logs).
                try:
                    with open(full, "r", encoding="utf-8") as f:
                        html = f.read()
                    tag = ('<script>window.__BASALT_VOICE_TOKEN__='
                           + json.dumps(VOICE_TOKEN) + ';</script>')
                    if "<head>" in html:
                        html = html.replace("<head>", "<head>" + tag, 1)
                    else:
                        html = tag + html
                    data = html.encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "text/html; charset=utf-8")
                    self.send_header("Content-Length", str(len(data)))
                    self.send_header("Cache-Control", "no-cache")
                    self.end_headers()
                    self.wfile.write(data)
                    return
                except Exception:
                    pass    # degrade to the plain static serving below
        else:
            full = os.path.normpath(os.path.join(WEB_DIR, path.lstrip("/")))
            if not full.startswith(WEB_DIR):
                self.send_error(403)
                return
        if not os.path.isfile(full):
            self.send_error(404)
            return
        ctype = "application/octet-stream"
        for ext, ct in STATIC_TYPES.items():
            if full.endswith(ext):
                ctype = ct
                break
        self._send_file(full, ctype)

    def _send_file(self, full: str, ctype: str):
        size = os.path.getsize(full)
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(size))
        self.send_header("Cache-Control", "no-cache")
        self.end_headers()
        with open(full, "rb") as f:
            while True:
                chunk = f.read(256 * 1024)
                if not chunk:
                    break
                self.wfile.write(chunk)

    def do_POST(self):
        base = self.path.split("?", 1)[0]
        # Audit P4c: the POST surface is the mutating one - the token gate
        # applies to ALL of it when a per-startup token is configured.
        if VOICE_TOKEN and (self.headers.get("X-Basalt-Voice-Token") or "") != VOICE_TOKEN:
            self._json(401, {"ok": False,
                             "error": "voice token required (X-Basalt-Voice-Token header)"})
            return
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length) if length else b""
        if base == "/tts":
            try:
                body = json.loads(raw or b"{}")
                text = (body.get("text") or "").strip()
                voice = (body.get("voice") or "").strip()
                if not text or not voice:
                    self._json(400, {"error": "text and voice required"})
                    return
                if not any(ch.isalnum() for ch in text):
                    self._json(400, {"error": "text has no letters or digits to speak"})
                    return
                path = synth_wav(text, voice)
                with open(path, "rb") as f:
                    data = f.read()
                self.send_response(200)
                self.send_header("Content-Type", "audio/wav")
                self.send_header("Content-Length", str(len(data)))
                self.send_header("Cache-Control", "no-cache")
                self.end_headers()
                self.wfile.write(data)
            except subprocess.TimeoutExpired:
                self._json(504, {"error": "tts timed out"})
            except Exception as exc:
                slog("ERROR", "tts", f"{type(exc).__name__}: {exc}")
                self._json(500, {"error": f"{type(exc).__name__}: {exc}"})
            return
        if base == "/stt":
            try:
                qs = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
                lang = (qs.get("lang") or ["en"])[0]
                if len(raw) < 1000:
                    self._json(400, {"error": "wav too short"})
                    return
                text, ms = transcribe_wav(raw, lang)
                slog("INFO", "stt", f"parakeet({lang}): {ms} ms -> {text[:80]!r}")
                self._json(200, {"text": text, "ms": ms})
            except Exception as exc:
                slog("ERROR", "stt", f"{type(exc).__name__}: {exc}")
                self._json(500, {"error": f"{type(exc).__name__}: {exc}"})
            return
        if base == "/stt-stream":
            try:
                qs = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
                sid = (qs.get("sid") or [""])[0]
                lang = (qs.get("lang") or ["auto"])[0]
                finish = (qs.get("finish") or ["0"])[0] == "1"
                try:
                    pad_s = float((qs.get("pad") or [""])[0] or TAIL_PAD_S)
                except ValueError:
                    pad_s = TAIL_PAD_S
                if not sid:
                    self._json(400, {"error": "sid required"})
                    return
                out = stt_stream(raw, sid, lang, finish, pad_s)
                shown = out.get("final") or out.get("partial") or ""
                slog("INFO", "stt",
                     f"nemotron-stream({lang}{',finish' if finish else ''}): "
                     f"{out['ms']} ms -> {shown[:80]!r}")
                self._json(200, out)
            except Exception as exc:
                slog("ERROR", "stt", f"{type(exc).__name__}: {exc}")
                self._json(500, {"error": f"{type(exc).__name__}: {exc}"})
            return
        if base == "/tool-confirm":
            # Audit P4a: the overlay answers a pending {type:"confirm"} card
            # here ({id, approve}). An unknown/expired id is a 404 - the
            # waiting sidecar leg has already moved on.
            try:
                body = json.loads(raw or b"{}")
                cid = str(body.get("id") or "")
                approve = bool(body.get("approve"))
            except Exception:
                self._json(400, {"ok": False, "error": "bad json"})
                return
            if not cid:
                self._json(400, {"ok": False, "error": "id required"})
                return
            known = resolve_confirm(cid, approve)
            if known:
                self._json(200, {"ok": True, "id": cid, "approve": approve})
            else:
                self._json(404, {"ok": False, "id": cid,
                                 "error": "no pending confirm with that id (expired or already answered)"})
            return
        if base == "/client-log":
            qs = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
            msg = (qs.get("msg") or [""])[0]
            if msg:
                slog("INFO", "page", msg[:300])
            self._json(200, {"ok": True})
            return
        if base == "/llm-stream":
            try:
                body = json.loads(raw or b"{}")
                text = (body.get("text") or "").strip()
                lang = (body.get("lang") or "en").strip() or "en"
                history = body.get("history") or []
            except Exception:
                self._json(400, {"error": "bad json"})
                return
            if not text:
                self._json(400, {"error": "empty text"})
                return
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Connection", "keep-alive")
            self.end_headers()

            def send(obj):
                self.wfile.write(("data: " + json.dumps(obj) + "\n\n").encode())
                self.wfile.flush()

            try:
                send({"type": "meta", "model": engine_model(), "lang": lang})
                llm_stream(text, lang, history, send)
            except Exception as exc:
                slog("ERROR", "llm", f"{type(exc).__name__}: {exc}")
                try:
                    send({"type": "error", "error": f"{type(exc).__name__}: {exc}"})
                except Exception:
                    pass
            return
        self.send_error(404)

    def _json(self, code, obj):
        data = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def main():
    server = http.server.ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    slog("INFO", "server", f"voice sidecar up on http://127.0.0.1:{PORT}")
    print(f"basalt voice sidecar on http://127.0.0.1:{PORT}", flush=True)
    if TTS_EXE_ERROR:
        # Audit P2: a missing TTS exe is announced LOUDLY at startup - the
        # companion captures this stdout into voice-service.log, and /health
        # carries the same message in its tts.error field.
        for _line in TTS_EXE_ERROR.splitlines():
            print(f"basalt voice sidecar: {_line}", flush=True)
        slog("ERROR", "tts", TTS_EXE_ERROR.replace("\n", " | "))
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()