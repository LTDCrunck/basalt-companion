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
param([switch]$ShowDashboard)

$ErrorActionPreference = 'Continue'

$Dir         = "C:\Basalt\companion"
$BasaltDir   = "C:\Basalt"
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

function CLog([string]$m) {
    try { ("[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m) | Add-Content -Path $LogFile -Encoding UTF8 } catch {}
}
function Log-Throttled([string]$tag, [string]$msg) {
    $now = Get-Date
    if (($now - $script:lastDrawErr).TotalSeconds -gt 60) { $script:lastDrawErr = $now; CLog "$tag : $msg" }
}
CLog "=== companion starting (pid $PID, ShowDashboard=$ShowDashboard) ==="

# ---------- single instance ----------
$script:mutex = New-Object System.Threading.Mutex($false, 'BasaltCompanionMutex')
if (-not $script:mutex.WaitOne(0, $false)) { CLog "another instance is running - exiting"; exit 0 }

# ---------- palette ----------
$Col = @{
    bg      = [System.Drawing.Color]::FromArgb(20, 22, 31)
    panel   = [System.Drawing.Color]::FromArgb(30, 33, 46)
    text    = [System.Drawing.Color]::FromArgb(222, 226, 236)
    muted   = [System.Drawing.Color]::FromArgb(142, 150, 170)
    grid    = [System.Drawing.Color]::FromArgb(52, 57, 74)
    green   = [System.Drawing.Color]::FromArgb(74, 222, 128)
    blue    = [System.Drawing.Color]::FromArgb(96, 165, 250)
    amber   = [System.Drawing.Color]::FromArgb(251, 191, 36)
    violet  = [System.Drawing.Color]::FromArgb(167, 139, 250)
    pink    = [System.Drawing.Color]::FromArgb(244, 114, 182)
    cyan    = [System.Drawing.Color]::FromArgb(34, 211, 238)
    red     = [System.Drawing.Color]::FromArgb(239, 68, 68)
    darkred = [System.Drawing.Color]::FromArgb(185, 28, 28)
}

# ---------- state ----------
function Load-State {
    if (Test-Path $StateFile) {
        try {
            $st = Get-Content $StateFile -Raw | ConvertFrom-Json
            # migration-safe: older state.json files have no mode
            if (-not $st.PSObject.Properties['mode'])      { $st | Add-Member -NotePropertyName mode      -NotePropertyValue 'basalt' }
            if (-not $st.PSObject.Properties['modeSince']) { $st | Add-Member -NotePropertyName modeSince -NotePropertyValue $null }
            # model selector: which Strata base profile the last handoff served, and which
            # Basalt entry answers as the pinned chat ID ('' = the official pack's internal name)
            if (-not $st.PSObject.Properties['strataProfile'])     { $st | Add-Member -NotePropertyName strataProfile     -NotePropertyValue 'iq3_s-256k' }
            if (-not $st.PSObject.Properties['basaltAliasHolder']) { $st | Add-Member -NotePropertyName basaltAliasHolder -NotePropertyValue '' }
            # default model (issue #5, 2026-12-09): the last-active Basalt entry, tracked from the
            # poll tick + the Models menu. '' = fall back to the alias holder (the chat's pinned pack).
            if (-not $st.PSObject.Properties['lastActiveModel']) { $st | Add-Member -NotePropertyName lastActiveModel -NotePropertyValue '' }
            return $st
        } catch { CLog "state.json unreadable, reseeding: $($_.Exception.Message)" }
    }
    $fnLocal = $null
    if (Test-Path $FnSeedFile) { $fnLocal = (Get-Content $FnSeedFile -Raw).Trim() }
    [PSCustomObject]@{
        mode = 'basalt'; modeSince = $null
        engine = [PSCustomObject]@{ installed = $null; latest = $null; notified = $null; url = $null }
        packs  = [PSCustomObject]@{
            'Qwen4-35B-A3B-NVFP4.basalt'   = [PSCustomObject]@{ repo = 'jesdga/Qwen4-35B-A3B-Basalt';     local = '09bc931b1a7b8e2544fcc2b9d8c567f72e778fd4b4cbad0d7c21f7a74e3d07c0'; published = $null; notified = $null }
            'Qwen3.8-FN-UD-IQ3_XXS.basalt' = [PSCustomObject]@{ repo = 'jesdga/Qwen3.8-Flash-Next-Basalt'; local = $fnLocal;                                                        published = $null; notified = $null }
        }
    }
}
function Save-State {
    try { $script:state | ConvertTo-Json -Depth 8 | Set-Content -Path $StateFile -Encoding UTF8 } catch { CLog "save state failed: $($_.Exception.Message)" }
}
$script:state = Load-State

# ---------- runtime model ----------
$script:mode        = 'basalt'   # basalt | strata - which backend owns port 8081
$script:hoDirection = ''         # direction of the handoff currently running
if ($script:state.mode -eq 'strata') {
    # Logon policy (decided 2026-12-08): always Basalt at logon. A persisted Strata mode
    # is never auto-resurrected - Strata only comes back through the tray menu.
    CLog "persisted mode was 'strata' - resetting to basalt (logon policy: never auto-start Strata)"
    $script:state.mode = 'basalt'; $script:state.modeSince = $null
}
# persist the migrated schema (mode/modeSince) even when nothing changed yet
Save-State
$script:status     = $null
$script:statusOk   = $false
$script:health     = 'red'
$script:samples    = New-Object System.Collections.Generic.List[object]
$script:liveRate   = $null
$script:lastDone   = $null
$script:expertHit  = $null
$script:gapToday   = 0
$script:ramToday   = 0
$script:gapEvents  = New-Object System.Collections.Generic.List[datetime]
$script:ramEvents  = New-Object System.Collections.Generic.List[datetime]
$script:logDate    = Get-Date -Format 'yyyyMMdd'
$script:logOffsets = @{}
$script:engineLog  = $null
$script:engineScan = [datetime]::MinValue
$script:op         = $null
$script:opT0       = [datetime]::MinValue
$script:opPhase    = 0
$script:opKills    = 0
$script:lastErrLog = [datetime]::MinValue
$script:lastDrawErr = [datetime]::MinValue
$script:dashboard  = $null
$script:reallyExit = $false
$script:miHeader   = $null
$script:miGaps     = $null
$script:menuUpdates = @{}

# ---------- serve-tree helpers (same filter the launcher uses) ----------
function Get-ServeRoots {
    $procs = Get-CimInstance Win32_Process -Filter "Name='basalt.exe' OR Name='python.exe' OR Name='pythonw.exe'" -ErrorAction SilentlyContinue
    $chain = @($procs | Where-Object {
        ($_.Name -eq 'basalt.exe' -and ($_.CommandLine -match '\sserve(\s|$)' -or $_.CommandLine -match '--serve')) -or
        # engine-aware: Strata's owned server also runs "python -m serve.server", but with
        # "--engine strata" - without this exclusion a Basalt stop would kill a live Strata
        ($_.Name -match '^pythonw?\.exe$' -and $_.CommandLine -match 'serve\.server' -and $_.CommandLine -notmatch '--engine\s+strata')
    })
    # Roots = chain members whose PARENT is outside the chain (the top of each subtree) - the same
    # selection run-basalt.ps1 Stop-BasaltTree uses, so taskkill /T takes the whole tree down.
    # NB: picking the leaves instead (no children in the chain) killed only the engine; the router
    # survived and respawned it from its IN-MEMORY config, so config edits (alias swaps) never took
    # effect - 2026-12-08: the abliterated pack never loaded, the official one kept answering.
    $ids = @($chain | ForEach-Object { $_.ProcessId })
    @($chain | Where-Object { $ids -notcontains $_.ParentProcessId })
}
function Get-StrataRoots {
    # The owned Strata server ("python -m serve.server --engine strata ...") and its
    # owner-host supervisor ("python -m strata_control.runtime --host ..."), which would
    # otherwise resurrect whatever we kill.
    $procs = Get-CimInstance Win32_Process -Filter "Name='python.exe'" -ErrorAction SilentlyContinue
    @($procs | Where-Object {
        ($_.CommandLine -match 'serve\.server' -and $_.CommandLine -match '--engine\s+strata') -or
        ($_.CommandLine -match 'strata_control\.runtime' -and $_.CommandLine -match '--host')
    })
}
function Stop-ServeTree {
    $roots = @(Get-ServeRoots)
    foreach ($r in $roots) {
        CLog "killing serve root pid $($r.ProcessId) ($($r.Name))"
        & taskkill.exe /T /F /PID $r.ProcessId 2>$null | Out-Null
    }
    return $roots.Count
}
function Get-LauncherRoots {
    # run-basalt.ps1 is a crash-guard loop: kill the serve tree alone and the launcher resurrects
    # it (3 s backoff), so "Stop" never stays stopped (issue #1, 2026-12-09). Same filter
    # handoff.ps1 uses; never the companion itself.
    @(Get-CimInstance Win32_Process -Filter "Name='pwsh.exe' OR Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match 'run-basalt\.ps1' })
}
function Stop-Launchers {
    # Kill order matters (handoff.ps1's rule): the launcher loop FIRST, then the serve tree -
    # otherwise the loop resurrects Basalt mid-kill.
    $l = @(Get-LauncherRoots)
    foreach ($p in $l) {
        CLog "killing launcher pid $($p.ProcessId) (Stop stays stopped: the loop would resurrect the tree)"
        & taskkill.exe /T /F /PID $p.ProcessId 2>$null | Out-Null
    }
    return $l.Count
}
function Start-Launcher {
    Set-BasaltDefaultOrder   # models[0] preloads: the last-active model, not whatever sat first (issues #2/#5)
    CLog "starting run-basalt.ps1 detached"
    Start-Process -FilePath $PwshExe -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File',$LauncherPs1) -WindowStyle Hidden
}
# Strata's /v1/status can omit machine (no telemetry snapshot): sample RAM/VRAM from the OS.
function Get-MemFallback {
    try {
        $os = Get-CimInstance Win32_OperatingSystem
        $row = (& nvidia-smi --query-gpu=memory.used,memory.total,utilization.gpu --format=csv,noheader,nounits | Select-Object -First 1)
        $f = ($row -split ',')
        return @{
            ramUsed      = [double]$os.TotalVisibleMemorySize / 1MB - [double]$os.FreePhysicalMemory / 1MB
            ramTotal     = [double]$os.TotalVisibleMemorySize / 1MB
            vramGiB      = [double]$f[0].Trim() / 1024.0
            vramTotalGiB = [double]$f[1].Trim() / 1024.0
            gpuPct       = [double]$f[2].Trim()
        }
    } catch { return $null }
}
function Get-MemTxt {
    # One RAM/VRAM/GPU phrase for the dashboard head and the tray tooltip, either mode.
    $s = $script:status
    if ($s -and $s.machine -and $s.machine.ram -and $s.machine.gpu) {
        return "RAM $([math]::Round([double]$s.machine.ram.used_gib,1))/$($s.machine.ram.total_gib) GiB  -  VRAM $([math]::Round([double]$s.machine.gpu.used_mib/1024.0,1))/$([math]::Round([double]$s.machine.gpu.total_mib/1024.0,1)) GiB  -  GPU $($s.machine.gpu.util_pct)%"
    }
    $fb = Get-MemFallback
    if ($fb) {
        return "RAM $([math]::Round($fb.ramUsed,1))/$([math]::Round($fb.ramTotal,1)) GiB  -  VRAM $([math]::Round($fb.vramGiB,1))/$([math]::Round($fb.vramTotalGiB,1)) GiB  -  GPU $([math]::Round($fb.gpuPct))%"
    }
    return ''
}
function Get-HoLastLine {
    try {
        if (-not (Test-Path $HoLogFile)) { return '' }
        $tail = (Get-Content $HoLogFile -Tail 1 -ErrorAction Stop)
        if ($tail -and $tail.Length -gt 150) { $tail = $tail.Substring(0, 150) }
        return $tail
    } catch { return '' }
}
function Set-TrayText([string]$t) {
    # NotifyIcon.Text has a hard 127-char cap - exceeding it threw the poll tick
    # while a handoff progress line was showing.
    try {
        if ($t -and $t.Length -gt 127) { $t = $t.Substring(0, 124) + '...' }
        $script:tray.Text = $t
    } catch { }
}

# ---------- tray icon ----------
function New-HIcon([System.Drawing.Color]$c) {
    $bmp = New-Object System.Drawing.Bitmap(32, 32)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.Clear([System.Drawing.Color]::Transparent)
    $g.FillEllipse((New-Object System.Drawing.SolidBrush($c)), 5, 5, 22, 22)
    $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(230, 24, 26, 36), 3)
    $g.DrawEllipse($pen, 5, 5, 22, 22); $pen.Dispose()
    $g.Dispose()
    $hicon = $bmp.GetHicon()
    $bmp.Dispose()
    return [System.Drawing.Icon]::FromHandle($hicon)
}
$script:icons = @{ green = New-HIcon $Col.green; yellow = New-HIcon $Col.amber; red = New-HIcon $Col.red }

# ---------- toast ----------
function Toast([string]$title, [string]$text, [string]$kind = 'Info') {
    CLog "TOAST [$kind] $title :: $text"
    $tip = switch ($kind) { 'Warning' { [System.Windows.Forms.ToolTipIcon]::Warning } 'Error' { [System.Windows.Forms.ToolTipIcon]::Error } default { [System.Windows.Forms.ToolTipIcon]::Info } }
    try { $script:tray.ShowBalloonTip(12000, $title, $text, $tip) } catch {}
}

# ---------- mode (basalt | strata) ----------
function Set-Mode([string]$m, [string]$why) {
    if ($m -ne 'basalt' -and $m -ne 'strata') { return }
    if ($m -eq $script:mode) { return }
    $script:mode = $m
    # per-request metrics from the old backend are stale the moment the mode flips
    $script:liveRate = $null; $script:lastDone = $null; $script:expertHit = $null
    if ($script:chHit -and $script:chHit.Tag) {
        $script:chHit.Tag.Title = if ($m -eq 'strata') { 'expert cache hit' } else { 'conversation cache hit' }
    }
    $script:state.mode = $m
    $script:state.modeSince = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    Save-State
    CLog "mode -> $m ($why)"
}

# ---------- status polling ----------
function Test-Status {
    try {
        $s = Invoke-RestMethod $StatusUrl -TimeoutSec 3
        $script:status = $s; $script:statusOk = $true
        return $true
    } catch {
        $script:statusOk = $false
        if (((Get-Date) - $script:lastErrLog).TotalSeconds -gt 120) {
            $script:lastErrLog = Get-Date
            CLog "status unreachable: $($_.Exception.Message)"
        }
        return $false
    }
}
function Get-Health {
    if (-not $script:statusOk) { return 'red' }
    $s = $script:status
    if ($s.loading) { return 'yellow' }
    # Strata's status has no concurrency.queued and its machine block can be null
    $freeGiB = $null
    if ($s.machine -and $s.machine.ram) { $freeGiB = [double]$s.machine.ram.total_gib - [double]$s.machine.ram.used_gib }
    $queued = 0
    if ($s.concurrency -and $s.concurrency.PSObject.Properties['queued']) { $queued = [int]$s.concurrency.queued }
    if (($script:mode -eq 'basalt' -and $script:gapToday -gt 0) -or ($null -ne $freeGiB -and $freeGiB -lt 6) -or $queued -gt 0) { return 'yellow' }
    if ($script:mode -eq 'basalt') {
        $cut = (Get-Date).AddMinutes(-10)
        foreach ($ev in $script:ramEvents) { if ($ev -gt $cut) { return 'yellow' } }
    }
    return 'green'
}
function Format-Ago($epochSec) {
    try {
        $t = [DateTimeOffset]::FromUnixTimeSeconds([double]$epochSec).LocalDateTime
        $d = (Get-Date) - $t
        if ($d.TotalSeconds -lt 90) { return "$([math]::Round($d.TotalSeconds))s ago" }
        if ($d.TotalMinutes -lt 90) { return "$([math]::Round($d.TotalMinutes))m ago" }
        return "$([math]::Round($d.TotalHours,1))h ago"
    } catch { return 'n/a' }
}
function FmtNum($v) { if ($null -eq $v) { return '-' } return ('{0:0.##}' -f [double]$v) }

# ---------- log tailing ----------
function Read-NewLines([string]$path, [hashtable]$store) {
    if (-not (Test-Path $path)) { return @() }
    $item = Get-Item $path
    $rec = $store[$path]
    if (-not $rec -or $item.Length -lt $rec.offset) { $rec = @{ offset = 0 }; $store[$path] = $rec }
    if ($item.Length -eq $rec.offset) { return @() }
    $fs = $null
    try {
        $fs = [System.IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
        $cap = [math]::Min($item.Length - $rec.offset, 2MB)
        $fs.Seek($item.Length - $cap, 'Begin') | Out-Null
        $buf = New-Object byte[] $cap
        $read = $fs.Read($buf, 0, $cap)
        $rec.offset = $item.Length - $cap + $read
        $text = [System.Text.Encoding]::UTF8.GetString($buf, 0, $read)
        return @($text -split "`r?`n")
    } catch { return @() } finally { if ($fs) { $fs.Dispose() } }
}
function Parse-EngineTs([string]$line) {
    if ($line -match '^(\d{2})-(\d{2}) (\d{2}):(\d{2}):(\d{2}) ') {
        try {
            $dt = Get-Date -Year (Get-Date).Year -Month ([int]$Matches[1]) -Day ([int]$Matches[2]) -Hour ([int]$Matches[3]) -Minute ([int]$Matches[4]) -Second ([int]$Matches[5])
            if ($dt -gt (Get-Date).AddDays(1)) { $dt = $dt.AddYears(-1) }
            return $dt
        } catch { return $null }
    }
    return $null
}
function Tail-Logs {
    $today = Get-Date -Format 'yyyyMMdd'
    if ($today -ne $script:logDate) {
        $script:logDate = $today; $script:gapToday = 0; $script:ramToday = 0
        $script:gapEvents.Clear(); $script:ramEvents.Clear()
        CLog "new day - counters reset"
    }
    # launcher run-log (today's file) - Basalt mode only: re-reading it in Strata mode
    # restored a stale liveRate/lastDone from the last Basalt lines and poisoned samples
    if ($script:mode -eq 'basalt') {
        $runLog = Join-Path $RunLogDir ("run-$today.log")
        foreach ($line in (Read-NewLines $runLog $script:logOffsets)) {
            if ($line -match 'live \| s\d+ tg=\d+/\d+ ([\d.]+)t/s \| total (\d+)t/s') {
                $script:liveRate = [double]$Matches[1]
            }
            elseif ($line -match 's\d+ done\s+pp=(\d+)/(\d+)c\s+([\d.]+)s(?:\s+(\d+)t/s)?\s+tg=(\d+)\s+([\d.]+)t/s\s+acc=(\d+)%\s+dl=([\d.]+)\s+ttft=([\d.]+)s\s+end=(\S+)\s+hit=([\d.]+)%') {
                $ppRate = $null; if ($Matches[4]) { $ppRate = [double]$Matches[4] }
                $script:lastDone = @{ tg = [double]$Matches[5]; acc = [double]$Matches[7]; hit = [double]$Matches[11]; ppRate = $ppRate }
            }
            # NOTE: no gap counting here - the run-log is a tee of the engine's own output,
            # so counting it here too double-counted every event (gaps are engine.log-only now)
        }
    }
    # newest engine.log under the cache (rescan every 60 s).
    # NOT mode-gated: today's gap/RAM event history is recounted from the day's log on
    # attach even in Strata mode, so a companion restart never zeroes "gaps today".
    if ((Get-Date) -gt $script:engineScan -or -not $script:engineLog -or -not (Test-Path $script:engineLog)) {
        $script:engineScan = (Get-Date).AddSeconds(60)
        $cand = Get-ChildItem "$env:USERPROFILE\.cache\basalt" -Directory -ErrorAction SilentlyContinue | ForEach-Object {
            $el = Join-Path $_.FullName 'engine.log'; if (Test-Path $el) { Get-Item $el }
        } | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($cand -and $cand.FullName -ne $script:engineLog) {
            $script:engineLog = $cand.FullName
            $script:logOffsets[$script:engineLog] = @{ offset = 0 }   # read the whole file; date filter below
            CLog "engine log now: $($script:engineLog)"
        }
    }
    if ($script:engineLog -and (Test-Path $script:engineLog)) {
        foreach ($line in (Read-NewLines $script:engineLog $script:logOffsets)) {
            $isToday = $true
            $ts = Parse-EngineTs $line
            if ($ts) { $isToday = ($ts.ToString('yyyyMMdd') -eq $today) }
            # real gap events only ("basalt gap: warning: slot=N ..."): excludes the
            # "warning: summary" aggregate lines (same events, not new ones) and any
            # echo of the --gap-warnings flag itself
            if ($line -match 'basalt gap: warning: slot=\d+') {
                if ($isToday) { $script:gapToday++; if ($ts) { $script:gapEvents.Add($ts) } }
            }
            if ($line -match 'RAM low|RAM critical|left VRAM dropped') {
                if ($isToday) { $script:ramToday++; if ($ts) { $script:ramEvents.Add($ts) } }
            }
            if ($script:mode -eq 'basalt' -and $line -match 'decode expert cache hit rate: ([\d.]+)%') { $script:expertHit = [double]$Matches[1] }
        }
    }
    # Strata mode: the handoff instance's own engine log carries the serve lines
    # (no timestamps there - they are rates, not dated events, so no day filter)
    if ($script:mode -eq 'strata' -and (Test-Path $HoEngineLog)) {
        foreach ($line in (Read-NewLines $HoEngineLog $script:logOffsets)) {
            if ($line -match 'strata serve: prompt .* in [\d.]+ ms \(([\d.]+) tok/s\), (\d+) generated in [\d.]+ ms \(([\d.]+) tok/s\), drafts accepted (\d+) of (\d+)') {
                # $1 prefill t/s, $3 decode t/s, $5/$6 draft acceptance
                $script:lastDone = @{ tg = [double]$Matches[3]; acc = (100.0 * [double]$Matches[5] / [double]$Matches[6]); ppRate = [double]$Matches[1]; hit = $null }
            }
            elseif ($line -match 'strata serve: decode expert cache hit rate: ([\d.]+)%') {
                $script:expertHit = [double]$Matches[1]
            }
        }
    }
}

# ---------- sampling ----------
function Add-Sample {
    $decode = $null; $prefill = $null; $acc = $null; $hit = $null; $ram = $null; $vram = $null; $gpu = $null
    if ($script:statusOk -and $script:status) {
        $s = $script:status
        $inFlight = 0
        if ($s.activity -and $s.activity.PSObject.Properties['in_flight']) { $inFlight = [int]$s.activity.in_flight }
        if ($inFlight -gt 0) {
            # Basalt has a live per-second line; Strata does not - its most recent
            # finished request's decode rate is the honest stand-in while busy.
            if ($script:liveRate) { $decode = $script:liveRate }
            elseif ($script:lastDone -and $script:lastDone.tg) { $decode = $script:lastDone.tg }
        }
        elseif ($s.last_timings) {
            if ($s.last_timings.predicted_per_second) { $decode = [double]$s.last_timings.predicted_per_second }
            if ($s.last_timings.prompt_per_second)    { $prefill = [double]$s.last_timings.prompt_per_second }
            if ($s.last_timings.draft_n -gt 0)        { $acc = 100.0 * [double]$s.last_timings.draft_n_accepted / [double]$s.last_timings.draft_n }
        }
        if ($script:lastDone) {
            if ($null -ne $script:lastDone.hit)    { $hit = $script:lastDone.hit }
            if ($null -ne $script:lastDone.acc)    { $acc = $script:lastDone.acc }
            if ($null -ne $script:lastDone.ppRate) { $prefill = $script:lastDone.ppRate }
        }
        # Strata has no conversation-cache metric; the expert-cache hit rate is the analog
        if ($null -eq $hit -and $script:mode -eq 'strata' -and $null -ne $script:expertHit) { $hit = $script:expertHit }
        # Strata's machine block can be null (no telemetry) - fill the gaps from the OS
        if ($s.machine) {
            if ($s.machine.ram) { $ram = [double]$s.machine.ram.used_gib }
            if ($s.machine.gpu) { $vram = [double]$s.machine.gpu.used_mib / 1024.0; $gpu = [double]$s.machine.gpu.util_pct }
        }
    }
    if ($null -eq $ram -or $null -eq $vram) {
        $fb = Get-MemFallback
        if ($fb) {
            if ($null -eq $ram)  { $ram  = $fb.ramUsed }
            if ($null -eq $vram) { $vram = $fb.vramGiB }
            if ($null -eq $gpu)  { $gpu  = $fb.gpuPct }
        }
    }
    $script:samples.Add([PSCustomObject]@{ ts = Get-Date; decode = $decode; prefill = $prefill; acc = $acc; hit = $hit; ram = $ram; vram = $vram; gpu = $gpu })
    while ($script:samples.Count -gt 400) { $script:samples.RemoveAt(0) }
}

# ---------- update checks ----------
function Check-Updates {
    CLog "update check starting"
    try {
        $installed = (& "$BasaltDir\bin\basalt.exe" --version 2>$null | Select-Object -First 1)
        if ($installed -match 'v?(\d+\.\d+\.\d+)') { $script:state.engine.installed = $Matches[1] }
        $rel = Invoke-RestMethod 'https://api.github.com/repos/jesdga95/basalt/releases/latest' -TimeoutSec 20 -Headers @{'User-Agent'='basalt-companion'}
        if ($rel.tag_name -match 'v?(\d+\.\d+\.\d+)') {
            $latest = $Matches[1]
            $script:state.engine.latest = $latest
            $script:state.engine.url = $rel.html_url
            $lat = [version]$latest
            $inst = [version]($script:state.engine.installed ? $script:state.engine.installed : '0.0.0')
            if ($lat -gt $inst -and $script:state.engine.notified -ne $latest) {
                $script:state.engine.notified = $latest
                Toast "Basalt $latest available" "You run $($script:state.engine.installed). Released $($rel.published_at). Notes: $($rel.html_url)" 'Info'
            } elseif ($lat -le $inst) {
                $script:state.engine.notified = $null
            }
            CLog "engine: installed $($script:state.engine.installed), latest $latest"
        }
    } catch { CLog "github check failed: $($_.Exception.Message)" }
    foreach ($pname in $script:state.packs.PSObject.Properties.Name) {
        $p = $script:state.packs.$pname
        try {
            $tree = Invoke-RestMethod "https://huggingface.co/api/models/$($p.repo)/tree/main" -TimeoutSec 20
            $file = $tree | Where-Object { $_.path -eq $pname } | Select-Object -First 1
            if ($file -and $file.lfs) {
                $oid = $file.lfs.oid
                $script:state.packs.$pname.published = $oid
                if (-not $p.local) {
                    $script:state.packs.$pname.local = $oid
                    CLog "$pname : local hash was unknown - seeded with published $oid"
                }
                if ($oid -ne $p.local -and $script:state.packs.$pname.notified -ne $oid) {
                    $script:state.packs.$pname.notified = $oid
                    Toast "$pname - new revision on HF" "The published pack changed ($($oid.Substring(0,12))...). Re-download from https://huggingface.co/$($p.repo)/tree/main when ready." 'Warning'
                } elseif ($oid -eq $p.local) {
                    $script:state.packs.$pname.notified = $null
                }
                CLog "pack ${pname}: local=$($p.local.Substring(0,12)) published=$($oid.Substring(0,12))"
            }
        } catch { CLog "hf check failed for ${pname}: $($_.Exception.Message)" }
    }
    Save-State
    Update-MenuDynamic
}

# ---------- dashboard drawing ----------
function Set-DoubleBuffered($ctrl) {
    $pi = [System.Windows.Forms.Control].GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'NonPublic,Instance')
    $pi.SetValue($ctrl, $true)
}
function New-Chart([string]$title, [string]$field, [System.Drawing.Color]$color, [double]$fixedMax, [string]$unit) {
    $p = New-Object System.Windows.Forms.Panel
    Set-DoubleBuffered $p
    $p.BackColor = $Col.panel
    $p.Tag = @{ Title = $title; Field = $field; Color = $color; Max = $fixedMax; Unit = $unit }
    $p.Add_Paint({ param($sender, $e) Draw-Chart $sender $e })
    return $p
}
function Draw-Chart($panel, $e) {
    $t = $panel.Tag
    $g = $e.Graphics
    $w = $panel.Width; $h = $panel.Height
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.Clear($Col.panel)
    $fontT = New-Object System.Drawing.Font('Segoe UI', 9.5, [System.Drawing.FontStyle]::Bold)
    $fontV = New-Object System.Drawing.Font('Segoe UI', 11, [System.Drawing.FontStyle]::Bold)
    $fontM = New-Object System.Drawing.Font('Segoe UI', 7.5)
    try {
        $g.DrawString($t.Title, $fontT, (New-Object System.Drawing.SolidBrush($Col.muted)), 10, 6)
        $cut = (Get-Date).AddMinutes(-60)
        $pts = @($script:samples | Where-Object { $_.ts -gt $cut -and ($null -ne $_.($t.Field)) })
        if ($pts.Count -gt 0) {
            $cur = [double]$pts[$pts.Count - 1].($t.Field)
            $valTxt = ('{0:0.##} {1}' -f $cur, $t.Unit)
        } else { $valTxt = 'no data' }
        $fmt = New-Object System.Drawing.StringFormat
        $fmt.Alignment = [System.Drawing.StringAlignment]::Far
        $g.DrawString($valTxt, $fontV, (New-Object System.Drawing.SolidBrush($t.Color)), (New-Object System.Drawing.RectangleF([single]($w - 250), 4, 240, 24)), $fmt)
        $x0 = 10.0; $x1 = $w - 10.0; $y0 = 26.0; $y1 = $h - 16.0
        $penGrid = New-Object System.Drawing.Pen($Col.grid, 1)
        $g.DrawLine($penGrid, [single]$x0, [single]$y1, [single]$x1, [single]$y1); $penGrid.Dispose()
        if ($pts.Count -lt 2) {
            $g.DrawString('waiting for traffic...', $fontM, (New-Object System.Drawing.SolidBrush($Col.muted)), [single]($x0 + 6), [single](($y0 + $y1) / 2 - 8))
            return
        }
        $maxV = 0.0
        foreach ($pt in $pts) { $v = [double]$pt.($t.Field); if ($v -gt $maxV) { $maxV = $v } }
        $ymax = if ($t.Max -gt 0) { $t.Max } else { [math]::Max($maxV * 1.15, 1.0) }
        $t0 = $pts[0].ts; $t1 = $pts[$pts.Count - 1].ts
        $span = [math]::Max(($t1 - $t0).TotalSeconds, 1)
        $path = New-Object System.Drawing.Drawing2D.GraphicsPath
        $fill = New-Object System.Drawing.Drawing2D.GraphicsPath
        $prevX = 0.0; $prevY = 0.0; $first = $true
        foreach ($pt in $pts) {
            $x = $x0 + ($w - 20) * (($pt.ts - $t0).TotalSeconds / $span)
            $y = $y1 - ($y1 - $y0) * ([math]::Min([double]$pt.($t.Field) / $ymax, 1.0))
            if ($first) {
                $path.AddLine([single]$x, [single]$y, [single]$x, [single]$y)
                $fill.AddLine([single]$x, [single]$y, [single]$x, [single]$y)
                $first = $false
            } else {
                $path.AddLine([single]$prevX, [single]$prevY, [single]$x, [single]$y)
                $fill.AddLine([single]$prevX, [single]$prevY, [single]$x, [single]$y)
            }
            $prevX = $x; $prevY = $y
        }
        $fill.AddLine([single]$prevX, [single]$y1, [single]$prevX, [single]$y1)
        $fill.AddLine([single]$x0, [single]$y1, [single]$x0, [single]$y1)
        $fill.CloseFigure()
        $brushFill = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(46, $t.Color.R, $t.Color.G, $t.Color.B))
        $penLine = New-Object System.Drawing.Pen($t.Color, 2)
        $g.FillPath($brushFill, $fill)
        $g.DrawPath($penLine, $path)
        $brushFill.Dispose(); $penLine.Dispose(); $path.Dispose(); $fill.Dispose()
        $g.DrawString(('{0:0.##}' -f $ymax), $fontM, (New-Object System.Drawing.SolidBrush($Col.muted)), 2, ($y0 - 2))
        $g.DrawString('0', $fontM, (New-Object System.Drawing.SolidBrush($Col.muted)), 2, ($y1 - 12))
        $g.DrawString('-60m', $fontM, (New-Object System.Drawing.SolidBrush($Col.muted)), [single]$x0, [single]($y1 + 3))
        $g.DrawString('now', $fontM, (New-Object System.Drawing.SolidBrush($Col.muted)), [single]($x1 - 24), [single]($y1 + 3))
    } catch { Log-Throttled 'chart paint' $_.Exception.Message }
    finally { $fontT.Dispose(); $fontV.Dispose(); $fontM.Dispose() }
}
function New-Timeline {
    $p = New-Object System.Windows.Forms.Panel
    Set-DoubleBuffered $p
    $p.BackColor = $Col.panel
    $p.Add_Paint({ param($sender, $e) Draw-Timeline $sender $e })
    return $p
}
function Draw-Timeline($panel, $e) {
    $g = $e.Graphics; $w = $panel.Width; $h = $panel.Height
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.Clear($Col.panel)
    $fontT = New-Object System.Drawing.Font('Segoe UI', 9.5, [System.Drawing.FontStyle]::Bold)
    $fontM = New-Object System.Drawing.Font('Segoe UI', 8)
    try {
        $g.DrawString("decode-gap warnings today: $($script:gapToday)   RAM alerts today: $($script:ramToday)", $fontT, (New-Object System.Drawing.SolidBrush($Col.text)), 10, 6)
        $g.DrawString('red = gap > 50 ms (engine log)    dark = RAM low/critical or conversation dropped', $fontM, (New-Object System.Drawing.SolidBrush($Col.muted)), 10, 26)
        $x0 = 10.0; $x1 = $w - 10.0; $yT = 44.0; $yB = $h - 14.0
        $penGrid = New-Object System.Drawing.Pen($Col.grid, 1)
        $g.DrawLine($penGrid, [single]$x0, [single]$yB, [single]$x1, [single]$yB); $penGrid.Dispose()
        $cut = (Get-Date).AddHours(-12)
        foreach ($ev in $script:gapEvents) {
            if ($ev -lt $cut) { continue }
            $x = $x0 + ($x1 - $x0) * (($ev - $cut).TotalHours / 12)
            $pen = New-Object System.Drawing.Pen($Col.red, 2)
            $g.DrawLine($pen, [single]$x, [single]$yT, [single]$x, [single]$yB); $pen.Dispose()
        }
        foreach ($ev in $script:ramEvents) {
            if ($ev -lt $cut) { continue }
            $x = $x0 + ($x1 - $x0) * (($ev - $cut).TotalHours / 12)
            $pen = New-Object System.Drawing.Pen($Col.darkred, 3)
            $g.DrawLine($pen, [single]$x, [single]$yT, [single]$x, [single]$yB); $pen.Dispose()
        }
        $g.DrawString('-12h', $fontM, (New-Object System.Drawing.SolidBrush($Col.muted)), [single]$x0, [single]($yB + 1))
        $g.DrawString('now', $fontM, (New-Object System.Drawing.SolidBrush($Col.muted)), [single]($x1 - 24), [single]($yB + 1))
    } catch { Log-Throttled 'timeline paint' $_.Exception.Message }
    finally { $fontT.Dispose(); $fontM.Dispose() }
}

function Layout-Dashboard($f) {
    try {
        # Be strict about what we receive: the resize handler passes the sender form,
        # but if anything ever hands us an array, unwrap + say so instead of throwing.
        if ($f -is [System.Array]) {
            CLog "layout: received an array of $($f.Count) items - unwrapping to the first form"
            $f = @($f | Where-Object { $_ -is [System.Windows.Forms.Form] } | Select-Object -First 1)
        }
        if (-not ($f -is [System.Windows.Forms.Form])) {
            CLog "layout: skipped, sender is $(if ($null -eq $f) { 'null' } else { $f.GetType().Name })"
            return
        }
        if (-not ($script:chDecode -is [System.Windows.Forms.Control])) { return }
        # Every coordinate is computed here as a plain [int] - no inline arithmetic
        # inside New-Object argument lists. (An operand arriving as an array used to
        # throw op_Addition from inside the resize event and take the app down.)
        $W = [int]$f.ClientSize.Width
        $H = [int]$f.ClientSize.Height
        $cw   = [int][math]::Floor(($W - 30) / 2)    # column width
        if ($cw -lt 120) { $cw = 120 }
        # rows scale down on short windows so the timeline never falls off-screen
        $rowsH = $H - 84 - 10 - 60                   # top offset, bottom margin, min timeline
        $rowH = [int][math]::Floor($rowsH / 3)
        if ($rowH -lt 60) { $rowH = 60 }
        if ($rowH -gt 120) { $rowH = 120 }
        $ch = $rowH - 8
        if ($ch -lt 40) { $ch = 40 }
        $xL   = 10
        $xR   = $xL + $cw + 10
        $y1   = 84
        $y2   = $y1 + $rowH
        $y3   = $y1 + 2 * $rowH
        # NOTE: every Point/Size below gets plain variables - in New-Object argument
        # mode a comma binds tighter than '+', so "Point($a, $b + $c)" parses as
        # "Point(($a, $b) + $c)" and explodes. Never inline arithmetic there.
        $script:chDecode.Location  = New-Object System.Drawing.Point($xL, $y1)
        $script:chDecode.Size      = New-Object System.Drawing.Size($cw, $ch)
        $script:chPrefill.Location = New-Object System.Drawing.Point($xR, $y1)
        $script:chPrefill.Size     = New-Object System.Drawing.Size($cw, $ch)
        $script:chAcc.Location     = New-Object System.Drawing.Point($xL, $y2)
        $script:chAcc.Size         = New-Object System.Drawing.Size($cw, $ch)
        $script:chHit.Location     = New-Object System.Drawing.Point($xR, $y2)
        $script:chHit.Size         = New-Object System.Drawing.Size($cw, $ch)
        $script:chRam.Location     = New-Object System.Drawing.Point($xL, $y3)
        $script:chRam.Size         = New-Object System.Drawing.Size($cw, $ch)
        $script:chVram.Location    = New-Object System.Drawing.Point($xR, $y3)
        $script:chVram.Size        = New-Object System.Drawing.Size($cw, $ch)
        $tlY = $y1 + 3 * $rowH
        $tlW = [math]::Max($W - 20, 100)
        $tlH = [int][math]::Max($H - $tlY - 10, 60)
        $script:tl.Location = New-Object System.Drawing.Point($xL, $tlY)
        $script:tl.Size     = New-Object System.Drawing.Size($tlW, $tlH)
    } catch {
        CLog "layout error: $($_.Exception.Message) | sender: $(if ($null -eq $f) { 'null' } else { $f.GetType().Name })"
    }
}
function New-Dashboard {
    $f = New-Object System.Windows.Forms.Form
    $f.Text = 'Basalt companion - live'
    $f.BackColor = $Col.bg
    $f.ClientSize = New-Object System.Drawing.Size(980, 590)
    $f.StartPosition = 'CenterScreen'
    $f.MinimumSize = New-Object System.Drawing.Size(430, 400)
    $f.Add_Shown({ $script:dashboard.Activate() })
    $f.Add_FormClosing({ param($s, $e) if (-not $script:reallyExit) { $e.Cancel = $true; $s.Hide() } })

    $script:lblHead1 = New-Object System.Windows.Forms.Label
    $script:lblHead1.Font = New-Object System.Drawing.Font('Segoe UI', 12, [System.Drawing.FontStyle]::Bold)
    $script:lblHead1.ForeColor = $Col.text
    $script:lblHead1.AutoSize = $true
    $script:lblHead1.Location = New-Object System.Drawing.Point(12, 10)
    $f.Controls.Add($script:lblHead1)
    $script:lblHead2 = New-Object System.Windows.Forms.Label
    $script:lblHead2.Font = New-Object System.Drawing.Font('Segoe UI', 9.5)
    $script:lblHead2.ForeColor = $Col.muted
    $script:lblHead2.AutoSize = $true
    $script:lblHead2.Location = New-Object System.Drawing.Point(12, 38)
    $f.Controls.Add($script:lblHead2)
    $script:lblHead3 = New-Object System.Windows.Forms.Label
    $script:lblHead3.Font = New-Object System.Drawing.Font('Segoe UI', 8.5)
    $script:lblHead3.ForeColor = $Col.muted
    $script:lblHead3.AutoSize = $true
    $script:lblHead3.Location = New-Object System.Drawing.Point(12, 60)
    $f.Controls.Add($script:lblHead3)

    $script:chDecode  = New-Chart 'decode tok/s'             'decode'  $Col.green  500   't/s'
    $script:chPrefill = New-Chart 'prefill tok/s'            'prefill' $Col.blue   15000 't/s'
    $script:chAcc     = New-Chart 'draft acceptance'         'acc'     $Col.amber  100   '%'
    $script:chHit     = New-Chart 'conversation cache hit'   'hit'     $Col.violet 100   '%'
    $script:chRam     = New-Chart 'RAM used'                 'ram'     $Col.pink   64     'GiB'
    $script:chVram    = New-Chart 'VRAM used'                'vram'    $Col.cyan   16     'GiB'
    $script:tl        = New-Timeline
    foreach ($c in @($script:chDecode, $script:chPrefill, $script:chAcc, $script:chHit, $script:chRam, $script:chVram, $script:tl)) { $f.Controls.Add($c) }
    Layout-Dashboard $f
    # use the event sender (always the form itself) - not a $script: variable that
    # could be anything by the time the event fires; and never let a layout hiccup
    # escape into the message loop
    $f.Add_Resize({ param($s, $e) try { Layout-Dashboard $s } catch { CLog "resize handler: $($_.Exception.Message)" } })
    CLog "New-Dashboard built: handle=$($f.Handle) visible=$($f.Visible)"
    return $f
}
function Fix-Visibility($form) {
    try {
        if (-not $form -or -not $form.IsHandleCreated) { return }
        $h = $form.Handle
        if ([W32Show]::IsWindowVisible($h)) { return }
        CLog "visibility watchdog: WinForms says visible but Win32 says hidden - nudging ShowWindow/SetWindowPos"
        [W32Show]::ShowWindow($h, 5) | Out-Null    # SW_SHOW
        # SWP_NOSIZE(1) | SWP_NOMOVE(2) | SWP_SHOWWINDOW(0x40)
        [W32Show]::SetWindowPos($h, [IntPtr]::Zero, 0, 0, 0, 0, 0x0043) | Out-Null
    } catch { CLog "visibility nudge failed: $($_.Exception.Message)" }
}
function Show-Dashboard {
    if (-not ($script:dashboard -is [System.Windows.Forms.Form])) {
        try { $script:dashboard = New-Dashboard }
        catch { CLog "New-Dashboard failed: $($_.Exception.Message) | stack: $($_.ScriptStackTrace)"; return }
    }
    CLog "Show-Dashboard: dashboard type=$($script:dashboard.GetType().Name) before-show Visible=$($script:dashboard.Visible)"
    try {
        $script:dashboard.Show(); $script:dashboard.Activate()
        Fix-Visibility $script:dashboard
        CLog "Show-Dashboard: after-show Visible=$($script:dashboard.Visible) handle=$($script:dashboard.Handle)"
    } catch { CLog "show/activate failed: $($_.Exception.Message) | type: $($script:dashboard.GetType().Name) | stack: $($_.ScriptStackTrace)" }
}
function Update-DashboardHead {
    if (-not $script:dashboard -or -not $script:dashboard.Visible) { return }
    if ($script:op -eq 'handoff' -and -not $script:statusOk) {
        $script:lblHead1.Text = "Handoff in progress ($script:hoDirection) - the server is switching; this can take several minutes"
        $script:lblHead1.ForeColor = $Col.amber
        $script:lblHead2.Text = (Get-HoLastLine)
        $script:lblHead3.Text = 'Charts keep sampling; they resume when the new backend answers on port 8081.'
        return
    }
    if (-not $script:statusOk) {
        $script:lblHead1.Text = "Server is NOT RESPONDING (127.0.0.1:8081, last mode: $($script:mode))"
        $script:lblHead1.ForeColor = $Col.red
        $script:lblHead2.Text = 'Use the tray menu to start it, or check the launcher terminal.'
        $script:lblHead3.Text = ''
        return
    }
    $s = $script:status
    if ($script:mode -eq 'strata') {
        $script:lblHead1.ForeColor = $Col.text
        $loadTxt = if ($s.loaded) { 'decode ' + (FmtNum $s.last_timings.predicted_per_second) + ' t/s' } else { 'decode -' }
        $ppTxt = if ($s.last_timings.prompt_per_second) { 'prefill ' + (FmtNum $s.last_timings.prompt_per_second) + ' t/s' } else { 'prefill -' }
        $accTxt = if ($s.last_timings.draft_n -gt 0) { 'acc ' + (FmtNum (100.0 * [double]$s.last_timings.draft_n_accepted / [double]$s.last_timings.draft_n)) + '%' } else { 'acc -' }
        $expertTxt = if ($null -ne $script:expertHit) { 'expert cache ' + (FmtNum $script:expertHit) + '%' } else { '' }
        $script:lblHead1.Text = "Strata $($s.model)  -  handoff on port 8081  -  $(if ($s.loaded) { 'loaded' } else { 'not loaded' })"
        $script:lblHead2.Text = "$loadTxt  -  $ppTxt  -  $accTxt  -  $(Get-MemTxt)  $expertTxt"
        $inFlight = 0
        if ($s.activity -and $s.activity.PSObject.Properties['in_flight']) { $inFlight = [int]$s.activity.in_flight }
        $serving = 0
        if ($s.concurrency -and $s.concurrency.PSObject.Properties['serving']) { $serving = [int]$s.concurrency.serving }
        $lastAt = if ($s.activity -and $s.activity.PSObject.Properties['last_request_at'] -and $s.activity.last_request_at) { Format-Ago $s.activity.last_request_at } else { 'n/a' }
        $script:lblHead3.Text = "requests $($s.activity.requests)  -  last request $lastAt  -  serving $serving, in flight $inFlight  -  gaps today $($script:gapToday) (Basalt-era)  -  RAM alerts $($script:ramToday) (Basalt-era)"
        return
    }
    $script:lblHead1.ForeColor = $Col.text
    $loadTxt = if ($s.loaded) { 'decode ' + (FmtNum $(if ($script:liveRate) { $script:liveRate } else { $s.last_timings.predicted_per_second })) + ' t/s' } else { 'decode -' }
    $ppTxt = if ($s.last_timings.prompt_per_second) { 'prefill ' + (FmtNum $s.last_timings.prompt_per_second) + ' t/s' } else { 'prefill -' }
    $accTxt = if ($s.last_timings.draft_n -gt 0) { 'acc ' + (FmtNum (100.0 * [double]$s.last_timings.draft_n_accepted / [double]$s.last_timings.draft_n)) + '%' } else { 'acc -' }
    $hitTxt = if ($null -ne $script:lastDone.hit) { 'cache hit ' + (FmtNum $script:lastDone.hit) + '%' } else { 'cache hit -' }
    $expertTxt = if ($null -ne $script:expertHit) { 'expert cache ' + (FmtNum $script:expertHit) + '%' } else { '' }
    $script:lblHead1.Text = "Basalt $($s.engine)  -  $($s.model)  -  $(if ($s.loaded) { 'loaded' } else { 'not loaded' })"
    $script:lblHead2.Text = "$loadTxt  -  $ppTxt  -  $accTxt  -  $hitTxt  -  $(Get-MemTxt)  $expertTxt"
    $script:lblHead3.Text = "requests $($s.activity.requests)  -  last request $(Format-Ago $s.activity.last_request_at)  -  serving $($s.concurrency.serving), queued $($s.concurrency.queued)  -  gaps today $($script:gapToday)  -  RAM alerts $($script:ramToday)"
}

# ---------- model selector + KV cache ----------
# The tray's "Models" menu is the full-stack selector: every Basalt models[] entry plus every
# Strata base run config, current marked. Basalt serves all its entries through one server (the
# router parks/swaps per request); the chat pins one ID ($PinnedChatId), so selecting a Basalt
# Qwen4 pack means deciding WHICH pack answers as that ID (alias swap + restart). Strata models
# go through handoff.ps1 (ToStrata / SwitchProfile), which aliases every pinned ID onto 8081.
$script:modelPretty = @{
    'Qwen4-35B-A3B-NVFP4.basalt'             = 'Qwen4-35B-A3B (NVFP4, official)'
    'Qwen4-35B-A3B-abliterated-NVFP4.basalt' = 'Qwen4-35B-A3B abliterated (NVFP4, uncensored)'
    'Qwen3.8-FN-UD-IQ3_XXS.basalt'           = 'Qwen3.8-FN UD-IQ3_XXS'
}
$script:strataPretty = @{
    'iq3_s-256k' = 'IQ3_S 256k (Qwen3.8-Flash-Next)'
    'iq3_s-128k' = 'IQ3_S 128k (Qwen3.8-Flash-Next)'
}
# file-stem (normalised) -> reported ID (normalised): the FN pack's internal name abbreviates
function Get-NormKey([string]$s) { return ($s -replace '[^A-Za-z0-9]', '').ToLower() }
$script:idHints = @{ (Get-NormKey 'Qwen3.8-FN-UD-IQ3_XXS.basalt') = (Get-NormKey 'Qwen3.8-Flash-Next UD-IQ3_XXS') }

function Get-BasaltModels {
    try {
        $cfg = Get-Content "$BasaltDir\basalt_config.json" -Raw | ConvertFrom-Json
        @($cfg.models | ForEach-Object {
            $file = [string]$_.model
            @{ file = $file
               name = Split-Path $file -Leaf
               alias = if ($_.PSObject.Properties['alias']) { [string]$_.alias } else { '' }
               exists = (Test-Path (Join-Path $BasaltDir $file)) }
        })
    } catch { CLog "Get-BasaltModels: $($_.Exception.Message)"; @() }
}
function Get-BasaltDefaultEntry {
    # The entry the next start should preload: state.lastActiveModel (tracked from the poll tick +
    # the Models menu), else the alias holder - the chat's pinned pack ('' = the official pack).
    $models = @(Get-BasaltModels)
    if (-not $models -or $models.Count -eq 0) { return $null }
    $la = [string]$script:state.lastActiveModel
    if ($la) { foreach ($m in $models) { if ($m.file -eq $la) { return $m } } }
    $holder = [string]$script:state.basaltAliasHolder
    if ($holder) { foreach ($m in $models) { if ($m.file -eq $holder) { return $m } } }
    foreach ($m in $models) { if ($m.name -match 'Qwen4-35B-A3B-NVFP4\.basalt$') { return $m } }   # holder '' = official
    return $null
}
function Get-BasaltKvTargetEntry {
    # The KV window tunes the model the machine actually runs - the last-active entry, else the
    # alias holder, else whatever is loaded, else the first entry. NOT simply the loaded model:
    # after a restart the preload target loads first, and KV edits cascaded onto it instead of
    # the chat model (issue #3, 2026-12-09 - the window showed/edited FN).
    $models = @(Get-BasaltModels)
    if (-not $models -or $models.Count -eq 0) { return $null }
    $def = Get-BasaltDefaultEntry
    if ($def) { return $def }
    $loaded = ''; if ($script:status -and $script:status.loaded) { $loaded = [string]$script:status.model }
    if ($loaded) { foreach ($m in $models) { if (Test-BasaltEntryLoaded $m $loaded $models) { return $m } } }
    return $models[0]
}
function Set-BasaltDefaultOrder {
    # Basalt preloads models[0] at startup (serve\server.py: registry.slots[0].svc; the launcher
    # passes no --lazy). Start / reboot / KV-restart therefore loaded whatever sat at index 0 -
    # always Flash Next, never the model the chat actually runs (issues #2/#5, 2026-12-09).
    # Move the default (last-active) entry to the front so the preload is the model the user wants.
    # The config file is the only thing that survives a reboot, so the order is written here.
    try {
        $path = "$BasaltDir\basalt_config.json"
        $j = Get-Content $path -Raw | ConvertFrom-Json
        $models = @($j.models)
        if ($models.Count -lt 2) { return }
        $def = Get-BasaltDefaultEntry
        if (-not $def) { return }
        $idx = -1
        for ($i = 0; $i -lt $models.Count; $i++) { if ([string]$models[$i].model -eq $def.file) { $idx = $i; break } }
        if ($idx -le 0) { return }   # already first (or the entry is gone from the config)
        $new = New-Object 'System.Collections.Generic.List[object]'
        $new.Add($models[$idx]) | Out-Null
        for ($i = 0; $i -lt $models.Count; $i++) { if ($i -ne $idx) { $new.Add($models[$i]) | Out-Null } }
        $j.models = $new.ToArray()
        [System.IO.File]::WriteAllText($path, ($j | ConvertTo-Json -Depth 20), (New-Object System.Text.UTF8Encoding($false)))
        CLog "config order: $($def.name) moved to models[0] (default model preloads at next start)"
    } catch { CLog "Set-BasaltDefaultOrder: $($_.Exception.Message)" }
}
function Get-StrataChoices {
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($f in (Get-ChildItem $StrataLaunchDir -Filter '*.json' -ErrorAction SilentlyContinue |
                Where-Object { $_.BaseName -notmatch '-handoff$' -and $_.BaseName -notmatch '\.choices$' } |
                Sort-Object Name)) {
        $stem = $f.BaseName
        $label = $stem
        if ($script:strataPretty.ContainsKey($stem)) { $label = $script:strataPretty[$stem] }
        else {
            try { $j = Get-Content $f.FullName -Raw | ConvertFrom-Json
                  if ($j.PSObject.Properties['display_name'] -and $j.display_name) { $label = [string]$j.display_name }
                  elseif ($j.PSObject.Properties['model_name'] -and $j.model_name) { $label = [string]$j.model_name } } catch {}
        }
        $out.Add(@{ stem = $stem; path = $f.FullName; label = $label })
    }
    return $out
}
# Does a Basalt models[] entry answer as the reported model ID ($loaded)? In order: an alias
# exact match (if ANY entry holds it, only that one answers); the normalised stem exact match
# or an abbreviation hint (the reported ID is the pack's internal name); else a containment
# fallback where the shortest stem - the plain pack - wins over a modifier-heavy one.
function Test-BasaltEntryLoaded($m, [string]$loadedModel, [object[]]$allModels) {
    if (-not $loadedModel) { return $false }
    if ($m.alias -and $m.alias -eq $loadedModel) { return $true }
    foreach ($x in $allModels) { if ($x.alias -and $x.alias -eq $loadedModel) { return $false } }
    $nLoaded = Get-NormKey $loadedModel
    foreach ($x in $allModels) {
        $n = Get-NormKey ([System.IO.Path]::GetFileNameWithoutExtension($x.name))
        if ($n -eq $nLoaded) { return $x.file -eq $m.file }
        $hk = Get-NormKey $x.name
        if ($script:idHints.ContainsKey($hk) -and $script:idHints[$hk] -eq $nLoaded) { return $x.file -eq $m.file }
    }
    # Containment, forward only (a stem like "Qwen4-35B-A3B-NVFP4" contains the reported
    # "Qwen4-35B-A3B"): the reverse direction let a one-letter stem match everything.
    $cands = @()
    foreach ($x in $allModels) {
        $n = Get-NormKey ([System.IO.Path]::GetFileNameWithoutExtension($x.name))
        if ($n.Contains($nLoaded)) { $cands += $x }
    }
    if ($cands.Count -gt 0) {
        $shortest = ($cands | Sort-Object { (Get-NormKey ([System.IO.Path]::GetFileNameWithoutExtension($_.name))).Length } | Select-Object -First 1)
        return $shortest.file -eq $m.file
    }
    return $false
}
function Restart-BasaltForConfig([string]$reason) {
    Set-BasaltDefaultOrder   # the launcher's resurrection re-reads the config: default model first
    Stop-ServeTree | Out-Null
    $script:op = 'restart'; $script:opT0 = Get-Date; $script:opPhase = 0
    Toast 'Basalt' "$reason Restarting the server (~1-4 min); the chat pauses meanwhile." 'Info'
}
function Set-BasaltQwen4Alias([string]$holderFile) {
    # Both Qwen4 entries ALWAYS carry explicit aliases: the two packs store the same internal
    # name ("Qwen4-35B-A3B"), and the server refuses two entries that answer as one name
    # (serve\server.py check_models: "names two models: give each its own alias").
    # $holderFile '' = the official pack answers as $PinnedChatId; a path = that entry does,
    # and the other yields to a suffixed alias ("... official" / "... abliterated").
    $path = "$BasaltDir\basalt_config.json"
    $j = Get-Content $path -Raw | ConvertFrom-Json
    foreach ($m in @($j.models)) {
        $m.PSObject.Properties.Remove('alias')
        $isOfficial = ($m.model -match 'Qwen4-35B-A3B-NVFP4\.basalt$')
        $isAbil     = ($m.model -match 'abliterated.*\.basalt$')
        if (-not ($isOfficial -or $isAbil)) { continue }
        if ($holderFile) {
            if ($isAbil)     { $m | Add-Member -NotePropertyName alias -NotePropertyValue $PinnedChatId }
            else             { $m | Add-Member -NotePropertyName alias -NotePropertyValue "$PinnedChatId official" }
        } else {
            if ($isOfficial) { $m | Add-Member -NotePropertyName alias -NotePropertyValue $PinnedChatId }
            else             { $m | Add-Member -NotePropertyName alias -NotePropertyValue "$PinnedChatId abliterated" }
        }
    }
    [System.IO.File]::WriteAllText($path, ($j | ConvertTo-Json -Depth 20), (New-Object System.Text.UTF8Encoding($false)))
    CLog "basalt Qwen4 alias holder: $(if ($holderFile) { $holderFile } else { '(official)' })"
}
function Select-BasaltModel($m) {
    if ($script:op) { Toast 'Companion' 'Another operation is already running.' 'Warning'; return }
    $isQ4 = ($m.name -match 'Qwen4-35B-A3B')
    $want = if ($isQ4 -and ($m.name -match 'abliterated')) { $m.file } else { '' }
    if ($script:mode -eq 'strata') {
        if ($isQ4 -and -not $m.exists) { Toast 'Basalt' "The pack file is not on disk yet ($($m.name))." 'Warning'; return }
        if ($isQ4 -and [string]$script:state.basaltAliasHolder -ne $want) {
            Set-BasaltQwen4Alias $want
            $script:state.basaltAliasHolder = $want
        }
        # the choice is also the default the returning Basalt start preloads (models[0])
        if ($isQ4 -and [string]$script:state.lastActiveModel -ne $m.file) { $script:state.lastActiveModel = $m.file }
        if ($isQ4) { Save-State }
        Start-Handoff 'ToBasalt' -baseConfig (Get-StrataBaseConfig)   # reorders the config for the Basalt start
        return
    }
    if (-not $isQ4) {
        Toast 'Basalt' "Basalt serves every configured model at once - the chat's model picker switches between them and the router loads one on demand (no restart)." 'Info'
        return
    }
    if (-not $m.exists) { Toast 'Basalt' "The pack file is not on disk yet ($($m.name))." 'Warning'; return }
    if ([string]$script:state.basaltAliasHolder -eq $want) {
        # Still record the choice: it is the default the next start preloads (models[0]).
        if ([string]$script:state.lastActiveModel -ne $m.file) { $script:state.lastActiveModel = $m.file; Save-State }
        Set-BasaltDefaultOrder
        Toast 'Basalt' "$($m.name) already answers as $PinnedChatId - kept as the default model." 'Info'
        return
    }
    Set-BasaltQwen4Alias $want
    $script:state.basaltAliasHolder = $want
    $script:state.lastActiveModel = $m.file
    Save-State
    $what = if ($want) { 'the abliterated pack' } else { 'the official pack' }
    Restart-BasaltForConfig "$PinnedChatId now answers as $what."
}
function Select-StrataModel($s) {
    if ($script:op) { Toast 'Companion' 'Another operation is already running.' 'Warning'; return }
    if (-not (Test-Path $s.path)) { Toast 'Strata' "run config missing: $($s.path)" 'Error'; return }
    if ($script:mode -eq 'basalt') { Start-Handoff 'ToStrata' -baseConfig $s.path; return }
    if ($s.stem -eq [string]$script:state.strataProfile) { Toast 'Strata' "$($s.label) is already the active profile." 'Info'; return }
    Start-Handoff 'SwitchProfile' -baseConfig $s.path -fromProfile "$($script:state.strataProfile)-handoff"
}
function Build-ModelsSubmenu($mi) {
    $mi.DropDownItems.Clear()
    $loaded = ''; if ($script:status -and $script:status.loaded) { $loaded = [string]$script:status.model }
    $hdr = New-Object System.Windows.Forms.ToolStripMenuItem(("Current: $script:mode" + $(if ($loaded) { " - $loaded" } else { ' - server down' })))
    $hdr.Enabled = $false; $mi.DropDownItems.Add($hdr) | Out-Null
    $mi.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null

    $sec = New-Object System.Windows.Forms.ToolStripMenuItem('Basalt - one server, the router swaps models per request')
    $sec.Enabled = $false; $mi.DropDownItems.Add($sec) | Out-Null
    $models = @(Get-BasaltModels)
    foreach ($m in $models) {
        $label = if ($script:modelPretty.ContainsKey($m.name)) { $script:modelPretty[$m.name] } else { [System.IO.Path]::GetFileNameWithoutExtension($m.name) }
        $isCur = ($script:mode -eq 'basalt') -and (Test-BasaltEntryLoaded $m $loaded $models)
        $text = $(if ($isCur) { [char]0x25CF + ' ' } else { '' }) + $label
        if (-not $m.exists) { $text += '  (file not on disk)' }
        if ($m.alias) { $text += "  [alias: $($m.alias)]" }
        $it = New-Object System.Windows.Forms.ToolStripMenuItem($text)
        $it.Tag = $m; $it.Enabled = (-not $script:op) -and $m.exists
        $it.Add_Click({ param($s) try { Select-BasaltModel $s.Tag } catch { CLog "select basalt model: $($_.Exception.Message)" } })
        $mi.DropDownItems.Add($it) | Out-Null
    }

    $mi.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null
    $sec2 = New-Object System.Windows.Forms.ToolStripMenuItem('Strata - handoff takes port 8081 with aliases for the pinned IDs')
    $sec2.Enabled = $false; $mi.DropDownItems.Add($sec2) | Out-Null
    foreach ($s in @(Get-StrataChoices)) {
        $isCur = ($script:mode -eq 'strata') -and ($s.stem -eq [string]$script:state.strataProfile)
        $it = New-Object System.Windows.Forms.ToolStripMenuItem(($(if ($isCur) { [char]0x25CF + ' ' } else { '' })) + $s.label)
        $it.Tag = $s; $it.Enabled = -not $script:op
        $it.Add_Click({ param($s2) try { Select-StrataModel $s2.Tag } catch { CLog "select strata model: $($_.Exception.Message)" } })
        $mi.DropDownItems.Add($it) | Out-Null
    }
}

# ---------- KV cache ----------
function Get-ArgVal([string[]]$argList, [string]$flag) {
    # NB: the parameter is NOT named $args - that is a PowerShell automatic variable.
    $i = [array]::IndexOf($argList, $flag)
    if ($i -ge 0 -and ($i + 1) -lt $argList.Count) { return [string]$argList[$i + 1] }
    return $null
}
function Get-KvCostText([string]$stem) {
    if ($stem -notmatch 'qwen4') { return $null }
    $lines = foreach ($k in @('fp16', 'int8', 'fp8', 'k8v4', 'q4_0')) {
        '{0,-5} {1,6:N2} MiB / 1k tokens' -f $k, (($KvBytesPerToken[$k] + $KvIndexerBytes) * 1000 / 1MB)
    }
    return ("KV cost, qwen4 family (incl. the 1.22 MiB/1k indexer):`n" + ($lines -join "`n") + "`nqwen4 .strata max context: 512K released (1M on engine >= 0.1.75).")
}
function Get-KvInfo {
    try {
        if ($script:mode -eq 'strata') {
            $base = Get-StrataBaseConfig
            if (-not $base) { return $null }
            $j = Get-Content $base -Raw | ConvertFrom-Json
            $argList = @($j.args)
            $stem = [System.IO.Path]::GetFileNameWithoutExtension($base)
            $label = $stem
            if ($script:strataPretty.ContainsKey($stem)) { $label = $script:strataPretty[$stem] }
            elseif ($j.PSObject.Properties['display_name'] -and $j.display_name) { $label = [string]$j.display_name }
            elseif ($j.PSObject.Properties['model_name'] -and $j.model_name) { $label = [string]$j.model_name }
            $kv = Get-ArgVal $argList '--kv'; $res = Get-ArgVal $argList '--kv-resident'
            $ctx = Get-ArgVal $argList '--max-context'
            if (-not $ctx) { $ctx = Get-ArgVal $argList '--max-ctx' }   # the qwen4-lite engine's flag name
            # the cost table keys on the model family, not the config stem: base_family (custom
            # builds) or arch (qwen4exp_q4_lite ...), else the stem
            $family = $stem
            if ($j.PSObject.Properties['base_family'] -and $j.base_family) { $family = [string]$j.base_family }
            elseif ($j.PSObject.Properties['arch'] -and $j.arch) { $family = [string]$j.arch }
            return @{ backend = 'strata'; modelLabel = $label; stem = $stem
                     kv = $(if ($kv) { $kv } else { '(engine default)' })
                     resident = $(if ($res) { $res } else { 'auto' })
                     ctx = $(if ($ctx) { $ctx } else { '(engine default)' })
                     kvOptions = @('int8', 'fp16', 'k8v4', 'fp8', 'q4_0')
                     costText = (Get-KvCostText $family); cfgPath = $base; entryModel = $null }
        }
        $cfg = Get-Content "$BasaltDir\basalt_config.json" -Raw | ConvertFrom-Json
        # target = the last-active / pinned entry, NOT simply the loaded model: after a restart the
        # preload target (formerly always FN) is loaded before the chat model ever is, and KV edits
        # cascaded onto it (issue #3, 2026-12-09). See Get-BasaltKvTargetEntry.
        $entry = Get-BasaltKvTargetEntry
        if (-not $entry) { return $null }
        $cj = Get-Content "$BasaltDir\basalt_config.json" -Raw | ConvertFrom-Json
        $raw = @($cj.models | Where-Object { $_.model -eq $entry.file }) | Select-Object -First 1
        $label = if ($script:modelPretty.ContainsKey($entry.name)) { $script:modelPretty[$entry.name] } else { $entry.name }
        return @{ backend = 'basalt'; modelLabel = $label; stem = $entry.name
                 kv = $(if ($raw.PSObject.Properties['kv']) { [string]$raw.kv } else { '(engine default)' })
                 resident = $(if ($raw.PSObject.Properties['kv-resident']) { [string]$raw.'kv-resident' } else { 'auto' })
                 ctx = $(if ($raw.PSObject.Properties['max-context']) { [string]$raw.'max-context' } else { '(engine default)' })
                 kvOptions = @('int8', 'fp16')
                 costText = $null   # Basalt's engine-managed elastic KV: no published per-token table
                 cfgPath = "$BasaltDir\basalt_config.json"; entryModel = $entry.file }
    } catch { CLog "Get-KvInfo: $($_.Exception.Message)"; return $null }
}
function Set-StrataKv([string]$cfgPath, [string]$kv, [int]$resident, [int]$ctx) {
    $j = Get-Content $cfgPath -Raw | ConvertFrom-Json
    $list = New-Object 'System.Collections.Generic.List[string]'
    $list.AddRange([string[]]@($j.args))
    $i = $list.IndexOf('--kv')
    if ($i -ge 0 -and ($i + 1) -lt $list.Count) { $list[$i + 1] = $kv } else { $list.Add('--kv'); $list.Add($kv) }
    # $resident: -1 = leave untouched, 0 = auto (flag removed), N = set
    $i = $list.IndexOf('--kv-resident')
    if ($resident -ge 0) {
        if ($resident -gt 0) {
            if ($i -ge 0 -and ($i + 1) -lt $list.Count) { $list[$i + 1] = "$resident" } else { $list.Add('--kv-resident'); $list.Add("$resident") }
        } elseif ($i -ge 0 -and ($i + 1) -lt $list.Count) { $list.RemoveRange($i, 2) }
    }
    # the context flag differs per engine: --max-ctx on the qwen4-lite engine, --max-context on
    # the iq3 one. Keep whichever the config already uses; default to --max-context.
    $ctxFlag = '--max-context'
    if ($list.Contains('--max-ctx')) { $ctxFlag = '--max-ctx' }
    $i = $list.IndexOf($ctxFlag)
    if ($ctx -gt 0) {
        if ($i -ge 0 -and ($i + 1) -lt $list.Count) { $list[$i + 1] = "$ctx" } else { $list.Add($ctxFlag); $list.Add("$ctx") }
    }
    $j.args = $list.ToArray()
    [System.IO.File]::WriteAllText($cfgPath, ($j | ConvertTo-Json -Depth 20), (New-Object System.Text.UTF8Encoding($false)))
    CLog "strata KV written: $cfgPath kv=$kv resident=$resident ctx=$ctx"
}
function Set-BasaltKv([string]$modelFile, [string]$kv, [int]$resident, [int]$ctx) {
    $path = "$BasaltDir\basalt_config.json"
    $j = Get-Content $path -Raw | ConvertFrom-Json
    $entry = @($j.models | Where-Object { $_.model -eq $modelFile }) | Select-Object -First 1
    if (-not $entry) { throw "no models[] entry for $modelFile" }
    if ($entry.PSObject.Properties['kv']) { $entry.kv = $kv } else { $entry | Add-Member -NotePropertyName kv -NotePropertyValue $kv }
    if ($ctx -gt 0) {
        if ($entry.PSObject.Properties['max-context']) { $entry.'max-context' = $ctx }
        else { $entry | Add-Member -NotePropertyName 'max-context' -NotePropertyValue $ctx }
    }
    if ($resident -gt 0) {
        if ($entry.PSObject.Properties['kv-resident']) { $entry.'kv-resident' = $resident }
        else { $entry | Add-Member -NotePropertyName 'kv-resident' -NotePropertyValue $resident }
    } else { $entry.PSObject.Properties.Remove('kv-resident') }
    [System.IO.File]::WriteAllText($path, ($j | ConvertTo-Json -Depth 20), (New-Object System.Text.UTF8Encoding($false)))
    CLog "basalt KV written: $modelFile kv=$kv resident=$resident ctx=$ctx"
}
function Restart-BackendForKv {
    if ($script:mode -eq 'strata') {
        if (-not $script:statusOk) { Toast 'Strata' 'The server is stopped - the KV change loads at the next start.' 'Info'; return }
        Start-Handoff 'RestartStrata' -baseConfig (Get-StrataBaseConfig)
    } else {
        Restart-BasaltForConfig 'KV change applied.'
    }
}
function Ask-RestartNow([string]$what) {
    $r = [System.Windows.Forms.MessageBox]::Show("$what`n`nRestart $($script:mode) now to apply?", 'KV change applied',
        [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
    return ($r -eq [System.Windows.Forms.DialogResult]::Yes)
}
function Apply-KvPreset([string]$name) {
    $info = Get-KvInfo
    if (-not $info) { Toast 'KV' 'Cannot read the KV configuration.' 'Error'; return }
    # Presets change the KV type (Basalt Compact also shrinks the resident pool); context untouched.
    $table = @{
        basalt = @{ Compact = @{ kv = 'int8'; resident = 16384 }; Balanced = @{ kv = 'int8'; resident = 0 }; Quality = @{ kv = 'fp16'; resident = 0 } }
        strata = @{ Compact = @{ kv = 'q4_0'; resident = -1 };  Balanced = @{ kv = 'int8'; resident = -1 }; Quality = @{ kv = 'fp16'; resident = -1 } }
    }
    $p = $table[$info.backend][$name]
    if (-not $p) { return }
    try {
        if ($info.backend -eq 'strata') {
            $curCtx = 0; if ($info.ctx -match '^\d+$') { $curCtx = [int]$info.ctx }
            Set-StrataKv $info.cfgPath $p.kv $p.resident $curCtx
        } else {
            $curCtx = 0; if ($info.ctx -match '^\d+$') { $curCtx = [int]$info.ctx }
            Set-BasaltKv $info.entryModel $p.kv $p.resident $curCtx
        }
    } catch { Toast 'KV' "Write failed: $($_.Exception.Message)" 'Error'; return }
    $txt = "KV preset '$name' written: $($p.kv)$(if ($p.resident -gt 0) { ", resident $($p.resident)" })."
    if (Ask-RestartNow $txt) { Restart-BackendForKv } else { Toast 'KV' "$txt Applies at the next start." 'Info' }
}
function Build-KvSubmenu($mi) {
    $mi.DropDownItems.Clear()
    $info = Get-KvInfo
    # name the model being tuned: the window targets the last-active/pinned entry, which is not
    # always the one currently loaded (issue #3)
    $hdrText = if ($info) { "Current ($($info.backend) - $($info.modelLabel)): kv $($info.kv), resident $($info.resident), context $($info.ctx)" } else { 'Current: (unreadable)' }
    $hdr = New-Object System.Windows.Forms.ToolStripMenuItem($hdrText); $hdr.Enabled = $false
    $mi.DropDownItems.Add($hdr) | Out-Null
    $mi.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null
    foreach ($p in @(@{ n = 'Compact';  d = 'smallest KV (Basalt also shrinks the resident pool)' },
                     @{ n = 'Balanced'; d = 'int8 KV (the default recommendation)' },
                     @{ n = 'Quality';  d = 'fp16 KV (largest, most faithful)' })) {
        $it = New-Object System.Windows.Forms.ToolStripMenuItem("$($p.n) - $($p.d)")
        $it.Tag = $p.n; $it.Enabled = [bool]$info
        $it.Add_Click({ param($s) try { Apply-KvPreset $s.Tag } catch { CLog "kv preset: $($_.Exception.Message)"; Toast 'KV' $_.Exception.Message 'Error' } })
        $mi.DropDownItems.Add($it) | Out-Null
    }
    $mi.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null
    $ft = New-Object System.Windows.Forms.ToolStripMenuItem('Fine-tune...')
    $ft.Enabled = [bool]$info
    $ft.Add_Click({ try { Show-KvWindow } catch { CLog "kv window: $($_.Exception.Message)"; Toast 'KV' $_.Exception.Message 'Error' } })
    $mi.DropDownItems.Add($ft) | Out-Null
}
function Show-KvWindow {
    $info = Get-KvInfo
    if (-not $info) { Toast 'KV' 'Cannot read the KV configuration.' 'Error'; return }
    $f = New-Object System.Windows.Forms.Form
    $f.Text = "KV cache - $($info.backend) / $($info.modelLabel)"
    $f.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
    $f.MaximizeBox = $false; $f.MinimizeBox = $false; $f.ShowInTaskbar = $false
    $f.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
    $f.ClientSize = New-Object System.Drawing.Size(480, 330)

    $tbl = New-Object System.Windows.Forms.TableLayoutPanel
    $tbl.Dock = [System.Windows.Forms.DockStyle]::Fill
    $tbl.ColumnCount = 2; $tbl.RowCount = 6
    $tbl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize, 0)))
    $tbl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    for ($r = 0; $r -lt 6; $r++) { $tbl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize, 0))) | Out-Null }
    $tbl.Padding = New-Object System.Windows.Forms.Padding(12)

    $lblCur = New-Object System.Windows.Forms.Label
    $lblCur.Text = "Current: kv $($info.kv)  -  resident-KV $($info.resident) tokens  -  max-context $($info.ctx)"
    $lblCur.AutoSize = $true; $tbl.Controls.Add($lblCur, 0, 0); $tbl.SetColumnSpan($lblCur, 2)

    $lblT = New-Object System.Windows.Forms.Label; $lblT.Text = 'KV type:'; $lblT.AutoSize = $true; $lblT.Margin = New-Object System.Windows.Forms.Padding(0, 10, 6, 3)
    $cb = New-Object System.Windows.Forms.ComboBox
    $cb.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
    $cb.Items.AddRange([string[]]$info.kvOptions) | Out-Null
    if ($info.kvOptions -contains $info.kv) { $cb.SelectedItem = $info.kv } else { $cb.SelectedIndex = 0 }
    $cb.Margin = New-Object System.Windows.Forms.Padding(0, 10, 0, 3)
    $tbl.Controls.Add($lblT, 0, 1); $tbl.Controls.Add($cb, 1, 1)

    $lblR = New-Object System.Windows.Forms.Label; $lblR.Text = 'Resident-KV tokens (0 = auto):'; $lblR.AutoSize = $true; $lblR.Margin = New-Object System.Windows.Forms.Padding(0, 10, 6, 3)
    $numR = New-Object System.Windows.Forms.NumericUpDown
    $numR.Minimum = 0; $numR.Maximum = 1048576; $numR.Increment = 16384
    $r0 = 0; if ($info.resident -match '^\d+$') { $r0 = [int]$info.resident }
    $numR.Value = [decimal][Math]::Min($r0, 1048576)
    $numR.Margin = New-Object System.Windows.Forms.Padding(0, 10, 0, 3)
    $tbl.Controls.Add($lblR, 0, 2); $tbl.Controls.Add($numR, 1, 2)

    $lblC = New-Object System.Windows.Forms.Label; $lblC.Text = 'Max context:'; $lblC.AutoSize = $true; $lblC.Margin = New-Object System.Windows.Forms.Padding(0, 10, 6, 3)
    $numC = New-Object System.Windows.Forms.NumericUpDown
    $numC.Minimum = 32768; $numC.Maximum = 1048576; $numC.Increment = 32768
    $c0 = 262144; if ($info.ctx -match '^\d+$') { $c0 = [int]$info.ctx }
    $numC.Value = [decimal][Math]::Min([Math]::Max($c0, 32768), 1048576)
    $numC.Margin = New-Object System.Windows.Forms.Padding(0, 10, 0, 3)
    $tbl.Controls.Add($lblC, 0, 3); $tbl.Controls.Add($numC, 1, 3)

    $lblCost = New-Object System.Windows.Forms.Label
    $lblCost.Text = $(if ($info.costText) { $info.costText } else { 'KV is engine-managed here (elastic pool; idle conversations offload to RAM on their own).' })
    $lblCost.AutoSize = $true; $lblCost.MaximumSize = New-Object System.Drawing.Size(440, 0)
    $lblCost.Margin = New-Object System.Windows.Forms.Padding(0, 12, 0, 3)
    $tbl.Controls.Add($lblCost, 0, 4); $tbl.SetColumnSpan($lblCost, 2)

    $btns = New-Object System.Windows.Forms.FlowLayoutPanel
    $btns.FlowDirection = [System.Windows.Forms.FlowDirection]::LeftToRight
    $btns.AutoSize = $true; $btns.Margin = New-Object System.Windows.Forms.Padding(0, 10, 0, 0)
    $bApply = New-Object System.Windows.Forms.Button; $bApply.Text = 'Apply'; $bApply.Width = 90
    $bApplyR = New-Object System.Windows.Forms.Button; $bApplyR.Text = 'Apply + restart now'; $bApplyR.Width = 140
    $bCancel = New-Object System.Windows.Forms.Button; $bCancel.Text = 'Cancel'; $bCancel.Width = 80; $bCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $btns.Controls.Add($bApply); $btns.Controls.Add($bApplyR); $btns.Controls.Add($bCancel)
    $tbl.Controls.Add($btns, 0, 5); $tbl.SetColumnSpan($btns, 2)

    $f.Controls.Add($tbl)
    $f.AcceptButton = $bApply
    $applyAction = {
        param($restartNow)
        $kv = [string]$cb.SelectedItem
        $res = [int]$numR.Value; $ctx = [int]$numC.Value
        try {
            if ($info.backend -eq 'strata') { Set-StrataKv $info.cfgPath $kv $res $ctx }
            else { Set-BasaltKv $info.entryModel $kv $res $ctx }
        } catch { Toast 'KV' "Write failed: $($_.Exception.Message)" 'Error'; return }
        $f.Close()
        $txt = "KV written: $kv, resident $(if ($res -gt 0) { $res } else { 'auto' }), context $ctx."
        if ($restartNow) { Toast 'KV' $txt 'Info'; Restart-BackendForKv }
        elseif (Ask-RestartNow $txt) { Restart-BackendForKv }
        else { Toast 'KV' "$txt Applies at the next start." 'Info' }
    }
    $bApply.Add_Click({ & $applyAction $false })
    $bApplyR.Add_Click({ & $applyAction $true })
    $f.Add_Shown({ $f.Activate() })
    if ($script:dashboard) { [void]$f.ShowDialog($script:dashboard) } else { [void]$f.ShowDialog() }
    $f.Dispose()
}

