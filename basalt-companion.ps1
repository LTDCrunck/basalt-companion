# basalt-companion.ps1 - Basalt tray companion + live dashboard
# Zero dependencies: PowerShell 7 + WinForms. Polls http://127.0.0.1:8081/v1/status,
# tails the launcher run-log and the newest engine.log, checks GitHub (engine releases)
# and Hugging Face (pack revisions) for updates, toasts when something is new.
#
# Machine paths (audit P1, 2026-12-29): ONE config source - companion.config.json
# next to this script (+ BASALT_* env overrides), resolved by modules\paths.ps1
# into this script's scope; missing/invalid config degrades to $PSScriptRoot-
# relative defaults (the pre-audit values) with a logged warning.
#
# Handoff: the tray menu can switch the machine between Basalt (Qwen4, port 8081) and
# Strata (IQ3_S Flash-Next) - one model server fits this RAM/VRAM at a time. During a
# handoff Strata takes port 8081 with aliases for the pinned model IDs, so clients
# (opencode.jsonc etc.) never change. The work runs in handoff.ps1 (hidden); this
# script watches handoff-result.json, commits the new mode and toasts.
#
# Tray:  left-click = dashboard, right-click = menu (start/stop/restart, handoff, open files,
#        check updates now, exit). Icon colour: green healthy / yellow degraded / red down.
# Start: pwsh -NoProfile -ExecutionPolicy Bypass -STA -File C:\Basalt\companion\basalt-companion.ps1
#        (-ShowVoiceOverlay opens the floating voice companion at startup;
#         start-voice-companion.cmd is the shortcut)
#
# Module map - single entry point. The former monolith was split (2026-12-09) into
# dot-sourced files under modules\. Dot-sourcing runs each module in THIS script's
# scope, so the $script:-scoped state and functions stay shared exactly as before.
# Load order matters because a few modules run top-level statements at load time:
#   modules\paths.ps1           the ONE machine-path config source (audit P1,
#                               2026-12-29): companion.config.json + BASALT_* env
#                               overrides -> $PSScriptRoot-relative defaults.
#                               Dot-sourced + Initialize-CompanionPaths FIRST;
#                               projects $CompanionDir/$BasaltDir/$PwshExe/
#                               $StateFile/$LogFile/$Gateway*/$TtsSetupExe/...
#                               into this script's scope.
#   modules\logging.ps1         CLog/Log-Throttled + the "companion starting" log line
#   modules\icon.ps1            Basalt.Companion process identity + shared multi-size
#                               application icon; load after logging and BEFORE the
#                               first window is created (taskbar grouping depends on it)
#   modules\state.ps1           palette, state.json load/save, all $script: runtime
#                               variables (the single-instance mutex sits between these
#                               two in the entry script - `exit` in a dot-sourced file
#                               does not stop the caller, so it must live here)
#   modules\analytics.ps1       daily CSV persistence of every sample row (analytics\;
#                               the worker dot-sources its OWN copy and does the writing)
#   modules\process-tree.ps1    serve-tree / launcher process discovery + stop/start
#   modules\disk.ps1            free-space measurement + the confirm-gate in front of
#                               the server-(re)start entry points (M7, 2026-12-13;
#                               2026-12-19: a fired prompt also marks the Ctl so the
#                               resource-gate announcement covers the disk gate too)
#   modules\events.ps1          structured event log (M5, 2026-12-13): one JSON object
#                               per line to events.jsonl - handoff episodes share a corr
#                               GUID; health transitions/bursts, model switches,
#                               disk-guard decisions and config rejections too
#   modules\gateway.ps1         tailnet/gateway awareness (Wave A G1+G6, 2026-12-14):
#                               live Caddyfile bind parse + tailscale state + token/ACL
#                               + 401/200 probes -> the composite remote-access verdict
#                               (Get-GatewayStatus). Zero load-time side effects.
#   modules\cost.ps1            cloud-vs-local cost comparison (2026-12-16): the curated
#                               hosted-agentic-model table (SWE-bench leaderboard order,
#                               provider pricing pages, as-of 2026-12) + the pure savings
#                               math (Get-CostSettings/Get-CostComparison/
#                               Get-GpuEnergyFromSamples). Zero load-time side effects;
#                               dot-sourced by the UI AND by the worker pipeline.
#   modules\notify.ps1          the notification policy (quickwins W1, 2026-12-28):
#                               the pure gate-announce damper decision (Test-GateAnnounce,
#                               the worker's Invoke-GateCheck), quiet hours (Get-NotifyPolicy
#                               /Test-QuietNow/Test-NotifyQuiet - the UI's toast sites) +
#                               the one-shot mute marker. Zero load-time side effects;
#                               dot-sourced by the UI AND by the worker pipeline. MUST
#                               precede status/tray/timers/worker-host.
#   modules\dashboard-geom.ps1  dashboard window size+place preservation (final feature,
#                               2026-12-13): state.json's dashboardGeom record per window;
#                               debounced LocationChanged/SizeChanged save, window
#                               creation restores
#   modules\status.ps1          UI-side projection ONLY since the 2026-12-13 UI-thread
#                               split: Update-FromSnapshot applies the worker's snapshot
#                               to the display state; plus Set-Mode + the formatters.
#   modules\updates.ps1         GitHub engine + Hugging Face pack update checks
#   modules\worker-host.ps1     spawns/drains/respawns the background poll pipeline
#   modules\worker.ps1          NOT dot-sourced: the pipeline script body itself - ALL
#                               blocking I/O (status HTTP, nvidia-smi/CIM, log tails,
#                               sampling, health + burst evaluation) runs there
#   modules\dashboard.ps1       classic WinForms window: cached-bitmap spline charts,
#                               today-binned timeline, status chip, visibility watchdog
#   modules\dashboard-wv2.ps1   WebView2 dashboard host + Show-Dashboard dispatcher
#                               (web\index.html; classic window stays as fallback)
#   modules\voice-service.ps1   floating voice companion lifecycle (2026-12-15):
#                               spawn/health/respawn/stop the voice sidecar
#                               (voice\server.py, port 8378) in the worker-host
#                               pattern; the blocking probing rides a separate
#                               runspace (modules\voice-health.ps1); events
#                               voice.start/stop/up/down
#   modules\voice-overlay.ps1   the floating assistant window: frameless topmost
#                               WebView2 (web\voice\index.html served by the
#                               sidecar), drag + geometry persistence
#                               (dashboardGeom.voice), permission-allow wiring,
#                               health-gated navigate; Show-VoiceOverlay
#   modules\voice-health.ps1    NOT dot-sourced - the sidecar health probe loop
#                               (spawned by voice-service.ps1 like worker.ps1)
#   modules\suspend.ps1         the suspend/resume memory switch (2026-12-29):
#                               stops the engine + the voice sidecar and
#                               reclaims their RAM/VRAM, recording what was
#                               running (state.json's suspend block, schema v6);
#                               resume restores the last state exactly. The
#                               dashboard's MEMORY panel + the tray Server-group
#                               item are its two surfaces. Zero load-time side
#                               effects (the disk.ps1 pattern).
#   modules\models.ps1          model-selector tables + Basalt/Strata selection logic
#   modules\kv.ps1              KV presets, config writers, fine-tune window
#   modules\handoff-ui.ps1      handoff result tail, Start-Handoff, base-config lookup
#   modules\gate-window.ps1     the resource gate window (2026-12-19): what is
#                               consuming the blocked resource (RAM top-10 / GPU
#                               holders / disk headroom) + the End buttons to free
#                               it; auto-opened by the gate announcement (status.ps1)
#                               and by the tray's 'Memory and resource usage...'
#   modules\config-history.ps1  config history (quickwins W2 #24, 2026-12-28):
#                               Copy-ConfigSnapshot snapshots basalt_config.json
#                               BEFORE every config write (config-history\, keep
#                               20, .trigger sidecars); the "Config history..."
#                               window lists/diffs/restores them. Zero load-time
#                               side effects; the writers in kv/models/handoff-ui
#                               call it at runtime.
#   modules\log-viewer.ps1      the unified log & event viewer (quickwins W2 #16,
#                               2026-12-28): Show-EventViewer - a read-only window
#                               over events.jsonl (source/class/search/corr
#                               filters, pretty-printed detail pane). Read-only:
#                               writes no events.
#   modules\crash-report.ps1    the crash-snapshot bundle (quickwins W2 #9,
#                               2026-12-28): New-CrashBundle stages the log tails
#                               + config copies and fires a hidden runner (doctor
#                               read-only + summary + zip + prune into
#                               C:\Basalt\crash-reports); the completion toast
#                               carries the zip path.
#   modules\tray-voice.ps1      the voice PTT + quick-prompts + confirm tray surfaces
#                               (audit P8d split from tray.ps1, 2026-12-29): the
#                               Quickwins W4 voice push-to-talk machinery
#                               (RegisterHotKey on a HIDDEN owner form + the WM_HOTKEY
#                               message filter + the 30 ms release poll -
#                               Initialize-VoicePttHotkey is the entry's run-section
#                               hook) + the key-setting dialog + the 'Voice quick
#                               prompts...' item + the confirm-knob readers. MUST
#                               dot-source before tray.ps1 (the menu construction
#                               reads its state + knob readers at load time).
#   modules\tray.ps1            tray icon, toast (fire-and-forget), context menu; runs
#                               Rebuild-Menu at load time, so it must follow the dashboards.
#   modules\timers.ps1          2 s UI drain timer (applies snapshots + renders),
#                               visibility-watch draw timer, update-check timers
#   modules\watchdog.ps1        NOT dot-sourced - standalone restart watchdog, spawned
#                               hidden below (and re-registered by register-watchdog.ps1)
# The run section at the bottom then starts the poll worker, optionally shows the
# dashboard and enters the WinForms message loop.
param([switch]$ShowDashboard, [switch]$ShowVoiceOverlay)

