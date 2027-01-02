<p align="center">
  <img src="assets/hero.png" alt="Basalt Companion — tray companion, live dashboard, voice assistant and MCP server for your local LLM server" width="100%">
</p>

# Basalt Companion

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="License: MIT"></a>
  <a href="https://github.com/LTDCrunck/basalt-companion/actions/workflows/verify.yml"><img src="https://github.com/LTDCrunck/basalt-companion/actions/workflows/verify.yml/badge.svg" alt="verify CI"></a>
  <a href="https://github.com/LTDCrunck/basalt-companion/wiki"><img src="https://img.shields.io/badge/docs-full_wiki-blue.svg" alt="Full feature wiki"></a>
</p>

A single-machine **tray companion, live dashboard, voice assistant and MCP server** for a
local LLM server (the Basalt engine, with an optional Strata handoff backend) on Windows.
PowerShell 7 + WinForms/WebView2 + one Python sidecar — **zero external dependencies**
beyond what Windows already ships.

It watches whichever backend currently owns port 8081, offers model and KV-cache switching
from the tray, gates model loads on RAM/VRAM/disk headroom, sees the tailnet remote-access
path, speaks and listens through a floating voice overlay, and exposes all of that to
MCP clients as typed tools.

## What it does

- **Tray companion** — health chip (green/yellow/red with a human-readable reason),
  start/stop/restart, server handoff between backends, models and KV menus, quiet hours,
  alerts, scheduled starts, doctor, event viewer, crash bundles, config history, and a
  four-tab **About Basalt Companion** dialog for live status, help, privacy/data retention,
  and licenses.
- **Live dashboard** — a WebView2 web dashboard (charts, today timeline, daily cost row,
  remote-access panel, digest line) with a classic GDI+ fallback that always works.
- **Voice companion** — a floating frameless overlay: streaming STT (EN/NL), sentence-
  pipelined TTS, push-to-talk from anywhere, quick-prompt macros, vision tools (look at
  your screen, drive windows) and read-only session-memory search.
- **Resource gates** — RAM / VRAM / disk gates hold model loads and announce themselves
  with a window that shows exactly what is consuming the blocked resource.
