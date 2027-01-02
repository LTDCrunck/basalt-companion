# Changelog

All notable changes to this project are documented in this file.

The format is inspired by [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html)
where versions are cut. NOTE: this is a single-machine tool - it ships in WAVES
(the internal hardening/feature programs recorded in `AGENTS.md`'s "Current
status"), not in scheduled releases. The wave entries below are those waves;
the authoritative per-wave records (commits, harness counts, decisions) stay in
`AGENTS.md`.

## [Unreleased]

### Added
- Visible, change-aware verification runner (`tests\run-companion-suite.ps1`): a
  top-screen overlay shows the current harness, detailed test focus, step/total,
  check counts, elapsed time and measured ETA; JSON reports and per-harness logs
  are retained under `%TEMP%\basalt-suite-runs`. `-Mode auto` selects from Git
  changes, `-Mode focused -Only 'harness-a,harness-b'` targets exact harnesses, and `-Mode full`
  retains all 14 canonical harnesses. Documentation-only changes need no runtime
  harness; core/unknown changes conservatively escalate. CI uses auto selection
  for push/PR and full mode for manual release verification. The runner has a
  41-check self-test (`tests\test-companion-suite.ps1`).
- **About Basalt Companion...** under the new `Help & about` tray group: a spacious
  four-tab dialog covering live application status, help and quick actions, local data
  locations and retention, network activity, MIT/third-party licenses, and project
  credits. Quick actions remain open as a launchpad and bring their destination
  forward; no tokens, API keys, conversations, screenshots, logs, or session history are exposed.
- Dedicated Basalt Companion application identity and multi-size rounded-hexagon
  icon: `Basalt.Companion` taskbar grouping, crisp 16-256 px icons for companion
  windows, and refined health-coloured tray marks. Icon geometry and window
  wiring are pinned by the fidelity harness (143 checks).

### Changed
- `companion.config.json` is now machine-local (gitignored); the committed
  template is `companion.config.example.json` (copy + edit). A configless
  checkout degrades to the derived `$PSScriptRoot`-relative defaults, which
  match the documented layout (post-v1.1.0 R5).
- Post-v1.1.0 polish round: the verification-suite count claim states its
  counting method + a recount note (R2); the web dashboard is probed over its
  production virtual-host path, `tests\test-web-dashboard-serving.ps1` (R3);
  the STT models' upstream sources are documented in `voice\README.md` §4
  (R4); a comment typo fixed in `mcp-server.ps1` (R1).

### Fixed
- About buttons and external/local links now use explicit WinForms event senders,
  so clicks no longer fail on a null `$sender`. Null callback/target guards are in
  place, and the fidelity harness performs real button/link click regressions.
- About now stays open as a launchpad instead of closing before each action. It is
  never TopMost, and companion target windows explicitly bring themselves forward
  and activate; Event Log and other destinations therefore remain interactive.
- The voice sidecar now resolves the active (or alias-holder) entry through
  `basalt_config.json` to its configured engine alias. A model whose filename
  differs from its alias - currently `Agent Venus` - is therefore no longer
  displaced by the fallback model. Live voice harnesses resolve the current
  model dynamically, and `tests\test_voice_model.py` adds five regression checks
  for alias mapping and fallback behavior.

## [1.1.0] - 2026-12-29

The audit-remediation wave: ten commits closing the P1-P8 audit findings.
Verified by the full suite - 1317 checks, counted as the runtime PASS sum of
the 14 canonical harnesses' RESULT lines on the dev machine (the recount
method lives in AGENTS.md) - all green on the final tree - plus a live
two-way handoff test.

### Added
- One machine-path configuration source: `companion.config.json` +
  `modules\paths.ps1`, with `BASALT_*` environment overrides. Every launcher,
  runner and module self-locates from it - on another machine it is the only
  file to edit.
- Vendored TTS setup fallback (`voice\setup.exe`, SHA256-pinned) that fails
  loudly instead of silently skipping, plus the voice sidecar's Python
  dependency manifest (`voice\requirements.txt` + `voice\README.md`).
- Confirm-before-act for the voice desktop tools: a tray-toggleable knob
  (state schema v7, off by default) that gates the sidecar's tool loop behind
  an explicit user confirmation.
- An `events.jsonl` audit trail of every voice tool invocation (the sidecar
  is a third writer of the file, same rotation contract as the companion).