$ErrorActionPreference = 'Continue'

# ---------- machine paths: ONE config source (audit P1, 2026-12-29) ----------
# companion.config.json next to this script (+ BASALT_* env overrides) ->
# modules\paths.ps1 resolves it and projects $CompanionDir/$BasaltDir/$PwshExe/
# $StateFile/$LogFile/$HoResultFile/$HoLogFile/$HoEngineLog/$StrataLaunchDir/
# $Gateway*/$TailscaleExe/$CrashReportDir/$EngineCacheRoot/$OpenCodeJson/
# $TtsSetupExe into THIS script's scope. A missing/invalid config degrades to
# the $PSScriptRoot-relative defaults (the pre-audit values) + warnings (logged
# once logging.ps1 is up). The historical literals live in paths.ps1 only; on
# another machine the one file to edit is companion.config.json.
. "$PSScriptRoot\modules\paths.ps1"
Initialize-CompanionPaths | Out-Null

$Dir         = $script:CompanionDir    # this script's directory (the repo root)
$FnSeedFile  = "$Dir\fn-local-sha.txt"
$StatusUrl   = "http://127.0.0.1:8081/v1/status"
$RunLogDir   = "$BasaltDir\logs"
$LauncherPs1 = "$BasaltDir\run-basalt.ps1"
# handoff (Basalt <-> Strata) pieces - $HoResultFile/$HoLogFile/$HoEngineLog are
# projected by Initialize-CompanionPaths (the $HoEngineLog stem matches
# handoff.ps1's baseStem default; iq3_s-256k retired 2026-12-21, 7592bd8)
$HandoffPs1   = "$Dir\handoff.ps1"
# model selector + KV pieces ($StrataLaunchDir is projected)
$PinnedChatId      = 'Qwen4-35B-A3B'          # the model ID this chat pins in opencode.jsonc (provider basalt)
# Strata qwen4 family KV sizes (strata_control\qwen4_fit.py): bytes/token + the sparse-attention
# indexer (always on top). Per-1k-token costs in the KV window derive from these.
# 2026-12-24 (0.11 alignment 1.1): + nvfp4 (= q4_0's old spelling in Basalt 0.8.0+, AGENTS.md)
# and k8v5 = 8160 PROVISIONAL (mirrors k8v4 - experimental, no published per-token cost). These
# two feed the Basalt FALLBACK validation path (the live path validates against /v1/models
# kv.supported); the Strata engine takes fp16/int8/fp8/k8v4/q4_0 only (qwen4_family.py
# KV_CHOICES - the Strata paths key on modules\kv.ps1 $script:StrataKvModes instead).
$KvBytesPerToken   = @{ fp16 = 20480; int8 = 10560; fp8 = 10560; k8v4 = 8160; q4_0 = 5760; nvfp4 = 5760; k8v5 = 8160 }
$KvIndexerBytes    = 1280
# tailnet gateway pieces (Wave A, 2026-12-14): the gateway repo stays the SOURCE
# OF TRUTH (orchestrate, never re-implement). The companion-side install
# constants ($GatewayRepoDir/$GatewayCaddyfile/$GatewayTokenFile/
# $GatewayAccessLog/$GatewayStartupLog/$GatewayAutostart/$GatewayVerifyPs/
# $GatewayRotatePs + $TailscaleExe) are projected by Initialize-CompanionPaths
# from the single config source (audit P1). modules\gateway.ps1 mirrors the
# same defaults (guarded) for the worker pipeline, which receives them via
# worker-host's $Cfg.
# floating voice companion (2026-12-15): the voice sidecar (voice\server.py on
# port 8378 - 8377 is the playroom, 8081 stays the engine invariant), its
# overlay page and its STT model hardlinks. modules\voice-service.ps1 spawns /
# health-probes / respawns the sidecar; modules\voice-overlay.ps1 hosts the
# frameless topmost WebView2 window. The TTS engine (kokoro-sapi setup.exe) is
# referenced by absolute path ($TtsSetupExe, projected by
# Initialize-CompanionPaths; assets shared under %LOCALAPPDATA%\KokoroSapi).
# P2 (2026-12-29): the resolution prefers the OpenChamber session build and
# falls back to the COMMITTED voice\setup.exe - the sidecar resolves the same
# candidates and fails loudly when neither exists.
$VoiceDir       = "$Dir\voice"
$VoiceServerPy  = "$VoiceDir\server.py"
$VoiceLogPath   = "$VoiceDir\voice-service.log"
$VoiceHealthScript = Join-Path $PSScriptRoot 'modules\voice-health.ps1'
$VoiceSvcPort   = 8378
$VoiceWebDir    = "$Dir\web\voice"
$VoiceModelsDir = "$Dir\models\stt"
# WinForms wants an STA thread; if launched without -STA, relaunch ourselves correctly.
if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne [System.Threading.ApartmentState]::STA) {
    $reArgs = @('-NoProfile','-ExecutionPolicy','Bypass','-STA','-File',$PSCommandPath)
    if ($ShowDashboard) { $reArgs += '-ShowDashboard' }
    if ($ShowVoiceOverlay) { $reArgs += '-ShowVoiceOverlay' }
    Start-Process -FilePath $PwshExe -ArgumentList $reArgs -WindowStyle Hidden
    exit 0
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
# Win32 helpers: in this environment Form.Show() before the message loop can leave the
# real window without WS_VISIBLE (WinForms thinks it is visible, the desktop never sees
# it). IsWindowVisible tells us the truth; ShowWindow/SetWindowPos force the desktop.
Add-Type @'
using System;
using System.Runtime.InteropServices;
public class W32Show {
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int nCmdShow);
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
}
'@
# High-DPI: per-monitor V2 keeps every WinForms surface crisp on mixed-DPI setups.
# Must run before the first window is created. If the mode is unavailable on this
# build, fall back to system-aware; if even that fails, carry on with the default.
try { [System.Windows.Forms.Application]::SetHighDpiMode([System.Windows.Forms.HighDpiMode]::PerMonitorV2) }
catch { try { [System.Windows.Forms.Application]::SetHighDpiMode([System.Windows.Forms.HighDpiMode]::SystemAware) } catch {} }
[System.Windows.Forms.Application]::EnableVisualStyles()