- **Remote access awareness** — a composite verdict (working / degraded / down / off) for
  the Caddy + Tailscale gateway in front of the engine, with restart and token rotation.
  The gateway itself lives in its own repo:
  [LTDCrunck/basalt-tailnet-gateway](https://github.com/LTDCrunck/basalt-tailnet-gateway).
- **Daily digest + analytics** — a once-a-day money/quality report (local energy cost vs
  hosted APIs), daily sample CSVs with 14-day retention.
- **MCP server** — a stdio JSON-RPC server (`mcp-server.ps1`) exposing 16 tools and
  4 resources so any MCP client (OpenCode, OpenChamber, …) can operate the companion
  with typed calls instead of ad-hoc shell scripts.
- **Self-diagnosis and resilience** — `doctor.ps1` (read-only, exit code = health),
  a watchdog (self-spawn + scheduled task), atomic state writes with schema migration,
  a structured event log (`events.jsonl`) with correlation GUIDs.

## Screenshots

The live dashboard - a capture of the running app, every panel: the memory switch, the health
chip with its reason line, the remote-access verdict, the cloud-vs-local cost row, six metric
charts, today's gap/RAM timeline and the daily spend/save row:

![Basalt Companion web dashboard](assets/screenshots/dashboard.png)

The floating voice companion — expanded overlay and minified circle mode (the capsule keeps the
conversation alive):

<img src="assets/screenshots/voice-overlay.png" alt="Voice overlay, expanded" height="300">
<img src="assets/screenshots/voice-circle.png" alt="Minified circle mode" height="300">

The globe pulses in sync with the assistant's voice while it speaks (animated):

<img src="assets/screenshots/voice-globe.gif" alt="The globe pulses while the assistant speaks">

## Prerequisites (full stack)

The companion orchestrates an existing stack; it does not install it. Sizes below are
measured on the box this was built for (64 GB RAM / RTX 5070 Ti).

**Required core**

| What | Notes |
|---|---|
| Windows 10/11 x64 | the tray app and the harnesses are WinForms/WinRT |
| PowerShell 7 at `C:\Program Files\PowerShell\7\pwsh.exe` | the default, resolved from `companion.config.json` (or `$env:BASALT_PWSH_EXE`) - see "Path configuration" below |
| Basalt engine tree at `C:\Basalt` | serve binaries (~2 GiB), `run-basalt.ps1`, `basalt_config.json`, `data\profiles\*.prof` (0.8.0+ fatal without them), `logs\` - the engine's own README installs this; the path resolves from `companion.config.json` (or `$env:BASALT_DIR`) |
| At least one model pack in `C:\Basalt\models` | measured: Qwen4-35B NVFP4 32 GiB, Qwen4 STQ 2.25bpw 24 GiB, Nano-95B MXFP4 55 GiB, FN-UD IQ3_XXS 82 GiB |
| RAM + GPU sized per pack | the launcher waits for >=35 GiB FREE RAM before loading the Qwen4 packs (it page-locks ~29 GiB of experts); VRAM per pack - the default pack runs on a 16 GB card |
| Disk headroom | the companion prompts below 10 GiB free; budget pack + engine + voice on top of that |

**Optional - the stack degrades, never breaks**

| Missing | What happens |
|---|---|
| Edge WebView2 runtime | the web dashboard falls back to the classic GDI+ window; the voice overlay refuses to start |
| Tailscale + the gateway repo (Caddy, token) | remote access is simply unavailable: the gateway verdict reads DOWN with a "tailscale down" detail; every local feature keeps working; the doctor calls gateway-down DEGRADED, never DOWN |
| Strata backend (`%LOCALAPPDATA%\Strata` + the CLI) | a handoff ends cleanly (`ok=false`, "strata CLI not found") and the machine stays on Basalt |
| Voice stack (python 3.12 on PATH + `voice\requirements.txt` pins, `voice\server.py`, STT models ~1.3 GiB, kokoro TTS assets ~2.3 GiB - `voice\README.md` documents every asset, §4 carries the STT-model upstream sources + reproduction) | the sidecar never starts; the voice items read off/down and the overlay shows a connection error; the rest of the companion is unaffected |
| ntfy topic | alerts stay local (toast + events.jsonl) |
| GitHub / Hugging Face reachability | update checks degrade silently |
| Autostart + watchdog registration | the companion runs until you close it |

Full walkthrough, hardware notes and the voice-stack details:
[Getting Started](https://github.com/LTDCrunck/basalt-companion/wiki/Getting-Started).

## Path configuration

The machine-specific absolute paths (the Basalt tree, the gateway repo, the pwsh7 exe) centralize in ONE
config source (audit P1, 2026-12-29; R5 example-file pattern): **`companion.config.json`** at the repo root
(gitignored - machine-local; `companion.config.example.json` is the committed template - copy it and fill in
your machine's values). Empty values auto-derive from the repo location - `modules\paths.ps1` resolves
everything and the repo root is the parent of `modules\`, so the tree is location-independent (a checkout at
`<engineTree>\companion` derives `basaltDir = <engineTree>` with no config at all). Env overrides win over the
file: `BASALT_COMPANION_CONFIG` (an alternate config file), `BASALT_DIR`, `BASALT_GATEWAY_REPO`,
`BASALT_PWSH_EXE`. On another machine: edit that one file. A missing/invalid file degrades to the defaults +
a `companion.log` warning, never a hard failure. The `.vbs`/`.cmd` launchers self-locate from their own
folder - no absolute path is baked into any script any more.

## Alert channel (ntfy) - trust model

When `alertNtfyTopic` in `state.json` is set (empty = local-only: toasts + `events.jsonl`),
sustained health alerts (M3), the gateway alert latch (S5) and the daily digest are ALSO
pushed to ntfy. Three things to know before you set a topic (audit P5, 2026-12-29):

- **The topic name IS the credential.** On the public `ntfy.sh` relay a topic is not
  authenticated: anyone who knows the topic name can subscribe to everything published on
  it - and publish to it. Treat `alertNtfyTopic` as a bearer secret: use a long random
  value, and remember `state.json` is a COMMITTED file - pushing this repo publishes the
  topic too. Rotate it by editing `state.json` while the companion is stopped, then
  starting it again.
- **What leaves the machine.** Each push is one small HTTPS POST to `https://ntfy.sh/<topic>`:
  a health alert ("Sustained <level> on <computer>: <why>"), a gateway alert ("Remote access
  <verdict> on <computer> (sustained N min): <detail>") or the digest one-liner ("Yesterday:
  saved EUR X, N gaps, ..."). The reason strings are operational telemetry (recent engine
  gaps, RAM pressure, GPU temperature, resource-gate holds, gateway verdict details) - no
  secrets, no file contents, no conversation text. The relay stores messages
  per its own policy (ntfy.sh keeps them briefly - see the ntfy.sh docs for the current
  limits). Quiet hours and the mute marker gate the desktop toasts, NOT this channel: a
  push fires whenever an episode fires.
- **Self-hosting.** ntfy is open source. To keep the payloads on your own tailnet, run your
  own ntfy server and repoint the two senders: `Send-AlertNtfy` and `Send-DigestNtfy` in
  `modules\worker.ps1` each build `https://ntfy.sh/` + the topic on one line - change the
  base there (nothing else touches the channel), or leave it and accept the public relay.

## Quick start

```powershell
# run it (self-relaunches with -STA when needed)
pwsh -NoProfile -ExecutionPolicy Bypass -STA -File C:\Basalt\companion\basalt-companion.ps1
# …or start it hidden, exactly as autostart does
wscript.exe C:\Basalt\companion\start-hidden.vbs
# …or with the dashboard and voice overlay open at start
pwsh -NoProfile -STA -File C:\Basalt\companion\basalt-companion.ps1 -ShowDashboard -ShowVoiceOverlay
```

Left-click the tray icon = dashboard; right-click = the menu. The watchdog brings it back
if it dies; a deliberate tray Exit writes `.exited` so it stays down until you start it.

## Documentation

The full feature wiki lives at
**[github.com/LTDCrunck/basalt-companion/wiki](https://github.com/LTDCrunck/basalt-companion/wiki)** —
one page per feature with usage, semantics and gotchas. `CHANGELOG.md` in this repo
records the wave history; `AGENTS.md` documents
the internal architecture and the house traps for anyone extending it; `C:\Basalt\RUNBOOK.md`
(on the machine this was built for) carries the operational history.

## Verification: full suite or focused changes

The canonical suite has **14 harnesses / 1,397 checks**, but a small change does not
need to run all of them. Use the visible runner:

```powershell
# Changed files vs HEAD; overlay on the primary monitor
pwsh -NoProfile -STA -File tests\run-companion-suite.ps1

# Explicit focused targets (fast agent inner loop)
pwsh -NoProfile -STA -File tests\run-companion-suite.ps1 -Mode focused `
  -Only 'verify-companion-fidelity,test-suspend'

# Compare the current branch with a base, then select affected harnesses
pwsh -NoProfile -STA -File tests\run-companion-suite.ps1 -Mode auto -Base origin/master

# Full release gate; -Monitor Cursor targets the mouse's monitor; -NoOverlay for CI
pwsh -NoProfile -STA -File tests\run-companion-suite.ps1 -Mode full
pwsh -NoProfile -STA -File tests\run-companion-suite.ps1 -Mode full -Monitor Cursor
pwsh -NoProfile -STA -File tests\run-companion-suite.ps1 -Mode full -NoOverlay
```

The overlay reports the current harness and what it tests, `step N/total`, check
counts, elapsed time, and an ETA based on measured per-harness baselines. Detailed
console output stays in each harness log. Every run writes a JSON report under
`%TEMP%\basalt-suite-runs\<run-id>\result.json`.

Selection is defined by `tests\suite.manifest.json`: About/tray/voice/worker/etc.
map to their owning harnesses, documentation-only changes select none, and core or
unmapped paths escalate to full coverage. `-Mode focused -Only ...` is an explicit
override. Release candidates and CI manual dispatch still run `-Mode full`; focused
runs are for development, not a removal of the release gate.

Run the runner's own guard with:

```powershell
pwsh -NoProfile -STA -File tests\test-companion-suite.ps1
```

## Repository layout

```
basalt-companion.ps1   entry point (STA relaunch, mutex, dot-source order, safety nets)
companion.config.json  the ONE machine-path config source (audit P1; gitignored - machine-local,
                       the committed template is companion.config.example.json) - on another machine copy
                       the example over it and edit; env overrides: BASALT_* (see below)
modules\               dot-sourced modules (state, worker, tray, dashboard, voice, gates,
                       notification policy, MCP ops layer, paths, …) — see AGENTS.md for the map
web\                   self-contained web dashboard (index.html) + voice overlay page
voice\                 Python sidecar (STT/TTS/LLM proxy/vision/session memory) - its
                       assets, pins and guardrails are documented in voice\README.md
lib\webview2\          vendored Microsoft.Web.WebView2 SDK (MIT)
handoff.ps1            the backend handoff runner
doctor.ps1             read-only self-diagnostic (exit code = health)
tests\                 run-companion-suite.ps1 - visible full/focused runner
                       suite.ps1 / suite.manifest.json - selection + timing data
                       test-companion-suite.ps1 - runner self-test
                       test-*.ps1 / verify-*.ps1 - 14 canonical harnesses,
                       1397 checks (runtime PASS sum; details in AGENTS.md)
```

## License

MIT — see [LICENSE](LICENSE). Third-party components keep their own licenses
(see [THIRD_PARTY_LICENSES](THIRD_PARTY_LICENSES) and `lib\webview2\README.txt`).