# ---------- tray + menu ----------
$script:cms = New-Object System.Windows.Forms.ContextMenuStrip
function Start-Handoff([string]$direction, [switch]$leaveDown, [string]$baseConfig, [string]$fromProfile) {
    if ($script:op) { Toast 'Companion' 'Another operation is already running.' 'Warning'; return }
    if (-not (Test-Path $HandoffPs1)) { Toast 'Companion' "handoff runner missing: $HandoffPs1" 'Error'; return }
    if (Test-Path $HoResultFile) { Remove-Item $HoResultFile -Force -ErrorAction SilentlyContinue }
    if ($direction -eq 'ToBasalt') { Set-BasaltDefaultOrder }   # handoff.ps1 launches run-basalt.ps1: default model must be models[0]
    $hoArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $HandoffPs1, '-Direction', $direction)
    if ($leaveDown)   { $hoArgs += '-LeaveDown' }
    if ($baseConfig)  { $hoArgs += @('-BaseConfig', $baseConfig) }
    if ($fromProfile) { $hoArgs += @('-FromProfile', $fromProfile) }
    CLog "starting handoff $direction (hidden, LeaveDown=$leaveDown, BaseConfig=$baseConfig, FromProfile=$fromProfile)"
    Start-Process -FilePath $PwshExe -ArgumentList $hoArgs -WindowStyle Hidden
    $script:op = 'handoff'; $script:hoDirection = $direction; $script:opT0 = Get-Date; $script:opPhase = 0
    $what = if ($direction -eq 'ToStrata') {
        $stem = if ($baseConfig) { [System.IO.Path]::GetFileNameWithoutExtension($baseConfig) } else { 'iq3_s-256k' }
        "Basalt drains and stops, Strata $stem starts on port 8081 with aliases. Engine load can take 15-20 min cold; the chat pauses meanwhile."
    } elseif ($direction -eq 'SwitchProfile') {
        "Strata drains, stops the running profile and loads the selected one on port 8081. Cold load can take 15-20 min; the chat pauses meanwhile."
    } elseif ($direction -eq 'RestartStrata') {
        'Strata drains and reloads in place (no backend switch).'
    } else {
        'Strata drains and stops, Basalt restarts on 8081. Model load takes a few minutes.'
    }
    Toast 'Handoff' "Started ($direction). $what" 'Info'
}
# The base run config behind the Strata profile the machine last served (state.strataProfile).
function Get-StrataBaseConfig([string]$stem) {
    if (-not $stem) { $stem = [string]$script:state.strataProfile }
    if (-not $stem) { $stem = 'iq3_s-256k' }
    $p = Join-Path $StrataLaunchDir "$stem.json"
    if (Test-Path $p) { return $p }
    return $null
}
function Rebuild-Menu {
    $script:cms.Items.Clear()
    $script:miHeader = New-Object System.Windows.Forms.ToolStripMenuItem('(status)')
    $script:miHeader.Enabled = $false
    $script:cms.Items.Add($script:miHeader) | Out-Null
    $script:cms.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null

    $miDash = New-Object System.Windows.Forms.ToolStripMenuItem('Open dashboard')
    $miDash.Add_Click({ Show-Dashboard })
    $script:cms.Items.Add($miDash) | Out-Null

    # Basalt serves a full web dashboard at the port root (issue #4, 2026-12-09: the menu had no
    # entry for it). Port 8081 in both modes - Strata aliases it during a handoff.
    $miWeb = New-Object System.Windows.Forms.ToolStripMenuItem('Open website (web UI)')
    $miWeb.Add_Click({
        try { Start-Process 'http://127.0.0.1:8081/' } catch { Toast 'Companion' "Could not open the browser: $($_.Exception.Message)" 'Error' }
    })
    $script:cms.Items.Add($miWeb) | Out-Null

    # Start/Restart/Stop are mode-aware: in Strata mode they route through handoff.ps1
    # (the engine-aware tree filters never touch the other backend).
    $script:miStart = New-Object System.Windows.Forms.ToolStripMenuItem('Start server')
    $script:miStart.Add_Click({
        if ($script:mode -eq 'strata') {
            if ($script:statusOk) { Toast 'Strata' 'The server is already running.' 'Info'; return }
            Start-Handoff 'ToStrata' -baseConfig (Get-StrataBaseConfig); return
        }
        if (((Get-ServeRoots).Count -gt 0) -or $script:statusOk) { Toast 'Basalt' 'The server is already running.' 'Info'; return }
        $def = Get-BasaltDefaultEntry
        $defLbl = if ($def -and $script:modelPretty.ContainsKey($def.name)) { $script:modelPretty[$def.name] } elseif ($def) { $def.name } else { '' }
        Start-Launcher
        $script:op = 'restart'; $script:opT0 = Get-Date; $script:opPhase = 0
        Toast 'Basalt' $(if ($defLbl) { "Starting the server - $defLbl preloads first (the default model); load takes a few minutes." } else { 'Starting the server (run-basalt.ps1)... model load takes a few minutes.' }) 'Info'
    })
    $script:cms.Items.Add($script:miStart) | Out-Null

    $script:miRestart = New-Object System.Windows.Forms.ToolStripMenuItem('Restart server')
    $script:miRestart.Add_Click({
        if ($script:mode -eq 'strata') { Start-Handoff 'RestartStrata' -baseConfig (Get-StrataBaseConfig); return }
        Set-BasaltDefaultOrder   # the resurrection re-reads the config: default model preloads, not FN
        Stop-ServeTree | Out-Null
        $script:op = 'restart'; $script:opT0 = Get-Date; $script:opPhase = 0
        Toast 'Basalt' 'Restarting... if your launcher terminal is open it comes back by itself (~1-4 min).' 'Info'
    })
    $script:cms.Items.Add($script:miRestart) | Out-Null

    $script:miStop = New-Object System.Windows.Forms.ToolStripMenuItem('Stop server')
    $script:miStop.Add_Click({
        if ($script:mode -eq 'strata') { Start-Handoff 'ToBasalt' -LeaveDown -baseConfig (Get-StrataBaseConfig); return }
        # Launcher FIRST (handoff.ps1's order): its crash-guard loop resurrects the serve tree with
        # backoff, so killing the tree alone never stays stopped (issue #1, 2026-12-09).
        Stop-Launchers | Out-Null
        Stop-ServeTree | Out-Null
        $script:op = 'stop'; $script:opT0 = Get-Date; $script:opPhase = 0; $script:opKills = 1
        Toast 'Basalt' 'Stopping the server and its launcher - it stays stopped; the chat pauses meanwhile.' 'Info'
    })
    $script:cms.Items.Add($script:miStop) | Out-Null

    $script:miHandoff = New-Object System.Windows.Forms.ToolStripMenuItem('Handoff to Strata (port 8081)')
    $script:miHandoff.Add_Click({
        if ($script:mode -eq 'basalt') { Start-Handoff 'ToStrata' -baseConfig (Get-StrataBaseConfig) }
        else { Start-Handoff 'ToBasalt' -baseConfig (Get-StrataBaseConfig) }
    })
    $script:cms.Items.Add($script:miHandoff) | Out-Null

    # Models: the full-stack selector (Basalt entries + Strata base profiles, current marked).
    # NB: a ToolStripMenuItem with an EMPTY dropdown is a leaf (HasDropDownItems=False): no arrow,
    # no DropdownOpened - the submenu must exist at build time, and is rebuilt on every open.
    $script:miModels = New-Object System.Windows.Forms.ToolStripMenuItem('Models')
    try { Build-ModelsSubmenu $script:miModels } catch { CLog "models submenu (initial build): $($_.Exception.Message)" }
    $script:miModels.Add_DropdownOpened({ try { Build-ModelsSubmenu $script:miModels } catch { CLog "models submenu: $($_.Exception.Message)" } })
    $script:cms.Items.Add($script:miModels) | Out-Null

    # KV cache: presets + the fine-tune window (current values, cost per 1k tokens). Same leaf trap.
    $script:miKv = New-Object System.Windows.Forms.ToolStripMenuItem('KV cache')
    try { Build-KvSubmenu $script:miKv } catch { CLog "kv submenu (initial build): $($_.Exception.Message)" }
    $script:miKv.Add_DropdownOpened({ try { Build-KvSubmenu $script:miKv } catch { CLog "kv submenu: $($_.Exception.Message)" } })
    $script:cms.Items.Add($script:miKv) | Out-Null

    $script:cms.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null

    $miUpd = New-Object System.Windows.Forms.ToolStripMenuItem('Check for updates now')
    $miUpd.Add_Click({ Check-Updates })
    $script:cms.Items.Add($miUpd) | Out-Null

    $script:miGaps = New-Object System.Windows.Forms.ToolStripMenuItem('gap warnings today: 0')
    $script:miGaps.Enabled = $false
    $script:cms.Items.Add($script:miGaps) | Out-Null

    $script:cms.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null

    $miRb = New-Object System.Windows.Forms.ToolStripMenuItem('Open RUNBOOK.md')
    $miRb.Add_Click({ Invoke-Item "$BasaltDir\RUNBOOK.md" })
    $script:cms.Items.Add($miRb) | Out-Null
    $miLog = New-Object System.Windows.Forms.ToolStripMenuItem("Open today's run-log")
    $miLog.Add_Click({
        $p = Join-Path $RunLogDir ("run-$(Get-Date -Format yyyyMMdd).log")
        if (Test-Path $p) { Start-Process notepad.exe $p } else { Toast 'Basalt' 'No run-log for today yet.' 'Warning' }
    })
    $script:cms.Items.Add($miLog) | Out-Null
    $miEl = New-Object System.Windows.Forms.ToolStripMenuItem('Open engine log')
    $miEl.Add_Click({
        $p = if ($script:mode -eq 'strata') { $HoEngineLog } else { $script:engineLog }
        if ($p -and (Test-Path $p)) { Start-Process notepad.exe $p }
        else { Toast 'Companion' 'Engine log not found.' 'Warning' }
    })
    $script:cms.Items.Add($miEl) | Out-Null
    $miCfg = New-Object System.Windows.Forms.ToolStripMenuItem('Open basalt_config.json')
    $miCfg.Add_Click({ Start-Process notepad.exe "$BasaltDir\basalt_config.json" })
    $script:cms.Items.Add($miCfg) | Out-Null

    $script:cms.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null
    $miExit = New-Object System.Windows.Forms.ToolStripMenuItem('Exit companion')
    $miExit.Add_Click({
        $script:reallyExit = $true
        if ($script:dashboard) { $script:dashboard.Close() }
        try { $script:tray.Visible = $false; $script:tray.Dispose() } catch {}
        [System.Windows.Forms.Application]::Exit()
    })
    $script:cms.Items.Add($miExit) | Out-Null
    Update-MenuDynamic
}
function Update-MenuLabels {
    # Cheap label/enabled pass for the poll tick (not the full rebuild with release notes)
    if ($script:miStart) {
        $script:miStart.Text  = if ($script:mode -eq 'strata') { 'Start Strata (handoff)' } else { 'Start server' }
        $script:miRestart.Text = if ($script:mode -eq 'strata') { 'Restart Strata (drain + reload)' } else { 'Restart server' }
        $script:miStop.Text   = if ($script:mode -eq 'strata') { 'Stop Strata (leave down)' } else { 'Stop server' }
    }
    if ($script:miHandoff) {
        $script:miHandoff.Text = if ($script:mode -eq 'basalt') { 'Handoff to Strata (port 8081)' } else { 'Hand back to Basalt (port 8081)' }
        $script:miHandoff.Enabled = -not $script:op
    }
    if ($script:miKv) {
        $kv = Get-KvInfo
        if ($kv) { $script:miKv.Text = "KV cache: $($kv.kv) @ $($kv.ctx) ($($kv.backend))" }
        else { $script:miKv.Text = 'KV cache' }
    }
    foreach ($it in @($script:miStart, $script:miRestart, $script:miStop)) { if ($it) { $it.Enabled = -not $script:op } }
}
function Update-MenuDynamic {
    Update-MenuLabels
    if ($script:miGaps) { $script:miGaps.Text = "gap warnings today: $($script:gapToday)  -  RAM alerts: $($script:ramToday)" }
    foreach ($key in @($script:menuUpdates.Keys)) { $script:cms.Items.Remove($script:menuUpdates[$key]) | Out-Null }
    $script:menuUpdates = @{}
    $e = $script:state.engine
    if ($e.notified -and $e.url) {
        $mi = New-Object System.Windows.Forms.ToolStripMenuItem("Release notes: Basalt $($e.notified)")
        $mi.Tag = $e.url
        $mi.Add_Click({ param($s) Start-Process $s.Tag })
        $script:cms.Items.Add($mi) | Out-Null
        $script:menuUpdates['engine'] = $mi
    }
    foreach ($pname in $script:state.packs.PSObject.Properties.Name) {
        $p = $script:state.packs.$pname
        if ($p.notified) {
            $mi = New-Object System.Windows.Forms.ToolStripMenuItem("HF page: $pname")
            $mi.Tag = "https://huggingface.co/$($p.repo)/tree/main"
            $mi.Add_Click({ param($s) Start-Process $s.Tag })
            $script:cms.Items.Add($mi) | Out-Null
            $script:menuUpdates[$pname] = $mi
        }
    }
}