if (-not (Test-Path $Dir)) { New-Item -ItemType Directory -Path $Dir -Force | Out-Null }

# ---------- modules (dot-sourced into this script's scope; order matters) ----------
. "$PSScriptRoot\modules\logging.ps1"
. "$PSScriptRoot\modules\icon.ps1"
Initialize-BasaltAppIdentity
# Audit P1: surface any path-config degradation (missing/invalid
# companion.config.json, absent TTS exe) in the human log.
foreach ($w in @($script:CompanionConfigWarnings)) { CLog "paths: $w" }

# ---------- single instance ----------
# NB: stays in the entry script on purpose - `exit` inside a dot-sourced module file
# only ends that file, it does not stop the caller (verified 2026-12-09).
$script:mutex = New-Object System.Threading.Mutex($false, 'BasaltCompanionMutex')
if (-not $script:mutex.WaitOne(0, $false)) { CLog "another instance is running - exiting"; exit 0 }
# A fresh start clears the deliberate-exit marker: a stale .exited would make the
# watchdog leave a later crash "deliberately exited" forever (the marker is only
# meaningful between a user exit and the next start).
try { $exitedMarker = Join-Path $Dir '.exited'; if (Test-Path $exitedMarker) { Remove-Item $exitedMarker -Force; CLog '.exited marker cleared - fresh start' } } catch {}

