# basalt-companion.ps1 - Basalt tray companion + live dashboard
# Zero dependencies: PowerShell 7 + WinForms. Polls http://127.0.0.1:8081/v1/status,
# tails the launcher run-log and the newest engine.log, checks GitHub (engine releases)
# and Hugging Face (pack revisions) for updates, toasts when something is new.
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
#
# Module map - single entry point. The former monolith was split (2026-12-09) into
# dot-sourced files under modules\. Dot-sourcing runs each module in THIS script's
# scope, so the $script:-scoped state and functions stay shared exactly as before.
# Load order matters because a few modules run top-level statements at load time:
#   modules\logging.ps1         CLog/Log-Throttled + the "companion starting" log line
#   modules\state.ps1           palette, state.json load/save, all $script: runtime variables
#                               (the single-instance mutex sits between these two in the
#                               entry script - `exit` in a dot-sourced file does not stop
#                               the caller, so it must live here)
#   modules\analytics.ps1       daily CSV persistence of every Add-Sample row (analytics\)
#   modules\process-tree.ps1    serve-tree / launcher process discovery + stop/start
#   modules\status.ps1          /v1/status polling, health, RAM/VRAM sampling,
#                               run-log + engine.log tailing, Add-Sample
#   modules\updates.ps1         GitHub engine + Hugging Face pack update checks
#   modules\dashboard.ps1       dashboard window, charts, timeline, visibility watchdog
#   modules\models.ps1          model-selector tables + Basalt/Strata selection logic
#   modules\kv.ps1              KV presets, config writers, fine-tune window
#   modules\handoff-ui.ps1      handoff result tail, Start-Handoff, base-config lookup
#   modules\tray.ps1            tray icon, toast, context menu; runs Rebuild-Menu at
#                               load time, so it must follow models/kv/updates/handoff-ui
#   modules\timers.ps1          poll/draw/update/first-check timers (started at load)
# The run section at the bottom then optionally shows the dashboard and enters the
# WinForms message loop.
param([switch]$ShowDashboard)

$ErrorActionPreference = 'Continue'

$Dir         = $PSScriptRoot          # this script's directory (C:\Basalt\companion)
$BasaltDir   = Split-Path -Parent $Dir
$StateFile   = "$Dir\state.json"
$LogFile     = "$Dir\companion.log"
$FnSeedFile  = "$Dir\fn-local-sha.txt"
$StatusUrl   = "http://127.0.0.1:8081/v1/status"
$RunLogDir   = "$BasaltDir\logs"
$LauncherPs1 = "$BasaltDir\run-basalt.ps1"
$PwshExe     = 'C:\Program Files\PowerShell\7\pwsh.exe'
# handoff (Basalt <-> Strata) pieces
$HandoffPs1   = "$Dir\handoff.ps1"
$HoResultFile = "$Dir\handoff-result.json"
$HoLogFile    = "$Dir\handoff.log"
$HoEngineLog  = 'C:\Users\<user>\AppData\Local\Strata\launch\iq3_s-256k-handoff.engine.log'
# model selector + KV pieces
$StrataLaunchDir   = 'C:\Users\<user>\AppData\Local\Strata\launch'
$PinnedChatId      = 'Qwen4-35B-A3B'          # the model ID this chat pins in opencode.jsonc (provider basalt)
# Strata qwen4 family KV sizes (strata_control\qwen4_fit.py): bytes/token + the sparse-attention
# indexer (always on top). Per-1k-token costs in the KV window derive from these.
$KvBytesPerToken   = @{ fp16 = 20480; int8 = 10560; fp8 = 10560; k8v4 = 8160; q4_0 = 5760 }
$KvIndexerBytes    = 1280

# WinForms wants an STA thread; if launched without -STA, relaunch ourselves correctly.
if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne [System.Threading.ApartmentState]::STA) {
    $reArgs = @('-NoProfile','-ExecutionPolicy','Bypass','-STA','-File',$PSCommandPath)
    if ($ShowDashboard) { $reArgs += '-ShowDashboard' }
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
[System.Windows.Forms.Application]::EnableVisualStyles()

if (-not (Test-Path $Dir)) { New-Item -ItemType Directory -Path $Dir -Force | Out-Null }

# ---------- modules (dot-sourced into this script's scope; order matters) ----------
. "$PSScriptRoot\modules\logging.ps1"

# ---------- single instance ----------
# NB: stays in the entry script on purpose - `exit` inside a dot-sourced module file
# only ends that file, it does not stop the caller (verified 2026-12-09).
$script:mutex = New-Object System.Threading.Mutex($false, 'BasaltCompanionMutex')
if (-not $script:mutex.WaitOne(0, $false)) { CLog "another instance is running - exiting"; exit 0 }

. "$PSScriptRoot\modules\state.ps1"
. "$PSScriptRoot\modules\analytics.ps1"
. "$PSScriptRoot\modules\process-tree.ps1"
. "$PSScriptRoot\modules\status.ps1"
. "$PSScriptRoot\modules\updates.ps1"
. "$PSScriptRoot\modules\dashboard.ps1"
. "$PSScriptRoot\modules\models.ps1"
. "$PSScriptRoot\modules\kv.ps1"
. "$PSScriptRoot\modules\handoff-ui.ps1"
. "$PSScriptRoot\modules\tray.ps1"
. "$PSScriptRoot\modules\timers.ps1"

# ---------- run ----------
if ($ShowDashboard) {
    try { Show-Dashboard } catch { CLog "startup show failed: $($_.Exception.Message) | stack: $($_.ScriptStackTrace)" }
}
CLog "entering message loop"
try {
    [System.Windows.Forms.Application]::Run()
} finally {
    CLog 'companion exiting'
    try { $script:tray.Visible = $false; $script:tray.Dispose() } catch {}
    try { $script:mutex.ReleaseMutex(); $script:mutex.Dispose() } catch {}
}
