# AGENTS.md — basalt companion

Tray companion + live dashboard for this machine's local model server (`<machine>`,
64 GB RAM / RTX 5070 Ti). It watches whichever backend currently owns **port 8081**
(basalt or a Strata handoff), offers model + KV-cache switching from the tray menu,
checks GitHub/Hugging Face for engine and model-pack updates, and orchestrates the
**handoff** between backends — because only one model server fits this RAM/VRAM at a
time. Zero dependencies: PowerShell 7 + WinForms; a small entry script plus
dot-sourced modules under `modules\` (see Layout).

## Layout

```
basalt-companion.ps1   entry point ONLY (180 lines): -ShowDashboard param, -STA
                       self-relaunch, $PSScriptRoot-based path vars, WinForms/W32
                       Add-Type, SetHighDpiMode(PerMonitorV2)+fallback, single-instance
                       mutex (stays here: `exit` inside a dot-sourced file does not stop
                       the caller) + .exited marker clear, dot-source order, global
                       ThreadException/UnhandledException safety-net, watchdog
                       self-spawn, run section. Module map comment at the top.
modules\               dot-sourced into the entry script's scope, so the $script:
                       state and functions stay shared exactly as in the old
                       monolith. Load order matters - a few modules run top-level
                       statements at load time:
  logging.ps1          CLog/Log-Throttled + startup log line + >5 MB rotation
                       (companion.log.1/.2/.3) (29)
  state.ps1            palette (fidelity-refined, additive chip/border keys), atomic
                       state.json load/save (.bad copies on corrupt, pruned to 3),
                       all $script: runtime vars (128)
  analytics.ps1        CSV sample persistence: daily analytics\ files, 14-day
                       retention; hooks Add-Sample (57)
  process-tree.ps1     serve-tree/launcher process discovery + stop/start (60)
  status.ps1           /v1/status polling (2 s timeout), health, RAM/VRAM sampling
                       (10 s nvidia-smi cache), run-log + engine.log tailing,
                       Add-Sample (244)
  updates.ps1          GitHub engine + Hugging Face pack update checks (50)
  dashboard.ps1        dashboard window, charts (Catmull-Rom splines, gradient
                       fills, gridlines, hover callouts), timeline, status chip,
                       rounded panels, visibility watchdog (522)
  models.ps1           model-selector tables + Basalt/Strata selection logic +
                       60 s model-switch debounce ($ModelSwitchCooldownSec) (305)
  kv.ps1               KV presets, config writers (atomic), fine-tune window (251)
  handoff-ui.ps1       handoff result tail, Start-Handoff, base-config lookup (45)
  tray.ps1             tray icon (multi-size ICO), toast (WinRT via a 5.1
                       subprocess / balloon fallback), context menu + Companion
                       health item; runs Rebuild-Menu at load, so it must follow
                       models/kv/updates/handoff-ui (440)
  timers.ps1           poll/draw/update/first-check timers, started at load;
                       adaptive 2 s/10 s poll cadence + per-label catches (129)
  watchdog.ps1         NOT dot-sourced: standalone restart watchdog (persistent
                       self-spawned loop + -Once for the scheduled task); .exited
                       honoured; BasaltWatchdogMutex single-instance (81)
handoff.ps1            hidden runner: drain -> stop backend -> wait RAM/VRAM/port
                       -> start other backend -> verify -> result JSON (356 lines)
test-handoff.ps1       live two-way handoff test (ToStrata -> alias checks -> ToBasalt);
                       never touches the companion process
register-watchdog.ps1  idempotent registration of the 'Basalt Companion Watchdog'
                       scheduled task (5-min repetition, watchdog -Once) (49)
verify-companion-robustness.ps1 / verify-companion-fidelity.ps1
                       the two verification harnesses (30 + 34 checks); absolute
                       paths inside, render PNGs into %TEMP%\opencode
start-hidden.vbs       hidden start: pwsh -NoProfile -ExecutionPolicy Bypass -STA -File
state.json             committed state: mode, modeSince, engine installed/latest/notified,
                       pack SHAs (local/published/notified), strataProfile,
                       basaltAliasHolder, lastActiveModel
