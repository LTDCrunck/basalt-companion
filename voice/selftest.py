#!/usr/bin/env python3
"""Closed-loop self-test for the Basalt voice sidecar (used by
verify-companion-voice.ps1 and runnable by hand: python selftest.py [port]).

What it proves, in order:
  1. /health answers with the expected shape.
  2. /voices lists EN + NL Phonon voices.
  3. TTS -> STT closed loop: synthesize a fixed sentence with the resident
     kokoro-sapi worker, resample it to 16 kHz float32 (numpy), feed it
     through /stt-stream in 0.1 s chunks (the overlay's exact wire pattern),
     finish, and score the final transcript against expected words.
  4. /llm-stream: SSE deltas + done from the Basalt engine on 8081, with
     first-delta timing and the dynamically selected model in meta. Skipped
     (not failed) when the engine is down.
  5. /screen-context answers (stub contract).

Prints one JSON result object on the last line; exit 0 = all present checks
passed. The playroom's test_stream.py / test_talk_stream.py are the pattern.
"""
import json
import os
import sys
import time
import urllib.parse
import urllib.request

sys.stdout.reconfigure(encoding="utf-8", errors="replace")

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 8378
BASE = f"http://127.0.0.1:{PORT}"


def _voice_token():
    # Audit P4c: when the sidecar runs with a per-startup token, every
    # request except /health needs the X-Basalt-Voice-Token header. Read it
    # from the environment or the sidecar's token file (voice\.voice-token,
    # written at spawn by modules\voice-service.ps1).
    tok = os.environ.get("BASALT_VOICE_TOKEN")
    if tok:
        return tok.strip() or None
    try:
        with open(os.path.join(os.path.dirname(os.path.abspath(__file__)),
                               ".voice-token"), encoding="utf-8") as f:
            return f.read().strip() or None
    except Exception:
        return None


TOKEN = _voice_token()
TEST_TEXT = "The quick brown fox jumps over the lazy dog near the river bank."
EXPECTED_WORDS = ["quick", "brown", "fox", "jumps", "lazy", "dog"]
result = {"ok": True, "checks": {}, "errors": []}
HEALTH_MODEL = None


def fail(name, msg):
    result["ok"] = False
    result["errors"].append(f"{name}: {msg}")


def get(path, timeout=30):
    headers = {"X-Basalt-Voice-Token": TOKEN} if TOKEN else {}
    req = urllib.request.Request(BASE + path, headers=headers)
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read()


def post(path, data, headers=None, timeout=180):
    h = dict(headers or {})
    if TOKEN:
        h["X-Basalt-Voice-Token"] = TOKEN
    req = urllib.request.Request(BASE + path, data=data, method="POST",
                                 headers=h)
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read(), r.headers.get_content_type()


# ---- 1. health ----
try:
    t0 = time.time()
    h = json.loads(get("/health", timeout=10))
    assert h.get("ok") is True
    result["checks"]["health"] = {"ms": int((time.time() - t0) * 1000),
                                  "engine": h.get("engine")}
    HEALTH_MODEL = h.get("llmModel")
except Exception as exc:
    fail("health", repr(exc))
    print(json.dumps(result))
    sys.exit(1)

# ---- 2. voices ----
try:
    v = json.loads(get("/voices", timeout=10))
    assert v.get("en") and v.get("nl"), "missing en/nl voice lists"
    result["checks"]["voices"] = {"en": len(v["en"]), "nl": len(v["nl"])}
except Exception as exc:
    fail("voices", repr(exc))