. "$PSScriptRoot\modules\state.ps1"
. "$PSScriptRoot\modules\analytics.ps1"
. "$PSScriptRoot\modules\process-tree.ps1"
. "$PSScriptRoot\modules\disk.ps1"
. "$PSScriptRoot\modules\events.ps1"
. "$PSScriptRoot\modules\gateway.ps1"
. "$PSScriptRoot\modules\cost.ps1"
. "$PSScriptRoot\modules\notify.ps1"
. "$PSScriptRoot\modules\dashboard-geom.ps1"
. "$PSScriptRoot\modules\status.ps1"
. "$PSScriptRoot\modules\updates.ps1"
. "$PSScriptRoot\modules\worker-host.ps1"
. "$PSScriptRoot\modules\dashboard.ps1"
. "$PSScriptRoot\modules\dashboard-wv2.ps1"
. "$PSScriptRoot\modules\voice-service.ps1"
. "$PSScriptRoot\modules\voice-overlay.ps1"
. "$PSScriptRoot\modules\tray-voice.ps1"   # the voice PTT/quick-prompt/confirm tray surfaces (audit P8d split from tray.ps1; MUST load before tray.ps1 - the menu construction reads its state + knob readers)
. "$PSScriptRoot\modules\suspend.ps1"
. "$PSScriptRoot\modules\models.ps1"
. "$PSScriptRoot\modules\kv.ps1"
. "$PSScriptRoot\modules\handoff-ui.ps1"
. "$PSScriptRoot\modules\gate-window.ps1"
. "$PSScriptRoot\modules\config-history.ps1"
. "$PSScriptRoot\modules\log-viewer.ps1"
. "$PSScriptRoot\modules\crash-report.ps1"
. "$PSScriptRoot\modules\about.ps1"
. "$PSScriptRoot\modules\tray.ps1"
. "$PSScriptRoot\modules\timers.ps1"