companion.log          companion's own log (append-only)
handoff.log            handoff runner progress log
handoff-result.json    handoff outcome — the truth (see pitfalls)
fn-local-sha.txt       seed SHA for the Qwen3.8-FN pack (update-check baseline)
```

Runtime artifacts of the thing it manages live elsewhere: `C:\Basalt\basalt_config.json`
(model list), `C:\Basalt\run-basalt.ps1` (crash-guarded launcher, waits for >=35 GiB
free RAM), `C:\Basalt\logs\` (run-log + engine.log), `%LOCALAPPDATA%\Strata\launch\`
(Strata handoff configs + engine logs).

## Run

- Start: `pwsh -NoProfile -ExecutionPolicy Bypass -STA -File C:\Basalt\companion\basalt-companion.ps1`
  (or `start-hidden.vbs`). Without `-STA` the script relaunches itself correctly and exits.
- `-ShowDashboard` opens the dashboard at startup. Left-click tray = dashboard,
  right-click = menu. Single-instance mutex; a second start is a no-op.
- Tray icon colour: green healthy / yellow degraded / red down.
- In the `HKCU\...\Run` autostart set (verified in the registry 2026-12-09):
  `BasaltCompanion` = `wscript.exe "C:\Basalt\companion\start-hidden.vbs"`,
  `BasaltGateway` (tailnet Caddy, sister repo `D:\_code\basalt-tailnet-gateway`)
  and `dev.openchamber.desktop`.

## The port-8081 invariant

`C:\Users\<user>\.config\opencode\opencode.jsonc` provider `basalt` points at
`http://127.0.0.1:8081/v1` with the model ID pinned to `Qwen4-35B-A3B`
(`$PinnedChatId` in the script). Clients must never notice a backend switch, so:

- In basalt mode, basalt binds 8081 (`127.0.0.1` only; remote access goes through the
  tailnet gateway, never this box directly).