# ---- 3. TTS -> STT closed loop ----
try:
    import numpy as np
    t0 = time.time()
    wav, ctype = post("/tts", json.dumps(
        {"text": TEST_TEXT, "voice": "Phonon Zoey (en-US)"}).encode(),
        {"Content-Type": "application/json"}, timeout=240)
    tts_ms = int((time.time() - t0) * 1000)
    assert ctype == "audio/wav" and wav[:4] == b"RIFF", f"not a WAV ({ctype})"
    import io
    import wave
    with wave.open(io.BytesIO(wav)) as w:
        rate = w.getframerate()
        raw = w.readframes(w.getnframes())
        dur = w.getnframes() / float(rate)
    data = np.frombuffer(raw, dtype=np.int16).astype(np.float32) / 32768.0
    n_out = int(round(len(data) * 16000.0 / rate))
    pcm16k = np.interp(np.linspace(0, len(data) - 1, n_out),
                       np.arange(len(data)), data).astype(np.float32)
    result["checks"]["tts"] = {"ms": tts_ms, "seconds": round(dur, 2),
                               "rate": rate, "bytes": len(wav)}
    # feed through /stt-stream in 0.1 s chunks, like the overlay does
    sid = "selftest-" + str(int(time.time()))
    CHUNK = 1600
    t1 = time.time()
    last_partial = ""
    finals = None
    for off in range(0, len(pcm16k), CHUNK):
        piece = pcm16k[off:off + CHUNK]
        body = piece.tobytes()          # float32 wire
        q = urllib.parse.urlencode({"sid": sid, "lang": "en", "finish": "0"})
        out, _ = post("/stt-stream?" + q, body,
                      {"Content-Type": "application/octet-stream"}, timeout=60)
        j = json.loads(out)
        last_partial = j.get("partial", last_partial)
        time.sleep(0.02)
    # a little tail so the decoder sees end-of-speech like a real utterance
    q = urllib.parse.urlencode({"sid": sid, "lang": "en", "finish": "1"})
    out, _ = post("/stt-stream?" + q, np.zeros(CHUNK, dtype=np.float32).tobytes(),
                  {"Content-Type": "application/octet-stream"}, timeout=60)
    j = json.loads(out)
    stt_ms = int((time.time() - t1) * 1000)
    final = (j.get("final") or "").strip()
    low = final.lower()
    hits = sum(1 for w in EXPECTED_WORDS if w in low)
    result["checks"]["stt"] = {"ms": stt_ms, "final": final,
                               "wordHits": hits, "expected": len(EXPECTED_WORDS),
                               "lastPartialSeen": bool(last_partial)}
    if hits < len(EXPECTED_WORDS) - 1:
        fail("stt", f"only {hits}/{len(EXPECTED_WORDS)} expected words in {final!r}")
except Exception as exc:
    fail("tts-stt-loop", repr(exc))

# ---- 4. LLM stream (skipped when the engine is down) ----
try:
    engine_up = result["checks"].get("health", {}).get("engine", {}).get("ok")
    if not engine_up:
        result["checks"]["llm"] = {"skipped": "engine down on 8081"}
    else:
        t0 = time.time()
        _llm_headers = {"Content-Type": "application/json"}
        if TOKEN:
            _llm_headers["X-Basalt-Voice-Token"] = TOKEN
        req = urllib.request.Request(
            BASE + "/llm-stream",
            data=json.dumps({"text": "Reply with exactly this sentence and nothing else: stream test ok.",
                             "lang": "en", "history": []}).encode(),
            method="POST", headers=_llm_headers)
        first_delta = None
        full = ""
        n_deltas = 0
        meta_model = None
        done = None
        with urllib.request.urlopen(req, timeout=180) as r:
            while True:
                line = r.readline()
                if not line:
                    break
                line = line.decode("utf-8", "replace").strip()
                if not line.startswith("data:"):
                    continue
                ev = json.loads(line[5:])
                if ev.get("type") == "meta":
                    meta_model = ev.get("model")
                elif ev.get("type") == "delta":
                    n_deltas += 1
                    if first_delta is None:
                        first_delta = time.time() - t0
                    full += ev.get("text", "")
                elif ev.get("type") == "done":
                    done = time.time() - t0
                    break
                elif ev.get("type") == "error":
                    fail("llm", ev.get("error", "stream error"))
                    break
        if not meta_model:
            fail("llm", "missing model in meta event")
        elif HEALTH_MODEL and meta_model != HEALTH_MODEL:
            fail("llm", f"model changed between health and meta: {HEALTH_MODEL!r} -> {meta_model!r}")
        if done is None and n_deltas == 0:
            fail("llm", "no deltas and no done event")
        result["checks"]["llm"] = {
            "model": meta_model, "healthModel": HEALTH_MODEL,
            "firstDeltaMs": int(first_delta * 1000) if first_delta is not None else None,
            "doneMs": int(done * 1000) if done is not None else None,
            "deltas": n_deltas, "chars": len(full), "text": full[:120]}
except Exception as exc:
    fail("llm", repr(exc))

# ---- 5. screen-context stub ----
try:
    sc = json.loads(get("/screen-context", timeout=30))
    assert sc.get("ok") is True
    result["checks"]["screenContext"] = {
        "implemented": sc.get("implemented"),
        "windowTitle": sc.get("windowTitle"),
        "pngBytes": sc.get("pngBytes")}
except Exception as exc:
    fail("screen-context", repr(exc))

print(json.dumps(result, indent=1))
sys.exit(0 if result["ok"] else 1)