# ---------- global exception safety-net ----------
# Registered after the modules (CLog/Toast exist) and before Application.Run().
# Both handlers only log + toast; neither rethrows (the ThreadException handler must
# not rethrow or the message loop dies), and a broken toast can never crash a handler
# (each half has its own try/catch).
try {
    [System.Windows.Forms.Application]::Add_ThreadException([System.Threading.ThreadExceptionEventHandler]{
        param($sender, $e)
        try { CLog "thread exception: $($e.Exception.Message) | stack: $($e.Exception.ScriptStackTrace)" } catch {}
        try { if ($script:tray) { Toast 'Companion' "Unexpected error: $($e.Exception.Message)" 'Error' } } catch {}
    })
} catch { CLog "Add_ThreadException failed: $($_.Exception.Message)" }
try {
    [AppDomain]::CurrentDomain.add_UnhandledException([System.UnhandledExceptionEventHandler]{
        param($sender, $e)
        try {
            $detail = $e.Exception.ToString()
            try { if ($e.Exception.ObjectData) { $detail += " | objectdata: $(($e.Exception.ObjectData | Out-String).Trim())" } } catch {}
            CLog "unhandled exception (terminating=$($e.IsTerminating)): $detail"
        } catch {}
        try { if ($script:tray) { Toast 'Companion' "Fatal error: $($e.Exception.Message)" 'Error' } } catch {}
    })
} catch { CLog "add_UnhandledException failed: $($_.Exception.Message)" }

