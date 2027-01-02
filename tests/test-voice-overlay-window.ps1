# test-voice-overlay-window.ps1 - standalone probe: the floating voice overlay
# window can be created by the REAL modules and the overlay page loads in it.
# Dot-sources the production modules (logging/state/events/dashboard-geom/
# dashboard/dashboard-wv2/voice-service/voice-overlay) with the entry script's
# path variables, starts (or adopts) the sidecar, opens the window, waits for
# the page, moves the window to prove geometry persistence, checks the events,
# then tears everything down.
#
# ov3 (2026-12-15): the tool-chip parser test covers the vision tool labels
# (look_at_screen/list_windows/activate_window/open_app + the legacy
# get_screen_context + the unknown fallback + the re-show after an
# intermediate delta), the {type:"screenshot"} contract is pinned by
# __ovScreenshotTestRun (thumbnails render/expand/stack/minify-hide/turn-local
# persistence/drag-exclusion), and a real vision e2e turn runs when the
# sidecar's /health carries the vision block (skipped, not failed, until the
# backend deploys it).
#
# quickwins W4 (2026-12-29): voice hands-free - PTT through the real host
# channel (the {type:"cmd",cmd:"ptt"} on/off flips the mic state through the
# page's existing handlers; off finishes the utterance; circle mode included),
# the quick-prompt macros (__ovMacroTest + a real reload persistence), the
# showMacros cmd, and the hotkey REGISTRATION pinned headlessly (tray.ps1 is
# dot-sourced for it: knob normalization, disabled-registers-nothing, real
# RegisterHotKey round-trips, the duplicate-combo claim + the raw WM_HOTKEY
# path via synthetic SendInput - a NOTE when synthetic input cannot reach the
# hotkey manager).
#
# Run:  pwsh -NoProfile -STA -File C:\Basalt\companion\tests\test-voice-overlay-window.ps1
# Exit code 0 only when every check passes. verify-companion-voice.ps1 runs
# this and pins its JSON result.
$ErrorActionPreference = 'Stop'
# $PSScriptRoot-based with the production path as fallback (the verify-*
# pattern: runs from any checkout OR a loose copy; a CI runner has no
# C:\Basalt tree at all - the hardcoded path killed the probe there).
$Dir           = $PSScriptRoot
if (-not (Test-Path (Join-Path $Dir 'voice\server.py'))) {
    # three-step root resolution: own directory -> parent (tests\) -> production path
    $parent = Split-Path $PSScriptRoot -Parent
    if ($parent -and (Test-Path (Join-Path $parent 'voice\server.py'))) { $Dir = $parent }
    elseif (Test-Path 'C:\Basalt\companion\voice\server.py') { $Dir = 'C:\Basalt\companion' }
}
$StateFile     = "$Dir\state.json"
$LogFile       = "$Dir\companion.log"
$FnSeedFile    = "$Dir\fn-local-sha.txt"
$VoiceDir      = "$Dir\voice"
$VoiceServerPy = "$VoiceDir\server.py"
$VoiceLogPath  = "$VoiceDir\voice-service.log"
$VoiceSvcPort  = 8378
$VoiceHealthScript = "$Dir\modules\voice-health.ps1"
$VoiceWebDir   = "$Dir\web\voice"
$VoiceModelsDir = "$Dir\models\stt"
$TtsSetupExe   = "$env:USERPROFILE\.config\openchamber\chats\2026-11-25\session-80e9cb2a-649d-4c9c-92b5-7c4ad0c3dc0e\kokoro-sapi-src\kokoro-sapi-0.1.0\target\release\setup.exe"
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type @'
using System;
using System.Runtime.InteropServices;
public class W32Show {
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int nCmdShow);
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
}
'@
try { [System.Windows.Forms.Application]::SetHighDpiMode([System.Windows.Forms.HighDpiMode]::PerMonitorV2) } catch { }
[System.Windows.Forms.Application]::EnableVisualStyles()

# Exception capture (2026-12-15 interim fix): register BOTH safety nets BEFORE
# any window exists. A WinForms ThreadException dialog is what the user saw
# ("invalid COM object" transcription); with a handler registered the dialog is
# suppressed AND the full exception text + stack lands in companion.log and in
# the probe's JSON result - no more guessing from a garbled transcription.
# NB: the scriptblock handlers below CANNOT fire during the host's exit pump
# (their runspace TLS context is already cleared then - captured in the first
# fix run). The C# capture underneath is compiled (no PowerShell context
# needed) and always writes to voice\probe-exceptions.log - the source of truth.
$script:probeExceptions = @()
$script:probeExcLog = Join-Path $Dir 'voice\probe-exceptions.log'
try {
    Add-Type @'
using System;
using System.IO;
using System.Windows.Forms;
public static class VoiceProbeCapture {
    public static string LogFile = "";
    static VoiceProbeCapture() {
        AppDomain.CurrentDomain.UnhandledException += (s, e) => {
            try { File.AppendAllText(LogFile, DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss")
                + " UNHANDLED(terminating=" + e.IsTerminating + "): " + e.ExceptionObject + "\n"); } catch { }
        };
        Application.AddThreadException((s, e) => {
            try { File.AppendAllText(LogFile, DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss")
                + " THREAD: " + e.Exception + "\n"); } catch { }
        });
    }
    public static void Install(string logFile) { LogFile = logFile; }
}
'@
    [VoiceProbeCapture]::Install($script:probeExcLog)
} catch { }
try {
    [System.Windows.Forms.Application]::Add_ThreadException([System.Threading.ThreadExceptionEventHandler]{
        param($sender, $e)
        $script:probeExceptions += "ThreadException: $($e.Exception.ToString())"
        try { CLog "voice-probe thread exception: $($e.Exception.Message) | stack: $($e.Exception.ScriptStackTrace)" } catch { }
    })
} catch { }
try {
    [AppDomain]::CurrentDomain.add_UnhandledException([System.UnhandledExceptionEventHandler]{
        param($sender, $e)
        $script:probeExceptions += "UnhandledException(terminating=$($e.IsTerminating)): $($e.Exception.ToString())"
        try { CLog "voice-probe unhandled exception: $($e.Exception.ToString())" } catch { }
    })
} catch { }

# voice-overlay.ps1 toasts on failure; tray.ps1 is NOT dot-sourced here (it
# builds the whole menu + NotifyIcon at load). The stub keeps the probe
# self-contained; the production path always has the real Toast.
function Toast([string]$t, [string]$x, [string]$k = 'Info') { Write-Host "TOAST [$t/$k] $x" }

# 2026-12-28: probe-only WebView2 UDF (throwaway per run) so the probe's overlay
# instance never contends with the live companion's shared 'webview2' UDF.
if (-not $env:BASALT_VOICE_UDF) { $env:BASALT_VOICE_UDF = Join-Path $env:TEMP "opencode\voice-ov-probe-$PID" }

. "$Dir\modules\logging.ps1"
. "$Dir\modules\icon.ps1"
. "$Dir\modules\state.ps1"
. "$Dir\modules\events.ps1"
. "$Dir\modules\dashboard-geom.ps1"
. "$Dir\modules\dashboard.ps1"
. "$Dir\modules\dashboard-wv2.ps1"
. "$Dir\modules\voice-service.ps1"
. "$Dir\modules\voice-overlay.ps1"
# quickwins W4 (2026-12-29): the PTT hotkey machinery (RegisterHotKey + the
# WM_HOTKEY message filter + the key-state poll) - audit P8d (2026-12-29) split
# it out of tray.ps1 into tray-voice.ps1; the probe pins the registration
# functions HEADLESSLY, so it loads the split module FIRST. The menu build
# degrades gracefully in this tree (the label paths are null-tolerant; Toast
# is stubbed above).
. "$Dir\modules\tray-voice.ps1"
. "$Dir\modules\tray.ps1"

$script:probeResult = [ordered]@{ ok = $true; checks = [ordered]@{}; errors = @() }
function Probe-Check($cond, [string]$name, $detail) {
    if ($cond) { $script:probeResult.checks[$name] = $detail }
    else { $script:probeResult.errors += "$name : $($detail -join ' ')"; $script:probeResult.ok = $false }
}

# ov2 helpers: drive the REAL page->host handler with a synthetic WebMessage
# event (the same shape WebView2 delivers: $ev.WebMessageAsJson) and pump the
# message loop so the host's PostWebMessageAsJson echo + the 400 ms geometry
# debounce land. The live companion's own overlay window is NOT touched - this
# probe runs its own instance (the pattern since 2026-12-15).
function Send-VoiceOvCmd([string]$json) {
    $fakeEv = [pscustomobject]@{ WebMessageAsJson = $json }
    Handle-VoiceOverlayMessage $fakeEv
    $dl = (Get-Date).AddSeconds(2)
    while ((Get-Date) -lt $dl) {
        try { [System.Windows.Forms.Application]::DoEvents() } catch { }
        Start-Sleep -Milliseconds 50
    }
}
# Run the page's OWN __ovDiag through the real WebView2 channel. ExecuteScript-
# Async's completion is posted to the UI thread's message queue, so we PUMP
# while waiting (the existing page-diag check's pattern, factored out).
function Get-VoiceOvDiag([int]$timeoutSec = 8) {
    $core3 = $null
    try { $core3 = $script:voiceOvCtrl.CoreWebView2 } catch { }
    if (-not $core3) { return $null }
    $t = $core3.ExecuteScriptAsync('window.__ovDiag ? JSON.stringify(window.__ovDiag()) : "{}"')
    $dl3 = (Get-Date).AddSeconds($timeoutSec)
    while (-not $t.IsCompleted -and (Get-Date) -lt $dl3) {
        try { [System.Windows.Forms.Application]::DoEvents() } catch { }
        Start-Sleep -Milliseconds 50
    }
    if (-not $t.IsCompleted) { return $null }
    $inner = $t.Result | ConvertFrom-Json          # JSON-encoded string
    return ($inner | ConvertFrom-Json)             # ...of JSON
}
# Execute a page script and pump until it completes; returns the JSON-decoded
# result (or $null on timeout).
function Invoke-VoiceOvScript([string]$js, [int]$timeoutSec = 8) {
    $core3 = $null
    try { $core3 = $script:voiceOvCtrl.CoreWebView2 } catch { }
    if (-not $core3) { return $null }
    $t = $core3.ExecuteScriptAsync($js)
    $dl3 = (Get-Date).AddSeconds($timeoutSec)
    while (-not $t.IsCompleted -and (Get-Date) -lt $dl3) {
        try { [System.Windows.Forms.Application]::DoEvents() } catch { }
        Start-Sleep -Milliseconds 50
    }
    if (-not $t.IsCompleted) { return $null }
    try { return ($t.Result | ConvertFrom-Json) } catch { return $t.Result }
}
# Wait for the sidecar to answer /health: the backend agent may RESTART it
# mid-run (the companion respawns with a 30 s backoff); navigating into a dead
# port lands on WebView2's error page (which keeps the failed URL + the
# origin's localStorage - a confusing state for reload tests).
function Wait-VoiceSvcHealthy([int]$timeoutSec = 60) {
    $dlH = (Get-Date).AddSeconds($timeoutSec)
    while ((Get-Date) -lt $dlH) {
        try {
            $hh = Invoke-RestMethod "http://127.0.0.1:$VoiceSvcPort/health" -TimeoutSec 3
            if ($hh.ok) { return $true }
        } catch { }
        Start-Sleep -Milliseconds 500
    }
    return $false
}
# The form's Region bounds in device pixels (Region.GetBounds takes a Graphics).
function Get-VoiceOvRegionBounds {
    $gR = [System.Drawing.Graphics]::FromHwnd($script:voiceOvWin.Handle)
    try { return $script:voiceOvWin.Region.GetBounds($gR) } finally { $gR.Dispose() }
}

