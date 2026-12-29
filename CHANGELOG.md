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
- Audit program P1-P8 (2026-12-29, complete - ten commits; the full suite of
  1317 checks across the 14 harnesses stayed green on the final tree): P1 one
  machine-path config
  source (`companion.config.json` + `modules\paths.ps1` + `BASALT_*` env
  overrides; the launchers self-locate); P2 vendored TTS fallback
  (`voice\setup.exe` + SHA256 pin) that fails loudly; P3 the Python dependency
  manifest (`voice\requirements.txt` + `voice\README.md` asset docs); P4 voice
  tool-loop guardrails (confirm-before-act knob - state schema v7 - + the
  `events.jsonl` audit trail + the per-startup sidecar token gate); P5 the ntfy
  trust model documented; P6 the opt-in honest `handoff.ps1 -ExitCode`; P7 MCP
  protocolVersion negotiation + the capped stdin reader; P8 hygiene (count
  reconciliation, this changelog, issue templates, the inline JS extracted
  from both web pages into adjacent .js files, the big-module split).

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