- In Strata handoff mode, **Strata takes port 8081** using the `<stem>-handoff` config
  with `aliases` for the pinned model IDs (server.py feature #297), so
  `Qwen4-35B-A3B` etc. keep resolving.
- Never let both backends run at once; the handoff drains and waits for the port.

## Handoff protocol

`handoff.ps1 -Direction {ToStrata|ToBasalt|RestartStrata|SwitchProfile}` plus switches
`-LeaveDown` (ToBasalt: stop Strata, don't start basalt back), `-GenerateOnly`
(write the handoff config/profile, touch no servers), `-BaseConfig`
(`%LOCALAPPDATA%\Strata\launch\<stem>.json`, default `iq3_s-256k`), `-FromProfile`.

- Flow: drain -> stop current backend -> wait for RAM/VRAM/port free -> start the
  other -> verify -> write `handoff-result.json`. **Exit code is always 0; the result
  file carries the truth** (`ok`, `mode`, `message`, `rolledBack`, `direction`, `at`).
- The companion polls for the result file (written even on failure), commits the new
  mode into `state.json`, toasts, and after 45 min without a result declares the
  runner stuck.
- Timings: basalt load ~1-4 min; **Strata cold load ~15-20 min** (this pack recorded
  `engine_ready_s=1008`; `strata runtime start --wait` ceiling is 1800 s).
- Strata facts verified 2026-12-08 against control 0.1.75.2: saved profiles in
  `%APPDATA%\Strata\profiles\<name>.json`; `strata profile create/use-config`;
  `runtime stop` drains; `runtime verify` rechecks API + one-token generation.
- Rollback exists (`rolledBack: true` = the machine runs the OLD profile; state then
  still names it — don't overwrite `strataProfile` on rollback).

## State & update checks

- `state.json` is the committed source of truth; `Save-State` on every change.
  Trust `/v1/status` + the config files over it after manual edits.
- Update check every 6 h + 20 s after start: engine via GitHub releases
  (`jesdga95/basalt`), packs via Hugging Face revisions
  (`jesdga/Qwen4-35B-A3B-Basalt`, `jesdga/Qwen3.8-Flash-Next-Basalt`) compared to
  local SHAs; `notified` flags prevent re-toasting the same version.
- Models menu: selecting a pack **moves it to `models[0]` in `basalt_config.json`**
  (the default preloads at next start) and asks for confirmation before the ~1-4 min
  restart; cancelling leaves the config untouched. Switches are **debounced**: one
  committed switch per `$ModelSwitchCooldownSec` (60 s, `modules\models.ps1`) on a
  shared clock covering both the menu path and the poll-tick last-active tracking -
  a re-selection inside the window is ignored with a throttled `model-debounce` log
  line (no toast, no write; the poll-tick reorder is deferred, never lost). Start /
  Restart / Stop, handoff and KV paths are deliberately unguarded.
  Live `basalt_config.json` entries (2026-12-09): `Qwen4-35B-A3B-NVFP4` (alias
  `Qwen4-35B-A3B`), `Qwen4-35B-A3B-abliterated-NVFP4` (own conversation-cache-dir),
  `Qwen3.8-FN-UD-IQ3_XXS` (no alias). All `max-context 1048576`, `kv int8`,
  `max-running 2`. `Inkling 2 Mini` exists but is deliberately not exposed remotely
  (tailnet-gateway ADR-6).

## KV presets

Per-token KV costs for the Qwen4 family (from `strata_control\qwen4_fit.py`, +1280 B
sparse-attention indexer on top): fp16 20480, int8/fp8 10560, k8v4 8160, q4_0 5760.
The KV window derives per-1k-token costs from these; `Set-StrataKv` / `Set-BasaltKv`
patch the respective configs, then `Restart-BackendForKv` reloads (basalt ~1-4 min).

## Analytics persistence

`modules\analytics.ps1` hooks the end of `Add-Sample` (status.ps1) and appends every
sample to `analytics\basalt-samples-YYYYMMDD.csv` (gitignored; daily roll; newest
**14** files kept — `$Script:AnalyticsKeepFiles`, older pruned at roll-over).
Columns: `ts, mode, model, decode_tps, prefill_tps, acc_pct, hit_pct, ram_used_gib,
ram_total_gib, vram_used_gib, vram_total_gib, gpu_pct, gap_today` (empty cell =
unavailable; UTF-8, invariant number formatting, commas in text cells escaped to
`;`). Charts keep reading the in-memory collections — persistence is purely
additive and a failed write only degrades to a Log-Throttled line. Tray menu:
"Open analytics folder".

## Resilience (2026-12-13)

- Global exception safety-net: Application.ThreadException + AppDomain.UnhandledException
  handlers log (message + stack) and toast; a broken toast can never crash a handler; the
  ThreadException handler does not rethrow.
- Watchdog: the entry script self-spawns ONE persistent hidden modules\watchdog.ps1
  (single instance via 'BasaltWatchdogMutex'); every 5 min it restarts the companion when
  its mutex is free and .exited is absent. register-watchdog.ps1 additionally registers
  the scheduled task 'Basalt Companion Watchdog' (5-min repetition running watchdog -Once)
  as belt-and-braces; registration failure is non-fatal. A deliberate tray Exit writes
  .exited (gitignored) BEFORE the mutex is released; the watchdog then leaves the
  companion down until the next start clears the marker.
- Atomic writes: state.json, basalt_config.json and the Strata launch configs are written
  tmp + Move-Item (same-volume rename, UTF-8 no BOM). A corrupt state.json is copied to
  state.json.bad-<yyyyMMdd-HHmmss> (3 newest kept) before reseeding.
- companion.log rotates at >5 MB. Poll cadence adapts: 2 s while an operation
  (handoff/restart/stop) runs, 10 s idle; status timeout 2 s; nvidia-smi fallback cached
  10 s so fast-poll never spawn-storms.

## Pitfalls

- **WinForms visibility hack is load-bearing.** `Form.Show()` can leave the window
  without `WS_VISIBLE` in this environment; `W32Show` (`IsWindowVisible` /
  `ShowWindow` / `SetWindowPos`) forces the desktop to actually show it. Do not
  "simplify" `Fix-Visibility`.
- **Handoff exit codes lie** (always 0). Read `handoff-result.json`, not `$LASTEXITCODE`.
- **A launcher keeps the server alive.** `run-basalt.ps1` is crash-guarded: Stop
  retries the kill up to 3 times within 150 s, then warns the user to close the
  launcher terminal. Restart likewise starts a launcher itself if none appears in 150 s.
- **Secrets stay out of here.** The tailnet gateway token lives at
  `C:\Basalt\gateway\basalt-token.txt` (NTFS: user + SYSTEM) and belongs to the sister
  repo `D:\_code\basalt-tailnet-gateway` — never copy it into this directory or git.
- Hardcoded paths: `C:\Program Files\PowerShell\7\pwsh.exe`, `C:\Basalt`,
  `%LOCALAPPDATA%\Strata`. This is a single-machine tool, not portable.
- `companion.log` rotates at >5 MB (kept as .1/.2/.3, pruned); `handoff.log` is still
  append-only and small.

## Current status (2026-12-09)

Engine **0.7.3 installed and running** (applied 2026-12-12 ~23:57; pre-update files kept
as `serve.bak-0.7.2` / `docs.bak-0.7.2` / `tools.bak-0.7.2` / `bin\*.exe.bak-0.7.2`;
`data\` untouched — byte-identical to the zip; version zips stored in `C:\Basalt`; full
record in the RUNBOOK's "Upgraded to 0.7.3 on 2026-12-12"). Mode `basalt`; alias holder =
the abliterated pack (models[0], per last-active tracking); both packs' local SHAs match
published; state.json `engine.installed` self-healed to 0.7.3 on the 2026-12-13 restart.
Companion runs from git and autostarts (Run key). The 2026-12-09 kanban chain landed as
`063f994` + `d0c096d` (module split), `bc05851` (analytics CSVs), `9c6f092`
(model-switch debounce); the 2026-12-13 hardening + fidelity pass landed as `bbe5682`
(hardening + watchdog) and `846538d` (fidelity), both verification harnesses committed
alongside.

## Related

- Sister repo: `D:\_code\basalt-tailnet-gateway` — Caddy gateway binding the Tailscale
  IP only (`100.69.92.43:8443`), Bearer-token gated, proxies to loopback 8081.
  Ops recipes in its `docs\runbook.md`; health gauntlet `scripts\verify.ps1`.
- Strata (the other backend): `C:\Users\<user>\Strata` launcher (R/P/K flag menu) +
  `%LOCALAPPDATA%\Strata\launch\*.json` run configs.
- Client side: OpenCode/OpenChamber on `peer-01` reaches this box only through the
  tailnet gateway; local OpenCode uses `opencode.jsonc` provider `basalt` (8081).