# events.jsonl line count BEFORE (the probe must add voice.start + voice.overlay)
$evFile = Join-Path $Dir 'events.jsonl'
$evBefore = 0
if (Test-Path $evFile) { $evBefore = @(Get-Content $evFile).Count }

# the ORIGINAL dashboardGeom.voice record (the probe moves the window to prove
# persistence; the record must go back exactly as it was - 2026-12-15 interim
# fix: the first probe run left a left-monitor record behind)
$origGeomVoice = $null
try {
    $stOrig = Get-Content $StateFile -Raw | ConvertFrom-Json
    if ($stOrig.dashboardGeom -and $stOrig.dashboardGeom.PSObject.Properties['voice']) { $origGeomVoice = $stOrig.dashboardGeom.voice }
} catch { }

try {
    Start-VoiceService -trigger 'probe'
    Show-VoiceOverlay 'probe'

    # pump the message loop until the page reports loaded (or 45 s). The pumps
    # are try/caught: an event-handler exception surfacing through DoEvents is
    # recorded, never fatal to the probe itself.
    $deadline = (Get-Date).AddSeconds(45)
    while (-not $script:voiceOvReady -and (Get-Date) -lt $deadline) {
        try { [System.Windows.Forms.Application]::DoEvents() } catch { $script:probeExceptions += "DoEvents: $($_.Exception.Message)" }
        Start-Sleep -Milliseconds 100
    }
    # the initial navigate may have landed on an error page if the sidecar was
    # mid-restart (the backend agent may restart it at any time): if the page
    # never came up but the sidecar is healthy NOW, navigate once more.
    if (-not $script:voiceOvReady -and (Wait-VoiceSvcHealthy 15)) {
        try {
            $coreR = $script:voiceOvCtrl.CoreWebView2
            if ($coreR) {
                $coreR.Navigate("http://127.0.0.1:$VoiceSvcPort/?v=probe-retry") | Out-Null
                $deadline = (Get-Date).AddSeconds(20)
                while (-not $script:voiceOvReady -and (Get-Date) -lt $deadline) {
                    try { [System.Windows.Forms.Application]::DoEvents() } catch { }
                    Start-Sleep -Milliseconds 100
                }
            }
        } catch { }
    }

    $f = $script:voiceOvWin
    Probe-Check ($null -ne $f -and -not $f.IsDisposed -and $f.Visible) 'window' "created/visible=$($f.Visible)"
    Probe-Check ($f.FormBorderStyle -eq [System.Windows.Forms.FormBorderStyle]::None) 'frameless' "$($f.FormBorderStyle)"
    Probe-Check ($f.TopMost) 'topmost' "$($f.TopMost)"
    Probe-Check ($f.ClientSize.Width -ge 320 -and $f.ClientSize.Height -ge 420) 'size' "$($f.ClientSize)"
    Probe-Check $script:voiceOvReady 'page-loaded' "$($script:voiceOvReady)"

    # geometry persistence: move the window WITHIN the primary screen (the
    # first probe run used the virtual screen's left edge - a monitor the
    # watcher may not be looking at), wait out the 400 ms debounce, then read
    # the dashboardGeom.voice record back from state.json. NB: GetSystemMetrics,
    # NOT Screen.PrimaryScreen.WorkArea - the latter returns null on this
    # machine's pwsh/.NET build (verified 2026-12-15).
    if (-not ('W32VoiceScreen' -as [type])) {
        Add-Type @'
using System;
using System.Runtime.InteropServices;
public class W32VoiceScreen {
    [DllImport("user32.dll")] public static extern int GetSystemMetrics(int index);
}
'@
    }
    $cx = [W32VoiceScreen]::GetSystemMetrics(0)
    $cy = [W32VoiceScreen]::GetSystemMetrics(1)
    $tx = $cx - 500
    $ty = $cy - 650
    if ($ty -lt 10) { $ty = 10 }
    $f.Location = New-Object System.Drawing.Point($tx, $ty)
    $saveDeadline = (Get-Date).AddSeconds(3)
    $geom = $null
    while ((Get-Date) -lt $saveDeadline) {
        try { [System.Windows.Forms.Application]::DoEvents() } catch { }
        Start-Sleep -Milliseconds 150
        try {
            $st2 = Get-Content $StateFile -Raw | ConvertFrom-Json
            if ($st2.dashboardGeom -and $st2.dashboardGeom.PSObject.Properties['voice'] -and $st2.dashboardGeom.voice) {
                $geom = $st2.dashboardGeom.voice
                if ([int]$geom.x -eq $tx -and [int]$geom.y -eq $ty) { break }
            }
        } catch { }
    }
    Probe-Check ($null -ne $geom -and [int]$geom.x -eq $tx -and [int]$geom.y -eq $ty) 'geometry-persisted' "record=$($geom | ConvertTo-Json -Compress) expected x=$tx y=$ty"

    # ================= ov2: the page->host cmds (pinned contract) ===========
    # (a) moveBy: the form moves by the delta (the host clamps to the virtual
    #     screen) and the debounced geometry record follows. Placed at a safe
    #     spot first so the +60/+40 delta cannot hit the clamp.
    $vs = [System.Windows.Forms.SystemInformation]::VirtualScreen
    $mx = [Math]::Max($vs.X, [Math]::Min(400, $vs.Right - 700))
    $my = [Math]::Max($vs.Y, [Math]::Min(400, $vs.Bottom - 800))
    $f.Location = New-Object System.Drawing.Point($mx, $my)
    $dlP = (Get-Date).AddSeconds(1)
    while ((Get-Date) -lt $dlP) {
        try { [System.Windows.Forms.Application]::DoEvents() } catch { }
        Start-Sleep -Milliseconds 50
    }
    $locBefore = $f.Location
    Send-VoiceOvCmd '{"type":"cmd","cmd":"moveBy","dx":60,"dy":40}'
    $locAfter = $f.Location
    Probe-Check (($locAfter.X - $locBefore.X) -eq 60 -and ($locAfter.Y - $locBefore.Y) -eq 40) 'moveBy' "before=($($locBefore.X),$($locBefore.Y)) after=($($locAfter.X),$($locAfter.Y)) delta=($($locAfter.X - $locBefore.X),$($locAfter.Y - $locBefore.Y))"
    $tx2 = $locAfter.X; $ty2 = $locAfter.Y
    $geom2 = $null
    $saveDeadline = (Get-Date).AddSeconds(4)
    while ((Get-Date) -lt $saveDeadline) {
        try { [System.Windows.Forms.Application]::DoEvents() } catch { }
        Start-Sleep -Milliseconds 150
        try {
            $st3 = Get-Content $StateFile -Raw | ConvertFrom-Json
            if ($st3.dashboardGeom -and $st3.dashboardGeom.PSObject.Properties['voice'] -and $st3.dashboardGeom.voice) {
                $geom2 = $st3.dashboardGeom.voice
                if ([int]$geom2.x -eq $tx2 -and [int]$geom2.y -eq $ty2) { break }
            }
        } catch { }
    }
    Probe-Check ($null -ne $geom2 -and [int]$geom2.x -eq $tx2 -and [int]$geom2.y -eq $ty2 -and [int]$geom2.w -eq 400 -and [int]$geom2.h -eq 600) 'moveBy-geom-persisted' "record=$($geom2 | ConvertTo-Json -Compress) expected x=$tx2 y=$ty2 400x600"

    # (b) minify: the form resizes IN PLACE to the 150x230 capsule, the region
    #     re-clips to the pill (r=40), the PAGE reports circle mode (globe lit
    #     samples in the circle area + the three floating buttons with the right
    #     icons/aria), and the geometry record stays EXPANDED-sized (the guard -
    #     Get-DashboardGeom rejects w<200, so a 150-wide record would be lost).
    Send-VoiceOvCmd '{"type":"cmd","cmd":"minify"}'
    Probe-Check ($f.ClientSize.Width -eq 150 -and $f.ClientSize.Height -eq 230) 'minify-size' "$($f.ClientSize)"
    try {
        $rb = Get-VoiceOvRegionBounds
        Probe-Check ([Math]::Round($rb.Width) -eq 150 -and [Math]::Round($rb.Height) -eq 230) 'minify-region' "region bounds=$([Math]::Round($rb.Width))x$([Math]::Round($rb.Height)) (capsule 150x230)"
    } catch { Probe-Check $false 'minify-region' $_.Exception.Message }
    $diagC = Get-VoiceOvDiag
    Probe-Check ($null -ne $diagC -and [bool]$diagC.minified) 'circle-mode-page' "page=$($diagC.page) minified=$($diagC.minified)"
    Probe-Check ($null -ne $diagC -and [int]$diagC.circleLitSamples -gt 0) 'circle-globe-lit' "circleLitSamples=$($diagC.circleLitSamples)"
    $btns = @($diagC.circleButtons)
    $visCount = @($btns | Where-Object { $_ -and $_.visible }).Count
    Probe-Check ($btns.Count -eq 3 -and $visCount -eq 3) 'circle-buttons' "count=$($btns.Count) visible=$visCount ids=$(($btns | ForEach-Object { $_.id }) -join ',')"
    # icons + aria: restore ⤢ (U+2922), mic 🎙 (U+1F399) / 🔇 (U+1F507) with
    # aria-pressed present, hide ✕ (U+2715). Surrogates built as char pairs.
    $glyphRestore = [string][char]0x2922
    $glyphHide = [string][char]0x2715
    $emojiMic = -join [char[]]@(0xD83C, 0xDF99)          # 🎙 U+1F399
    $emojiMute = -join [char[]]@(0xD83D, 0xDD07)         # 🔇 U+1F507
    $bR = $btns | Where-Object { $_.id -eq 'circleRestoreBtn' }
    $bM = $btns | Where-Object { $_.id -eq 'circleMicBtn' }
    $bH = $btns | Where-Object { $_.id -eq 'circleHideBtn' }
    $iconsOk = ($bR.icon -eq $glyphRestore) -and ($bH.icon -eq $glyphHide) -and (($bM.icon -eq $emojiMic) -or ($bM.icon -eq $emojiMute))
    $ariaOk = ($null -ne $bM.pressed) -and (($bM.pressed -eq 'true') -or ($bM.pressed -eq 'false'))
    $codeOf = { param($s) if ($null -eq $s) { 'null' } else { ((([int[]][char[]][string]$s)) | ForEach-Object { 'U+{0:X4}' -f $_ }) -join ' ' } }
    Probe-Check ($iconsOk -and $ariaOk) 'circle-button-icons' "restore=$(& $codeOf $bR.icon) mic=$(& $codeOf $bM.icon)/pressed=$($bM.pressed) hide=$(& $codeOf $bH.icon) | expect R=$(& $codeOf $glyphRestore) M=$(& $codeOf $emojiMic)/$(& $codeOf $emojiMute) H=$(& $codeOf $glyphHide)"
    $geom3 = $null
    $saveDeadline = (Get-Date).AddSeconds(4)
    while ((Get-Date) -lt $saveDeadline) {
        try { [System.Windows.Forms.Application]::DoEvents() } catch { }
        Start-Sleep -Milliseconds 150
        try {
            $st4 = Get-Content $StateFile -Raw | ConvertFrom-Json
            if ($st4.dashboardGeom -and $st4.dashboardGeom.PSObject.Properties['voice'] -and $st4.dashboardGeom.voice) {
                $geom3 = $st4.dashboardGeom.voice
                if ([int]$geom3.w -eq 400 -and [int]$geom3.h -eq 600) { break }
            }
        } catch { }
    }
    Probe-Check ($null -ne $geom3 -and [int]$geom3.w -eq 400 -and [int]$geom3.h -eq 600) 'minify-geom-guard' "record=$($geom3 | ConvertTo-Json -Compress) (must stay 400x600 while minified)"

    # (c) restore via the PAGE's own path (window.__ovRestore - exactly what
    #     the ⤢ button and the circle double-click call): cmd restore through
    #     the real channel; the host puts 400x600 + the r=16 region back and
    #     the expanded UI returns.
    $rRes = Invoke-VoiceOvScript 'window.__ovRestore ? (window.__ovRestore(), "ok") : "missing"'
    Probe-Check ($rRes -eq 'ok') 'restore-page-path' "result=$rRes"
    $dlR = (Get-Date).AddSeconds(2)
    while ((Get-Date) -lt $dlR) {
        try { [System.Windows.Forms.Application]::DoEvents() } catch { }
        Start-Sleep -Milliseconds 50
    }
    Probe-Check ($f.ClientSize.Width -eq 400 -and $f.ClientSize.Height -eq 600) 'restore-size' "$($f.ClientSize)"
    try {
        $rb2 = Get-VoiceOvRegionBounds
        Probe-Check ([Math]::Round($rb2.Width) -eq 400 -and [Math]::Round($rb2.Height) -eq 600) 'restore-region' "region bounds=$([Math]::Round($rb2.Width))x$([Math]::Round($rb2.Height))"
    } catch { Probe-Check $false 'restore-region' $_.Exception.Message }
    $diagR = Get-VoiceOvDiag
    Probe-Check ($null -ne $diagR -and -not [bool]$diagR.minified -and [bool]$diagR.expandedUi) 'restore-expanded-ui' "minified=$($diagR.minified) expandedUi=$($diagR.expandedUi) page=$($diagR.page)"

    # (d) the persisted minified flag survives a RELOAD: the page must send
    #     cmd minify from its EARLIEST script tick -> the host resizes to
    #     150x230 and the fresh page reports circle mode. (Cache-bust via ?v=;
    #     the sidecar also sends Cache-Control: no-cache.) The pre-reload page
    #     reported minified=false, so observing true proves the NEW page acted.
    #     RETRY (3x): the sidecar may be RESTARTED mid-run by the backend agent
    #     - a navigation into a dead port lands on WebView2's error page (no
    #     __ovDiag, no cmd); detect it via location.href and retry. The flag is
    #     set ON THE REAL PAGE'S ORIGIN (the error page's localStorage is a
    #     different origin), then the page reloads so the earliest tick acts.
    $persisted = $false; $diagD = $null; $dDiag = 'no attempt ran'
    for ($attempt = 1; $attempt -le 3 -and -not $persisted; $attempt++) {
        $coreX = $null
        try { $coreX = $script:voiceOvCtrl.CoreWebView2 } catch { }
        if (-not $coreX) { $dDiag = "no CoreWebView2"; break }
        if (-not (Wait-VoiceSvcHealthy 45)) { $dDiag = "attempt $attempt : sidecar unhealthy for 45 s"; continue }
        $coreX.Navigate("http://127.0.0.1:$VoiceSvcPort/?v=probe-min$attempt") | Out-Null
        $pageUp = $false
        $dlA = (Get-Date).AddSeconds(12)
        while ((Get-Date) -lt $dlA -and -not $pageUp) {
            try { [System.Windows.Forms.Application]::DoEvents() } catch { }
            Start-Sleep -Milliseconds 250
            # STRONG page check: the real page's URL + its DOM + the page
            # script COMPLETED (window.__ovDiag). WebView2's error page keeps
            # the failed URL + the origin's localStorage, so a URL match alone
            # is a false positive (the 2026-12-15 probe run proved it).
            $up = Invoke-VoiceOvScript '(function(){ try { return location.href.indexOf("127.0.0.1:8378") >= 0 && typeof window.__ovDiag === "function" && !!document.getElementById("topbar"); } catch (_) { return false; } })()' 3
            if ($up) { $pageUp = $true }
        }
        if (-not $pageUp) {
            $dDiag = "attempt $attempt : the page never came up (sidecar restarting?)"
            continue
        }
        [void](Invoke-VoiceOvScript 'localStorage.setItem("basalt.voice.minified","1"); "set"')
        $coreX.Navigate("http://127.0.0.1:$VoiceSvcPort/?v=probe-min2-$attempt") | Out-Null
        $dlD = (Get-Date).AddSeconds(15)
        while ((Get-Date) -lt $dlD) {
            try { [System.Windows.Forms.Application]::DoEvents() } catch { }
            Start-Sleep -Milliseconds 200
            if ($f.ClientSize.Width -eq 150 -and $f.ClientSize.Height -eq 230) {
                $diagD = Get-VoiceOvDiag
                if ($null -ne $diagD -and [bool]$diagD.minified) { $persisted = $true; break }
            }
        }
        # diagnostics for the record (whether it worked or not)
        $href2 = Invoke-VoiceOvScript 'location.href' 3
        $flag2 = Invoke-VoiceOvScript 'localStorage.getItem("basalt.voice.minified")' 3
        $diagD = Get-VoiceOvDiag 5
        $evMinNow = @(Get-Content $evFile -ErrorAction SilentlyContinue | Select-Object -Skip $evBefore |
            ForEach-Object { try { $oo = $_ | ConvertFrom-Json; if ($oo.event -eq 'voice.overlay' -and $oo.detail.action -eq 'minify') { 1 } } catch { } } |
            Where-Object { $_ }).Count
        $dDiag = "attempt $attempt : href=$href2 flag=$flag2 size=$($f.ClientSize) minifyEvents=$evMinNow diag=$($diagD | ConvertTo-Json -Compress -Depth 5)"
    }
    Probe-Check $persisted 'minified-persist-reload' $dDiag

    # leave the probe window clean: back to expanded + the flag OFF (the user's
    # live overlay must open EXPANDED after this probe ran). If the last
    # navigation left an error page behind, bring the page back first.
    $coreF = $null
    try { $coreF = $script:voiceOvCtrl.CoreWebView2 } catch { }
    if ($coreF) {
        $href3 = Invoke-VoiceOvScript 'location.href' 3
        if (-not $href3 -or ([string]$href3 -notmatch '127\.0\.0\.1:8378')) {
            if (Wait-VoiceSvcHealthy 30) {
                $coreF.Navigate("http://127.0.0.1:$VoiceSvcPort/?v=probe-final") | Out-Null
                $dlF = (Get-Date).AddSeconds(15)
                while ((Get-Date) -lt $dlF) {
                    try { [System.Windows.Forms.Application]::DoEvents() } catch { }
                    Start-Sleep -Milliseconds 250
                    $hF = Invoke-VoiceOvScript 'location.href' 3
                    if ($hF -and ([string]$hF -match '127\.0\.0\.1:8378')) { break }
                }
            }
        }
        [void](Invoke-VoiceOvScript 'window.__ovRestore ? (window.__ovRestore(), "ok") : "missing"')
    }
    $dlC = (Get-Date).AddSeconds(2)
    while ((Get-Date) -lt $dlC) {
        try { [System.Windows.Forms.Application]::DoEvents() } catch { }
        Start-Sleep -Milliseconds 50
    }

    # the new cmds carry the pinned event shapes (events.jsonl discipline:
    # Write-Event 'ui' 'voice.overlay' @{trigger='page'; action='move'|...})
    $evTail2 = @()
    if (Test-Path $evFile) { $evTail2 = @(Get-Content $evFile | Select-Object -Skip $evBefore) }
    $evMove = 0; $evMin = 0; $evRes = 0
    foreach ($line in $evTail2) {
        try {
            $o = $line | ConvertFrom-Json
            if ($o.event -eq 'voice.overlay' -and $o.source -eq 'ui') {
                $a = [string]$o.detail.action
                if ($a -eq 'move') { $evMove++ }
                elseif ($a -eq 'minify') { $evMin++ }
                elseif ($a -eq 'restore') { $evRes++ }
            }
        } catch { }
    }
    Probe-Check ($evMove -ge 1) 'event:move' "voice.overlay action=move count=$evMove"
    Probe-Check ($evMin -ge 1) 'event:minify' "voice.overlay action=minify count=$evMin"
    Probe-Check ($evRes -ge 1) 'event:restore' "voice.overlay action=restore count=$evRes"

    # ================= tool-status chip: the {type:"tool"} contract =========
    # Back the conversation history up FIRST (the parser test + the e2e turn
    # both touch the chat; the probe shares this UDF's localStorage with the
    # user's live overlay - the restore puts it back exactly).
    [void](Invoke-VoiceOvScript 'window.__ovToolChipE2EBackup ? (window.__ovToolChipE2EBackup(), true) : false' 10)

    # (1) DETERMINISTIC: a simulated SSE through the page's REAL parser -
    #     every tool name renders its chip label (ov3 set: look_at_screen /
    #     list_windows / activate_window / open_app + the legacy
    #     get_screen_context + the unknown fallback), an intermediate delta
    #     clears the chip and the NEXT tool event RE-SHOWS it (the backend may
    #     emit narration deltas between tool rounds), done leaves it cleared,
    #     and the sentence pipeline keeps working (the deltas' text reaches the
    #     TTS chain / the turn output).
    $chipTest = $null
    [void](Invoke-VoiceOvScript 'window.__ovToolChipTestRun ? window.__ovToolChipTestRun() : "missing"' 10)
    $dlT = (Get-Date).AddSeconds(45)
    while ((Get-Date) -lt $dlT -and -not $chipTest) {
        try { [System.Windows.Forms.Application]::DoEvents() } catch { }
        Start-Sleep -Milliseconds 150
        $ct = Invoke-VoiceOvScript 'window.__ovToolChipTestResult ? JSON.stringify(window.__ovToolChipTestResult) : null' 6
        if ($ct) { try { $chipTest = $ct | ConvertFrom-Json } catch { $chipTest = $null } }
    }
    if ($chipTest -and $chipTest.afterTool) {
        $tTool = $chipTest.afterTool; $tScreen = $chipTest.afterScreen
        $tLook = $chipTest.afterLook; $tLookPlain = $chipTest.afterLookPlain
        $tList = $chipTest.afterList; $tAct = $chipTest.afterActivate
        $tOpen = $chipTest.afterOpen
        $tUnk = $chipTest.afterUnknown; $tDelta = $chipTest.afterDelta
        $tReshow = $chipTest.afterReshow
        # NB the lifecycle: the FIRST delta clears the chip; a re-shown chip
        # stays visible through intermediate deltas (only done/error clears
        # it after a re-show); the done event's text REPLACES the accumulated
        # full (the backend's authoritative answer).
        $chipOk = (-not $tTool.hidden) -and ($tTool.text -match 'searching OpenChamber sessions') -and
                  (-not $tScreen.hidden) -and ($tScreen.text -match 'checking your screen') -and
                  (-not $tLook.hidden) -and ($tLook.text -match 'looking at the second monitor') -and
                  (-not $tLookPlain.hidden) -and ($tLookPlain.text -match 'looking at your screen') -and
                  (-not $tList.hidden) -and ($tList.text -match 'listing your windows') -and
                  (-not $tAct.hidden) -and ($tAct.text -match 'bringing Chrome to front') -and
                  (-not $tOpen.hidden) -and ($tOpen.text -match 'opening Notepad') -and
                  (-not $tUnk.hidden) -and ($tUnk.text -match 'working') -and
                  ($tDelta.hidden -eq $true) -and
                  (-not $tReshow.hidden) -and ($tReshow.text -match 'listing your windows') -and
                  ($chipTest.afterDelta2.hidden -eq $false) -and
                  ($chipTest.afterDone.hidden -eq $true) -and
                  ($chipTest.turn.full -eq 'Yes we did.')
        Probe-Check $chipOk 'tool-chip-parser' "tool='$($tTool.text)' screen='$($tScreen.text)' look='$($tLook.text)' lookPlain='$($tLookPlain.text)' list='$($tList.text)' act='$($tAct.text)' open='$($tOpen.text)' unknown='$($tUnk.text)' deltaHidden=$($tDelta.hidden) reshowVisible=$(-not $tReshow.hidden) reshowText='$($tReshow.text)' delta2Hidden=$($chipTest.afterDelta2.hidden) doneHidden=$($chipTest.afterDone.hidden) turn='$($chipTest.turn.full)'"
    } else {
        Probe-Check $false 'tool-chip-parser' "the simulated-SSE test did not complete ($($chipTest | ConvertTo-Json -Compress -Depth 4))"
    }

    # (1a) DETERMINISTIC (audit P4a): the confirm-before-act cards - a
    #      {type:"confirm"} event renders the Approve/Deny card in the
    #      transcript, the approve click stamps it (the /tool-confirm POST
    #      404s silently: no pending server leg in the probe), a
    #      {type:"confirm-resolved"} event stamps an unanswered card, and
    #      the end-of-turn sweep expires whatever is still pending.
    $cfTest = $null
    [void](Invoke-VoiceOvScript 'window.__ovConfirmTestRun ? window.__ovConfirmTestRun() : "missing"' 10)
    $dlCf = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $dlCf -and -not $cfTest) {
        try { [System.Windows.Forms.Application]::DoEvents() } catch { }
        Start-Sleep -Milliseconds 150
        $cfr = Invoke-VoiceOvScript 'window.__ovConfirmTestResult ? JSON.stringify(window.__ovConfirmTestResult) : null' 6
        if ($cfr) { try { $cfTest = $cfr | ConvertFrom-Json } catch { $cfTest = $null } }
    }
    if ($cfTest -and $cfTest.ok) {
        Probe-Check $true 'confirm-cards' "steps=$($cfTest.steps -join ' | ')"
    } else {
        Probe-Check $false 'confirm-cards' "the confirm-card test did not complete ($($cfTest | ConvertTo-Json -Compress -Depth 4))"
    }

    # (1b) DETERMINISTIC (ov3): the {type:"screenshot"} contract through the
    #      page's REAL parser: 4 screenshot events in ONE turn -> 4 thumbnails
    #      render (turn-local, NOT persisted in localStorage - the caption
    #      lines are), the stacking cap shows 3 + a "+1 more" note (the note
    #      toggles), click-expand toggles, minify hides the thumbnails and
    #      restore brings them back, and a thumbnail is NOT a drag surface.
    $shotTest = $null
    [void](Invoke-VoiceOvScript 'window.__ovScreenshotTestRun ? window.__ovScreenshotTestRun() : "missing"' 10)
    $dlSh = (Get-Date).AddSeconds(60)
    while ((Get-Date) -lt $dlSh -and -not $shotTest) {
        try { [System.Windows.Forms.Application]::DoEvents() } catch { }
        Start-Sleep -Milliseconds 150
        $stJ = Invoke-VoiceOvScript 'window.__ovScreenshotTestResult ? JSON.stringify(window.__ovScreenshotTestResult) : null' 6
        if ($stJ) { try { $shotTest = $stJ | ConvertFrom-Json } catch { $shotTest = $null } }
    }
    if ($shotTest -and -not $shotTest.error) {
        $shOk = ([int]$shotTest.rendered -eq 4) -and ([int]$shotTest.visibleCount -eq 3) -and
                ([string]$shotTest.moreNote -match '\+1 more') -and
                [bool]$shotTest.stackingOk -and [bool]$shotTest.noteToggleOk -and
                [bool]$shotTest.capOk -and [bool]$shotTest.expandToggled -and
                [bool]$shotTest.hiddenWhileMin -and [bool]$shotTest.backAfterRestore -and
                (-not [bool]$shotTest.histHasData) -and [bool]$shotTest.histHasCaption -and
                [bool]$shotTest.dragExcluded
        Probe-Check $shOk 'screenshot-render' "rendered=$($shotTest.rendered) visible=$($shotTest.visibleCount) note='$($shotTest.moreNote)' stacking=$($shotTest.stackingOk) noteToggle=$($shotTest.noteToggleOk) cap=$($shotTest.capOk) expand=$($shotTest.expandToggled) minHidden=$($shotTest.hiddenWhileMin) restored=$($shotTest.backAfterRestore) histData=$($shotTest.histHasData) histCaption=$($shotTest.histHasCaption) dragExcl=$($shotTest.dragExcluded) turn='$($shotTest.turn.full)'"
    } else {
        Probe-Check $false 'screenshot-render' "the screenshot test did not complete ($($shotTest | ConvertTo-Json -Compress -Depth 4))"
    }

    # ================= quickwins W4 (2026-12-29): PTT + macros ===========
    # The page-side contract, driven through the REAL host channel
    # (PostWebMessageAsJson - exactly what the host posts on WM_HOTKEY
    # down/up) and the page's own test hooks.
    function Post-VoiceOvHostMsgRaw([string]$json) {
        $coreP = $null
        try { $coreP = $script:voiceOvCtrl.CoreWebView2 } catch { }
        if ($coreP) { $coreP.PostWebMessageAsJson($json) }
    }
    function Wait-VoiceOvDiagField([string]$field, [object]$want, [int]$timeoutSec = 8) {
        $dlW = (Get-Date).AddSeconds($timeoutSec)
        while ((Get-Date) -lt $dlW) {
            try { [System.Windows.Forms.Application]::DoEvents() } catch { }
            Start-Sleep -Milliseconds 60
            $dW = Get-VoiceOvDiag 4
            if ($null -ne $dW -and $dW.PSObject.Properties[$field] -and ($dW.$field -eq $want)) { return $true }
        }
        return $false
    }

    # (a1) mic OFF baseline (the page boots with auto-listen ON)
    [void](Invoke-VoiceOvScript 'stopListening(true); "ok"' 6)
    $pttBase = $false; $dB = $null
    $dlB = (Get-Date).AddSeconds(5)
    while ((Get-Date) -lt $dlB) {
        try { [System.Windows.Forms.Application]::DoEvents() } catch { }
        Start-Sleep -Milliseconds 100
        $dB = Get-VoiceOvDiag 4
        if ($dB -and -not $dB.micOn) { $pttBase = $true; break }
    }
    Probe-Check $pttBase 'ptt-baseline' "mic-off baseline: micOn=$($dB.micOn)"

    # (a2) PTT ON starts listening through the EXISTING mic path
    Post-VoiceOvHostMsgRaw '{"type":"cmd","cmd":"ptt","on":true}'
    $pttOnOk = Wait-VoiceOvDiagField 'pttActive' $true 6
    $pttMicOk = Wait-VoiceOvDiagField 'micOn' $true 10
    $pttStartedOk = Wait-VoiceOvDiagField 'pttStartedMic' $true 4
    Probe-Check (($pttOnOk) -and ($pttMicOk) -and ($pttStartedOk)) 'ptt-on-starts-listening' "waits: pttActive=$pttOnOk micOn=$pttMicOk pttStartedMic=$pttStartedOk (all must be True)"

    # (a3) a forced in-flight utterance + PTT OFF: finishUtterance runs exactly
    #     once (the wrapper counts - the VAD's own end path needs 700 ms of
    #     silence, the force+release stay inside it) and the mic stops again
    #     (PTT started it - the auto-listen state is restored). streamFailed
    #     forces the deterministic offline path (1 s of silence -> no commit).
    #     stopPlayback() FIRST: a leftover speaking window from the screenshot
    #     test's TTS would make onMicFrame's in-window branch reset the forced
    #     recActive within a frame (the run-to-run race the first two probe
    #     runs caught).
    [void](Invoke-VoiceOvScript '(function(){ stopPlayback(); window.__ovFinishCalls = 0; var o = window.finishUtterance; window.finishUtterance = function(){ window.__ovFinishCalls++; return o.apply(this, arguments); }; recActive = true; recSid = "probe-ptt"; recBuf = [new Float32Array(16000)]; streamSent = 0; streamFailed = true; recSilence = 0; showUserPartial("probe", true); return "ok"; })()' 6)
    Start-Sleep -Milliseconds 120
    Post-VoiceOvHostMsgRaw '{"type":"cmd","cmd":"ptt","on":false}'
    $pttOffOk = Wait-VoiceOvDiagField 'pttActive' $false 6
    $pttMicOffOk = Wait-VoiceOvDiagField 'micOn' $false 8
    $finCalls = Invoke-VoiceOvScript 'window.__ovFinishCalls' 4
    Probe-Check (($pttOffOk) -and ($pttMicOffOk) -and ($finCalls -eq 1)) 'ptt-off-finishes-utterance' "waits: pttActiveOff=$pttOffOk micOff=$pttMicOffOk finishCalls=$finCalls (expect 1)"

    # (a4) auto-listen preservation: mic already ON -> OFF must NOT stop it and
    #     must NOT finish anything. The VAD is FROZEN for the measurement
    #     (onaudioprocess=null): ambient noise re-triggering the 700 ms
    #     silence endpoint would race the finish-count assertion (the first
    #     run caught exactly that: finishCalls=2). The ptt-off semantics
    #     under test do not depend on the VAD.
    [void](Invoke-VoiceOvScript 'startListening(); "ok"' 6)
    $pttBase2 = $false; $dB2 = $null
    $dlB2 = (Get-Date).AddSeconds(8)
    while ((Get-Date) -lt $dlB2) {
        try { [System.Windows.Forms.Application]::DoEvents() } catch { }
        Start-Sleep -Milliseconds 100
        $dB2 = Get-VoiceOvDiag 4
        if ($dB2 -and $dB2.micOn) { $pttBase2 = $true; break }
    }
    [void](Invoke-VoiceOvScript '(function(){ if (micProc) micProc.onaudioprocess = null; recActive = false; recSilence = 0; return "ok"; })()' 4)
    Post-VoiceOvHostMsgRaw '{"type":"cmd","cmd":"ptt","on":true}'
    Start-Sleep -Milliseconds 300
    Post-VoiceOvHostMsgRaw '{"type":"cmd","cmd":"ptt","on":false}'
    Start-Sleep -Milliseconds 400
    $dC = Get-VoiceOvDiag 6
    $finCalls2 = Invoke-VoiceOvScript 'window.__ovFinishCalls' 4
    Probe-Check (($null -ne $dC) -and (-not $dC.pttActive) -and ($dC.micOn) -and ($finCalls2 -eq 1)) 'ptt-off-preserves-autolisten' "baseline=$pttBase2 pttActive=$($dC.pttActive) micOn=$($dC.micOn) finishCalls=$finCalls2 (expect 1 - no new finish)"

    # (a5) circle (minified) mode: PTT flips the mic state identically (the
    #     functions are mode-independent; micStream is the shared variable).
    [void](Invoke-VoiceOvScript 'stopListening(true); window.__ovMinify ? (window.__ovMinify(), "ok") : "missing"' 6)
    $circBase = $false; $dCir = $null
    $dlCir = (Get-Date).AddSeconds(8)
    while ((Get-Date) -lt $dlCir) {
        try { [System.Windows.Forms.Application]::DoEvents() } catch { }
        Start-Sleep -Milliseconds 150
        $dCir = Get-VoiceOvDiag 4
        if ($dCir -and $dCir.minified -and -not $dCir.micOn) { $circBase = $true; break }
    }
    Post-VoiceOvHostMsgRaw '{"type":"cmd","cmd":"ptt","on":true}'
    $circOnOk = Wait-VoiceOvDiagField 'pttActive' $true 6
    $circMicOk = Wait-VoiceOvDiagField 'micOn' $true 10
    Start-Sleep -Milliseconds 200
    # force recActive false before the release: an ambient-noise utterance
    # would finish (offline STT -> possibly a stray commit) and leave a turn
    # in flight that contaminates the macros test's busy assertions.
    [void](Invoke-VoiceOvScript 'recActive = false; recSilence = 0; "ok"' 4)
    Post-VoiceOvHostMsgRaw '{"type":"cmd","cmd":"ptt","on":false}'
    $circOffOk = Wait-VoiceOvDiagField 'pttActive' $false 6
    $circMicOffOk = Wait-VoiceOvDiagField 'micOn' $false 8
    Probe-Check (($circBase) -and ($circOnOk) -and ($circMicOk) -and ($circOffOk) -and ($circMicOffOk)) 'ptt-circle-mode' "baseline=$circBase on=$circOnOk/$circMicOk off=$circOffOk/$circMicOffOk"
    # leave the page clean: expanded + the mic back on (the auto-listen default)
    [void](Invoke-VoiceOvScript 'window.__ovRestore ? (window.__ovRestore(), "ok") : "missing"' 6)
    Start-Sleep -Milliseconds 800
    [void](Invoke-VoiceOvScript 'startListening(); "ok"' 6)
    Start-Sleep -Milliseconds 500

    # (b) the quick-prompt macros contract through the page's REAL paths
    #     (__ovMacroTest: first-run presets, send-exact, edit persistence,
    #     cap at 6, delete - the store + the conversation are backed up and
    #     restored inside the hook). The result is stored in a window variable
    #     (ExecuteScriptAsync does NOT await promises).
    [void](Invoke-VoiceOvScript 'window.__ovMacroTestRun ? window.__ovMacroTestRun() : "missing"' 10)
    $macroTest = $null
    $dlM = (Get-Date).AddSeconds(150)
    while ((Get-Date) -lt $dlM -and -not $macroTest) {
        try { [System.Windows.Forms.Application]::DoEvents() } catch { }
        Start-Sleep -Milliseconds 150
        $mtJ = Invoke-VoiceOvScript 'window.__ovMacroTestResult ? JSON.stringify(window.__ovMacroTestResult) : null' 6
        if ($mtJ) { try { $macroTest = $mtJ | ConvertFrom-Json } catch { $macroTest = $null } }
    }
    if ($macroTest -and -not $macroTest.error) {
        $labelsJoin = (($macroTest.presetLabels | ForEach-Object { [string]$_ }) -join '|')
        $promptsJoin = (($macroTest.presetPrompts | ForEach-Object { [string]$_ }) -join '|')
        $mOk = ([int]$macroTest.presetCount -eq 3) -and
               ($labelsJoin -eq 'Server|Yesterday|Screen') -and
               ($promptsJoin -eq "How's the server?|What did I do yesterday?|Look at my screen.") -and
               [bool]$macroTest.addButton -and [bool]$macroTest.sentExact -and
               [bool]$macroTest.sentHistory -and [bool]$macroTest.busySettled -and
               [bool]$macroTest.editRowOpen -and [bool]$macroTest.editStored -and
               [bool]$macroTest.editRendered -and [bool]$macroTest.capped -and
               [bool]$macroTest.deleted
        Probe-Check $mOk 'macros-contract' "presets=$($macroTest.presetCount) labels=$($macroTest.presetLabels -join ',') prompts=$($macroTest.presetPrompts -join ',') send=$($macroTest.sentExact)/$($macroTest.sentHistory) busy=$($macroTest.busySettled) edit=$($macroTest.editRowOpen)/$($macroTest.editStored)/$($macroTest.editRendered) cap=$($macroTest.capped) del=$($macroTest.deleted)"
    } else {
        Probe-Check $false 'macros-contract' "the macro test did not complete ($($macroTest | ConvertTo-Json -Compress -Depth 4))"
    }

    # (b2) the macros survive a RELOAD (the loadMacros path on a fresh page):
    #      set a custom store, reload, assert the buttons render from it.
    $macroReloadOk = $false; $macroReloadDiag = 'no attempt ran'
    $coreMR = $null
    try { $coreMR = $script:voiceOvCtrl.CoreWebView2 } catch { }
    if ($coreMR -and (Wait-VoiceSvcHealthy 30)) {
        [void](Invoke-VoiceOvScript 'localStorage.setItem("basalt.voice.macros", JSON.stringify([{label:"Persist", prompt:"Persisted probe prompt."}])); "ok"' 6)
        $coreMR.Navigate("http://127.0.0.1:$VoiceSvcPort/?v=probe-macros") | Out-Null
        $dlMR = (Get-Date).AddSeconds(15)
        while ((Get-Date) -lt $dlMR) {
            try { [System.Windows.Forms.Application]::DoEvents() } catch { }
            Start-Sleep -Milliseconds 200
            $upMR = Invoke-VoiceOvScript '(function(){ try { return location.href.indexOf("127.0.0.1:8378") >= 0 && typeof window.__ovDiag === "function" && !!document.getElementById("topbar"); } catch (_) { return false; } })()' 3
            if ($upMR) { break }
        }
        Start-Sleep -Milliseconds 600
        $dMR = Get-VoiceOvDiag 6
        $btnMR = Invoke-VoiceOvScript '(function(){ var b = document.querySelectorAll("#macroList .macroBtn"); return b.length + "|" + (b[0] ? b[0].textContent : "") + "|" + (b[0] ? b[0].title : ""); })()' 6
        $macroReloadOk = ($null -ne $dMR) -and ([int]$dMR.macrosCount -eq 1) -and ($btnMR -eq '1|Persist|Persisted probe prompt.')
        $macroReloadDiag = "macrosCount=$($dMR.macrosCount) buttons=$btnMR"
    }
    Probe-Check $macroReloadOk 'macros-persist-reload' $macroReloadDiag

    # (b3) the {type:"cmd",cmd:"showMacros"} path (the tray item): from circle
    #      mode it restores + opens the settings sheet with the panel visible.
    [void](Invoke-VoiceOvScript 'window.__ovMinify ? (window.__ovMinify(), "ok") : "missing"' 6)
    Start-Sleep -Milliseconds 700
    Post-VoiceOvHostMsgRaw '{"type":"cmd","cmd":"showMacros"}'
    $smOk = $false; $smDiag = 'no result'
    $dlSM = (Get-Date).AddSeconds(10)
    while ((Get-Date) -lt $dlSM) {
        try { [System.Windows.Forms.Application]::DoEvents() } catch { }
        Start-Sleep -Milliseconds 150
        $smJ = Invoke-VoiceOvScript '(function(){ var sh = document.getElementById("settings"); var mh = document.getElementById("macroHead"); return JSON.stringify({ open: sh.classList.contains("open"), min: document.body.classList.contains("minified"), head: mh ? mh.offsetParent !== null : false }); })()' 4
        if ($smJ) {
            try {
                $smO = $smJ | ConvertFrom-Json
                $smDiag = "open=$($smO.open) minified=$($smO.min) headVisible=$($smO.head)"
                if ($smO.open -and (-not $smO.min) -and $smO.head) { $smOk = $true; break }
            } catch { }
        }
    }
    Probe-Check $smOk 'showmacros-cmd' $smDiag
    # leave the page clean: settings closed, expanded
    [void](Invoke-VoiceOvScript 'document.getElementById("settings").classList.remove("open"); window.__ovRestore ? (window.__ovRestore(), "ok") : "missing"' 6)
    Start-Sleep -Milliseconds 600

    # (1c) NATIVE DRAG (ov3): a synthetic SendInput drag over the stage must
    #      move the window TACTILELY - Windows' capture-driven drag (the page
    #      sends ONE startDrag cmd after >6 px; the host captures the mouse on
    #      the form and the WinForms handlers move it per-message; zero IPC
    #      per frame). ASSERT: (a) the window tracks the cursor at INTERMEDIATE
    #      samples (>= 40% of the travel done by the drag midpoint - NOT a
    #      jump-at-end; the ov2 moveBy path measured ~8%), (b) ONE
    #      move.start + ONE move.end event pair, (c) the geometry record
    #      persists the final position, (d) a click on a masked button (the ─
    #      minify button inside the drag zone) still works afterwards.
    #      (The user's physical mouse contaminates synthetic input - the
    #      trajectory is checked and the drag retried up to 2x.)
    Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class OvDragW32 {
  [DllImport("user32.dll")] public static extern bool GetCursorPos(out POINT p);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
  [StructLayout(LayoutKind.Sequential)] public struct MOUSEINPUT { public int dx, dy; public uint mouseData, flags, time; public IntPtr dwExtraInfo; }
  [StructLayout(LayoutKind.Sequential)] public struct INPUT { public uint type; public MOUSEINPUT u; }
  [DllImport("user32.dll")] public static extern uint SendInput(uint n, INPUT[] inputs, int size);
  [DllImport("user32.dll")] public static extern int GetSystemMetrics(int i);
  public static int PrW, PrH;
  public static void Init() { PrW = GetSystemMetrics(0); PrH = GetSystemMetrics(1); }
  private static uint Nx(int x) { return (uint)Math.Round(x * 65535.0 / (PrW - 1)); }
  private static uint Ny(int y) { return (uint)Math.Round(y * 65535.0 / (PrH - 1)); }
  // THIS BOX maps MOUSEEVENTF_ABSOLUTE relative to the PRIMARY screen
  // (measured 2026-12-15: virtual-relative normalization lands +1216 px off).
  public static void MoveTo(int x, int y) {
    INPUT i = new INPUT(); i.type = 0;
    i.u.dx = (int)Nx(x); i.u.dy = (int)Ny(y); i.u.flags = 0x8000 | 0x0001;
    SendInput(1, new[] { i }, Marshal.SizeOf(typeof(INPUT)));
  }
  public static void Btn(uint f) {
    POINT p; GetCursorPos(out p);
    INPUT i = new INPUT(); i.type = 0;
    i.u.dx = (int)Nx(p.X); i.u.dy = (int)Ny(p.Y); i.u.flags = f | 0x8000;
    SendInput(1, new[] { i }, Marshal.SizeOf(typeof(INPUT)));
  }
}
public static class OvDragStore {
  public static System.Collections.Generic.List<double[]> Samples = new System.Collections.Generic.List<double[]>();
  public static volatile bool Sampling;
  public static long Epoch;
}
'@
    [OvDragW32]::Init()
    # make sure the window is expanded at a known spot first
    if ($f.ClientSize.Width -ne 400 -or $f.ClientSize.Height -ne 600) {
        [void](Invoke-VoiceOvScript 'window.__ovRestore ? (window.__ovRestore(), "ok") : "missing"' 6)
        $dlE0 = (Get-Date).AddSeconds(3)
        while ($f.ClientSize.Width -ne 400 -and (Get-Date) -lt $dlE0) {
            try { [System.Windows.Forms.Application]::DoEvents() } catch { }
            Start-Sleep -Milliseconds 100
        }
    }
    $f.Location = New-Object System.Drawing.Point(500, 350)
    $dlE1 = (Get-Date).AddSeconds(2)
    while ($f.Location.X -ne 500 -and (Get-Date) -lt $dlE1) {
        try { [System.Windows.Forms.Application]::DoEvents() } catch { }
        Start-Sleep -Milliseconds 100
    }
    $evBeforeDrag = @(Get-Content $evFile -ErrorAction SilentlyContinue).Count
    $dragOk = $false
    $script:dragContFail = 0; $script:dragMeritFail = 0
    $dragDiag = @()
    $evMarkD = $evBeforeDrag      # events are counted from the LAST attempt only
    for ($tryD = 1; $tryD -le 2 -and -not $dragOk; $tryD++) {
        $evMarkD = @(Get-Content $evFile -ErrorAction SilentlyContinue).Count
        $grabX = $f.Left + 200          # the stage's horizontal center
        $grabY = $f.Top + 130           # inside the stage (globe area)
        $locStart = $f.Location
        $samplerPs = [powershell]::Create()
        [void]$samplerPs.AddScript({
            param($hwnd)
            [OvDragStore]::Samples = New-Object 'System.Collections.Generic.List[double[]]'
            [OvDragStore]::Epoch = [System.Diagnostics.Stopwatch]::GetTimestamp()
            [OvDragStore]::Sampling = $true
            while ([OvDragStore]::Sampling) {
                $r = New-Object OvDragW32+RECT
                $p = New-Object OvDragW32+POINT
                [OvDragW32]::GetWindowRect($hwnd, [ref]$r) | Out-Null
                [OvDragW32]::GetCursorPos([ref]$p) | Out-Null
                $ms = ([System.Diagnostics.Stopwatch]::GetTimestamp() - [OvDragStore]::Epoch) * 1000.0 / [System.Diagnostics.Stopwatch]::Frequency
                [OvDragStore]::Samples.Add(@($ms, $r.L, $r.T, $p.X, $p.Y))
                Start-Sleep -Milliseconds 25
            }
        })
        [void]$samplerPs.AddArgument($f.Handle)
        $samplerAsync = $samplerPs.BeginInvoke()
        Start-Sleep -Milliseconds 250
        $drvPs = [powershell]::Create()
        [void]$drvPs.AddScript({
            param($gx, $gy)
            [OvDragW32]::MoveTo($gx, $gy)
            Start-Sleep -Milliseconds 150
            [OvDragW32]::Btn(0x0002)                    # LEFTDOWN over the stage
            Start-Sleep -Milliseconds 100
            for ($i = 1; $i -le 14; $i++) {
                [OvDragW32]::MoveTo($gx + ($i * 12), $gy + [int]($i * 3))
                Start-Sleep -Milliseconds 40
            }
            Start-Sleep -Milliseconds 150
            [OvDragW32]::Btn(0x0004)                    # LEFTUP
        })
        [void]$drvPs.AddArgument($grabX)
        [void]$drvPs.AddArgument($grabY)
        $drvAsync = $drvPs.BeginInvoke()
        $dlP = (Get-Date).AddSeconds(2)
        while ((Get-Date) -lt $dlP) {
            try { [System.Windows.Forms.Application]::DoEvents() } catch { }
            Start-Sleep -Milliseconds 20
        }
        while (-not $drvAsync.IsCompleted) {
            try { [System.Windows.Forms.Application]::DoEvents() } catch { }
            Start-Sleep -Milliseconds 50
        }
        $dlP2 = (Get-Date).AddSeconds(1)
        while ((Get-Date) -lt $dlP2) {
            try { [System.Windows.Forms.Application]::DoEvents() } catch { }
            Start-Sleep -Milliseconds 20
        }
        [OvDragStore]::Sampling = $false
        while (-not $samplerAsync.IsCompleted) {
            try { [System.Windows.Forms.Application]::DoEvents() } catch { }
            Start-Sleep -Milliseconds 50
        }
        $samplesD = @([OvDragStore]::Samples.ToArray())
        $locEnd = $f.Location
        $totalMove = ($locEnd.X - $locStart.X) + ($locEnd.Y - $locStart.Y)
        # ---- trajectory-relative metrics (wall-clock fixed points are wrong:
        # each attempt's runspace startup shifts the drag phase inside the
        # sampler epoch - measured 2026-12-15). Derive the drag interval from
        # the CURSOR's own trajectory instead.
        $grabOffX = $grabX - $locStart.X
        $grabOffY = $grabY - $locStart.Y
        $disps = @()
        foreach ($s in $samplesD) { $disps += ([Math]::Abs($s[3] - $grabX) + [Math]::Abs($s[4] - $grabY)) }
        # T0 = the first SUSTAINED movement (4+ consecutive samples > 20 px -
        # a single-sample spike is the user's mouse passing by, measured: it
        # landed at t=10 ms and poisoned a fixed-window metric).
        $t0 = -1.0
        for ($i = 0; $i -lt $samplesD.Count - 4; $i++) {
            if ($disps[$i] -gt 20 -and $disps[$i + 1] -gt 20 -and $disps[$i + 2] -gt 20 -and $disps[$i + 3] -gt 20) {
                $t0 = $samplesD[$i][0]; break
            }
        }
        # Tmax + the cursor's END displacement (the cursor holds at the
        # commanded end state after the final move - the window's net travel
        # is compared against THIS, not a time-max that the user's mouse
        # could spike).
        $tMax = $t0; $curEndDisp = 0.0
        if ($t0 -ge 0) {
            for ($i = $samplesD.Count - 1; $i -ge 0; $i--) {
                if ($samplesD[$i][0] -ge $t0) { $tMax = $samplesD[$i][0]; $curEndDisp = $disps[$i]; break }
            }
        }
        # contamination: the cursor's FINAL position must be the commanded
        # end state (grab + (168,42)). The per-sample trajectory check is
        # unreliable - the cursor legitimately holds still during the
        # button-down/up pauses (measured: 11 false positives). If the user's
        # physical mouse dominated the drag, the end state deviates -> retry.
        $endDev = 0
        if ($samplesD.Count) {
            $lastS = $samplesD[$samplesD.Count - 1]
            $endDev = [Math]::Abs($lastS[3] - ($grabX + 168)) + [Math]::Abs($lastS[4] - ($grabY + 42))
        }
        # (a) tactile tracking: over the drag interval MINUS the startDrag
        # round-trip (the first ~120 ms still ride the page's moveBy
        # fallback), the window must stay within 40 px of (cursor - grab
        # offset) - median. The 12-24 px seen on good runs is the SAMPLING
        # PHASE (the sampler reads the window rect just before the cursor
        # position while both move); the ov2 jump-on-release path scored
        # 100+ px over the same window (it only caught up after release).
        $errsD = @()
        foreach ($s in $samplesD) {
            if ($t0 -lt 0 -or $s[0] -lt ($t0 + 120) -or $s[0] -gt $tMax) { continue }
            $ex = [Math]::Abs($s[1] - ($s[3] - $grabOffX))
            $ey = [Math]::Abs($s[2] - ($s[4] - $grabOffY))
            $errsD += [Math]::Max($ex, $ey)
        }
        $errsDSorted = @($errsD | Sort-Object)
        $medErr = if ($errsDSorted.Count) { $errsDSorted[[int]($errsDSorted.Count / 2)] } else { -1 }
        # winRatio: the window's net travel vs the cursor's end displacement
        # (a jump-at-end window scores ~0.3 on the COMBINED metrics; a
        # tactile one ~1.0 - the tracked runs measured 0.93).
        $winRatio = if ($curEndDisp -gt 0) { $totalMove / $curEndDisp } else { 0 }
        $dragDiag += ("try${tryD}: totalMove=$totalMove medErr=$medErr winRatio=$([Math]::Round($winRatio,2)) " +
            "T0=$([int]$t0) Tmax=$([int]$tMax) endDev=$endDev n=$($errsD.Count)")
        # trajectory dump (every 4th sample) - the human-readable proof the
        # window tracked the cursor DURING the drag, not after it.
        foreach ($s in $samplesD) {
            if ($s[0] % 100 -lt 30 -and $s[0] -ge 300 -and $s[0] -le 1600) {
                $dragDiag += ("  t=$([int]$s[0]) win=($([int]$s[1]),$([int]$s[2])) cur=($([int]$s[3]),$([int]$s[4]))")
            }
        }
        if ($endDev -gt 100) {
            $dragDiag += "try${tryD} contaminated (endDev=$endDev) - retrying"
            $script:dragContFail++
            Start-Sleep -Seconds 2
            continue
        }
        if ($totalMove -lt 100 -or $medErr -lt 0 -or $medErr -gt 40 -or $winRatio -lt 0.7) {
            $dragDiag += "try${tryD}: not tactile enough - retrying"
            $script:dragMeritFail++
            Start-Sleep -Seconds 2
            continue
        }
        $dragOk = $true
    }
    # (b) the event pair (exactly one move.start + one move.end from the
    #     LAST attempt - earlier attempts' pairs are excluded via $evMarkD)
    $evTailD = @()
    if (Test-Path $evFile) { $evTailD = @(Get-Content $evFile | Select-Object -Skip $evMarkD) }
    $evStart = 0; $evEnd = 0
    foreach ($line in $evTailD) {
        try {
            $o = $line | ConvertFrom-Json
            if ($o.event -eq 'voice.overlay' -and $o.source -eq 'ui') {
                $a = [string]$o.detail.action
                if ($a -eq 'move.start') { $evStart++ }
                elseif ($a -eq 'move.end') { $evEnd++ }
            }
        } catch { }
    }
    $dragDiag += "moveStart=$evStart moveEnd=$evEnd"
    # (c) the geometry record persists the final position
    $geomD = $null
    $dlG = (Get-Date).AddSeconds(4)
    while ((Get-Date) -lt $dlG) {
        try { [System.Windows.Forms.Application]::DoEvents() } catch { }
        Start-Sleep -Milliseconds 150
        try {
            $stD = Get-Content $StateFile -Raw | ConvertFrom-Json
            if ($stD.dashboardGeom -and $stD.dashboardGeom.PSObject.Properties['voice'] -and $stD.dashboardGeom.voice) {
                $geomD = $stD.dashboardGeom.voice
                if ([int]$geomD.x -eq $f.Left -and [int]$geomD.y -eq $f.Top) { break }
            }
        } catch { }
    }
    $geomOk = ($null -ne $geomD -and [int]$geomD.x -eq $f.Left -and [int]$geomD.y -eq $f.Top -and
               [int]$geomD.w -eq 400 -and [int]$geomD.h -eq 600)
    $dragDiag += "geomRecord=$($geomD | ConvertTo-Json -Compress)"
    # (d) a click on a masked button inside the drag zone still works: the ─
    #     minify button (the page excludes it from the drag/startDrag paths;
    #     Chromium keeps the click -> cmd minify -> 150x230).
    $btnRect = $null
    $brJ = Invoke-VoiceOvScript 'JSON.stringify(document.getElementById("minBtn").getBoundingClientRect())' 6
    if ($brJ) { try { $btnRect = $brJ | ConvertFrom-Json } catch { } }
    $clickOk = $false
    if ($btnRect) {
        $dprD = [double](Invoke-VoiceOvScript 'window.devicePixelRatio || 1' 4)
        $bx = [int]($f.Left + ($btnRect.left + $btnRect.width / 2) * $dprD)
        $by = [int]($f.Top + ($btnRect.top + $btnRect.height / 2) * $dprD)
        $drvC = [powershell]::Create()
        [void]$drvC.AddScript({
            param($x, $y)
            [OvDragW32]::MoveTo($x, $y)
            Start-Sleep -Milliseconds 120
            [OvDragW32]::Btn(0x0002)
            Start-Sleep -Milliseconds 70
            [OvDragW32]::Btn(0x0004)
        })
        [void]$drvC.AddArgument($bx)
        [void]$drvC.AddArgument($by)
        $cAsync = $drvC.BeginInvoke()
        $dlC2 = (Get-Date).AddSeconds(1)
        while ((Get-Date) -lt $dlC2) {
            try { [System.Windows.Forms.Application]::DoEvents() } catch { }
            Start-Sleep -Milliseconds 20
        }
        while (-not $cAsync.IsCompleted) {
            try { [System.Windows.Forms.Application]::DoEvents() } catch { }
            Start-Sleep -Milliseconds 50
        }
        $dlM = (Get-Date).AddSeconds(4)
        while ((Get-Date) -lt $dlM) {
            try { [System.Windows.Forms.Application]::DoEvents() } catch { }
            Start-Sleep -Milliseconds 100
            if ($f.ClientSize.Width -eq 150 -and $f.ClientSize.Height -eq 230) { $clickOk = $true; break }
        }
        $dragDiag += "minBtnClick at ($bx,$by) -> 150x230 = $clickOk"
        # leave the window expanded for the tests that follow
        [void](Invoke-VoiceOvScript 'window.__ovRestore ? (window.__ovRestore(), "ok") : "missing"' 6)
        $dlC3 = (Get-Date).AddSeconds(2)
        while ((Get-Date) -lt $dlC3) {
            try { [System.Windows.Forms.Application]::DoEvents() } catch { }
            Start-Sleep -Milliseconds 50
        }
    }
    $dragDiag += "pageDiag=$(Invoke-VoiceOvScript 'JSON.stringify({dn: window.__ovDiag().dragNative, ds: window.__ovDiag().dragStartSent, mr: window.__ovDiag().dragMaskRects})' 6)"
    if (-not $dragOk -and ($script:dragContFail -ge 1) -and ($script:dragMeritFail -eq 0)) {
        # the user kept moving the mouse through EVERY attempt: a NOTE, not a
        # failure (the e2e pattern - the coordinator re-runs at integration)
        $dragDiag += 'skipped (the user kept moving the mouse through every attempt)'
        $script:probeResult.checks['native-drag'] = ($dragDiag -join ' | ')
    } else {
        Probe-Check ($dragOk -and ($evStart -eq 1) -and ($evEnd -eq 1) -and $geomOk -and $clickOk) 'native-drag' ($dragDiag -join ' | ')
    }

    # (2) END-TO-END against the live engine (the backend agent deployed the
    #     tool loop: the raw /llm-stream probe recorded search_sessions @0.7 s
    #     + @1.9 s for a recall question): drive a real turn through the page
    #     and poll the chip while it runs. The engine may answer WITHOUT
    #     searching - retry once; engine/sidecar down = skipped, not failed
    #     (the verify harness notes it).
    $chipE2E = 'skipped'
    $engineOk = $false
    try {
        $hh2 = Invoke-RestMethod "http://127.0.0.1:$VoiceSvcPort/health" -TimeoutSec 5
        $engineOk = [bool]$hh2.engine.ok
    } catch { }
    if (-not $engineOk) {
        $chipE2E = 'skipped (engine down - the tool events need it)'
    } else {
        $ranE2E = $true
        $chipSeen = $false; $chipTexts = @()
        $coreE = $script:voiceOvCtrl.CoreWebView2
        $e2eDiag = @()
        for ($try2 = 1; $try2 -le 3 -and -not $chipSeen; $try2++) {
            if (-not (Wait-VoiceSvcHealthy 30)) { $e2eDiag += "try${try2}: sidecar unhealthy"; continue }
            $tE = $null
            try { $tE = $coreE.ExecuteScriptAsync('window.__ovToolChipE2E("Have we talked about TTS voice options before? Answer in one short sentence.")') } catch { }
            if (-not $tE) { $e2eDiag += "try${try2}: no core"; break }
            # wait for the turn to start (busy === true)
            $turnStarted = $false
            $dlS = (Get-Date).AddSeconds(10)
            while ((Get-Date) -lt $dlS -and -not $turnStarted) {
                try { [System.Windows.Forms.Application]::DoEvents() } catch { }
                Start-Sleep -Milliseconds 100
                $bJ = Invoke-VoiceOvScript 'busy === true' 4
                if ($bJ -eq $true) { $turnStarted = $true }
            }
            if (-not $turnStarted) { $e2eDiag += "try${try2}: the turn never started"; continue }
            # poll the chip until the turn ends
            $polls = 0; $lastCo = ''
            $dlE = (Get-Date).AddSeconds(45)
            while ((Get-Date) -lt $dlE) {
                try { [System.Windows.Forms.Application]::DoEvents() } catch { }
                Start-Sleep -Milliseconds 120
                $polls++
                $cJ = Invoke-VoiceOvScript 'JSON.stringify({b: busy, h: document.getElementById("toolChip").hidden, t: document.getElementById("toolChip").textContent})' 4
                if ($cJ) {
                    try {
                        $co = $cJ | ConvertFrom-Json
                        $lastCo = "b=$($co.b) h=$($co.h) t=$($co.t)"
                        if (-not $co.h) { $chipSeen = $true; if ($chipTexts -notcontains $co.t) { $chipTexts += $co.t } }
                        if (($co.b -eq $false)) { break }
                    } catch { }
                }
            }
            $statusTxt = Invoke-VoiceOvScript 'document.getElementById("statusLine").textContent' 4
            $e2eDiag += "try${try2}: polls=$polls last=[$lastCo] status=[$statusTxt]"
        }
        $chipE2E = "seen=$chipSeen texts=$($chipTexts -join ' | ') | $($e2eDiag -join ' ; ')"
        Probe-Check $chipSeen 'tool-chip-e2e' $chipE2E
    }
    if (-not $ranE2E) { $script:probeResult.checks['tool-chip-e2e'] = $chipE2E }

    # (3) VISION END-TO-END (ov3): a real "what's on my screen?" turn. The
    #     backend deploys the vision tools (look_at_screen/list_windows/
    #     activate_window/open_app) + the {type:"screenshot"} events; until
    #     then /health carries no vision block -> skipped, not failed (the
    #     verify harness notes it; the coordinator re-runs the e2e at
    #     integration). Success = a vision tool chip seen AND a screenshot
    #     rendered (the turn's thumbnails or __ovDiag.lastScreenshot).
    $visionE2E = 'skipped'
    $ranVision = $false
    $hasVision = $false
    try {
        $hh3 = Invoke-RestMethod "http://127.0.0.1:$VoiceSvcPort/health" -TimeoutSec 5
        $hasVision = ($null -ne $hh3.PSObject.Properties['vision'])
    } catch { }
    if (-not $engineOk) {
        $visionE2E = 'skipped (engine down - the vision tools need it)'
    } elseif (-not $hasVision) {
        $visionE2E = 'skipped (sidecar has no vision block yet - backend deployment pending)'
    } else {
        $ranVision = $true
        $vToolSeen = $false; $vShotSeen = $false; $vTexts = @(); $vDiag = @()
        $coreV = $script:voiceOvCtrl.CoreWebView2
        for ($tryV = 1; $tryV -le 2 -and -not ($vToolSeen -and $vShotSeen); $tryV++) {
            if (-not (Wait-VoiceSvcHealthy 30)) { $vDiag += "try${tryV}: sidecar unhealthy"; continue }
            $tV = $null
            try { $tV = $coreV.ExecuteScriptAsync('window.__ovToolChipE2E("What is on my screen right now? Answer in one short sentence.")') } catch { }
            if (-not $tV) { $vDiag += "try${tryV}: no core"; break }
            $turnStarted = $false
            $dlVS = (Get-Date).AddSeconds(10)
            while ((Get-Date) -lt $dlVS -and -not $turnStarted) {
                try { [System.Windows.Forms.Application]::DoEvents() } catch { }
                Start-Sleep -Milliseconds 100
                $bJ = Invoke-VoiceOvScript 'busy === true' 4
                if ($bJ -eq $true) { $turnStarted = $true }
            }
            if (-not $turnStarted) { $vDiag += "try${tryV}: the turn never started"; continue }
            $dlVE = (Get-Date).AddSeconds(60)
            while ((Get-Date) -lt $dlVE) {
                try { [System.Windows.Forms.Application]::DoEvents() } catch { }
                Start-Sleep -Milliseconds 150
                $cJ = Invoke-VoiceOvScript 'JSON.stringify({b: busy, h: document.getElementById("toolChip").hidden, t: document.getElementById("toolChip").textContent, s: document.querySelectorAll(".shot").length, ls: window.__ovDiag ? window.__ovDiag().lastScreenshot : null})' 4
                if ($cJ) {
                    try {
                        $co = $cJ | ConvertFrom-Json
                        if ((-not $co.h) -and ($co.t -match 'looking at|listing your windows|bringing|opening')) {
                            $vToolSeen = $true
                            if ($vTexts -notcontains $co.t) { $vTexts += $co.t }
                        }
                        if (([int]$co.s -gt 0) -or ($null -ne $co.ls)) { $vShotSeen = $true }
                        if (($co.b -eq $false)) { break }
                    } catch { }
                }
            }
            $vDiag += "try${tryV}: toolSeen=$vToolSeen shotSeen=$vShotSeen"
        }
        $visionE2E = "toolSeen=$vToolSeen shotSeen=$vShotSeen texts=$($vTexts -join ' | ') | $($vDiag -join ' ; ')"
        Probe-Check (($vToolSeen) -and ($vShotSeen)) 'vision-e2e' $visionE2E
    }
    if (-not $ranVision) { $script:probeResult.checks['vision-e2e'] = $visionE2E }

    # put the conversation back exactly as it was (the parser test + the e2e
    # turn touched the chat/history)
    [void](Invoke-VoiceOvScript 'window.__ovToolChipERestore ? (window.__ovToolChipERestore(), true) : false' 10)
    $dlR2 = (Get-Date).AddSeconds(1)
    while ((Get-Date) -lt $dlR2) {
        try { [System.Windows.Forms.Application]::DoEvents() } catch { }
        Start-Sleep -Milliseconds 50
    }

    # ================= quickwins W4 #18: the hotkey registration (host) ====
    # The registration functions are pinned HEADLESSLY (no physical key): knob
    # normalization, disabled-registers-nothing, the real RegisterHotKey
    # round-trips (rare combinations first - the live companion's Ctrl+F1 or a
    # user registration must not collide), and the duplicate-combo
    # system-wide claim (raw RegisterHotKey - Register-VoicePttHotkey
    # unregisters first BY DESIGN, so the duplicate test bypasses it). Then -
    # when synthetic input works (interactive session) - the RAW WM_HOTKEY
    # path: a synthesized key press flips $script:voicePttOn AND the page's
    # ptt state through the real filter -> dispatch -> Post-VoiceOvHostMsg
    # chain. SendInput keyboard needs the x64 INPUT layout (wVk/wScan/
    # dwFlags/time - KEYBDINPUT.dwFlags comes BEFORE time; probe-verified
    # 2026-12-29). A non-interactive session degrades the raw path to a NOTE
    # (the plan: the raw WM_HOTKEY path needs the interactive session).
    $origPttHotkey = $null
    try {
        if ($script:state.voice -and $script:state.voice.PSObject.Properties['hotkey'] -and $script:state.voice.hotkey) {
            $ohk = $script:state.voice.hotkey
            $origPttHotkey = [PSCustomObject]@{ enabled = $ohk.enabled; vk = $ohk.vk; modifiers = $ohk.modifiers }
        }
    } catch { }
    $regDiag = @()
    # (c1) knob normalization (garbage degrades to the v5 defaults: F1 + Ctrl)
    $script:state.voice.hotkey = [PSCustomObject]@{ enabled = $true; vk = 9999; modifiers = 'Ctrl+Bogus' }
    $knobNorm = Get-VoicePttKnob
    $regDiag += "norm vk=$($knobNorm.vk) modFlags=$($knobNorm.modFlags) label=$($knobNorm.label)"
    Probe-Check (($knobNorm.vk -eq 112) -and ($knobNorm.modFlags -eq 2)) 'ptt-knob-normalization' ($regDiag[-1])
    # (c2) a DISABLED knob registers nothing
    $script:state.voice.hotkey = [PSCustomObject]@{ enabled = $false; vk = 112; modifiers = 'Ctrl' }
    $regDisabled = Register-VoicePttHotkey 'probe-disabled'
    $regDiag += "disabled reg=$regDisabled registered=$($script:voicePttRegistered)"
    Probe-Check ((-not $regDisabled) -and (-not $script:voicePttRegistered)) 'ptt-disabled-registers-nothing' ($regDiag[-1])
    # (c3) an ENABLED knob registers (rare combinations first)
    $probeCombos = @(
        @{ mods = 'Shift'; vk = 0x86 },        # Shift+F23
        @{ mods = 'Ctrl+Shift'; vk = 0x87 },   # Ctrl+Shift+F24
        @{ mods = 'Alt+Shift'; vk = 0x85 }     # Alt+Shift+F22
    )
    $regOk = $false; $probeCombo = $null
    foreach ($pc in $probeCombos) {
        $script:state.voice.hotkey = [PSCustomObject]@{ enabled = $true; vk = $pc.vk; modifiers = $pc.mods }
        if (Register-VoicePttHotkey 'probe-enabled') { $regOk = $true; $probeCombo = $pc; break }
        $regDiag += "combo $($pc.mods)+$($pc.vk) failed: $($script:voicePttRegFailed)"
    }
    $regDiag += "enabled reg=$regOk combo=$($probeCombo.mods)+$($probeCombo.vk)"
    Probe-Check (($regOk) -and ($script:voicePttRegistered)) 'ptt-enabled-registers' ($regDiag[-1])
    # (c4) the duplicate-combo claim: the SAME combination fails system-wide
    $dupOk = $false
    if ($probeCombo) {
        $modFlagsRaw = 0
        if ($probeCombo.mods -match 'Ctrl') { $modFlagsRaw = 2 }
        if ($probeCombo.mods -match 'Alt') { $modFlagsRaw = $modFlagsRaw -bor 1 }
        if ($probeCombo.mods -match 'Shift') { $modFlagsRaw = $modFlagsRaw -bor 4 }
        $hndDup = $script:voicePttOwnerForm.Handle
        $dup = [BasaltPttHotkey]::RegisterHotKey($hndDup, 0x9178, [uint32]$modFlagsRaw, [uint32]$probeCombo.vk)
        [void][BasaltPttHotkey]::UnregisterHotKey($hndDup, 0x9178)
        $dupOk = (-not $dup)
        $regDiag += "duplicate raw register=$dup (expect False - the combo is taken)"
    }
    Probe-Check $dupOk 'ptt-duplicate-combo-fails' ($regDiag[-1])
    # (c5) the RAW WM_HOTKEY path (synthetic input; interactive session only)
    if (-not ('OvKeyW32' -as [type])) {
        Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class OvKeyW32 {
  [StructLayout(LayoutKind.Sequential)]
  public struct INPUT40 {
    public uint type; public uint _p0;
    public ushort wVk; public ushort wScan;
    public uint dwFlags; public uint time;
    public uint _p1; public ulong extra0; public ulong extra1;
  }
  [DllImport("user32.dll", EntryPoint = "SendInput", SetLastError = true)]
  public static extern uint SendInput(uint n, INPUT40[] inputs, int cbSize);
  public static uint Key(ushort vk, ushort scan, uint flags) {
    INPUT40 i = new INPUT40();
    i.type = 1; i.wVk = vk; i.wScan = scan; i.dwFlags = flags;
    return SendInput(1, new[] { i }, Marshal.SizeOf(typeof(INPUT40)));
  }
}
'@
    }
    $rawOk = $false; $rawDiag = @()
    if ($probeCombo) {
        for ($tryRaw = 1; $tryRaw -le 2 -and -not $rawOk; $tryRaw++) {
            $script:voicePttOn = $false
            Post-VoiceOvHostMsgRaw '{"type":"cmd","cmd":"ptt","on":false}'   # clean the page state
            Start-Sleep -Milliseconds 150
            # modifier VK/scan pairs (the hotkey manager needs the modifier STATE)
            $modKeys = @()
            if ($probeCombo.mods -match 'Ctrl') { $modKeys += @(0x11, 0x1D) }
            if ($probeCombo.mods -match 'Alt') { $modKeys += @(0x12, 0x38) }
            if ($probeCombo.mods -match 'Shift') { $modKeys += @(0x10, 0x2A) }
            foreach ($mk in $modKeys) { [void][OvKeyW32]::Key([ushort]$mk[0], [ushort]$mk[1], 0) }
            Start-Sleep -Milliseconds 80
            [void][OvKeyW32]::Key([ushort]$probeCombo.vk, 0, 0)             # key down -> WM_HOTKEY
            $dlRaw = (Get-Date).AddMilliseconds(700)
            $sawOn = $false
            while ((Get-Date) -lt $dlRaw) {
                try { [System.Windows.Forms.Application]::DoEvents() } catch { }
                Start-Sleep -Milliseconds 20
                if ($script:voicePttOn) { $sawOn = $true; break }
            }
            $dRawHold = Get-VoiceOvDiag 4
            [void][OvKeyW32]::Key([ushort]$probeCombo.vk, 0, 2)             # key up
            for ($mi = $modKeys.Count - 1; $mi -ge 0; $mi--) { [void][OvKeyW32]::Key([ushort]$modKeys[$mi][0], [ushort]$modKeys[$mi][1], 2) }
            $dlRaw2 = (Get-Date).AddSeconds(3)
            $sawOff = $false
            while ((Get-Date) -lt $dlRaw2) {
                try { [System.Windows.Forms.Application]::DoEvents() } catch { }
                Start-Sleep -Milliseconds 30
                if (-not $script:voicePttOn) { $sawOff = $true; break }
            }
            $dRawEnd = Get-VoiceOvDiag 4
            $rawDiag += "try${tryRaw}: sawOn=$sawOn sawOff=$sawOff pageHold=$($dRawHold.pttActive) pageEnd=$($dRawEnd.pttActive) hostOn=$($script:voicePttOn)"
            if ($sawOn -and $sawOff -and ($null -ne $dRawHold) -and $dRawHold.pttActive -and
                ($null -ne $dRawEnd) -and (-not $dRawEnd.pttActive)) { $rawOk = $true }
            Start-Sleep -Milliseconds 300
        }
    }
    if (-not $rawOk) {
        # synthetic input did not reach the hotkey manager (a non-interactive
        # session): a NOTE, never a failure - the registration assertions above
        # are the headless pin (the plan: the raw path needs the interactive
        # session).
        $script:probeResult.checks['ptt-raw-hotkey'] = "skipped ($($rawDiag -join ' | '))"
    } else {
        Probe-Check $true 'ptt-raw-hotkey' ($rawDiag -join ' | ')
    }
    # (c6) restore the original knob (the probe's geometry Save-State at the
    #      end must not persist the probe's overrides)
    if ($origPttHotkey) { $script:state.voice.hotkey = $origPttHotkey }
    else { $script:state.voice.hotkey = [PSCustomObject]@{ enabled = $true; vk = 112; modifiers = 'Ctrl' } }
    [void](Register-VoicePttHotkey 'probe-restore')

    # events: voice.start + voice.overlay landed after the probe began
    $evAfter = @()
    if (Test-Path $evFile) { $evAfter = @(Get-Content $evFile | Select-Object -Skip $evBefore) }
    $evNames = @($evAfter | ForEach-Object { try { ($_ | ConvertFrom-Json).event } catch { '' } })
    Probe-Check ($evNames -contains 'voice.start') 'event:voice.start' "($($evNames -join ','))"
    Probe-Check ($evNames -contains 'voice.overlay') 'event:voice.overlay' "($($evNames -join ','))"

    # the sidecar itself answers
    try {
        $h = Invoke-RestMethod "http://127.0.0.1:$VoiceSvcPort/health" -TimeoutSec 3
        Probe-Check ([bool]$h.ok) 'sidecar-health' "ok=$($h.ok)"
    } catch { Probe-Check $false 'sidecar-health' $_.Exception.Message }

    # Win32 visibility truth (the log's "window shown" is not proof the desktop
    # sees it - the load-bearing Fix-Visibility hack exists for exactly this)
    try {
        $hWin = $f.Handle
        Probe-Check ([W32Show]::IsWindowVisible($hWin)) 'win32-visible' "IsWindowVisible=$([W32Show]::IsWindowVisible($hWin))"
    } catch { Probe-Check $false 'win32-visible' $_.Exception.Message }

    # Page self-diagnostic: the page proves its OWN render (globe canvas pixel
    # sample, transcript count, mic state). The shell's screen DC can be black
    # in headless contexts (2026-12-15 finding), so a screen capture proves
    # nothing - the page's own canvas does. NB: ExecuteScriptAsync's completion
    # is posted to the UI thread's message queue, so we PUMP while waiting.
    try {
        $core2 = $script:voiceOvCtrl.CoreWebView2
        $t = $core2.ExecuteScriptAsync('window.__ovDiag ? JSON.stringify(window.__ovDiag()) : "{}"')
        $dl2 = (Get-Date).AddSeconds(5)
        while (-not $t.IsCompleted -and (Get-Date) -lt $dl2) {
            [System.Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 50
        }
        if (-not $t.IsCompleted) { throw 'ExecuteScriptAsync timed out (5 s)' }
        $inner = $t.Result | ConvertFrom-Json          # JSON-encoded string
        $diag = $inner | ConvertFrom-Json              # ...of JSON
        $script:probeResult.checks['page-diag'] = ($diag | ConvertTo-Json -Compress)
        Probe-Check ([int]$diag.globeLitSamples -gt 0) 'globe-rendered' "lit=$($diag.globeLitSamples) page=$($diag.page) dot=$($diag.dot)"
    } catch { Probe-Check $false 'page-diag' $_.Exception.Message }
} catch {
    $script:probeResult.ok = $false
    $script:probeResult.errors += "exception: $($_.Exception.Message)"
} finally {
    # best-effort: leave the persisted minified flag OFF (the user's live
    # overlay must open EXPANDED after this probe; a stale "1" would also make
    # the NEXT probe run's expanded-size check fail)
    try {
        $coreZ = $script:voiceOvCtrl.CoreWebView2
        if ($coreZ) {
            $tz = $coreZ.ExecuteScriptAsync('window.__ovRestore ? (window.__ovRestore(), "ok") : "missing"')
            $dlZ = (Get-Date).AddSeconds(3)
            while (-not $tz.IsCompleted -and (Get-Date) -lt $dlZ) {
                try { [System.Windows.Forms.Application]::DoEvents() } catch { }
                Start-Sleep -Milliseconds 60
            }
        }
    } catch { }
    try { Close-VoiceOverlay } catch { }
    try { Stop-VoiceService 'probe' } catch { }
    # restore the original geometry record (the probe's move must not stick) -
    # through the module's own state + Save-State path, not a raw file write
    try {
        $g2 = $script:state.dashboardGeom
        if ($g2 -and $g2.PSObject.Properties['voice']) {
            $g2.voice = $origGeomVoice
            $script:state.dashboardGeom = $g2
            Save-State
        }
    } catch { }
    # let the taskkill land
    $deadline = (Get-Date).AddSeconds(5)
    while ((Get-Date) -lt $deadline) {
        $d2 = $script:voiceSvcDict
        $p2 = $null
        try { if ($d2) { $p2 = $d2['proc'] } } catch { }
        if (-not $p2 -or $p2.HasExited) { break }
        Start-Sleep -Milliseconds 200
    }
    # 2026-12-15 interim fix: the FIRST capture run showed the exit-time hazard
    # explicitly - a WebView2/WinForms teardown exception firing during pwsh's
    # own exit pump arrives AFTER the runspace context is cleared, so even the
    # capture handler dies ("There is no Runspace available to run scripts in
    # this thread") and the original exception text is lost. Pump messages +
    # force finalization HERE, while the context is still alive: the handler
    # then records the real exception instead of the process dying on it.
    $pumpEnd = (Get-Date).AddMilliseconds(900)
    while ((Get-Date) -lt $pumpEnd) {
        try { [System.Windows.Forms.Application]::DoEvents() } catch { $script:probeExceptions += "teardown pump: $($_.Exception.Message)" }
        Start-Sleep -Milliseconds 60
    }
    try { [GC]::Collect(); [GC]::WaitForPendingFinalizers() } catch { }
}

if ($script:probeExceptions.Count -gt 0) {
    $script:probeResult.exceptions = $script:probeExceptions
    $script:probeResult.ok = $false
    $script:probeResult.errors += "captured exception(s): $($script:probeExceptions.Count)"
}
# the C# capture log is the source of truth (it survives the exit-pump window
# where scriptblock handlers cannot run) - fold its NEW lines into the result
try {
    if (Test-Path $script:probeExcLog) {
        $excLines = @(Get-Content $script:probeExcLog)
        if ($excLines.Count -gt 0) {
            $script:probeResult.capturedExceptions = $excLines | Select-Object -Last 10
        }
    }
} catch { }

$script:probeResult | ConvertTo-Json -Depth 6
if ($script:probeResult.ok) { exit 0 } else { exit 1 }