$script:tray = New-Object System.Windows.Forms.NotifyIcon
$script:tray.Text = 'Basalt companion'
$script:tray.ContextMenuStrip = $script:cms
$script:tray.Icon = $script:icons.red
$script:tray.Add_MouseClick({ param($sender, $e) if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) { Show-Dashboard } })
$script:tray.Visible = $true

Rebuild-Menu

# ---------- timers ----------
$script:pollTimer = New-Object System.Windows.Forms.Timer
$script:pollTimer.Interval = 10000
$script:pollTimer.Add_Tick({
    try {
        $ok = Test-Status
        # mode follows the service field of whoever answers on 8081 (Basalt may not have one:
        # anything that is not "strata" is basalt)
        if ($ok) {
            if ($script:status.PSObject.Properties['service'] -and [string]$script:status.service -eq 'strata') { Set-Mode 'strata' '/v1/status service field' }
            else { Set-Mode 'basalt' '/v1/status service field' }
        }
        # last-active tracking (issue #5, 2026-12-09): Basalt loads one model at a time, so a loaded
        # model that is NOT the config's first entry was swapped in by a request - that is the newest
        # activity. Record it and move it to models[0] so the next start/restart preloads it (the
        # first entry is the preload target itself, not evidence of use).
        if ($ok -and $script:mode -eq 'basalt' -and $script:status.loaded -and -not $script:status.loading -and [string]$script:status.model) {
            try {
                $lm = @(Get-BasaltModels)
                if ($lm.Count -gt 0) {
                    $le = $null
                    foreach ($m in $lm) { if (Test-BasaltEntryLoaded $m ([string]$script:status.model) $lm) { $le = $m; break } }
                    if ($le -and $le.file -ne [string]$lm[0].file -and [string]$script:state.lastActiveModel -ne $le.file) {
                        $script:state.lastActiveModel = $le.file; Save-State
                        Set-BasaltDefaultOrder
                        CLog "last-active Basalt model -> $($le.file) (moved to models[0]; next start preloads it)"
                    }
                }
            } catch { CLog "last-active tracking: $($_.Exception.Message)" }
        }
        Add-Sample
        Tail-Logs
        $script:health = Get-Health
        $script:tray.Icon = $script:icons[$script:health]
        if ($script:statusOk) {
            $s = $script:status
            $dec = if ($script:mode -eq 'strata') {
                if ($s.last_timings.predicted_per_second) { $s.last_timings.predicted_per_second }
                elseif ($script:lastDone -and $script:lastDone.tg) { $script:lastDone.tg } else { $null }
            } else { if ($script:liveRate) { $script:liveRate } else { $s.last_timings.predicted_per_second } }
            $name = if ($script:mode -eq 'strata') { 'Strata' } else { 'Basalt' }
            Set-TrayText "$name $($s.model)`nDecode $(FmtNum $dec) t/s | gaps today $($script:gapToday)`n$(Get-MemTxt)"
            if ($script:miHeader) { $script:miHeader.Text = "$name $($s.model) - decode $(FmtNum $dec) t/s" }
        } else {
            if ($script:op -eq 'handoff') {
                Set-TrayText "Handoff ($script:hoDirection) in progress...`n$(Get-HoLastLine)"
            } else {
                Set-TrayText "Server NOT responding (127.0.0.1:8081, mode: $($script:mode))`nUse the menu to start it"
                if ($script:miHeader) { $script:miHeader.Text = 'server not responding' }
            }
        }
        # op watch (handoff / restart / stop), launcher-aware
        if ($script:op) {
            $elapsed = ((Get-Date) - $script:opT0).TotalSeconds
            if ($script:op -eq 'handoff') {
                # handoff.ps1 always writes a result file when it ends - even on failure
                if ((Test-Path $HoResultFile) -and ((Get-Item $HoResultFile).LastWriteTime -ge $script:opT0.AddSeconds(-2))) {
                    try {
                        $res = Get-Content $HoResultFile -Raw | ConvertFrom-Json
                        Set-Mode ([string]$res.mode) "handoff result: $($res.message)"
                        # commit which Strata base profile is now serving (skipped on rollback:
                        # the machine runs the OLD profile then, which state already names)
                        if ([string]$res.mode -eq 'strata' -and -not $res.rolledBack -and $res.PSObject.Properties['base'] -and [string]$res.base) {
                            $script:state.strataProfile = [string]$res.base; Save-State
                        }
                        if ($res.ok) { Toast 'Handoff' "$($res.message)" 'Info' } else { Toast 'Handoff' "$($res.message)" 'Error' }
                    } catch { Toast 'Handoff' "Result unreadable: $($_.Exception.Message) - check handoff.log" 'Error' }
                    $script:op = $null; $script:hoDirection = ''
                } elseif ($elapsed -gt 2700) {
                    Toast 'Handoff' 'No result after 45 min - the runner may be stuck; check handoff.log.' 'Error'
                    $script:op = $null; $script:hoDirection = ''
                } elseif ($script:miHeader) {
                    $script:miHeader.Text = "handoff: $(Get-HoLastLine)"
                }
            } elseif ($script:op -eq 'restart') {
                $roots = @(Get-ServeRoots)
                if ($ok -and $script:status.loaded) {
                    Toast 'Basalt' "Server is back: $($script:status.model) loaded on engine $($script:status.engine)." 'Info'
                    $script:op = $null
                } elseif ($script:opPhase -eq 0 -and $elapsed -gt 150 -and $roots.Count -eq 0) {
                    Start-Launcher; $script:opPhase = 1; $script:opT0 = Get-Date
                    CLog 'no launcher detected within 150 s - companion started one'
                } elseif ($script:opPhase -eq 1 -and $elapsed -gt 420) {
                    Toast 'Basalt' 'Restart did not come back up - check the run-log and engine log.' 'Error'
                    $script:op = $null
                }
            } elseif ($script:op -eq 'stop') {
                # launcher-aware (issue #1): the click killed the loop AND the tree; retry both if
                # anything survived (taskkill stragglers, or a launcher started outside the companion)
                $roots = @(Get-ServeRoots)
                $launchers = @(Get-LauncherRoots)
                if (($roots.Count -gt 0) -or ($launchers.Count -gt 0)) {
                    if ($script:opKills -lt 3 -and $elapsed -lt 150) {
                        Stop-Launchers | Out-Null; Stop-ServeTree | Out-Null; $script:opKills++
                    } else {
                        Toast 'Basalt' 'A launcher keeps restarting the server. Close the Basalt terminal window (or its launcher) to keep it stopped.' 'Warning'
                        $script:op = $null
                    }
                } elseif ($elapsed -gt 20) {
                    Toast 'Basalt' 'Server stopped - the launcher ended too, so it stays down until you start it.' 'Info'
                    $script:op = $null
                }
            }
        }
        Update-MenuLabels
        Update-DashboardHead
    } catch { CLog "poll tick error: $($_.Exception.Message)" }
})
$script:pollTimer.Start()

$script:drawTimer = New-Object System.Windows.Forms.Timer
$script:drawTimer.Interval = 1000
$script:drawTimer.Add_Tick({
    try {
        if ($script:dashboard -and $script:dashboard.Visible) {
            Fix-Visibility $script:dashboard
            foreach ($c in @($script:chDecode, $script:chPrefill, $script:chAcc, $script:chHit, $script:chRam, $script:chVram, $script:tl)) { $c.Invalidate() }
        }
    } catch { Log-Throttled 'draw timer' $_.Exception.Message }
})
$script:drawTimer.Start()

$script:updateTimer = New-Object System.Windows.Forms.Timer
$script:updateTimer.Interval = 21600000   # 6 h
$script:updateTimer.Add_Tick({ try { Check-Updates } catch { CLog "update check error: $($_.Exception.Message)" } })
$script:updateTimer.Start()

$script:firstCheck = New-Object System.Windows.Forms.Timer
$script:firstCheck.Interval = 20000
$script:firstCheck.Add_Tick({ $script:firstCheck.Stop(); try { Check-Updates } catch { CLog "first check error: $($_.Exception.Message)" } })
$script:firstCheck.Start()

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
