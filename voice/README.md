# Voice companion stack - assets & reproduction (audit P2/P3, 2026-12-29)

The voice companion is the optional sidecar of the basalt companion:
`voice\server.py` (Python, port 8378) + `web\voice\index.html` + `web\voice\
overlay.js` (the overlay page it serves - the script was extracted from the
inline block by audit P8c, 2026-12-29). The PowerShell side never installs or
vendors anything for it - this file documents every asset the sidecar needs
and how a fresh machine reproduces the whole stack from docs alone.

Nothing here is required for the rest of the companion: a missing asset
degrades the voice domain only (doctor reports it WARN/INFO, never DOWN;
the sidecar starts lazily on the first overlay open).

## 1. Python + dependencies

- Python **3.12** (the reference for this stack; verified on 3.12.10 x64),
  on PATH as `python`.
- `python -m pip install -r voice\requirements.txt` - the sidecar is stdlib
  plus **numpy** and **sherpa-onnx**, pinned there to the verified versions.

## 2. TTS exe - `voice\setup.exe` (COMMITTED)

The kokoro-sapi `setup.exe` drives TTS (`setup tts --serve` resident workers;
assets are shared under `%LOCALAPPDATA%\KokoroSapi`). It is vendored **in the
repo** so a cleaned-up build session cannot break TTS:

- `voice\setup.exe` - the exe itself (kokoro-sapi 0.1.0 release build).
- `voice\setup.exe.sha256` - its pinned SHA256 (the voice harness verifies
  the file against this pin; `tests\verify-companion-voice.ps1`).

The sidecar resolves the exe from candidates in this order
(`voice\server.py`, `TTS_EXE_CANDIDATES`):

1. `ttsSetupExe` in `companion.config.json` (repo root) when set - the
   machine-specific override.
2. the OpenChamber session build
   (`~\.config\openchamber\chats\<date>\session-<id>\kokoro-sapi-src\kokoro-sapi-0.1.0\target\release\setup.exe`)
   - the historical location; resolved by `modules\paths.ps1` for the doctor.