# ---------- watchdog self-spawn ----------
# The primary resilience layer: a persistent hidden watchdog (modules\watchdog.ps1)
# restarts the companion if it ever dies. 'BasaltWatchdogMutex' held => one is already
# running. A spawn failure must never stop the companion - the scheduled task from
# register-watchdog.ps1 is the belt-and-braces layer.
try {
    $wdMutex = New-Object System.Threading.Mutex($false, 'BasaltWatchdogMutex')
    if ($wdMutex.WaitOne(0, $false)) {
        Start-Process -FilePath $PwshExe -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File',"$Dir\modules\watchdog.ps1") -WindowStyle Hidden
        try { $wdMutex.ReleaseMutex() } catch {}
        CLog 'watchdog: spawned a persistent watchdog instance'
    }
    $wdMutex.Dispose()
} catch { CLog "watchdog spawn failed: $($_.Exception.Message)" }

# ---------- poll worker (2026-12-13 UI-thread split) ----------
# The background pipeline that owns ALL blocking I/O (status HTTP with its 2 s timeout,
# nvidia-smi/Get-CimInstance, the run-log/engine.log tails, sampling + analytics writes,
# process-tree counts, health/burst evaluation). The UI timer (timers.ps1) only drains
# snapshots and renders. Start it BEFORE showing any dashboard so first paint has data
# as soon as the first worker tick (~2-4 s) lands.
Start-Worker

# ---------- run ----------
if ($ShowDashboard) {
    try { Show-Dashboard } catch { CLog "startup show failed: $($_.Exception.Message) | stack: $($_.ScriptStackTrace)" }
}
if ($ShowVoiceOverlay) {
    try { Show-VoiceOverlay 'startup' } catch { CLog "voice overlay show failed: $($_.Exception.Message) | stack: $($_.ScriptStackTrace)" }
}
# Voice push-to-talk (quickwins W4 #18): install the WM_HOTKEY message filter +
# register the global hotkey per state.json voice.hotkey BEFORE the message
# loop (the filter must be in the loop). A disabled knob registers nothing;
# a failure never stops the companion (the tray item remaps; the label projects
# the failure).
try { Initialize-VoicePttHotkey } catch { CLog "voice-ptt init failed: $($_.Exception.Message)" }
CLog "entering message loop"
try {
    [System.Windows.Forms.Application]::Run()
} finally {
    CLog 'companion exiting'
    # Deliberate-exit marker (tray menu "Exit companion" sets $script:reallyExit):
    # the watchdog leaves a companion down while .exited exists - it is written
    # BEFORE the mutex is released so the watchdog can never race a restart in.
    if ($script:reallyExit) {
        try { Set-Content -Path (Join-Path $Dir '.exited') -Value (Get-Date -Format o) -NoNewline -ErrorAction Stop }
        catch { CLog ".exited marker write failed: $($_.Exception.Message)" }
    }
    try { Close-Wv2Dashboard } catch {}
    try { Close-VoiceOverlay } catch {}
    try { Unregister-VoicePttHotkey } catch {}
    try { Stop-VoiceService 'exit' } catch {}
    try { Stop-Worker } catch {}
    try { $script:tray.Visible = $false; $script:tray.Dispose() } catch {}
    try { $script:mutex.ReleaseMutex(); $script:mutex.Dispose() } catch {}
}
