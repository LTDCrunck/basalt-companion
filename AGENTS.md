# AGENTS.md — basalt companion

Tray companion + live dashboard for this machine's local model server (`<machine>`,
64 GB RAM / RTX 5070 Ti). It watches whichever backend currently owns **port 8081**
(basalt or a Strata handoff), offers model + KV-cache switching from the tray menu,
checks GitHub/Hugging Face for engine and model-pack updates, and orchestrates the
**handoff** between backends — because only one model server fits this RAM/VRAM at a
time. Zero external dependencies: PowerShell 7 + WinForms; a small entry script plus
dot-sourced modules under `modules\` (see Layout). The optional web dashboard uses a
vendored WebView2 SDK under `lib\webview2\` (MIT; see its README) — still nothing to
install, and the classic GDI+ dashboard remains the full-featured fallback.

## Layout

```
basalt-companion.ps1   entry point ONLY (232 lines): -ShowDashboard param, -STA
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
  paths.ps1            the ONE machine-path config source (audit P1, 2026-12-29):
                       companion.config.example.json (the live file is gitignored -
                       R5) + BASALT_* env overrides -> $PSScriptRoot-relative
                       defaults. Dot-sourced FIRST in the
                       entry script; Initialize-CompanionPaths projects
                       $CompanionDir/$BasaltDir/$PwshExe/$Gateway*/$StrataLaunchDir/
                       $HoEngineLog/$CrashReportDir/$EngineCacheRoot/$TtsSetupExe/
                       ... into scope. ONE load-time side effect:
                       $script:CompanionPathDefaults (the only place the
                       historical literals live). The standalone runners
                       (handoff/watchdog/doctor/register-watchdog) and the
                       guarded mirrors (gateway/ops/tray/crash-report) read the
                       same source; pre-set $script: variables still win (the
                       harness stub seam). The .vbs/.cmd launchers self-locate
                       from their own folder instead.
  logging.ps1          CLog/Log-Throttled + startup log line + >5 MB rotation
                       (companion.log.1/.2/.3) (29)
  state.ps1            palette (fidelity-refined, additive chip/border keys), atomic
                       state.json load/save (.bad copies on corrupt, pruned to 3),
                       schema versioning (M4: schema versioning - Migrate-State +
                       Test-StateSchema; currently v7 - v4 adds engine.lastRemindAt,
                       v5 the notifications+voice blocks, v6 the suspend block,
                       v7 voice.confirmActions (2026-12-29, audit P4);
                       JSON that parses but breaks the schema
                       routes through .bad + reseed) + daily snapshots
                       (state.json.daily-<yyyyMMdd>, 7 kept), all $script: runtime
                       vars (128)
  analytics.ps1        CSV sample persistence: daily analytics\ files, 14-day
                       retention; hooks Add-Sample (57)
  process-tree.ps1     serve-tree/launcher process discovery + stop/start (60)
  disk.ps1             M7 disk-space guard (2026-12-13 wave 3): Get-FreeDiskGiB +
                       Confirm-DiskSpace confirm-gate ($script:DiskGuardMinGiB = 10,
                       overrideable; the prompt is its own stubbable function) in
                       front of Start-Handoff / Restart-BasaltForConfig / the tray
                       Start+Restart handlers; the op-watch follow-through
                       Start-Launcher is deliberately NOT gated (no double dialogs).
                       Resource gates (2026-12-19): a fired prompt marks the Ctl
                       ('diskGate') so the worker's gate evaluation announces it
                       like the RAM/VRAM gates (the prompt itself is unchanged)
  events.ps1           M5 structured event log (2026-12-13 wave 4): Write-Event
                       appends one JSON object per line to events.jsonl (gitignored,
                       >5 MB rotation like companion.log). Written by BOTH the UI
                       process and the worker pipeline. Handoff episodes carry ONE
                       correlation GUID (handoff.start -> handoff.result/stuck);
                       health.transition/health.burst, model.switch, disk.guard,
                       config.reject and the Wave A gateway events (gateway.down/
                       up, tailnet.ip-changed, gateway.restart*) are recorded too
                        voice.start/stop/up/down + voice.overlay ride it as well;
                        audit P4 (2026-12-29) adds TWO more: the voice sidecar
                        appends voice.tool lines DIRECTLY (voice\server.py
                        write_voice_event - the third writer of the file, same
                        contract incl. the rotation chain; best-effort), and the
                        tray's confirm toggle records voice.confirm.
   gateway.ps1          tailnet/gateway awareness (Wave A G1+G6, 2026-12-14): the
                       composite remote-access verdict. Get-GatewayStatus([bool]
                       $backendOk) folds caddy-up (a listener on the Caddyfile's
                       bind port - parsed LIVE, the repo owns the config), bind
                       scope, tailscale state + IP-drift, the token file + ACL and
                       the 401/200 gauntlet into ONE verdict (working/degraded/
                       down/off) - see the tailnet gateway awareness section. Zero
                       load-time side effects (the disk.ps1 pattern); the worker
                       dot-sources it and owns the blocking ~60 s probe. Wave B:
                       Get-TailscalePeers/ConvertFrom-TailscaleStatusPeers (S2 peer
                       visibility - .Peer is keyed by public key, enumerate
                       .PSObject.Properties) + $script:GatewayWanted (the S4 toggle
                       target, initialised $true at load)
  notify.ps1           notification policy (quickwins W1, 2026-12-28): the pure
                       layer between "something happened" and "the user is
                       disturbed" - Get-NotifyPolicy (normalized knobs),
                       Test-QuietNow (midnight-wrap quiet window + the
                       mute-until marker), Test-NotifyQuiet (the single UI
                       consumption helper), Test-GateAnnounce (the gate-flap
                       damper decision: hold >= gateMinHoldSec + cooldown since
                       the same gate's last release). Zero load-time side
                       effects; dot-sourced by the UI chain AND the worker.
                       Only the ANNOUNCE edge is damped - gate states, health
                       reasons and gate.hold/release events stay exact.
  log-viewer.ps1       visibility & safety (quickwins W2, 2026-12-28; AAA UX
                       rebuild 2026-12-29): Show-EventViewer - read-only
                       events.jsonl ANALYSIS window: owner-drawn columned grid
                       (time/source/class/event/corr/detail; header-click sort;
                       severity edge-bars + striped rows; amber selection),
                       resizable with a SPLITTER to a large word-wrapped
                       pretty-JSON detail pane + a human-readable header line,
                       source/class/within(15m-7d)/search/corr filters,
                       Ctrl+C / double-click copy, in-place rows keyed
                       ts|seq|source WITH newest-first order restore (the old
                       fill appended new events to the BOTTOM). Owner-draw args
                       on this build are DrawListViewItemEventArgs (.Item/
                       .ItemIndex) - the classic .Index comes back $null.
                       Perf (2026-12-29, the live freeze + refresh-error fix):
                       stat-keyed tail cache (live list + keyset; appends are
                       O(new rows)) with an incremental append parse (cache.len
                       always sits at a line-start), key dedupe (the live file
                       carries double-appended lines - duplicate keys made the
                       reorder index math run ahead of the list: the
                       'refresh failed: Insert index' error), reference-
                       equality cell skip, early-skip tick when file + filters
                       are unchanged, default time-desc view skips the
                       redundant Sort pass, guarded move-misplaced reorder
                       (the old detach/re-add threw 'item in more than one
                       place'), first fill rides SHOWN so the window opens
                       instantly. Live file: idle tick ~3 ms, change tick
                       ~200 ms, scroll 2 ms. Tray item.
  crash-report.ps1     same wave: New-CrashBundle - 8-member zip in
                       C:\Basalt\crash-reports (keep 10) via a hidden runner
                       (doctor summary.txt), crash-bundle-result.json +
                       crash.bundle[.result/.stuck] events under one corr.
  ops.ps1              the MCP ops layer (quickwins W5, 2026-12-28): probe-based
                       read/write verbs shared by mcp-server.ps1 and (later) the
                       voice proxy. Self-contained mirrors of the house
                       primitives (OpsLog, Write-OpsEvent with source='mcp',
                       kill-order filters, M12-equivalent shape assert, config
                       snapshot mirror); state.json writes mtime-retried because
                       a THIRD process must not blindly Save-State over the
                       UI's. Zero load-time side effects.
                       P7 (audit, 2026-12-29) hardens mcp-server.ps1 itself:
                       initialize NEGOTIATES the protocolVersion (a proposal is
                       honored only from the 2024-11-05/2025-03-26/2025-06-18
                       set; anything else or nothing gets the preferred
                       2025-06-18 - the old code echoed ANY string) and the
                       stdin reader is capped at ~8 MiB/line (over-long line =
                       -32700 + drain to the next LF, framing stays aligned).
  config-history.ps1   same wave: Copy-ConfigSnapshot before every basalt_config
                       write (hook inside each writer beside its M12 validators;
                       trigger-note taxonomy kv-apply/model-switch/last-active/
                       restart/handoff-to-basalt/alias-swap/restore), diff +
                       guarded verbatim restore, config-history\ keep 20,
                       config.backup/config.restore events.
  cost.ps1             cloud-vs-local cost comparison (2026-12-16): the curated
                        hosted-agentic-model table ($script:CloudModels - 8 rows across
                        OpenAI/Anthropic/Google/xAI, benchmark citations + as-of dates,
                        December 2026 pricing pages; refresh = EDIT THIS TABLE) + the
                        assumption defaults ($script:CostDefaults: kwhRateEur 0.34 NL
                        all-in Dec 2026, fxUsdEur 0.85, dailyTokensM 20, mixInShare
                        0.85, systemBaselineW 0) + the PURE functions
                        Get-CostSettings/Get-CloudDailyCost/Get-GpuEnergyFromSamples/
                        Get-CostComparison/Get-CostHeadTxt/Get-CostAggField. Zero
                        load-time side effects; dot-sourced by the UI AND the worker
                        (the worker only uses Get-GpuEnergyFromSamples for the daily
                        GPU-energy integration). See the cost-comparison section.
  dashboard-geom.ps1   dashboard window size+place preservation (final feature,
                       2026-12-13): state.json's dashboardGeom record per window
                       (wv2/classic, M4-migrated to $null); Register-DashboardGeomSave
                       debounces LocationChanged/SizeChanged into ONE Save-State
                       (Control has NO MoveEnd event); window creation restores via
                       Restore-DashboardGeom with a virtual-screen sanity check - an
                       insane record (monitor change) is ignored, the window centers
  status.ps1           UI-side projection ONLY since the 2026-12-13 UI-thread split:
                       Update-FromSnapshot applies the worker snapshot to the display
                       state (the only writer of it, incl. $script:gatewayState from
                       the snapshot's 'gateway' field - $null until the worker's
                       first ~60 s probe; Wave B adds $script:gatewayAccess /
                       gatewayPeers / gatewayAlert from their snapshot fields -
                       projection only, the S5 toast lives in timers.ps1). Resource
                       gates (2026-12-19): $script:gateState from the snapshot's
                       'gates' field (each cell $null = inactive) + the announce edge
                       ($snap.gateAnnounce) toasts + auto-opens the gate window
                       (modules\gate-window.ps1) once per episode (burst pattern);
                       Set-Mode + formatters (110)
  updates.ps1          GitHub engine + Hugging Face pack update checks (50)
  worker-host.ps1      Start-Worker / Read-WorkerSnapshots / Test-Worker (respawn
                       with 30 s backoff) / Request-WorkerPoll / Stop-Worker: owns
                       the background [powershell] pipeline running worker.ps1
  worker.ps1           NOT dot-sourced - the pipeline script body itself (spawned by
                       worker-host via AddScript '& $cfg.WorkerScript -Ctl -Queue -Cfg').
                       P8d split (audit, 2026-12-29): the resource-gate
                       evaluation (the 2026-12-19 section: the detectors +
                       the announcement edges + the holder summaries) lives
                       in modules\worker-gates.ps1 - the worker dot-sources
                       it with its other shared modules.
                       Owns ALL blocking I/O: /v1/status (2 s timeout), nvidia-smi/CIM
                       fallback, run-log + engine.log tailing (gap/RAM/expert-hit
                       parsing), Add-Sample + analytics CSV writes, recency-weighted
                       Get-HealthNew + one-toast-per-episode Get-BurstMessage, serve/
                       launcher counts, daily CSV aggregates; publishes FULL-STATE
                       snapshots (seq'd, queue cleared if the UI stops draining >40)
                       through a ConcurrentQueue; Ctl keys: mode/op/cancel/pollNow
                       (+ the 'diskGate' prompt marker disk.ps1 sets, 2026-12-19).
                       Engine-log cache root is a $Cfg seam since M1 (EngineCacheRoot,
                       defaults to ~/.cache/basalt) so the contract harness can stub
                       discovery; strata serve-line acc = accepted/of (the pre-M1 code
                       read a 6th nonexistent $Matches group -> Infinity). M10: GPU
                       thermal/power probe (nvidia-smi, 10 s cache, failures cached)
                       rides every sample + snapshot; M5: Write-Event -> events.jsonl
                       (worker.start/stop, health transitions, bursts); M3: the
                       escalation engine (Invoke-AlertCheck) - a sustained non-green
                       level fires ONE alert episode per $AlertRealertMin (RED >5 min
                       per the 2026-12-13 user decision - the yellow knob ships off),
                       suppressed while an op runs; alert.fire event + ntfy POST when
                       $Cfg.AlertNtfyTopic is set + the snapshot's alert field carries
                       the toast message (the burst edge pattern). Wave A (G1+G6):
                       Invoke-GatewayProbe on a ~60 s slow cadence (first ~15 s in;
                       the 2 s fast path never waits on it) - the worker dot-sources
                       gateway.ps1 and rides the result on every snapshot as
                       'gateway'; gateway.down/up + tailnet.ip-changed events on the
                       burst edge; the gateway path constants arrive via the $Cfg
                       seam (ContainsKey-guarded). Wave B: the same ~60 s cadence
                       also tails the gateway access.log (S1 -> snapshot
                       'gatewayAccess', the remoteInFlight S6 heuristic), probes
                       tailscale peers (S2 -> 'gatewayPeers'), runs the independent
                       gateway-alert latch (S5 -> 'gatewayAlert',
                       GatewayAlertSustainMin default 5.0) and Sync-GatewayWanted
                       reads $Ctl['gatewayWanted'] before every probe (the S4
                       UI->worker seam - separate runspaces). Resource gates
                       (2026-12-19): Invoke-GateCheck runs EVERY tick and
                       evaluates the three gates - ramGate tails the newest
                       launcher transcript (logs\launcher-*-pid*.log) for the
                       "waiting for RAM" lines (25 s freshness; a
                       launcher-up/serve-start epoch pair in the run-log drives
                       a state fallback when the transcript is unavailable),
                       vramGate compares free VRAM to the model's need
                       (min-free-vram-mib when set, else the 6144 MiB floor; a
                       GpuBusy log line enriches best-effort), diskGate reads
                       the disk.ps1 threshold + the Ctl prompt marker or a
                       launcher start-up. Each gate rides the snapshots as
                       'gates'; the announce edge rides 'gateAnnounce' ONCE per
                       episode (the burst pattern) + a gate.hold/gate.release
                       event; the active gates join the health reasons
                       (Add-GateReasons). The worker dot-sources disk.ps1 for
                       the threshold + Get-FreeDiskGiB.
  dashboard.ps1        classic WinForms dashboard window: cached-bitmap charts
                       (Catmull-Rom splines, gradient fills, gridlines, hover callouts;
                       palette-cached pens/brushes/fonts - callers must NOT dispose
                       them), today 15-min-binned two-lane timeline, status chip
                       (+healthWhy tooltip), rounded panels, visibility watchdog
  dashboard-wv2.ps1    WebView2 host + the Show-Dashboard dispatcher: prefers the web
                       dashboard, falls back to Show-ClassicDashboard. Init is a 200 ms
                       Forms-timer state machine (never .Wait() the Task chain on the
                       STA thread) with a 30 s timeout -> classic; Push-Wv2State posts
                       full state JSON incl. the Wave A 'gateway' field + the Wave B
                       gatewayAccess/gatewayPeers/gatewayAlert fields (see
                       web\CONTRACT.md + the 2026-12-29 'suspend' field);
                       page->host cmd channel:
                       openWeb/openAnalytics/openEngineLog/openRunLog/refresh/
                       restartGateway (+ the Wave B rotation/remote-toggle cmds
                       + toggleSuspend)
   voice-service.ps1    floating voice companion lifecycle (2026-12-15): spawn /
                        adopt / health-probe / respawn / stop the voice sidecar
                        (voice\server.py, port 8378) in the worker-host pattern -
                        a healthy listener on the port is ADOPTED (no double
                        spawn after a companion crash), a dead one is killed;
                        the BLOCKING probing rides modules\voice-health.ps1 (own
                        runspace); the UI poll tick only reads the shared
                        ConcurrentDictionary + drives a 30 s respawn backoff;
                        events voice.start/voice.stop (UI) + voice.up/voice.down
                        (transition edges; the 'starting' phase is not a down
                        episode)
   voice-overlay.ps1    the floating assistant window: frameless topmost
                        WebView2 (web\voice\index.html served by the sidecar on
                        http://127.0.0.1:8378/), 400x600, rounded-corner region
                        via Set-VoiceOvRegion (the same helper re-clips to the
                        150x230 capsule r=40 for circle mode; the old Region is
                        disposed - GDI handles), PAGE-driven drag via cmd
                        moveBy (the WinForms mouse handlers can't fire over
                        the Chromium child HWND - they stay as a harmless
                        border fallback, sender-resolved - the closure trap),
                        geometry persistence under dashboardGeom.voice with
                        Attach-VoiceOvGeomGuard (the record stays EXPANDED-
                        sized while minified - Get-DashboardGeom rejects
                        w<200; default place: bottom-right of the primary via
                        GetSystemMetrics - NOT Screen.PrimaryScreen, which
                        returns null on this box's pwsh/.NET build),
                        PermissionRequested->Allow (mic), health-gated navigate
                        (20 s bound), page->host cmds hide/togglePin/moveBy/
                        minify/restore + {type:"mode"} echoes. Close = HIDE;
                        disposal order: the WebView2 CONTROL is disposed BEFORE
                        the form (the exit-time 'invalid COM object' hazard).
                        Show-VoiceOverlay.
   voice-health.ps1     NOT dot-sourced: the sidecar health probe loop (spawned
                        by voice-service.ps1 like worker.ps1 is spawned by
                        worker-host.ps1): ~4 s cadence, GET /health (2 s
                        timeout), publishes up/detail/engineModel/fails into the
                        shared dictionary; never spawns/kills (the UI module
                        owns the process handle)
  suspend.ps1          the suspend/resume memory switch (2026-12-29):
                       Start-Suspend records what is running (state.json's
                       suspend block, schema v6: mode, engine/voice/overlay
                       presence, the intentional-stop marker state, the reclaim
                       accounting), sets the intentional-stop marker (the
                       EXISTING alert-suppression seam), drains in-flight work
                       up to 4 s, stops the voice sidecar + the engine
                       (launcher first, then the tree - or the Strata roots) and
                       reclaims their RAM/VRAM; Resume-Suspend restores the
                       recorded last state through the normal start paths
                       (Invoke-StartServer / the strata handoff; the recorded
                       voice/overlay presence the way it was). The surfaces:
                       the web dashboard's MEMORY panel (cmd toggleSuspend) +
                       the tray Server-group item. The timers' stop-completion
                       toast routes through Test-SuspendActive. Zero load-time
                       side effects (the disk.ps1 pattern)
  web\                 index.html + dashboard.js self-contained web dashboard (served
                       via virtual host app.basalt.local -> this folder; folder-scope
                       only, no host filesystem exposure; dashboard.js = the page
                       script extracted from the inline block by audit P8c,
                       2026-12-29); CONTRACT.md documents the host<->page protocol;
                       ?mock=1 previews standalone
   web\voice\           the floating voice companion overlay page (index.html +
                        overlay.js - the script extracted from the inline block
                        by audit P8c, 2026-12-29; the sidecar token-exempts
                        static assets so the <script src> loads). A slimmed
                        descendant of the Voice Playroom v16 page:
                        AEC reference subtraction, soft AGC, VAD, streaming-STT
                        chunks, clamped sentence-TTS scheduling, barge-in) + the
                        VU meter + the pulsing cyberpunk globe + the conversation
                        transcript. ov2 (2026-12-15): page-driven drag (moveBy),
                        circle/minified mode (150x230 capsule, VU ring, persisted
                        flag) + the tool-status chip ({type:"tool"} events).
                        ov3 (2026-12-15): the vision tool chip labels + the
                        {type:"screenshot"} turn-local thumbnails + the tactile
                        native drag (setDragMask + startDrag).
                        Served BY the sidecar (http://127.0.0.1:8378/),
                        NOT by the virtual host. CONTRACT.md = the page<->sidecar
                        <->host contract (endpoints, cmd channel, WebView2
                        requirements, resource budget).
   voice\               the voice sidecar (server.py - resident stdlib
                        http.server on 127.0.0.1:8378: /stt-stream Nemotron
                        streaming, /stt Parakeet fallback, /tts resident
                        kokoro-sapi workers, /llm-stream SSE proxy to the engine
                        on 8081 with the model resolved from /v1/models +
                        state.json (never hardcoded), /screen-context future
                        hook, /health, /voices, /client-log) + sessions.py (the
                        OpenChamber memory store: read-only FTS5/LIKE search,
                        recent list, transcripts - 2026-12-15 backend agent;
                        /sessions/* endpoints + the /llm-stream {type:"tool"}
                        SSE events ride on it) + screens.py (ov3 vision
                        backend - 2026-12-15 backend agent: focus-free
                        PrintWindow/BitBlt capture of a voice-resolved target +
                        window enumeration/activation; look_at_screen rounds
                        emit {type:"screenshot"} display thumbnails) +
                        selftest.py (the TTS->STT
                        closed loop used by the verify harness) +
                        voice-service.log (the sidecar's stdout, rotated at
                        >2 MB) + _tts-cache\ (gitignored)
   models\stt\          STT model HARDLINKS (same C: volume as the playroom
                        session - zero extra disk, gitignored): the Nemotron 3.5
                        streaming int8 model + the Parakeet TDT v3 int8 model
  models.ps1           model-selector tables + Basalt/Strata selection logic +
                       60 s model-switch debounce ($ModelSwitchCooldownSec) (305)
  kv.ps1               KV presets, config writers (atomic; M12 pre-write validation:
                       Test-KvPresetInputs + Assert-BasaltConfigShape /
                       Assert-StrataConfigShape throw BEFORE the write - the file
                       stays untouched on rejection), fine-tune window (251)
  handoff-ui.ps1       handoff result tail, Start-Handoff, base-config lookup; M8:
                       Get-HoPhase/Get-HoOpInfo parse handoff.log's tagged MILESTONE/
                       PROGRESS lines (episode boundary = the "=== handoff" header)
                       into phase + elapsed + the usual-duration note for the
                       op-watch surfaces; Start-Handoff passes -Corr to the runner.
                       Wave B S6: the op-watch surfaces the remote/local in-flight
                       split during a handoff (the remoteInFlight heuristic; $null =
                       unknown -> total in_flight + the remoteToday context)
  gate-window.ps1       the resource gate window (2026-12-19): Show-GateWindow -
                       what is consuming the blocked resource (top-10 RAM by
                       working set / GPU holders via nvidia-smi / disk headroom)
                       + the End buttons to free it (taskkill; Basalt's own
                       serve/launcher processes are marked + confirmed first -
                       the engine you wait on must not die by accident) + Open
                       Task Manager + Close; ADAPTS to the blocking gate (the
                       worker's gate states ride $script:gateState - the holding
                       panel goes amber); live 4 s refresh while open; the same
                       window the gate announcement auto-opens AND the tray's
                       permanent 'Memory and resource usage...' item. On Windows
                       (WDDM) NVML reports the GPU-holding PIDs but NOT per-
                       process amounts - the panel says so. Zero load-time side
                       effects beyond one mirrored constant; functions only.
  about.ps1            the read-only About Basalt Companion dialog (dot-sourced before
                        tray.ps1): four tabs - Overview (live state/build/paths), Support
                        (quick actions + docs/community), Privacy & data (network, local
                        files, retention, sharing caution), Legal & credits (MIT, bundled
                        notices, projects). Release comes from CHANGELOG.md; build from
                        git describe. Actions leave About open as a launchpad; the
                        selected companion function/link brings its destination forward.
                        No token, API-key, conversation, screenshot, log, or session reads.
                        The fidelity harness pins tab contents, visible Overview values/
                        locations, paths, wiring, real clicks, launchpad/target z-order, and disposal.
  tray.ps1             tray icon (multi-size ICO), toast (WinRT via a hidden 5.1
                       subprocess, FIRE-AND-FORGET since 2026-12-13 - no WaitForExit
                       on the UI thread; balloon fallback only if the spawn itself
                       fails). Context menu (2026-12-29 declutter - the user
                       report "very crowded and noisy"): THREE primary actions
                       (Open dashboard / Voice companion / Memory and resource
                       usage...) + SEVEN named groups - Server (start/restart/stop
                       + the suspend/resume item + Schedule start + Handoff +
                       Models + KV cache + the classic dashboard + the engine
                       web UI), Voice (hide overlay / service state / PTT key /
                       quick prompts), Remote access (verdict / restart /
                       on-off / rotate token), Notifications (quiet hours /
                       mute), Files & logs (event log / run-log / engine log /
                       config / analytics / RUNBOOK), Health & repair
                       (Companion health / doctor / crash bundle / config
                       history / updates / GitHub), Help & about (About Basalt
                        Companion...) - then the gap status line
                       + Exit. Every item keeps its handler + $script:mi*
                       projection; only the placement changed. The fidelity
                       harness (section 10) + test-suspend.ps1 (section E) pin
                       the structure. Set-TrayText (here) and the poll tick's
                       tray.Icon assignment (timers.ps1) assign ONLY on change -
                       the per-tick churn closed the open context menu
                       (2026-12-21 fix); runs Rebuild-Menu at load, so it
                       must follow models/kv/updates/handoff-ui/gate-window
                       P8d split (audit, 2026-12-29): the voice PTT hotkey
                       machinery + the quick-prompt macros + the confirm-knob
                       readers live in modules\tray-voice.ps1 - the entry
                       dot-sources it BEFORE this module (the menu build reads
                       its state + knob readers at load time).
  timers.ps1           the UI tick: a 2 s pollTimer drains the worker queue (newest
                       snapshot wins), applies it (Update-FromSnapshot), updates tray/
                       head/menus and pushes to the web dashboard; a 1 s draw timer only
                       runs Fix-Visibility; update/first-check timers unchanged. Wave
                       A: the poll-tick also watches gateway-restart-result.json (the
                       G4 hidden runner's output; toast + gateway.restart.result/
                       .stuck events, 3-min stuck bound - NOT op-gated, a gateway
                       restart is a different failure domain) and toasts one per
                       remote-access verdict TRANSITION. Wave B: it also watches
                       gateway-rotate-result.json (the S3 rotation runner) and is
                       the ONLY S5 toast site (one per $script:gatewayAlert episode;
                       status.ps1 projects only). All handlers individually
                       try/caught; NO I/O on the UI thread.
  watchdog.ps1         NOT dot-sourced: standalone restart watchdog (persistent
                       self-spawned loop + -Once for the scheduled task); .exited
                       honoured; BasaltWatchdogMutex single-instance (81)
handoff.ps1            hidden runner: drain -> stop backend -> wait RAM/VRAM/port
                       -> start other backend -> verify -> result JSON. M8: tagged
                       MILESTONE lines per phase boundary, mirrored into the result
                       JSON (milestones[]), optional -Corr GUID -> handoff.milestone
                       events, and a hidden progress pump (PROGRESS lines / 60 s)
                       during the blocking engine loads. P6 (audit, 2026-12-29): an
                       optional -ExitCode switch makes the PROCESS exit code honest
                       (0 on ok, 1 on ok=false); default stays "exit 0, the result
                       file carries the truth" for the companion that polls it
tests\test-handoff.ps1  live two-way handoff test (ToStrata -> alias checks -> ToBasalt);
                       never touches the companion process; M8: each phase passes a
                       -Corr GUID + asserts the milestone events/result mirror
                       P6: each phase passes -ExitCode + asserts the honest code
doctor.ps1             M9 self-diagnostic (2026-12-13 wave 6): one read-only command
                       bundling engine/port 8081, companion+worker liveness, state
                       schema sanity (M4), config validation (the M12 validators on
                       the real files), disk headroom (M7), analytics CSV consistency,
                       log sizes, the Wave A G5 gateway/tailnet checks (bind scope,
                       401/200 probes, token+ACL, tailscale/IP-drift, startup-log
                       errors - gateway-down ALONE is DEGRADED/exit 1, never DOWN/
                       exit 2) and the WebView2 probe (absorbs test-webview2-probe).
                       Exit code = health: 0 healthy / 1 degraded / 2 down. Tray menu
                       'Run doctor' spawns it -NoExit. -Dir/-BasaltDir/-StrataLaunchDir/
                       -MinDiskGiB/-GatewayRepoDir params exist for the harness's
                       stub trees.
tests\test-webview2-probe.ps1 standalone check that lib\webview2\ loads + the Edge WebView2
                       runtime registry key is present (run before debugging wv2 issues;
                       doctor.ps1 absorbs these checks)
 tests\test-webview2-mic-probe.ps1 standalone proof that getUserMedia +
                        AudioContext + ScriptProcessorNode work INSIDE the
                        vendored WebView2 runtime (secure-context +
                        PermissionRequested findings; 2026-12-15)
 tests\test-voice-overlay-window.ps1 standalone probe of the overlay window via the
                          REAL modules (frameless/topmost/size/page-load/
                          geometry-persist/events/win32-visible + ov2:
                          moveBy/minify/restore + the capsule region + the
                          circle-mode page self-diag + the geometry guard +
                          the reload persistence + the event shapes + the
                          tool chip - simulated SSE and a real /llm-stream
                          end-to-end); runs inside verify-companion-voice.ps1
lib\webview2\          vendored Microsoft.Web.WebView2 managed DLLs + WebView2Loader.dll
                       (README.txt has version + SHA256; Loader resolves via $env:PATH
                       prepended by dashboard-wv2.ps1 - DllImport probes PATH)
register-watchdog.ps1  idempotent registration of the 'Basalt Companion Watchdog'
                       scheduled task (5-min repetition, watchdog -Once) - the task
                       runs wscript.exe against watchdog-hidden.vbs (re-written on
                       every registration), NOT pwsh.exe directly: an Interactive
                       task running a console app pops a ~1 s terminal window into
                       the user's session every 5 minutes; wscript is a non-console
                       host and the vbs starts pwsh hidden from birth (same pattern
                       as start-hidden.vbs)
watchdog-hidden.vbs    the hidden launcher above (register-watchdog.ps1 re-writes
                       it; committing it keeps a loose checkout whole)
tests\              the verification harness suite (2026-12-29: moved from the repo
                       root into tests\): verify-companion-robustness / -fidelity /
                       -binder / -worker / -doctor / -gateway / -voice / -cost plus
                       test-gate-window / test-notify-policy / test-visibility /
                       test-mcp-server / test-digest-page / test-suspend
                       tests\run-companion-suite.ps1 is the central full/focused runner: a top-screen
                        overlay shows current harness, detailed focus, step/total,
                        checks, elapsed and measured ETA; JSON reports + logs land
                        in %TEMP%\basalt-suite-runs. suite.ps1 + suite.manifest.json
                        hold pure selection/timing data. Mode auto uses Git changes;
                        focused -Only is the agent inner loop; full is the release
                        gate. Docs-only changes select no runtime harness; core/
                        unmapped paths escalate. test-companion-suite.ps1 is the
                        standalone 41-check runner self-test (not part of the 14).
                        the canonical harnesses (audit P1-P8 baseline 574 on
                       2026-12-29; current 2027-01-02: robustness 113 + fidelity
                       143 + binder 7 + worker 112 + doctor 45 + gateway 161 +
                       cost 65 = 646)
                       + the gate probe (50) + the notify policy probe (110) +
                       the visibility probe (138) + the mcp probe (134) + the
                       digest page probe (21) + voice 205 + the suspend probe
                       (93) = 1397 across 14 harnesses (the historical per-wave
                       "suite now N" records below stay as they were written);
                       Counting method (post-v1.1.0 R2, updated 2027-01-02): 1397
                       is the RUNTIME PASS sum of the 14 harnesses' RESULT lines
                       on the dev machine (previous 1392 baseline + three fidelity
                       launchpad fidelity checks + two Event Viewer focus checks; recount:
                       run each harness, sum its RESULT line);
                       a static grep of Check/Assert call-sites is a
                       DIFFERENT, higher metric (~1.4k across the 17 files
                       carrying checks - some checks sit behind
                       environment/machine-ready gates and loops, and the
                       standalone probes - test-handoff, test-voice-sessions,
                       test-voice-vision, test-webview2-*,
                       test-web-dashboard-serving - are not part of the 14);
                       $PSScriptRoot-based paths with a fixed-path
                       fallback (run from any checkout or a loose copy - both
                       directions verified); fidelity renders PNGs into
                       %TEMP%\opencode. The binder harness (M11) pins the compiled-
                       handler workaround patterns - see Pitfalls; run it after any
                       pwsh update. The worker harness (M1+M6) dot-sources the real
                       worker.ps1 (cancel pre-set) and pins the log-parsing contracts
                       + health/burst/alert goldens against fixtures recorded from
                       engine 0.7.3. The gate probe (2026-12-19) does the same for
                       the resource gates: transcript-tail RAM episodes + edges,
                       the launcher/serve-start fallback, the VRAM comparison, the
                       disk Ctl marker, the health reasons, the gate.hold/
                       release events, the full module chain and the window itself
                       (open/refresh/End-path/close, headless). The doctor harness
                       (M9) builds stub trees in
                       %TEMP% and runs doctor.ps1 against them (valid tree /
                       duplicate-model config / corrupt state.json), pinning the
                       exit-code contract + the read-only guarantee; Wave A added
                       the gateway scenarios (gateway-down alone = DEGRADED).
                       The gateway harness (Wave A + B) stubs the caddy/tailscale/probe
                       results and pins the composite-verdict truth table, Caddyfile
                       bind parsing, IP-drift detection and token redaction; Wave B
                       added access-log parsing, peer-status parsing (+ the empty-peer
                       trap), alert gating and the S4 Ctl->verdict-'off' seam.
                       The suspend probe (2026-12-29) pins the schema v6
                       migration + the Get-SuspendInfo normalization + the
                       Start/Resume op contracts against a stubbed kill/start
                       surface + the menu declutter structure + the source
                       contracts (headless, CI-eligible).
.github\workflows\verify.yml
                       CI gate: change-aware runner on push/PR; manual dispatch runs the full 14-harness
                       gate + runner self-test; windows-latest because the harnesses are WinForms/STA.
                       the repo HAS a remote (github.com/LTDCrunck/
                       basalt-companion, 2026-12-29); push/PR CI uses tests\run-companion-suite.ps1 -Mode auto.
                       Local visible/focused commands are documented in README.md and the Verification wiki.
.github\ISSUE_TEMPLATE\
                       bug report + feature request forms + config.yml (audit
                       P8b, 2026-12-29: blank issues off, the wiki + this file
                       linked as contact links; the forms ask for the doctor
                       result + the environment block this single-machine tool
                       needs)
CHANGELOG.md           the wave-history changelog (audit P8b, 2026-12-29):
                       Keep-a-Changelog style adapted to this repo's wave-based
                       shipping; the authoritative per-wave records stay in the
                       Current status section below
start-hidden.vbs       hidden start: self-locating (audit P1) - runs THIS file's
                       folder\basalt-companion.ps1 via pwsh.exe (PATH); no absolute path is baked in
companion.config.json  the ONE machine-path config source (audit P1, 2026-12-29;
                       R5 example-file pattern: GITIGNORED - machine-local; the
                       committed template is companion.config.example.json):
                       basaltDir/pwshExe/gatewayRepoDir/gatewayDir/tailscaleExe/
                       crashReportDir/strataHome/engineCacheRoot/openCodeJson/
                       ttsSetupExe (empty = auto-derived; BASALT_* env overrides
                       win). On another machine: copy the example over this file
                       and edit it - the only edit - or run configless (the
                       derived defaults match the documented layout) - resolved
                       by modules\paths.ps1
state.json             committed state: schemaVersion, mode, modeSince, engine
                       installed/latest/notified, pack SHAs (local/published/
                       notified), strataProfile, basaltAliasHolder,
                       lastActiveModel, alertNtfyTopic, dashboardGeom,
                       costCompare, notifications, voice (hotkey + confirmActions),
                       (schema v7, 2026-12-29; plus .bad-*/daily-* runtime copies, gitignored)
companion.log          companion's own log (append-only)
handoff.log            handoff runner progress log
handoff-result.json    handoff outcome — the truth (see pitfalls)
gateway-restart-result.json  the Wave A G4 restart runner's outcome (the truth for
                       a gateway restart; gitignored - same convention as
                       handoff-result.json)
gateway-rotate-result.json  the Wave B S3 rotation runner's outcome (the truth for
                       a token rotation; gitignored - same convention)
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
 - Voice companion: tray 'Voice companion' / start-voice-companion.cmd (-ShowVoiceOverlay) opens the floating overlay; the sidecar starts lazily on first open (see the voice companion section).
- `pwsh -NoProfile -STA -File C:\Basalt\companion\doctor.ps1` (M9) - the
  read-only self-diagnostic; exit code = health (0 healthy / 1 degraded /
  2 down). Tray menu: 'Run doctor (self-diagnostic)'.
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
(`%LOCALAPPDATA%\Strata\launch\<stem>.json`, default `balanced-256k`), `-FromProfile`,
`-Corr` (M8: the episode GUID from the companion's handoff.start event - milestones
then also land in events.jsonl under that correlation; '' on manual runs).

- Flow: drain -> stop current backend -> wait for RAM/VRAM/port free -> start the
  other -> verify -> write `handoff-result.json`. **Exit code is always 0; the result
  file carries the truth** (`ok`, `mode`, `message`, `rolledBack`, `direction`, `at`,
  `milestones`). The P6 `-ExitCode` switch (audit, 2026-12-29) opts a caller into the
  honest code (0 on ok, 1 on ok=false, rolledBack included); the companion never passes
  it, so the default contract is unchanged.
- M8 telemetry: the runner writes tagged `MILESTONE <name> (+<elapsed>s)` lines at
  every phase boundary (draining/drained/basalt-stopped/mem-free/port-free/
  strata-start/strata-ready/strata-healthy/done...) and a hidden pump writes
  `PROGRESS <what> elapsed=<s>s` every 60 s during the blocking engine loads.
  The companion parses them (Get-HoPhase/Get-HoOpInfo - episode boundary = the
  `=== handoff` header line): tray/menu/web op-watch show phase + elapsed + the
  usual-duration note instead of a frozen log tail. The result file mirrors the
  milestone list.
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
- M3: `alertNtfyTopic` (M4-migrated to '' on older files; '' = local-only
  alerts) is the ntfy escalation channel the worker POSTs to. Change it by
  editing state.json while the companion is stopped, then start. The trust
  model (audit P5, 2026-12-29 - documented in the README's "Alert channel
  (ntfy) - trust model" section): the topic NAME is the credential (a public
  ntfy.sh topic is unauthenticated - anyone knowing it can read/publish), and
  state.json is committed, so a set topic travels with the repo; the payloads
  are operational telemetry only (health level + computer name + the healthWhy
  string / the digest one-liner). The relay base URL is hardcoded in the two
  senders (`Send-AlertNtfy` + `Send-DigestNtfy` in worker.ps1) - self-hosting
  means repointing those two lines. Quiet hours / mute gate the toasts, NOT
  the ntfy channel.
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
  Live `basalt_config.json` entries (2026-12-29): `Qwen4-35B-A3B-abliterated-NVFP4`
  (ALIAS HOLDER for `Qwen4-35B-A3B`, models[0], own conversation-cache-dir),
  `Qwen4-35B-A3B-orcarouter-abl-STQ-2.25bpw` (alias "Qwen4-35B-A3B STQ" - the
  2026-12-28 replacement for the retired 275-pack, 256K cap, NOT default),
  `NemoChonk-Nano-95B-A7B-Uncensored-MXFP4-MTP` (alias "Mistral-5-Nano Uncensored",
  `kv fp8`, max-running 1), `Qwen3.8-FN-UD-IQ3_XXS` (no alias), `Qwen4-35B-A3B-NVFP4`
  (official). Qwen4 entries `max-context 524288`, `kv nvfp4`, `max-running 4`;
  FN/STQ `262144` `kv int8`; Nano `262144` `kv fp8`.
  `engine.vram-reserve-mib 512`; the live config carries NO expert-profile-save key.
  `Inkling 2 Mini` exists but is deliberately not exposed remotely (tailnet-gateway
  ADR-6).

## KV presets

Per-token KV costs for the Qwen4 family (from `strata_control\qwen4_fit.py`, +1280 B
sparse-attention indexer on top): fp16 20480, int8/fp8 10560, k8v4 8160, q4_0 5760.
The KV window derives per-1k-token costs from these; `Set-StrataKv` / `Set-BasaltKv`
patch the respective configs, then `Restart-BackendForKv` reloads (basalt ~1-4 min).
0.8.0 note: Basalt Qwen4/FN accept fp16/int8/nvfp4/k8v4/k8v5 (`q4_0` removed - it was
nvfp4's old spelling); `/v1/models` `kv.supported` is the authoritative list and the
fine-tune window offers nvfp4 since 2026-12-15; since 2026-12-24 the window builds
its option list from the live `kv.supported` of the target entry (a cached 60 s probe;
offline fallback = the five Basalt modes) and validation is per-backend - the Strata
paths key on Strata's own `KV_CHOICES` set (int8/fp16/k8v4/fp8/q4_0; nvfp4/k8v5 are
Basalt-only). The `$KvBytesPerToken` table (five copies) carries nvfp4=5760 +
k8v5=8160 (provisional, mirrors k8v4 - experimental, no published cost).
2026-12-16 profile rule (see RUNBOOK "EXPERT PROFILE RULES"): 0.8.0 serve FATALLY requires
`data/profiles/<arch>-<geom>.prof` next to the exe dir for every loaded model
(Qwen4-family=qwen4exp-40x256.prof, FN=qwen4exp-48x512.prof); missing OR wrong-geometry
file = crash-loop every request. Never delete/rename/redirect those files, never set
engine.expert-profile-save to a fixed filename (cross-geometry poison - it caused the
2026-12-15 remote-Qwen4 outage). Profiles ship in each version zip's data\profiles\;
copies live in C:\Basalt\data\profiles-archive for recovery.

## Analytics persistence

`modules\analytics.ps1` hooks the end of `Add-Sample` (worker.ps1 since the 2026-12-13
UI-thread split; analytics.ps1 is dot-sourced by BOTH the UI and the worker pipeline)
and appends every
sample to `analytics\basalt-samples-YYYYMMDD.csv` (gitignored; daily roll; newest
**14** files kept — `$Script:AnalyticsKeepFiles`, older pruned at roll-over).
Columns: `ts, mode, model, decode_tps, prefill_tps, acc_pct, hit_pct, ram_used_gib,
ram_total_gib, vram_used_gib, vram_total_gib, gpu_pct, gap_today, gpu_temp_c,
gpu_power_w` (the last two added by M10, 2026-12-13 - appended AFTER gap_today so
index-based readers keep working; empty cell =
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
  state.json.bad-<yyyyMMdd-HHmmss> (3 newest kept) before reseeding. Since the M4 pass
  (2026-12-13) state.json also carries a schemaVersion marker: Migrate-State upgrades
  older files (v1 -> v2 adds the marker; the per-property defaults are the v0 -> v1
  history), Test-StateSchema rejects JSON that parses but breaks the types production
  dereferences (both route through the .bad + reseed path), and Save-State keeps ONE
  daily snapshot per day (state.json.daily-<yyyyMMdd>, 7 newest) so a valid-but-wrong
  commit is recoverable too.
- companion.log rotates at >5 MB. Poll cadence adapts: 2 s while an operation
  (handoff/restart/stop) runs, 10 s idle; status timeout 2 s; nvidia-smi fallback cached
  10 s so fast-poll never spawn-storms.
- run-basalt.ps1 (2026-12-15): every launcher phase logs to the run-log and a per-launch
  transcript (logs\launcher-<date>-pid<N>.log); log writes and WMI calls are wrapped (EAP=Stop
  used to kill hidden launchers silently); Stop-BasaltTree kills straggler port holders;
  exit 2/78 with port 8081 still held = kill the holder and retry (3x) instead of a terminal
  refusal. A hidden launcher that disappears is diagnosable after the fact.
- Disk-space guard (M7, 2026-12-13): modules\disk.ps1 measures free space on the
  volume holding $Dir; below $script:DiskGuardMinGiB (10 GiB) an overrideable
  confirm gates the server-(re)start ENTRY points (Start-Handoff,
  Restart-BasaltForConfig, tray Start/Restart). An unreadable measurement degrades
  to a pass + throttled log line. Pre-write config validation (M12) throws on
  unknown KV presets / out-of-range context / malformed or duplicate model entries
  BEFORE any config write.
- Structured event log (M5, 2026-12-13): modules\events.ps1 appends one JSON
  object per line to events.jsonl (gitignored; >5 MB rotation like companion.log),
  written by BOTH the UI process and the worker pipeline (the same two-writer
  pattern companion.log proves safe). Handoff episodes carry ONE correlation GUID
  from handoff.start through handoff.milestone (M8, via the runner's -Corr)
  through handoff.result/handoff.stuck; health transitions (emitted by
  New-HealthResult on level change), bursts, alerts (M3 alert.fire), model
  switches, disk-guard decisions and config rejections are recorded too.
  Human troubleshooting stays in companion.log; automation reads events.jsonl.
- Escalating alerts (M3, 2026-12-13 wave 5): the worker's Invoke-AlertCheck
  fires ONE alert per sustained non-green episode - RED past 5 min (the user's
  2026-12-13 decision: RED-only; the yellow knob ships off), re-alerting at
  most once per 30 min, suppressed while a handoff/restart op runs. Delivery:
  a toast (the snapshot's alert field - the burst edge pattern) + an ntfy
  webhook POST when state.json's alertNtfyTopic is set ('' = local-only).
  The topic + gates are forwarded to the worker via worker-host's $Cfg
  (ContainsKey-guarded, so harness stubs keep working).

## UI-thread split + health model (2026-12-13)

The 2026-12-13 incident (284+ engine gap warnings, chip stuck DEGRADED all day, UI
stalls while the status HTTP call timed out) drove a rework in two tiers:

- **Tier 1 - worker pipeline:** every blocking call left the UI thread. `modules\
  worker.ps1` (own PowerShell pipeline, NOT a separate process) does the status poll,
  RAM/VRAM sampling, log tails, sampling + CSV writes and health/burst evaluation; the
  UI timer only drains a `ConcurrentQueue` of FULL-STATE snapshots every 2 s and
  renders. Snapshot semantics are loss-free by design: applying the newest always
  converges, so backlogs may be discarded (queue >40 => clear). Worker death is
  respawned with a 30 s backoff (`Test-Worker`); graceful exit via Ctl `cancel`.
- **Charts:** each chart/timeline renders into an off-screen bitmap cached by
  (sample-count | newest-timestamp | size | 5-min clock for the timeline); Paint is a
  blit + hover overlay. Pens/brushes/fonts are palette-cached — NEVER dispose them at
  the call site (the fidelity harness catches that class of bug). The timeline changed
  from a 12 h smear to TODAY in 15-min bins (two lanes: gaps, RAM) with hover counts.
- **Health model:** `gapToday > 0` no longer degrades the chip (it was sticky until
  midnight). Yellow now requires *recent* trouble: gaps in the last 10 min (>=1), a RAM
  warning in the last 10 min, or low free RAM; the human-readable reason lives in
  `$script:healthWhy` (chip tooltip, head line 3, health panel) and one burst toast
  fires per episode (>=5 gaps in 10 min, reset at <=1). Since M10 (2026-12-13 wave 4)
  also GPU >= 88 C ("thermal ceiling" - the 5070 Ti throttles around 88-90; below
  that thermal is display-only), and RAM-warning lines (which carry NO timestamp)
  now land in `ramEvents` at observation time - before M10 the RAM recency trigger
  was inert (M1 fixtures found it; wave 2 flagged it).
- **Tier 2 - WebView2 dashboard:** `Show-Dashboard` (tray left-click + menu) dispatches
  to the web window (`web\index.html` via `modules\dashboard-wv2.ps1`) and transparently
  falls back to the classic window (`Show-ClassicDashboard`, its own menu entry) when
  the vendored SDK, the Edge runtime, or init are unavailable - failures disable wv2
  for the session (see `wv2:` log lines; `test-webview2-probe.ps1` diagnoses). The page
  speaks one JSON state message in, one small cmd channel out (web\CONTRACT.md is the
  source of truth; both Push-Wv2State and index.html must stay in sync).

## Tailnet gateway awareness (Wave A, 2026-12-14)

The companion now SEES the remote-access path (Caddy gateway + Tailscale + token) that
sits downstream of the port-8081 invariant. The governing boundary: **orchestrate, never
re-implement** - the repo `D:\_code\basalt-tailnet-gateway` stays the source of truth for
the Caddyfile / autostart.vbs / verify.ps1 / rotate-token.ps1; the companion parses its
config, probes its state, and spawns its scripts. (Full suite + the depth ladder:
`C:\Users\<user>\.opencode\plan\basalt-companion-gateway-2026-12-14.md`.)

- **modules\gateway.ps1** (GA): `Get-GatewayStatus([bool]$backendOk)` folds caddy-up (a
  listener on the Caddyfile's bind port - parsed LIVE, the single source of truth for
  the port; since 2026-12-29 the production Caddyfile pins the PORT but binds the IP
  through `{$BASALT_TAILNET_IP}` - autostart.vbs injects the live tailscale IP at every
  start, the parser records ipEnv, and the probe folds the LIVE tailscale IP into scope
  + gauntlet, so a post-start IP change surfaces as a scope mismatch), bind SCOPE (the
  Tailscale IP only, no 0.0.0.0/::/*), Tailscale state +
  IP-drift (the Caddyfile's IP vs the live `tailscale ip -4` - literal configs only;
  placeholder configs have nothing to drift against), the token file +
  user/SYSTEM ACL, and the 401-without / 200-with gauntlet into ONE **composite
  verdict**: `working` / `degraded` / `down` / `off`. Never conflate "caddy up" with
  "remote works" - the verdict is caddy AND tailscale AND token AND backend. `off` is
  reserved for Wave B S4 (caddy stopped deliberately via `$script:GatewayWanted`); the
  token never crosses a boundary in clear (fingerprint = first-4 + length only).
- **Worker probe** (G1): `Invoke-GatewayProbe` runs on a ~60 s slow cadence (first ~15 s
  in; the 2 s status fast-path never waits on it) - the worker owns the blocking I/O
  (tailscale.exe, the curl 401/200 gauntlet, Get-NetTCPConnection, the token ACL). The
  result rides EVERY snapshot as the `gateway` field; status.ps1 projects it to
  `$script:gatewayState` ($null until the first probe - every consumer must tolerate
  $null). Transition events on the burst edge: `gateway.down` / `gateway.up`, and
  `tailnet.ip-changed` on any change of the live Tailscale IPv4 (the first observation
  seeds the baseline silently).
- **Status surfaces** (G2): tray "Gateway: <verdict>" item (tooltip = the worker's detail
  line) + the health panel's gateway line + the classic dashboard head's "remote:
  <verdict>" + the web dashboard's "REMOTE ACCESS" panel (verdict chip + bind address +
  the worker's detail). One toast per verdict TRANSITION (timers.ps1).
- **Restart action** (G4): tray "Restart gateway" + the web page's button (cmd
  `restartGateway`) run the runbook recipe - `caddy validate` -> (on validate failure:
  do NOT kill, the running gateway keeps serving) -> kill caddy -> `wscript.exe
  gateway\autostart.vbs` -> the repo's `scripts\verify.ps1` - in a HIDDEN runner
  (fire-and-forget; the STA thread never blocks). The runner writes
  `gateway-restart-result.json` (the truth; exit code always 0 - the handoff
  convention); timers.ps1 watches it and toasts + emits `gateway.restart.result`/
  `.stuck` under ONE corr GUID (the `gateway.restart` action event opens the episode).
  Deliberately NOT op-gated: a gateway restart never touches the backend (a different
  failure domain), so it stays clickable during a handoff.
- **Doctor integration** (G5): doctor.ps1's gateway checks (repo files present, Caddyfile
  bind parse + caddy process, bind scope, Tailscale/IP-drift, token+ACL, 401/200 probes,
  caddy-startup.log error surfacing) emit PASS/WARN/INFO only - **gateway-down alone is
  DEGRADED (exit 1), never DOWN (exit 2)**: the backend (port 8081) is independent and
  owns the DOWN path. `-GatewayRepoDir` stubs the repo for the harness.
- **Events** (G3 + Wave B): `gateway.down` / `gateway.up` / `tailnet.ip-changed` (worker)
  and `gateway.restart` / `.result` / `.stuck` / `.error` (UI); Wave B adds
  `token.rotated` (UI) and the gateway-alert `alert.fire` with `detail.domain='gateway'`
  (worker). Token redacted everywhere.
- **No state.json changes**: the gateway paths are install constants in the entry script
  (like `$StrataLaunchDir`), mirrored (guarded) as $Cfg seams for the worker;
  enable/disable (Wave B S4) is runtime caddy-process presence, not persisted state.

Wave B (Should tier) landed 2026-12-14 - re-split BY LAYER (GC data layer / GD UI-action
layer) against a fixed snapshot contract, built by two parallel ownWork sessions and
integrated + verified by the lead. The gateway harness grew 71 -> 146 (suite 364). What
landed:
- **S1 access-log analytics**: the worker tails `C:\Basalt\gateway\access.log` (Caddy
  JSON, epoch `ts`) on the ~60 s cadence -> snapshot `gatewayAccess` (remoteToday /
  localToday / unauth401 / lastRemoteAgo) -> `$script:gatewayAccess` -> dashboard/web.
  remoteToday excludes loopback AND the box's own tailscale IP; localToday may be $null
  when the engine is down (surfaces tolerate).
- **S2 tailnet peer visibility**: `Get-TailscalePeers` -> snapshot `gatewayPeers`
  (dnsName/online/lastSeen) -> `$script:gatewayPeers` -> dashboard/web (is the client
  box peer-01 online?). The Wave A empty-peer trap is RESOLVED: `tailscale status
  --json` `.Peer` is a PSCustomObject keyed by public key - enumerate
  `.PSObject.Properties` (foreach/@() over it yields the container); localapi
  (100.100.100.100) refused on this box, so the exe path is live.
- **S3 token rotation**: tray "Rotate token" runs the repo's `rotate-token.ps1` in a
  hidden runner -> `gateway-rotate-result.json` + a `token.rotated` event (fingerprint
  only) + clipboard; timers.ps1 watches the result.
- **S4 remote enable/disable**: tray/web toggle sets `$script:GatewayWanted` and the
  worker's `Sync-GatewayWanted` reads `$Ctl['gatewayWanted']` before every probe (the UI
  process and the worker are SEPARATE runspaces - a UI-side variable assignment does NOT
  propagate, hence the Ctl seam); caddy stopped + GatewayWanted false -> the `off`
  verdict. The marker survives restarts.
- **S5 gateway alert latch**: an INDEPENDENT episode latch in the worker (not M3) -
  down/degraded sustained >= `GatewayAlertSustainMin` (default 5.0, a ContainsKey-guarded
  $Cfg knob worker-host does NOT forward yet) -> `$script:gatewayAlert` (one message,
  30-min re-alert, NOT op-suppressed, cleared on working/off) + reuses the `alert.fire`
  event with `detail.domain='gateway'` + the ntfy POST. timers.ps1 toasts ONE per episode
  (the only toast site - status.ps1 projects only). May overlap M3's alert on
  backend-down BY DESIGN.
- **S6 handoff remote-awareness**: `remoteInFlight` in `gatewayAccess` - a documented
  HEURISTIC (the engine has no per-request source field; attribution only when in_flight
  > 0 + a remote completion within 10 min + no non-gateway engine request in the
  interval; otherwise $null = unknown -> the op-watch shows total in_flight + the
  remoteToday context). Surfaced during a handoff; the drain is unchanged.

## Pitfalls

- **WinForms visibility hack is load-bearing.** `Form.Show()` can leave the window
  without `WS_VISIBLE` in this environment; `W32Show` (`IsWindowVisible` /
  `ShowWindow` / `SetWindowPos`) forces the desktop to actually show it. Do not
  "simplify" `Fix-Visibility`.
- **`@($someList)` can throw "Argument types do not match"** (pwsh 7.6/.NET 10 dynamic
  binder regression in PSEnumerableBinder.MaybeDebase - reproduced on this box
  2026-12-13). Enumerate a `List<T>` with `foreach ($x in $list)` or copy it first with
  `$list.ToArray()`; arrays and `@($arrayFromJson)` are fine. This bit the web push path
  (`@($script:samples)`); the fix pattern is `.ToArray()`. `verify-companion-binder.ps1`
  pins this class (hard checks on the working patterns under a compiled handler, soft
  notes on the current regression status) - also note: a bare `$pass++` inside a
  function creates a LOCAL copy; `$script:`-qualify harness counters.
- **Member access does NOT expand inside double-quoted strings.** `"$Cfg.HoEngineLog"`
  interpolates `$Cfg` (its ToString) + the literal text `.HoEngineLog` - it wrote a file
  literally named `System.Collections.Hashtable.HoEngineLog` in the CWD before the
  worker harness caught it (2026-12-13). Use `"$($Cfg.HoEngineLog)"` or pass the
  variable / hashtable lookup directly. Related: assigning a NOT-yet-existing property
  on a PSCustomObject throws - build the object with all properties up front or use
  Add-Member.
- **New-Object generic type names MUST be quoted**: `New-Object
  'System.Collections.Concurrent.ConcurrentDictionary[string,object]'` - unquoted, the
  comma inside the generic argument list parses as an argument separator (the resulting
  "Cannot convert 'System.Object[]' to ... 'ComObject'" error is misleading). Also: the
  PowerShell event method is `Add_Disposed` (the event is `Disposed`; `Add_Dispose`
  does not exist).
- **`A -and B` where both are `-match`: `$Matches` holds only B's groups.** The gap-line
  parser once printed `cause 75.9` (a gap_ms value) by reading `$Matches[1]` after a
  compound match; separate `-if` statements instead.
- **Toast must stay fire-and-forget:** pwsh 7 has no WinRT toast projection, so Toast
  spawns a hidden 5.1 subprocess; `WaitForExit(4000)` on it reintroduced a 4 s UI stall.
  Do not await it or observe its exit code (the old retry path did).
- **Closures over function-local variables resolve to $null once the function
  returns.** A WinForms handler scriptblock created inside a function (e.g. a
  debounce timer's `$timer.Stop()`) does NOT keep the function's locals alive -
  when the event fires later, `$timer` is $null ("cannot call a method on a
  null-valued expression" from UpdateBounds; the geometry feature's first
  harness run caught it, the JIT dialog it threw is harmless). Resolve through
  the event sender instead: hang the state off the form/timer with Add-Member
  (`$s.GeomSaveTimer`, `$snd.GeomWhich`) and use `param($snd, $e)` handlers.
  Related: Control exposes Move/LocationChanged/ResizeBegin/ResizeEnd/
  SizeChanged - there is NO MoveEnd event (reflection-verified 2026-12-13).
- **Over a Dock=Fill WebView2 child, the FORM receives almost no mouse
  messages** (measured 2026-12-15, micro-recipe harness): a form-level
  WM_NCHITTEST subclass fires ZERO times on hover/drag (the child claims
  every client-area message), the classic synthetic WM_NCLBUTTONDOWN/
  HTCAPTION recipe does NOT start the modal move loop on this build
  (enterMove=0 even with correct client-coord lParam), and child
  HTTRANSPARENT punch-through delivers hover routing but not button
  messages. The working tactile drag is SetCapture(form.Handle) + the
  WinForms MouseMove handlers (the ov3 startDrag path). Two related traps:
  WM_CAPTURECHANGED did NOT fire on a same-thread capture handoff in
  testing - guard with a button-state check inside MouseMove instead; and
  synthetic SendInput MOUSEEVENTF_ABSOLUTE on this box maps relative to
  the PRIMARY screen, not the virtual desktop (virtual-relative
  normalization lands +1216 px off with the dual-monitor layout).
- **Handoff exit codes lie** (always 0 by default). Read `handoff-result.json`, not `$LASTEXITCODE`.
  The P6 `-ExitCode` switch (opt-in per invocation) makes the code honest (0/1); it does not
  change the default, so the pitfall stands for every existing caller.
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
- **A 1-element array returned from a function UNROLLS to a bare object** through the
  pipeline - and `.Count` on a hashtable counts its KEYS (the cost harness caught it:
  a 1-row daily result reported Count 8 = the hashtable key count). Return `,$array`
  (the comma operator) when callers need the array shape; `@($x)` on the consumer
  side re-wraps a bare object safely (the production @() patterns already do).
- **Get-Acl's FileSystemAccessRule adapter is BROKEN inside a `[powershell]::Create()`
  runspace** (the worker's context, worker-host.ps1): `.Access` returns rules with a
  NULL IdentityReference and blank AccessControlType/FileSystemRights (verified
  2026-12-14), so an ACL check written against those properties reports a FALSE
  negative there while working fine in a full `pwsh -File` process (the doctor, the
  harness). The gateway module's Test-GatewayTokenAcl therefore falls back to
  `icacls` (native, adapter-independent) when it detects the broken adapter. Any new
  worker-side ACL code must not trust Get-Acl's rule properties - use icacls, or
  detect the null IdentityReference first.
- **A Form whose WebView2 browser children are killed stays ALIVE as an empty
  husk** (2026-12-28 empty-dashboard bug): the form's BackColor renders as a
  blank dark window with no error, and `FormClosing` cancels `Close()` into a
  `Hide()`, so neither the user's X nor `Fail-Wv2`'s teardown removes it. Guard
  any re-show path with a per-window-generation liveness handshake (the page
  posts a cmd on load; no cmd = dead renderer = dispose + rebuild -
  `$script:wv2PageAlive` in dashboard-wv2.ps1), and tear husks down with
  `Dispose()`, never `Close()`. Related: two WebView2 hosts sharing ONE UDF
  (`%LOCALAPPDATA%\BasaltCompanion\webview2`) can fail concurrent
  `EnsureCoreWebView2Async` with 0x8007139F - the dashboard now owns
  `webview2-dash`, the voice overlay keeps `webview2`.

## Current status (2026-12-29)

Engine **0.12.0 installed and running** (applied 2026-12-29 03:05-03:06 via
`update-0.12.0\do-swap-0.12.0.ps1`; the 0.11.0 swap landed 2026-12-24; pre-update trees
kept as `*.bak-0.10.0` / `*.bak-0.11.0` / `*.bak-0.12.0` - the 0.7.x generation was
deleted 2026-12-29; version zips + signed manifests in `C:\Basalt`; full records in the
RUNBOOK's upgrade sections + the plan
`C:\Users\<user>\.opencode\plan\basalt-0.12-feature-alignment.md`). Mode `basalt`;
alias holder = the abliterated pack (models[0]); the STQ lane (alias "Qwen4-35B-A3B STQ"
= the orcarouter 2.25bpw pack at C:\Basalt\models\, 256K cap) is NOT default; the
NemoChonk Nano 95B ("Mistral-5-Nano Uncensored", kv fp8) entry exists. Live config
2026-12-29: Qwen4 entries max-context 524288 / kv nvfp4 / max-running 4; FN/STQ 262144
/ int8; Nano 262144 / fp8 / max-running 1; engine.vram-reserve-mib 512; the config
carries NO expert-profile-save key. The 2026-12-29 deployment wave verified green the
same morning (the #4961 multi-model cycle test, the done-line contract unchanged, the
13-harness suite 13/13 = 1140 checks, two-way handoff, gateway gauntlet; doctor
DEGRADED rc=1 on one stale-caddy-log warning only). 0.12.0 features DEFERRED per user
decision (adapters / Hy4.1-flash / kv-resident host / pool-workers pin - plan phase 5).
Companion runs from git and autostarts (Run key). The 2026-12-09 kanban chain
landed as `063f994` + `d0c096d` (module split), `bc05851` (analytics CSVs), `9c6f092`
(model-switch debounce); the 2026-12-13 hardening + fidelity pass landed as `bbe5682` and
`846538d`; the 2026-12-15 kv/ops updates follow. The 2026-12-13 UI-thread split + web dashboard (worker pipeline,
recency-weighted health with a visible `healthWhy`, cached-bitmap charts, WebView2 with
classic fallback, today-binned timeline, fire-and-forget toast) is the CURRENT tree:
both harnesses green on it (30+34) and the live companion shows the web dashboard
receiving real state pushes (`wv2:` log lines, DEGRADED-chip reason subline).

The 2026-12-13 MoSCoW wave 1 (reference plan: `C:\Users\<user>\.opencode\plan\
basalt-companion-moscow-2026-12-13.md`) landed as `ba46671` (M4 state schema
versioning + daily snapshots), `e81fef0` (M11 binder guard harness) and `b11ef9e`
(M2 CI workflow + portable harness paths); all three harnesses green on it (40+34+7).
The CI workflow activates when the repo gets a GitHub remote. The wave 2 pair landed
as `46dfbf3` (M1+M6): verify-companion-worker.ps1 (49 checks) pins the worker's
parser + health/burst/sample-derivation contracts against engine-0.7.3 fixtures and
FOUND + FIXED a real bug - the Strata serve-line acc read a 6th nonexistent
$Matches group (Infinity); it is now accepted/of. Findings flagged for wave 3/4:
engine RAM-warning lines carry NO timestamp, so ramEvents stays empty and the
"RAM warning in last 10 min" trigger can never fire (the free-RAM trigger covers
RAM pressure today). Harness suite now 40+34+7+49; CI runs all four. The wave 3
pair landed as `ec69323` (M12+M7): modules\disk.ps1 (the confirm-gate described
under Resilience) + pre-write validation in every config writer; the robustness
harness grew test (vi)/(vii). The wave 4 pair landed as `f405e83` (M5+M10):
modules\events.ps1 (structured events.jsonl with correlation-GUID'd handoff
episodes) + the GPU thermal probe (>= 88 C degrades the chip; thermal rides
samples/CSV/snapshot/web) + the RAM-event fix (untimestamped RAM warnings now
land in ramEvents - the recency trigger was inert). The wave 5 pair landed as
`6a137de` (M8+M3): handoff milestone telemetry (tagged MILESTONE/PROGRESS
lines in handoff.log, mirrored into the result JSON, -Corr events, a 60 s
progress pump during the blocking engine loads; the op-watch shows phase +
elapsed + the usual-duration note) + escalating alerts (the worker's
Invoke-AlertCheck: RED past 5 min per the 2026-12-13 user decision - the
yellow knob ships off - one alert per episode, 30-min re-alert window,
op-suppressed; ntfy webhook channel via state.json's alertNtfyTopic).
Harness suite now 62+34+67+7 (170), all green. The wave 6 pair landed as
`9fe6575` (M9 + final pass): doctor.ps1 - the read-only self-diagnostic
(engine/port 8081, companion+worker liveness, state schema sanity, config
validation via the real M12 validators, disk headroom, analytics CSV
consistency, log sizes, the absorbed WebView2 probe; exit code = health:
0/1/2) with a 'Run doctor' tray item and verify-companion-doctor.ps1
(stub-tree harness pinning the exit-code contract + the read-only
guarantee). Harness suite now 62+34+67+7+19 (189), all green. The Must
tier is COMPLETE - waves 1-6 all landed; the plan's Should/Could tiers
remain unscheduled by design. The final feature (user-requested
2026-12-13) landed as `0839733`: dashboard window size+place preservation -
state.json's dashboardGeom (one {x,y,w,h} record per window: wv2/classic,
M4-migrated), debounced LocationChanged/SizeChanged saves (400 ms timer;
Control has no MoveEnd event - see Pitfalls), Restore-DashboardGeom at
window creation with a virtual-screen sanity check. Harness suite now
75+39+67+7+19 (207), all green; the live dashboard geometry saves already
(wv2 record captured on the post-feature restart). A post-landing fix followed
(user-reported): the 'Basalt Companion Watchdog' scheduled task popped a ~1 s
terminal window every 5 minutes (Interactive task running pwsh.exe directly,
Hidden=False); register-watchdog.ps1 now runs wscript.exe against
watchdog-hidden.vbs instead - zero flash, same pattern as the autostart.

The 2026-12-14 tailnet/gateway awareness Wave A (plan: `C:\Users\<user>\.opencode\plan\basalt-companion-gateway-2026-12-14.md`) landed the MUST tier - see the tailnet gateway awareness section above. modules\gateway.ps1 + the worker's ~60 s gateway probe + the status surfaces + the fire-and-forget gateway-restart action + the doctor gateway checks + the gateway events, built by two parallel ownWork build sessions (GA + GB) against a fixed interface contract and integrated by the lead. Harness suite now 75+39+67+7+30+71 (289), all green on the combined tree; the gateway restart recipe + the web Remote-access panel verified live (caddy bounced, verify.ps1 passed, WORKING + PENDING render). The Should tier (S1-S6) followed as Wave B.

The 2026-12-14 tailnet/gateway awareness Wave B (Should tier) landed - see the tailnet gateway awareness section above. S1 access-log analytics + S2 tailnet peer visibility (the Wave A empty-peer trap resolved: `.Peer` is public-key-keyed, enumerate `.PSObject.Properties`) + S3 token rotation + S4 remote enable/disable (the `off` verdict, via a worker Ctl seam) + S5 the independent gateway-alert latch + S6 the handoff remote-in-flight heuristic, re-split BY LAYER (GC data / GD UI-action) against a fixed snapshot contract, built by two parallel ownWork sessions and integrated by the lead. Harness suite now 75+39+67+7+30+146 (364), all green on the combined tree.

## Floating voice companion (2026-12-15)

The user-facing "small assistant on the desktop": a compact frameless topmost
WebView2 window (400x600, rounded corners, draggable, position persisted under
state.json dashboardGeom.voice) showing the conversation transcript, a VU meter
of the live mic while the user talks, and a pulsing cyberpunk wireframe globe
(canvas 2D, amplitude-synced to the TTS playback envelope) while the assistant
speaks. Opened from the tray ('Voice companion'), start-voice-companion.cmd
(basalt-companion.ps1 -ShowVoiceOverlay), or the startup switch. Languages:
EN + NL (per-stream STT language, per-language TTS voices).

Architecture (three parts; the full contract lives in web\voice\CONTRACT.md):

- voice\server.py - the resident voice sidecar on 127.0.0.1:8378 (8377 = the
  playroom, 8081 = the engine invariant): streaming STT (Nemotron 3.5, 100 ms
  float32 chunks, per-stream en/nl, 1.3 s tail pad), Parakeet offline fallback,
  resident kokoro-sapi TTS workers (Phonon en+nl voices, cached by voice+text),
  the /llm-stream SSE proxy to the engine (model resolved from /v1/models +
  state.json, never hardcoded), the /screen-context future hook (PrintWindow
  capture implemented via ctypes + a stdlib PNG encoder; OCR a documented stub
  until a Windows.Media.Ocr binding exists) and /health. Stdlib + numpy +
  sherpa-onnx only; the PowerShell side stays zero-dependency.
- web\voice\index.html - the overlay page (served by the sidecar): a slimmed
  descendant of the Voice Playroom v16 page - reference-subtraction AEC
  (echoCancellation:false, AEC_DELAY 60 ms), soft AGC, 2-frame VAD confirm,
  pre-roll ring, keep-dips, 700 ms consecutive-silence endpoint, barge-in with
  echo content/time gates, incremental sentence splitting + clamped TTS
  scheduling (startAt = max(nextSlot, currentTime + 0.02)) so speech overlaps
  generation. VAD auto-listen is the default (the mic button mutes/unmutes);
  the transcript persists to localStorage and feeds the LLM history (last 12).
- modules\voice-service.ps1 + voice-health.ps1 + voice-overlay.ps1 - the
  lifecycle (see Layout): spawn/adopt/respawn/stop, the blocking health probe in
  its own runspace, and the window host.

Ports + events + surfaces: the sidecar binds ONLY 8378 (the verify harness
pins it). events.jsonl carries voice.start/voice.stop/voice.up/voice.down/
voice.overlay. The tray menu carries 'Voice companion' / 'Hide voice overlay'
/ 'Voice service: <state>'; the poll tick projects the service state
(Update-VoiceServiceState). doctor.ps1 checks the voice domain (PASS/WARN/INFO
only - the sidecar is optional until the first overlay open; gateway-style
semantics: voice problems never take the exit code to DOWN).

Resource budget (measured 2026-12-15, i7-13700K, CPU-only int8): sidecar idle
~30 MB (boot ~0.1 s); models are LAZY - the first utterance loads Nemotron
(~780 MB resident), the first sentence warms a per-language TTS worker (~200
MB; ~1.4 s/sentence warm, ~3.1 s cold); the overlay renders only while visible
(the globe's rAF pauses when the host window hides => zero CPU); the companion
process itself ~330 MB with the overlay open. Latencies (engine-warm): STT
warm chunk cycle ~36 ms per 0.1 s chunk, finish flush ~0.5 s; LLM first delta
~220-500 ms; TTS closed-loop transcript scoring 6/6 words.

Pitfalls found building it (all pinned by verify-companion-voice.ps1 /
test-voice-overlay-window.ps1 / test-webview2-mic-probe.ps1):

- getUserMedia needs a SECURE CONTEXT: navigator.mediaDevices is absent on
  data: URLs; the overlay is served from http://127.0.0.1 (loopback is
  potentially-trustworthy). The host must handle PermissionRequested -> Allow
  or the mic request hangs. Windows mic privacy must allow desktop apps
  (ConsentStore microphone = Allow on this box).
- The WebView2 control's HWND must not die while its controller is live:
  dispose the CONTROL before the form on close/exit, or an 'invalid COM
  object'-class exception fires during the host's exit pump - when even a
  registered ThreadException handler is too late (its runspace TLS context is
  already cleared), so capture such exceptions with a COMPILED (C#) handler.
- Screen.PrimaryScreen.WorkArea returns null on this box's pwsh/.NET build
  (even after the form is shown) - use GetSystemMetrics for window placement.
- A script block invoked as an event handler runs in a per-invocation child
  scope: bare assignments die with the invocation - everything the tick/
  message handlers touch is $script:-qualified (the AGENTS.md closure trap).
- The TTS worker protocol's request() takes (text, voice, out) - swapping text
  and voice synthesizes the VOICE NAME (the closed-loop selftest caught it:
  the transcript read back 'Phonon Zoe').
- **`let` TDZ vs the earliest tick (ov2)**: the circle mode's earliest-tick
  restore (setMinified -> syncMicUi) runs BEFORE the later VU/mic sections'
  declarations - `let micStream`/`ringTarget`/`ringLevel` were in their TDZ, so
  a page reloaded with the minified flag died with "Cannot access 'micStream'
  before initialization" (and the rAF loop then threw on 'ringLevel' every
  frame). State that early code touches must be declared in the top
  settings-persistence block. The page now also logs uncaught errors to
  /client-log (window.addEventListener("error")) - a dying script is otherwise
  INVISIBLE from the host (the page just never finishes).
- **MinimumSize clamps a SHOWN form's programmatic resize**: ClientSize below
  MinimumSize snaps to MinimumSize on a shown form (150x230 came back as
  320x420; an UNshown form does not clamp - hence the misleading standalone
  probe). voice-overlay.ps1 lowers MinimumSize around the minify resize and
  restores it on restore.
- **ExecuteScriptAsync does NOT await promises**: it JSON-serializes the promise
  object itself ({}). Async page test hooks must store their result in a window
  variable the probe polls (the __ovToolChipTestRun pattern).
- **WebView2's error page keeps the failed URL + the origin's localStorage**: a
  navigation into a restarting sidecar looks "up" to a location.href check -
  the real-page check must also require the page's own DOM/globals (the probe
  requires typeof window.__ovDiag). The sidecar may be RESTARTED mid-run (the
  backend agent iterates on it); treat connection-refused as transient, wait
  for /health, and retry.

### ov2 (2026-12-15): movable overlay + circle mode + tool-status chip

The user-reported "window won't move" fix + three features, built by two
parallel agents (frontend/host + backend) against a pinned contract.

- **Drag is page-driven now.** The frameless window's Dock=Fill WebView2 means
  the Chromium child HWND consumes EVERY mouse message over the client area -
  the WinForms MouseDown/Move/Up handlers only ever fired over the (zero)
  non-WebView2 pixels (that was the "stuck" bug). The page owns the drag:
  pointerdown on a non-interactive surface (top bar with a visible ⋮⋮ grip,
  the stage/globe; buttons/inputs/transcript-text/settings excluded) ->
  setPointerCapture -> movement accumulated -> ONE `moveBy` cmd per animation
  frame (device px = CSS px x devicePixelRatio, flushed on pointerup) -> the
  host clamps to SystemInformation.VirtualScreen + the existing debounced
  geometry save persists the new place. Every cmd emits
  Write-Event 'ui' 'voice.overlay' action='move'|'minify'|'restore' + CLog.
  The WinForms handlers stay as a harmless border fallback. Double-click the
  top bar = togglePin (unchanged). Dragging works identically in both modes.
- **Circle (minified) mode**: the ─ header button (or the persisted flag)
  resizes the form IN PLACE to the 150x230 capsule + re-clips the region to a
  pill (r=40; Set-VoiceOvRegion replaces the inline clip and disposes the old
  Region). The page hides everything but the globe (~120px circle centered in
  the top 150px) + three floating 36px round buttons (restore ⤢ / mic
  mute-unmute - shares the settings auto-listen state variable, persisted /
  hide ✕) + a VU RING around the globe whose radius/glow track the live
  post-gain mic RMS (the VU meter's own source, attack/release smoothed) - the
  circle is a living presence indicator while the conversation keeps running
  (STT/TTS/LLM continue). Double-click/double-tap the circle restores. The
  mode persists (localStorage basalt.voice.minified); a reload sends
  cmd minify from the earliest script tick. Attach-VoiceOvGeomGuard keeps the
  dashboardGeom.voice record at the EXPANDED size while minified (Get-
  DashboardGeom rejects w<200 - the capsule size would corrupt the record).
- **Tool-status chip**: the backend agent (same release) added voice\
  sessions.py - read-only OpenChamber memory (SQLite message-store + FTS5,
  LIKE fallback) behind GET /sessions/search|recent|<id>/messages + a
  sessions block in /health - and /llm-stream now emits
  {type:"tool", name, detail} per tool call when the assistant searches its
  memory. The page renders a floating chip (search_sessions/list_recent_
  sessions/read_session -> "🔎 searching OpenChamber sessions…",
  get_screen_context -> "🖥 checking your screen…", unknown -> "🔎 working…"),
  cleared on the first delta/done/error; it never touches the sentence-split
  TTS pipeline. Proven end-to-end by the window probe (simulated SSE through
  the real parser + a real recall turn: search_sessions @0.7 s).

Harness: verify-companion-voice.ps1 grew 43 -> 83 checks (the ov2 contract on
both sides + the window probe's moveBy/minify/restore/geometry-guard/reload/
event-shape/tool-chip checks); test-voice-overlay-window.ps1 drives all of it
against its own window instance (the user's live overlay is never touched).

### ov3 (2026-12-15): vision tools + screenshot thumbnails + tactile native drag

The second two-agent release against a pinned contract (frontend/host +
backend); the backend landed first and is in production.

- **Vision / window-control tools**: `get_screen_context` is REMOVED, replaced
  by `look_at_screen(target?)`, `list_windows()`, `activate_window(reference)`
  and `open_app(name)` (voice\screens.py - the backend agent).
  look_at_screen resolves voice references (window title/app, "second
  monitor", "left screen"; omit for the window in front) and captures
  FOCUS-FREE (PrintWindow/BitBlt - the foreground window does NOT change);
  open_app ACTIVATES an already-running app instead of launching a second
  copy. /health carries the `vision` block ({screens, engineModel}) - its
  presence is what the window probe's vision e2e gates on.
- **{type:"screenshot"} SSE event**: at capture time during a look_at_screen
  round: {"type":"screenshot","label","pngBase64","mime","w","h"} - zero or
  more per turn, possibly between tool events; the DISPLAY version (JPEG,
  long side <= 480 px; the engine sees a separate <= 1280 px image). The page
  renders TURN-LOCAL thumbnails (rounded <= 160 px, caption "🖥 <label>",
  click-expand <= 340 px inline; > 3 per turn collapse into a "+N more"
  note). The images are NOT persisted in the localStorage transcript (they
  would bloat it) - a caption line "🖥 looked at <label>" goes into the
  history instead. Hidden while minified (with the chat), return on restore;
  excluded from the drag surfaces. The parser is mime-tolerant (mime field ->
  magic-byte sniff -> png default; existing data: URLs pass through).
- **Chip labels**: look_at_screen -> "🖥 looking at <detail>…", list_windows
  -> "🖥 listing your windows…", activate_window -> "🪟 bringing <detail> to
  front…", open_app -> "🚀 opening <detail>…"; the legacy get_screen_context
  stays mapped (an ov2 sidecar mid-rollout may emit it); the chip RE-SHOWS on
  every tool event (narration deltas can land between tool rounds).
- **Tactile native drag** (the user-reported "window doesn't move until
  release"): the ov2 page-driven drag measured ~590 ms median lag (one IPC +
  one UI-thread queue entry + two file appends per animation frame - the
  window caught up after release). The user-facing drag is now the page's
  startDrag cmd (> 6 px of drag intent on a non-interactive surface) + the
  host's SetCapture on the form: the EXISTING WinForms drag handlers move the
  window per-message with ZERO IPC. {cmd:"setDragMask",rects} (device px,
  <= 10/s debounce) is the page's interactive-surface declaration - the host
  hit-test layer uses it for the form's own border/corner pixels. Drag
  lifecycle: move.start event + {type:"drag",on:true} at start; clamp +
  forced geometry save + move.end event + {type:"drag",on:false} at end. The
  ov2 moveBy path stays (fallback + the probe's direct test channel).
  EMPIRICAL ROUTING FACTS pinned by the micro-recipe harness (2026-12-15): a
  FORM-level WM_NCHITTEST subclass NEVER fires over the Dock=Fill Chromium
  child (0 hits on hover/drag), the classic synthetic
  WM_NCLBUTTONDOWN/HTCAPTION recipe does NOT start the modal loop on this
  build, child HTTRANSPARENT punch-through delivers hover routing but not
  button messages - SetCapture is what works; and there is NO modal loop, so
  WM_ENTERSIZEMOVE/EXITSIZEMOVE are NOT the lifecycle here (the documented
  deviation from the task's design).

Harness: verify-companion-voice.ps1 grew 83 -> 126 checks (the ov3 contract on
both sides: the page's vision chip labels + thumbnail renderer + drag-mask/
startDrag side, the host's SetCapture lifecycle + hit-test layer, CONTRACT.md
documentation, and the window probe's tool-chip-parser (new labels + the
re-show), screenshot-render (render/expand/stack/minify-hide/turn-local
persistence/drag-exclusion), vision-e2e (real tool + screenshot events against
production) and native-drag (synthetic SendInput drag: tactile tracking +
event pair + geometry + masked-button click) checks).

The 2026-12-15 floating voice companion landed (user-requested): the frameless
topmost overlay window + the voice sidecar (streaming STT in, sentence-pipelined
TTS out, LLM SSE proxy) + the lifecycle/health/overlay modules + the doctor
checks + verify-companion-voice.ps1 (43 checks) + test-voice-overlay-window.ps1
+ test-webview2-mic-probe.ps1 (the mic-in-WebView2 proof). Harness suite now
75+39+67+7+30+146+43 (407), all green. The interim user-reported issues (the
exit-time COM dialog, the window placement) are root-caused, fixed and pinned
by the window probe; measured footprint + latencies live in the voice companion
section. The screen-context hook (active-window capture + OCR) and the desktop
conversation surface are in place as designed - the transcript IS the desktop
conversation surface; OCR waits on a Windows.Media.Ocr binding.

## Cloud vs local cost comparison (2026-12-16)

User-requested dashboard feature: pick one of the top hosted agentic models and see
what the SAME workload would cost on that hosted API versus running it on this
machine - the daily money saved + the daily power usage/cost at the Netherlands
default kWh tariff.

- **modules\cost.ps1** (pure, zero load-time side effects): the curated model table
  (8 rows - Claude Opus/Sonnet 5.5, Gemini 4 Carbon/Neon, GPT-5.5/GPT-5, Grok
  4.7/4.3 - ordered by benchmark standing, each row citing its benchmark + source
  + as-of date; December 2026 prices from the providers' pricing pages and the
  agentic-repo benchmark leaderboards (swebench.com ranks the official SWE-bench
  leaderboards; llm-stats.com / benchlm.ai / alye.ai aggregate)). Refreshing
  prices/benchmarks = EDITING THE TABLE (the KV-table way; the page cites the row).
  The assumption defaults: kwhRateEur 0.34 (NL all-in average Dec 2026 incl.
  energiebelasting + btw - consumentenbond/enfy figures), fxUsdEur 0.85 (assumed),
  dailyTokensM 20 (assumed agentic workload volume), mixInShare 0.85 (agentic
  coding is input-heavy: long contexts, short edits), systemBaselineW 0 (the
  measurement is GPU-only - nvidia-smi sees the GPU, not the rest of the box).
- **state.json schema v3**: the costCompare block { selectedModel ('' = the table
  default), kwhRateEur, fxUsdEur, dailyTokensM } - Migrate-State adds it to v2
  files, Test-StateSchema validates it (a string in a numeric knob = schema-
  invalid -> the .bad + reseed path), the reseed carries it.
- **The worker owns the only full-day power measurement**: Get-CostPowerAgg
  integrates TODAY's analytics-CSV gpu_power_w column (previous-rectangle over
  consecutive observations; gaps > 300 s are not attributed) on the ~60 s slow
  cadence with a 60 s cache; the result rides every snapshot as 'costPower'
  ($null until the first cycle - the same null-until-first-probe contract as the
  gateway fields). The in-memory sample window (~67 min) is NOT enough for a
  daily number - the daily CSV is. status.ps1 projects it ($script:costPower,
  Update-FromSnapshot the only writer).
- **The UI composes everything else** (no new I/O): Get-Wv2State calls
  Get-CostSettings/Get-CostComparison (pure) + adds the live nvidia-smi wattage.
  The web dashboard's CLOUD VS LOCAL panel (web\index.html; web\CONTRACT.md owns
  the contract) carries the model selector + three cells (cloud equivalent /day,
  local GPU energy /day, saved /day - green positive, red negative) + the three
  editable assumption inputs; the cmds setCloudModel + setCost write state.json +
  one cost.changed event each. The classic dashboard (fallback) gets the compact
  Get-CostHeadTxt phrase on head line 2 (guarded - a harness tree without
  cost.ps1 sourced still renders).
- TRAP found + pinned by the harness BEFORE production: a bare [hashtable] does
  NOT expose its entries through .PSObject.Properties (that surface lists the
  hashtable's own Keys/Values/Count) - and the worker's costPower IS a hashtable.
  Get-CostComparison reads it through Get-CostAggField (dictionary indexer first,
  property surface for the PSCustomObject shape). Same family as the @($list)
  trap in Pitfalls.
- **Per-day spend/save (2026-12-16 follow-up)**: the DAILY - LAST 7 DAYS row carries
  the same money story per day. The worker's Get-DailyAgg now also integrates each
  day's gpu_power_w (energyWh) + estimated completion tokens (tokOutM = SUM decode_tPS
  x interval while the decode cell is present - decode is non-null only in flight -
  same 300 s cap); Get-DailyCostRows (pure) turns them into localEur / cloudEur
  (tokOutM / (1 - mixInShare) at the selected model's rates) / savedEur per day, and
  the page renders "spend EUR X" + a green/red "save EUR Y" per cell (cloud
  equivalent in the tooltip; days older than the M10 power column show "spend -",
  idle days a NEGATIVE save - the honest arithmetic).
- verify-companion-cost.ps1 (65 checks): table sanity + provider coverage,
  settings normalization (garbage/out-of-range -> defaults), the cost + energy +
  composition + per-day-row goldens (Opus 5.5 @ 20M tok/day = $128 = EUR 108.80 at
  fx 0.85; a 0.5M-completion day = EUR 18.1333 cloud), schema v3 migration, the
  worker CSV column contract + the 60 s cache + Get-DailyAgg fixtures, and the
  page/contract pins. CI runs it (and the voice harness) now.

Harness suite now 75+39+67+7+30+146+127+65 (556), all green on the combined tree;
the web panel + the per-day row verified live against the mock feed AND the real
companion (browser render + screen capture, no errors).

## Resource gates: the held-load announcement + the resource window (2026-12-19)

When a resource gate holds the model load, the companion used to sit out in silence
(the RAM gate especially: the HIDDEN launcher waits up to 3 min with no visible cue -
the user just stares at a spinner). The three gates are now announced the moment
they start holding, and a window shows what to free:

- **Detection (worker.ps1, Invoke-GateCheck - every tick):**
  - **ramGate** - tails the NEWEST launcher transcript (logs\launcher-*-pid*.log -
    the "waiting for RAM" lines live in the TRANSCRIPT, which the run-log tail never
    saw; attach-at-EOF so a stale episode can't announce itself, 25 s freshness
    because the launcher's own cadence is 10 s, the WARNING line ends the episode
    at once). State fallback when the transcript is unavailable: launcher up +
    server not answering + free RAM < 35 + no "==== start" since the last
    "==== launcher up" (the run-log epoch pair). $script:RamGateGiB MIRRORS
    run-basalt.ps1's constant - OBSERVE-ONLY, the launcher's gate logic is untouched.
  - **vramGate** - server up + model unloaded + free VRAM below the need: the
    default entry's min-free-vram-mib when set (OFF by default - service_core.py),
    else the 6144 MiB floor ($script:VramGateFloorMiB - below it no Basalt load
    starts on this 16 GiB card). A GpuBusy log line ("the GPU is in use by another
    program: ...") enriches the numbers best-effort - it is returned as a 503 body,
    not logged, so the state comparison is the real detector. Holders: nvidia-smi
    compute-app PIDs -> names (Windows/WDDM: amounts unreadable, the PIDs still say
    WHO holds the card).
  - **diskGate** - free space <= $script:DiskGuardMinGiB while the UI's guard prompt
    is active (disk.ps1 marks the Ctl 'diskGate' when Confirm-DiskSpace fires - the
    prompt itself is unchanged) or a launcher is coming up with the disk low.
- **Announcement (edge-triggered, the burst pattern):** each gate latches ONE
  announcement per episode - the message rides the snapshot's gateAnnounce ONLY on
  the tick it goes active; status.ps1 toasts it ('Load held') + auto-opens
  Show-GateWindow; gate.hold/gate.release events close the episode; the active
  gates join the health reasons (Add-GateReasons - the red "not responding" branch
  carries them too, so the chip explains the hold).
- **The window (modules\gate-window.ps1, Show-GateWindow):** dark, FixedDialog,
  modal (the Show-KvWindow pattern); ADAPTS to the blocking gate (the holding
  panel goes amber + the header names it; all three panels stay live). Memory:
  free-vs-gate line + top-10 by working set. GPU: free-vs-need + the holder list
  (Basalt's own first, then by dedicated VRAM largest-first; per-process amounts
  come from Windows' "GPU Process Memory" performance counters - Task Manager's
  own source, 2026-12-21 - with nvidia-smi's compute-app PID list as the fallback
  when the counters are unavailable). Disk: free-vs-headroom + the
  proceed-reminder. Every row has an End button (taskkill /F; /T for Basalt's own
  - confirmed first, the engine you wait on must not die by accident; a permissions
  failure points at Task Manager) + an 'Open Task Manager' button + Close; a 4 s
  timer refreshes while open - the row lists update IN PLACE keyed by pid
  (Fill-GateRowList + a per-panel RowMap; the 2026-12-21 scroll-jump fix: the old
  wholesale rebuild reset the scroll position every tick); the window is
  re-entrancy-guarded ($script:gateWin).
  The tray's permanent 'Memory and resource usage...' item opens the same window
  any time. Measured HERE on the window's own timer (the Show-CompanionHealth
  precedent); the 2 s poll tick stays I/O-free.
- Pitfalls found building it (pinned by test-gate-window.ps1): PowerShell variable
  names are case-INSENSITIVE - a $script:VramGateNeedMiB CONSTANT would be the same
  variable as the $script:vramGateNeedMiB state initialization and get wiped by it;
  ConcurrentDictionary has NO 1-argument Remove on this binder (TryRemove + [ref]);
  ColumnStyleCollection.Add returns an Int32 index and Application.SetHighDpiMode
  returns a Boolean on this build - bare calls emit into the pipeline ([void] them).

test-gate-window.ps1 (50 checks): the worker's gate detection against fixtures
(episode edges, fallback, VRAM comparison, disk marker, health reasons, events) +
the full module chain + the window itself headless + the 2026-12-21 UX pins
(Section 3: the GPU Process Memory counter pipeline, Fill-GateRowList's IN-PLACE
refresh, the permanent GitHub tray item). CI does NOT run it yet (the
window probe wants an interactive session); the eight verify-*.ps1 harnesses stay
the CI gate. Since 2026-12-29 the voice harness's WINDOW PROBE (section C) also
degrades to a NOTE on a bare CI checkout (no C:\Basalt engine tree: the probe
needs the mic, the engine on 8081, the kokoro TTS assets and this box's screen
geometry - the gate-window precedent; the 2026-12-29 CI run proved every runner
failure environmental, the structural contract checks passed there); the dev
machine runs the probe in full. Harness suite now 75+39+67+7+30+146+127+65+50 (606), all green.

The 2026-12-28 quick-win program (plan
`C:\Users\<user>\.opencode\plan\basalt-companion-quickwins-2026-12-28.md`,
29-item wishlist -> 10 quick wins in 4 waves) is in flight. **Wave 1 landed as
`2d062fe`** (notification policy: gate-flap damper, quiet hours + mute marker,
stop-aware alerts + scheduled one-shot start, state schema v5, new
`modules\notify.ps1` + `test-notify-policy.ps1` (106 checks); suite 735 green)
**plus the lead's dashboard-renderer fix `c134711`** (dedicated webview2-dash
UDF + ghost-window liveness guards - see the empty-window pitfall and the
RUNBOOK's 2026-12-28 sections). Waves 2 (event viewer / crash bundle / config
history) and 3 (daily digest / client-alignment doctor checks) run in parallel
build sessions; Wave 4 (voice PTT hotkey + macros, needs the v5 `voice.hotkey`
block shipped by Wave 1) follows. Live companion restarted 22:50 on the new
tree; the web dashboard renders again. **Wave 2 landed as `8091123`**
(log-viewer / crash-report / config-history + test-visibility 100 checks +
robustness 113) plus the lead's voice-probe UDF override (kills the 82/45
voice flake at its root); Waves 3 and 5 run in parallel; Wave 4 queues next.
**Wave 5 landed as `80d8d84`** (mcp-server.ps1 stdio MCP server + modules\ops.ps1
+ test-mcp-server 126 checks; registered in opencode.jsonc's mcp section;
live smoke passed through the real MCP client path - companion_status +
list_models return live data). **Wave 3 landed as `1f3015d`** (daily digest with
the marker-latch-restore semantics + client-alignment doctor checks; suite
1057 across 13 harnesses). **Wave 4 landed as `7a0a610`** (PTT hotkey Ctrl+F1
hold-to-talk + quick-prompt macros; voice 174; suite 1104) and the program is
COMPLETE: all five waves plus the lead fixes (voice-probe UDF, wv2 UDF +
ghost guards, config-history tie-break, midnight analytics scope). The daily
digest verified in production at 00:30:07 on 2026-12-29. Deferred: MCP-3,
the timers mtime watcher, and the wishlist's L/XL items.

The 2026-12-29 suspend/resume memory switch + the tray menu declutter landed
(user request): modules\suspend.ps1 (Start-Suspend/Resume-Suspend; state
schema v6 records the running backend, the voice sidecar + overlay presence,
the intentional-stop marker state + the reclaim accounting; resume restores
the recorded last state through the normal start paths) + the web dashboard's
MEMORY panel (cmd toggleSuspend; the chip mirrors ACTIVE/SUSPENDED) + the tray
Server-group item (the label flips with the state). The alert-suppression seam
is the EXISTING intentional-stop marker; the timers' stop-completion toast
routes through Test-SuspendActive; the gateway S5 latch may fire one "backend
down" episode during a long suspend - accepted (the backend genuinely is
down). The flat ~24-item tray menu became 3 primary actions + 6 named groups
(the user report "very crowded and noisy"); every item keeps its handler +
projection - only the placement changed. New tests\test-suspend.ps1 (86
checks, headless, in CI); the fidelity harness's section 10 + the gate-window
GitHub pin follow the new structure; suite now 1259 across 14 harnesses, all
green. The live companion restarted on the new tree.

The 2026-12-29 audit-remediation program (P1-P8, the user-approved wave) landed
in ten commits: P1 90b2d97 (the ONE machine-path config source), P2+P3 d742262
(the vendored TTS fallback that fails loudly + the Python dependency
manifest), P4 fb2bca0 (the voice tool-loop guardrails: the confirm-before-act
knob - schema v7 - + the events.jsonl audit trail + the per-startup sidecar
token gate), P5 cf3d53a (the ntfy trust-model docs), P6 ef3125a (the opt-in
honest handoff exit code), P7 f638463 (the MCP protocolVersion negotiation +
the capped stdin reader), P8 b42e4e9/893a4c1/5cc7fc2/05b2f8a (the count
reconciliation + the CHANGELOG + the issue templates + the inline-JS
extraction + the tray-voice/worker-gates module split). Every harness stayed
green through the wave; the suite stands at 1317 checks across the 14
harnesses (the canonical table above); the live companion runs the new tree.
Known non-green (pre-existing, proven identical on the pre-P4 tree): the
test-voice-sessions screen-tool check - the engine 0.12.0 answers "what
window is open" with list_windows instead of look_at_screen (model-behaviour
drift, not a companion regression).

The 2027-01-02 About dialog landed as `modules\about.ps1` + the tray's **Help &
about > About Basalt Companion...** group. The fixed-size dialog has Overview,
Support, Privacy & data, and Legal & credits tabs; live status/build/path metadata
is derived from state, CHANGELOG.md and Git, and quick actions leave it open as
a launchpad while the selected destination is brought to the front. The privacy tab states network contacts,
local files/retention and sharing cautions without reading secrets or conversations;
the legal tab links the MIT file, third-party notices and project credits. The
local RUNBOOK action opens `C:\Basalt\RUNBOOK.md`. Fidelity now has 143 checks
(38 base + two click + three launchpad), suspend/tray adds four (93 total), and
the canonical suite is now 1397 checks across the 14 harnesses; all four tabs
were also visually inspected.

The 2027-01-02 verification UX wave added `tests\run-companion-suite.ps1`,
`suite.ps1`, `suite.manifest.json` and the standalone 41-check
`test-companion-suite.ps1`. The visible runner shows per-harness detail, steps,
checks, elapsed and ETA; auto/focused mode selects from Git changes and full mode
retains the release gate. CI push/PR now uses auto selection, while manual
workflow_dispatch runs the full canonical suite + runner self-test. After the
About launchpad changes, the focused runner passed 5/5 harnesses and 649/649
checks; the standalone runner self-test is also re-verified before release.

## Related

- Sister repo: `D:\_code\basalt-tailnet-gateway` (PUBLIC since 2026-12-29:
  github.com/LTDCrunck/basalt-tailnet-gateway, MIT) — Caddy gateway binding the
  Tailscale IP only, Bearer-token gated, proxies to loopback 8081. The Caddyfile pins
  the PORT and binds the IP through `{$BASALT_TAILNET_IP}` (autostart.vbs injects it
  at every start - ADR-8); the literal tailnet IP lives in no public file.
  Ops recipes in its `docs\runbook.md`; health gauntlet `scripts\verify.ps1`. The
  companion probes its state + spawns its scripts (Wave A - see the tailnet gateway
  awareness section); the repo stays the source of truth for its config.
- Strata (the other backend): `C:\Users\<user>\Strata` launcher (R/P/K flag menu) +
  `%LOCALAPPDATA%\Strata\launch\*.json` run configs.
- Client side: OpenCode/OpenChamber on `peer-01` reaches this box only through the
  tailnet gateway; local OpenCode uses `opencode.jsonc` provider `basalt` (8081).