- Opt-in honest handoff exit code: `handoff.ps1 -ExitCode` (0 on success,
  1 on failure, `rolledBack` included). The default contract - exit 0, the
  result file carries the truth - is unchanged for the companion that polls
  it.
- The wave-history changelog (this file) + GitHub issue templates (bug
  report and feature request forms).

### Changed
- The ntfy alert channel's trust model is documented: the topic NAME is the
  bearer credential (an unauthenticated public ntfy.sh topic), the committed
  `state.json` carries it, the payloads are operational telemetry only, quiet
  hours gate the toasts and not the pushes, and self-hosting means repointing
  the two hardcoded relay lines.
- Both web dashboard pages' inline JavaScript extracted into adjacent `.js`
  files; the voice sidecar serves them as token-exempt static assets (they
  carry no secrets).
- The two largest modules split at their natural seams, no behavior change:
  `modules\tray-voice.ps1` (the PTT hotkey machinery + quick-prompt macros +
  confirm-knob readers) and `modules\worker-gates.ps1` (the resource-gate
  evaluation).

### Security
- The voice sidecar is token-gated per startup: the overlay page receives a
  fresh token via HTML injection; every non-exempt endpoint requires it.
- The MCP stdio server negotiates `protocolVersion` (a proposal is honored
  only from the supported set, preferred `2025-06-18`; anything else gets the
  preferred version) and caps its stdin reader at 8 MiB per line - an
  over-long line is rejected with `-32700` and drained to the next newline,
  so the framing stays aligned.

## [1.0.0] - 2026-12-29

The v1.0.0 tag landed with the suspend/resume wave (below) as the last feature
before it; the repository history before that point is the wave record.

### Added
- Suspend/resume memory switch (`modules\suspend.ps1`, the web dashboard MEMORY
  panel, the tray Server-group item; state schema v6) + the tray menu declutter
  (3 primary actions + 6 named groups) + `tests\test-suspend.ps1`.
- The harness suite moved from the repo root into `tests\` (a three-step root
  resolver keeps every harness runnable from any checkout or a loose copy).

## Earlier waves (summary)

- **2026-12-29** - engine 0.12.0 deployment + the deployment-wave verification
  (the 13-harness suite green, the two-way handoff, the gateway gauntlet;
  deferred 0.12.0 features recorded in the plan).
- **2026-12-28** - the quickwins program (29-item wishlist -> 5 waves): W1
  notification policy (quiet hours + mute, gate-flap damper, stop-aware alerts,
  scheduled one-shot start; state schema v5); W2 the event viewer + crash
  bundles + config history; W3 the daily digest + client-alignment doctor
  checks; W4 the voice PTT hotkey + quick-prompt macros; W5 the MCP stdio
  server (`mcp-server.ps1`) + the ops layer (`modules\ops.ps1`).
- **2026-12-19** - the resource gates (RAM/VRAM/disk hold detection + the
  held-load announcement + the gate window), M12 pre-write config validation,
  M7 the disk-space guard, M11 the binder guard harness.
- **2026-12-16** - the cloud-vs-local cost comparison (the curated model table
  + the GPU-energy integration + the dashboard panel).
- **2026-12-15** - the floating voice companion (the Python sidecar + the
  WebView2 overlay; ov2: page-driven drag + circle mode + tool-status chip;
  ov3: vision tools + screenshot thumbnails + the tactile native drag).
- **2026-12-14** - tailnet gateway awareness waves A + B (the composite
  remote-access verdict, the ~60 s worker probe, the restart/rotate actions,
  access-log analytics, peer visibility, the enable/disable seam, the gateway
  alert latch, the handoff remote-in-flight heuristic).
- **2026-12-13** - the MoSCoW hardening waves 1-6 (state schema versioning +
  daily snapshots, the CI workflow, the worker contract harness, M12+M7, M5
  structured events + M10 the GPU thermal probe, M8 handoff milestone
  telemetry + M3 escalating alerts, M9 the doctor) + the UI-thread split (the
  worker pipeline) + the web dashboard (WebView2 + classic fallback) + the
  dashboard geometry preservation.
- **2026-12-09 and earlier** - the initial import, the module split, the
  kanban-chain commits (the model-switch debounce, the analytics CSVs).