3. **`voice\setup.exe`** - the committed fallback (this file's directory).

**Fail loudly (audit P2):** when no candidate exists the sidecar prints an
explicit "TTS exe not found - looked in: ..." block to its stdout (captured
in `voice\voice-service.log`), logs an ERROR to its ring buffer, exposes the
same message as `/health` `tts.error`, and every `/tts` call fails with that
exact error. It never degrades quietly. STT/LLM/vision keep working.

**Refreshing the exe:** copy a new kokoro-sapi release build over
`voice\setup.exe`, then update the pin:

```powershell
$h = (Get-FileHash voice\setup.exe -Algorithm SHA256).Hash.ToLower()
"$h  voice/setup.exe" | Set-Content voice\setup.exe.sha256 -Encoding ascii
```

## 3. KokoroSapi TTS assets - `%LOCALAPPDATA%\KokoroSapi` (NOT in git)

The runtime assets the exe synthesizes with (~2.3 GiB): `model.onnx`,
`kokoro_sapi*.dll`, `espeak-ng*`, `canora.onnx`, `voices\`, `ptts-voices\`,
`bin\`. They come from the kokoro-sapi installation in the build session
(`kokoro-sapi-src\kokoro-sapi-0.1.0`) and are shared by every exe copy - the
exe is referenced by absolute path, never reinstalled. The Phonon voices
(`Phonon Zoey (en-US)` etc.) are installed as SAPI voices in the registry
(`HKLM\...\Speech\Voices\Tokens`); `setup tts` matches the exact display
name or token (the curated list lives in `voice\server.py`, `VOICES`).

On a fresh machine: run the kokoro-sapi setup/install once (it provisions
this directory + the SAPI voices), or copy `%LOCALAPPDATA%\KokoroSapi` from
an existing machine. `doctor.ps1` checks `voice:tts`/`voice:service` and
reports what is missing.

## 4. STT models - `models\stt\` (NOT in git; ~1.3 GiB)

Two sherpa-onnx int8 model directories, hardlinked (same C: volume, zero
extra disk) from the voice-playroom build session:

```
models\stt\sherpa-onnx-nemotron-3.5-asr-streaming-0.6b-1120ms-int8-2026-06-11\
    encoder.int8.onnx  decoder.int8.onnx  joiner.int8.onnx  tokens.txt  README.md
models\stt\sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8\
    encoder.int8.onnx  decoder.int8.onnx  joiner.int8.onnx  bpe.vocab  tokens.txt  README.md
```

- Nemotron 3.5 streaming = the live `/stt-stream` path (lazy-loaded on the
  first utterance, ~780 MB resident). Parakeet TDT v3 = the offline
  `/stt` fallback.
- Provenance: the build session's `stt-models\` directory
  (`~\.config\openchamber\chats\<date>\session-<id>\stt-models\`) carries
  the same two directory names.
- Upstream sources (so the re-download fallback is actionable WITHOUT the
  session folder - each model dir's own `README.md` is the package card):
  - Nemotron: https://huggingface.co/nvidia/nemotron-3.5-asr-streaming-0.6b
    (cited by the local dir's card; the local copy is its int8 export with
    the 1120 ms chunk size). The `-2026-06-11` suffix on the local dir name
    is LOCAL naming - the upstream package is not date-suffixed.
  - Parakeet: base weights https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3
    (NVIDIA); the sherpa-onnx int8 export package is
    `sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8` -
    https://huggingface.co/csukuangfj/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8
    (fp32 sibling: `sherpa-onnx-nemo-parakeet-tdt-0.6b-v3`; the sherpa-onnx
    pretrained-model docs list it under NeMo transducers).
- Reproduce on a fresh machine (copy or hardlink - hardlinks need the same
  volume):

```powershell
$src = "$env:USERPROFILE\.config\openchamber\chats\<date>\session-<id>\stt-models"
$dst = "C:\Basalt\companion\models\stt"   # your checkout's models\stt
foreach ($d in Get-ChildItem $src -Directory) {
    New-Item -ItemType Directory -Path (Join-Path $dst $d.Name) -Force | Out-Null
    Get-ChildItem $d.FullName -File | ForEach-Object {
        New-Item -ItemType HardLink -Path (Join-Path $dst "$($d.Name)\$($_.Name)") -Value $_.FullName -Force
    }
}
```

(If the session folder is gone, re-download the upstream packages above
into `models\stt\<name>\` with the file lists above - `server.py` resolves
the two dirs by the EXACT names in the tree listing (match the nemotron
dir's `-2026-06-11` suffix), and only requires the paths + `tokens.txt`. If
the upstream download does not carry the int8 graphs, quantise
encoder/decoder/joiner to int8 or copy them from an existing machine.)

## 5. Tool-loop guardrails (audit P4, 2026-12-29)

The sidecar executes desktop actions on the assistant's tool calls. Three
guardrails ship (all documented in `web\voice\CONTRACT.md`):

- **Confirm-before-act (OFF by default).** `state.json` `voice.confirmActions`
  (schema v7; the tray Voice group item "Confirm before desktop actions"
  toggles it; the sidecar reads it live with a 60 s cache). When ON, the
  ACTING tools (`open_app`, `activate_window`) emit a `{type:"confirm"}` SSE
  event instead of executing: the overlay renders an Approve/Deny card, the
  decision goes back as `POST /tool-confirm {id, approve}`, and a denied or
  unanswered (120 s) action is SKIPPED and reported to the engine as not
  executed. The read-only tools never confirm.
- **Audit trail.** Every executed (or confirm-blocked) tool call appends one
  `voice.tool` line to the companion's `events.jsonl` - the same
  `{ts,seq,pid,source,event,corr,detail}` contract `modules\events.ps1`
  writes (the sidecar is the third writer; appends are proven safe there).
  `detail` carries name/detail/ok/ms + the confirm outcome + truncated args.
  Best-effort: a broken audit trail never breaks a turn.
- **Per-startup token.** The companion spawns the sidecar with a fresh
  `--token=` (a GUID, mirrored to `voice\.voice-token`, gitignored). When
  set, every endpoint except `GET /`, `GET /index.html`, `GET /health` and
  the static page assets (`_static_asset` - the extracted `overlay.js`; a
  `<script src>` cannot carry the token header) requires the
  `X-Basalt-Voice-Token` header; the page receives the token
  through the sidecar's HTML injection (`window.__BASALT_VOICE_TOKEN__`)
  and attaches it to every fetch. A sidecar spawned WITHOUT a token (the
  harnesses do) enforces nothing - backward compatible by design.
  Threat model: a loopback guard against stray/cross-origin requests (a
  custom header forces a CORS preflight the sidecar never answers) - NOT
  secrecy from local users (the token rides the process command line + the
  token file).

## 6. LLM model selection

The overlay sends no model ID. `voice\server.py` resolves the model for each
`/llm-stream` turn as follows:

1. Query `http://127.0.0.1:8081/v1/models` for the IDs the engine advertises.
2. Read the preference hint from `state.json`: `lastActiveModel` first, then
   `basaltAliasHolder`.
3. Match that entry's path against `models[]` in `basalt_config.json` and use its
   configured `alias`. This matters when the filename and engine ID differ - for
   example `models/Agent-Venus-35B-A3B.basalt` configures the alias
   `Agent-Venus-35BA3B`.
4. If the resolved hint is not advertised, retain the existing fallback order:
   the pinned `Qwen4-35B-A3B` ID when present, otherwise the first advertised ID.

The selected ID and ID list are cached for 60 seconds, used for every generation
round in the turn, and returned in the SSE `meta` event and `/health` `llmModel`.

`python tests\test_voice_model.py` covers active-entry and holder alias mapping,
stale hints, and both fallbacks. It runs from `verify-companion-voice.ps1`.

## 7. Running + verifying

- The companion spawns the sidecar hidden (tray "Voice companion" /
  `start-voice-companion.cmd`); stdout is captured to `voice\voice-service.log`
  (rotated >2 MB). Manual run: `python voice\server.py [port]`.
- Health: `GET http://127.0.0.1:8378/health` - `stt`, `tts` (exe/error/workers),
  `engine`, `llmModel`, `vision`, `sessions` blocks; the contract lives in
  `web\voice\CONTRACT.md`.
- Closed loop: `python voice\selftest.py` (TTS -> STT plus LLM model reporting),
  and the harnesses `tests\verify-companion-voice.ps1` +
  `tests\test-voice-sessions.ps1` + `tests\test-voice-vision.ps1`. The live
  harnesses resolve the current model at runtime; they do not pin a particular
  engine ID.
