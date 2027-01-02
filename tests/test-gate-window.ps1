# test-gate-window.ps1 - headless probe for the 2026-12-19 resource-gate feature.
# Section 1: the worker's gate detection (dot-sources the REAL worker.ps1 with
#   cancel pre-set, exactly like verify-companion-worker.ps1) - transcript-tail
#   RAM gate + episode edges, the launcher/serve-start state fallback, the VRAM
#   state comparison, the disk gate (Ctl marker + launcher start-up), the health
#   reasons and the gate.hold/gate.release events.
# Section 2: the entry script's module chain (timers/watchdog excluded - they
#   start loops) + the gate window itself: opens it, lets its 4 s refresh run,
#   reports the live lines + row counts, exercises Stop-GateProcess on a dead
#   pid (no dialog), checks the Basalt process map, closes - no user interaction.
# Section 3 (2026-12-21 UX fixes): the GPU Process Memory counter pipeline
#   (per-process VRAM amounts), Fill-GateRowList's IN-PLACE refresh (the
#   scroll-jump fix - the surviving row keeps its panel instance) and the
#   tray's permanent 'Basalt on GitHub' item.
# Run:  pwsh -NoProfile -ExecutionPolicy Bypass -STA -File <this>
# Exit: 0 = all green, 1 = at least one failure.
$ErrorActionPreference = 'Stop'
$pwsh7 = 'C:\Program Files\PowerShell\7\pwsh.exe'
if (-not (Test-Path $pwsh7)) { $pwsh7 = (Get-Command pwsh -ErrorAction SilentlyContinue).Source }
if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne [System.Threading.ApartmentState]::STA) {
    Start-Process -FilePath $pwsh7 -NoNewWindow -Wait -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-STA','-File',$PSCommandPath)
    exit $LASTEXITCODE
}
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$repoRoot = $PSScriptRoot
if (-not (Test-Path (Join-Path $repoRoot 'modules\worker.ps1'))) {
    # three-step root resolution: own directory -> parent (tests\) -> production path
    $parent = Split-Path $PSScriptRoot -Parent
    if ($parent -and (Test-Path (Join-Path $parent 'modules\worker.ps1'))) { $repoRoot = $parent }
    elseif (Test-Path 'C:\Basalt\companion\modules\worker.ps1') { $repoRoot = 'C:\Basalt\companion' }
}
$ModDir = Join-Path $repoRoot 'modules'
$TestRoot = Join-Path $env:TEMP ('basalt-gate-probe-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + $PID)
foreach ($d in @('', 'runlog', 'cache\fakehash01')) { New-Item -ItemType Directory -Path (Join-Path $TestRoot $d) -Force | Out-Null }

$script:harnessPass = 0; $script:harnessFail = 0
function Check([bool]$cond, [string]$name) {
    if ($cond) { $script:harnessPass++; Write-Host "  PASS: $name" }
    else       { $script:harnessFail++; Write-Host "  FAIL: $name" }
}

# ============================================================================
Write-Host ''
Write-Host 'Section 1: worker gate detection (the REAL worker.ps1, cancel pre-set)'
$Cfg = @{
    Dir              = $TestRoot
    BasaltDir        = $TestRoot          # stand-in: basalt_config.json absent -> the floor
    LogFile          = "$TestRoot\companion.log"
    StatusUrl        = 'http://127.0.0.1:8081/v1/status'
    RunLogDir        = "$TestRoot\runlog"
    HoEngineLog      = "$TestRoot\strata\handoff.engine.log"
    EngineCacheRoot  = "$TestRoot\cache"
    ModulesDir       = $ModDir
    WorkerScript     = Join-Path $ModDir 'worker.ps1'
    Mode             = 'basalt'
}
$Ctl = New-Object 'System.Collections.Concurrent.ConcurrentDictionary[string,object]'
$null = $Ctl.TryAdd('cancel', $true)   # the main loop exits at its first check
$Queue = New-Object System.Collections.Concurrent.ConcurrentQueue[object]
. "$ModDir\worker.ps1" -Ctl $Ctl -Queue $Queue -Cfg $Cfg
Write-Host "worker.ps1 dot-sourced (loop exited via cancel); probe root: $TestRoot"

# ---- 1a: the transcript-tail RAM gate + the episode edges ----
$transcript = Join-Path $Cfg.RunLogDir 'launcher-20991231-pid4242.log'
@'
**********************
PowerShell transcript start
Start time: 20991231000000
**********************
'@ | Set-Content -Path $transcript -Encoding UTF8
$script:launcherTranscript = $transcript
$script:logOffsets[$transcript] = @{ offset = (Get-Item $transcript).Length }   # attach at EOF
# This is a staged transcript, not a live launcher log. Keep discovery from
# resolving CI's short TEMP path to a different FullName and resetting the offset.
$script:transcriptScan = [datetime]::MaxValue
$script:ramGateSeenAt = $null; $script:ramGateFreeGiB = $null; $script:ramGateNeedGiB = $null
$script:gateRam = $null; $script:gateRamFired = $false; $script:gateAnnounce = $null
$script:statusOk = $true
$script:status = [PSCustomObject]@{ service = 'basalt'; loaded = $true; loading = $false
    machine = [PSCustomObject]@{ ram = [PSCustomObject]@{ used_gib = 30.0; total_gib = 63.8 }
                                 gpu = [PSCustomObject]@{ used_mib = 14000; total_mib = 16303; util_pct = 10 } } }

# the launcher starts waiting: two "waiting for RAM" lines 10 s apart
Add-Content -Path $transcript -Value '[basalt-ps1] waiting for RAM: 34.9 GiB free (want >= 35)' -Encoding UTF8
Add-Content -Path $transcript -Value '[basalt-ps1] waiting for RAM: 34.7 GiB free (want >= 35)' -Encoding UTF8
Invoke-GateCheck 1
Check ($null -ne $script:gateRam -and $script:gateRam.resource -eq 'ram') 'transcript evidence activates the RAM gate'
Check ([math]::Abs($script:gateRam.freeAmount - 34.7) -lt 0.05 -and $script:gateRam.neededAmount -eq 35) 'the gate carries the transcript free/need numbers (34.7 of 35)'
Check ($script:gateAnnounce -and $script:gateAnnounce -match 'Load held - waiting for memory: 34\.7 of 35 GiB free') 'the announce edge carries the exact copy (once per episode)'
Invoke-GateCheck 1
Check ($null -eq $script:gateAnnounce -and $null -ne $script:gateRam) 'the same episode does NOT re-announce (latched)'
# the transcript goes quiet past the 25 s freshness -> the episode ends
$script:ramGateSeenAt = (Get-Date).AddSeconds(-30)
Invoke-GateCheck 0
Check ($null -eq $script:gateRam -and $null -eq $script:gateAnnounce) 'a quiet transcript ends the episode (25 s freshness)'
# a NEW episode announces again
Add-Content -Path $transcript -Value '[basalt-ps1] waiting for RAM: 20.1 GiB free (want >= 35)' -Encoding UTF8
Invoke-GateCheck 1
Check ($script:gateAnnounce -and $script:gateAnnounce -like '*20.1 of 35*') 'a new episode announces again (latch re-armed)'
# the WARNING line ends it immediately (the launcher starts anyway)
Add-Content -Path $transcript -Value "[basalt-ps1] WARNING: starting with only 20.1 GiB free - expect 'experts on SSD' and slow decode." -Encoding UTF8
Invoke-GateCheck 1
Check ($null -eq $script:gateRam) 'the WARNING line ends the episode at once (the gate gave up waiting)'

# ---- 1b: the state fallback (transcript unavailable) ----
$script:ramGateSeenAt = $null; $script:ramGateFreeGiB = $null; $script:ramGateNeedGiB = $null
$script:gateRam = $null; $script:gateRamFired = $false; $script:gateAnnounce = $null
$script:statusOk = $false; $script:status = $null
$script:lastLauncherUp = Get-Date; $script:lastServeStart = $null
# a DETERMINISTIC mem fallback (the 10 s cache): 8.8 GiB free < 35
$script:memCache = @{ ts = Get-Date; val = @{ ramUsed = 55.0; ramTotal = 63.8; vramGiB = 14.0; vramTotalGiB = 16.0; gpuPct = 50 } }
Invoke-GateCheck 1   # launcher up, server down, serve loop not started, free RAM < 35
Check ($null -ne $script:gateRam -and $script:gateRam.neededAmount -eq 35) 'state fallback: launcher up + server down + free RAM < 35 -> the RAM gate'
Check ($script:gateAnnounce -like '*waiting for memory*') 'the fallback episode announces'
$script:lastServeStart = Get-Date   # the serve loop started: the gate has passed this launch
Invoke-GateCheck 1
Check ($null -eq $script:gateRam) 'the serve-start epoch closes the fallback gate'
$script:lastLauncherUp = $null; $script:lastServeStart = $null

# ---- 1c: the VRAM gate (state comparison; the server's knob is OFF on this box) ----
$script:statusOk = $true
$script:status = [PSCustomObject]@{ service = 'basalt'; loaded = $false; loading = $false
    machine = [PSCustomObject]@{ ram = [PSCustomObject]@{ used_gib = 30.0; total_gib = 63.8 }
                                 gpu = [PSCustomObject]@{ used_mib = 15300; total_mib = 16303; util_pct = 40 } } }   # 1003 MiB free
$script:vramGateNeedAt = [datetime]::MinValue   # force the config re-read (absent -> floor)
$script:gateVram = $null; $script:gateVramFired = $false; $script:gateAnnounce = $null
Invoke-GateCheck 0
Check ($null -ne $script:gateVram -and $script:gateVram.resource -eq 'vram') 'model unloaded + free VRAM below the need -> the GPU gate'
Check ($script:gateVram.neededAmount -eq 6144) 'the need is the companion floor when min-free-vram-mib is unset'
Check ($script:gateAnnounce -like '*the GPU is busy*') 'the GPU episode announces'
$script:status.loaded = $true
$script:gateVram = $null; $script:gateVramFired = $false; $script:gateAnnounce = $null
Invoke-GateCheck 0
Check ($null -eq $script:gateVram) 'the model loading again clears the GPU gate'

# ---- 1d: the disk gate (Ctl marker + the launcher start-up condition) ----
$script:DiskGuardMinGiB = 999999.0   # force "below the threshold" on any volume
$script:gateDisk = $null; $script:gateDiskFired = $false; $script:gateAnnounce = $null
$script:statusOk = $true
$Ctl['diskGate'] = @{ freeGiB = 8.2; what = 'the server restart'; at = '2099-12-31 00:00:00' }
Invoke-GateCheck 0
Check ($null -ne $script:gateDisk -and $script:gateDisk.freeAmount -eq 8.2) 'the UI prompt marker (Ctl) activates the disk gate with its numbers'
Check ($script:gateAnnounce -like '*disk low: 8.2 of*') 'the disk episode announces'
# NB: ConcurrentDictionary has NO 1-argument Remove on this binder - TryRemove
$removedVal = $null
$null = $Ctl.TryRemove('diskGate', [ref]$removedVal)
Invoke-GateCheck 0
Check ($null -eq $script:gateDisk) 'the marker clearing ends the disk gate'
# the launcher coming up with the disk low keeps it honest without the marker
$script:statusOk = $false; $script:status = $null
Invoke-GateCheck 1
Check ($null -ne $script:gateDisk) 'launcher start-up + low disk keeps the disk gate (no marker needed)'
$script:DiskGuardMinGiB = 10.0
$script:statusOk = $true
$script:status = [PSCustomObject]@{ service = 'basalt'; loaded = $true; loading = $false
    machine = [PSCustomObject]@{ ram = [PSCustomObject]@{ used_gib = 30.0; total_gib = 63.8 }
                                 gpu = [PSCustomObject]@{ used_mib = 14000; total_mib = 16303; util_pct = 10 } } }

# ---- 1e: the health reasons + the events ----
$script:gateRam = @{ resource = 'ram'; freeAmount = 34.7; neededAmount = 35; detail = 'x'; since = 'y' }
$script:statusOk = $false
$h = Get-HealthNew
Check ($h.level -eq 'red' -and (@($h.why) -contains 'server not responding on 8081') -and (@($h.why) -contains 'memory gate: 34.7 of 35 GiB free')) 'the red health carries the gate reason alongside "not responding"'
$script:gateRam = $null; $script:statusOk = $true
$script:status = [PSCustomObject]@{ service = 'basalt'; loaded = $true; loading = $false
    machine = [PSCustomObject]@{ ram = [PSCustomObject]@{ used_gib = 57.7; total_gib = 62.5 }
                                 gpu = [PSCustomObject]@{ used_mib = 9800; total_mib = 16384; util_pct = 23 } }
    concurrency = [PSCustomObject]@{ queued = 0 } }
$script:thermal = $null
$h = Get-HealthNew
Check (@($h.why) -contains 'free RAM 4.8 GiB < 6') 'the golden reason order is untouched with no gate active'
$evFile = Join-Path $TestRoot 'events.jsonl'
$evs = @(); $evOk = $true
foreach ($ln in @(Get-Content $evFile)) { if ($ln) { try { $evs += ($ln | ConvertFrom-Json) } catch { $evOk = $false } } }
Check $evOk 'every events.jsonl line parses as JSON (gate events included)'
$holds = @($evs | Where-Object { [string]$_.event -eq 'gate.hold' })
Check (@($holds | Where-Object { $_.detail.resource -eq 'ram' }).Count -ge 2) 'gate.hold events carry the ram episodes (>= 2 in this probe)'
Check (@($holds | Where-Object { $_.detail.resource -eq 'vram' }).Count -ge 1) 'gate.hold events carry the vram episode'
Check (@($holds | Where-Object { $_.detail.resource -eq 'disk' }).Count -ge 1) 'gate.hold events carry the disk episode'
Check (@($evs | Where-Object { [string]$_.event -eq 'gate.release' }).Count -ge 1) 'gate.release closes an episode'

# ============================================================================
Write-Host ''
Write-Host 'Section 2: the module chain + the gate window'
# stub the entry script's path variables (the fidelity harness pattern). $Dir is
# the temp root (state/logs stay out of the repo); $BasaltDir is the REAL one so
# the model/KV readers see the real basalt_config.json exactly like production.
$Dir              = $TestRoot
$BasaltDir        = 'C:\Basalt'
$StateFile        = "$Dir\state.json"
$LogFile          = "$Dir\companion.log"
$FnSeedFile       = "$Dir\fn-local-sha.txt"
$StatusUrl        = 'http://127.0.0.1:8081/v1/status'
$RunLogDir        = "$BasaltDir\logs"
$LauncherPs1      = "$BasaltDir\run-basalt.ps1"
$PwshExe          = $pwsh7
$HandoffPs1       = "$Dir\handoff.ps1"
$HoResultFile     = "$Dir\handoff-result.json"
$HoLogFile        = "$Dir\handoff.log"
$HoEngineLog      = "$env:USERPROFILE\AppData\Local\Strata\launch\iq3_s-256k-handoff.engine.log"
$StrataLaunchDir  = "$env:USERPROFILE\AppData\Local\Strata\launch"
$PinnedChatId     = 'Qwen4-35B-A3B'
# 2026-12-24 (0.11 alignment 1.1): + nvfp4 (q4_0's old Basalt spelling) + k8v5 = 8160
# PROVISIONAL (mirrors k8v4; experimental, no published per-token cost) - see the entry script.
$KvBytesPerToken  = @{ fp16 = 20480; int8 = 10560; fp8 = 10560; k8v4 = 8160; q4_0 = 5760; nvfp4 = 5760; k8v5 = 8160 }
$KvIndexerBytes   = 1280
$GatewayRepoDir    = 'D:\_code\basalt-tailnet-gateway'
$GatewayCaddyfile  = "$GatewayRepoDir\gateway\Caddyfile"
$GatewayTokenFile  = 'C:\Basalt\gateway\basalt-token.txt'
$GatewayAccessLog  = 'C:\Basalt\gateway\access.log'
$GatewayStartupLog = 'C:\Basalt\gateway\caddy-startup.log'
$GatewayAutostart  = "$GatewayRepoDir\gateway\autostart.vbs"
$GatewayVerifyPs   = "$GatewayRepoDir\scripts\verify.ps1"
$GatewayRotatePs   = "$GatewayRepoDir\scripts\rotate-token.ps1"
$VoiceDir          = Join-Path $Dir 'voice'
$VoiceServerPy     = "$VoiceDir\server.py"
$VoiceLogPath      = "$VoiceDir\voice-service.log"
$VoiceHealthScript = Join-Path $ModDir 'voice-health.ps1'
$VoiceSvcPort      = 8378
$VoiceWebDir       = Join-Path $Dir 'web\voice'
$VoiceModelsDir    = Join-Path $Dir 'models\stt'
$ShowDashboard     = $false
Add-Type @'
using System;
using System.Runtime.InteropServices;
public class W32Show {
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int nCmdShow);
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
}
'@
try { [void][System.Windows.Forms.Application]::SetHighDpiMode([System.Windows.Forms.HighDpiMode]::PerMonitorV2) } catch { }
[System.Windows.Forms.Application]::EnableVisualStyles()
New-Item -ItemType Directory -Path "$Dir\logs" -Force | Out-Null

# the entry script's dot-source order (timers.ps1 excluded - it starts loops;
# watchdog.ps1 is spawned, not dot-sourced)
$loadErrors = @()
foreach ($m in @('logging','icon','state','analytics','process-tree','disk','events','gateway','cost','dashboard-geom','status','updates','worker-host','dashboard','dashboard-wv2','voice-service','voice-overlay','tray-voice','suspend','models','kv','handoff-ui','gate-window','tray')) {
    try { . (Join-Path $ModDir "$m.ps1") } catch { $loadErrors += "$m : $($_.Exception.Message)" }
}
Check ($loadErrors.Count -eq 0) "the module chain dot-sources without errors$(if ($loadErrors.Count) { ' -> ' + ($loadErrors -join '; ') })"
Check ($null -ne (Get-Command Show-GateWindow -ErrorAction SilentlyContinue)) 'gate-window.ps1 loaded (Show-GateWindow defined)'
Check ($null -ne (Get-Command Update-GateWindowLive -ErrorAction SilentlyContinue)) 'gate-window.ps1 loaded (Update-GateWindowLive defined)'

# Hosted CI has no RTX / nvidia-smi and no running Basalt engine. Probe those
# sources once before the window opens: CI must see graceful empty/unreadable
# state, while a real local machine keeps the strict populated-telemetry checks.
# The cache makes these measurements reusable by the window and section 3.
$isCiHarness = $env:GITHUB_ACTIONS -eq 'true'
$probeMemMap = Get-GateGpuMemMap
$probeGpuRows = @(Get-GateGpuRows 40)
$probeHasGpuTelemetry = $probeGpuRows.Count -gt 0

# the window probe: open it, let the 4 s refresh run, report, exercise the End
# path on a DEAD pid (taskkill "not found" - no dialog), close.
$script:probeAt = (Get-Date).AddMilliseconds(5200)
$pump = New-Object System.Windows.Forms.Timer
$pump.Interval = 400
$pump.Add_Tick({
    if ((Get-Date) -lt $script:probeAt) { return }
    $pump.Stop()
    try {
        $w = $script:gateWin
        if (-not $w -or $w.IsDisposed) { Check $false 'the window opened'; [System.Windows.Forms.Application]::ExitThread(); return }
        Check ($w.Text -eq 'Memory and resource usage') 'the window title'
        Check ([bool]$w.GateHeadLine.Text) "the header reports the gate state ($($w.GateHeadLine.Text.Substring(0, [Math]::Min(60, $w.GateHeadLine.Text.Length))))"
        Check ($w.GateRamRows.Controls.Count -gt 0) "the memory panel lists processes ($($w.GateRamRows.Controls.Count) rows)"
        Check ($w.GateRamLine.Text -match 'free RAM') "the memory line is live ($($w.GateRamLine.Text.Substring(0, [Math]::Min(70, $w.GateRamLine.Text.Length))))"
        if ($isCiHarness) {
            Check (-not $probeHasGpuTelemetry -or $w.GateGpuRows.Controls.Count -gt 0) "the GPU panel is empty without telemetry or populated with it ($($w.GateGpuRows.Controls.Count) rows)"
            Check ($w.GateGpuLine.Text -match 'VRAM free' -or $w.GateGpuLine.Text -match 'VRAM: unreadable') "the GPU line reports live telemetry or the no-GPU fallback ($($w.GateGpuLine.Text.Substring(0, [Math]::Min(70, $w.GateGpuLine.Text.Length))))"
        } else {
            Check ($w.GateGpuRows.Controls.Count -gt 0) "the GPU panel lists holders ($($w.GateGpuRows.Controls.Count) rows)"
            Check ($w.GateGpuLine.Text -match 'VRAM free') "the GPU line is live ($($w.GateGpuLine.Text.Substring(0, [Math]::Min(70, $w.GateGpuLine.Text.Length))))"
        }
        Check ($w.GateDiskLine.Text -match 'GiB free') "the disk line is live ($($w.GateDiskLine.Text.Substring(0, [Math]::Min(70, $w.GateDiskLine.Text.Length))))"
        # the End path: a dead pid -> taskkill "not found" -> no dialog, window survives
        Stop-GateProcess @{ pid = 999999; name = 'ghost'; isBasalt = $false; basaltTag = '' } $w
        Check (-not $w.IsDisposed) 'the End path on a dead pid keeps the window alive (no dialog)'
        # The local engine is running; CI must not invent Basalt process marks.
        $bm = Get-BasaltProcMap
        if ($isCiHarness) {
            Check ($bm.Count -eq 0) "CI has no Basalt engine and Get-BasaltProcMap marks no processes ($($bm.Count) marked)"
        } else {
            Check ($bm.Count -ge 1) "Get-BasaltProcMap marks Basalt's own processes ($($bm.Count) marked)"
        }
        $w.Close()
    } catch { Check $false "window probe: $($_.Exception.Message)" }
    [System.Windows.Forms.Application]::ExitThread()
})
$pump.Start()
Show-GateWindow
Check ($null -eq $script:gateWin) 'the window closed cleanly (gateWin cleared)'

# ============================================================================
Write-Host ''
Write-Host 'Section 3: the 2026-12-21 UX fixes (VRAM counters, in-place rows, GitHub item)'

# ---- 3a: the GPU per-process VRAM counters (Task Manager's own source) ----
$memMap = Get-GateGpuMemMap
Check ($memMap -is [hashtable]) 'Get-GateGpuMemMap returns a pid->bytes map (the counters are readable)'
$gpuRows = @(Get-GateGpuRows 40)
$withAmt = @($gpuRows | Where-Object { $null -ne $_.mib -and $_.mib -ge 1 }).Count
if ($isCiHarness) {
    # The hosted GPU counter can initialize between reads and can contain
    # sub-MiB processes that Fill-GateRowList deliberately filters out. Validate
    # the shape and values in either state; the local branch still requires real
    # populated RTX telemetry and non-empty holder/amount lists.
    $validMap = @($memMap.GetEnumerator() | Where-Object { $_.Key -is [int] -and $_.Value -ge 0 }).Count
    Check ($validMap -eq $memMap.Count) "CI pid map has valid process IDs and nonnegative VRAM ($($memMap.Count) pids)"
    Check (@($gpuRows | Where-Object { $_.pid -le 0 }).Count -eq 0) "CI GPU rows have valid process IDs ($($gpuRows.Count) rows)"
    Check (@($gpuRows | Where-Object { $null -ne $_.mib -and $_.mib -lt 0 }).Count -eq 0) 'CI GPU amounts are nonnegative or unavailable'
} else {
    Check ($memMap.Count -gt 0) "the GPU Process Memory counters report per-process VRAM ($($memMap.Count) pids)"
    Check ($gpuRows.Count -gt 0) "Get-GateGpuRows lists GPU holders ($($gpuRows.Count) rows)"
    Check ($withAmt -gt 0) "$withAmt of those rows carry a real MiB amount (the all-N/A list is gone)"
}

# ---- 3b: Fill-GateRowList updates IN PLACE (the scroll-jump fix) ----
$flow = New-Object System.Windows.Forms.FlowLayoutPanel
$rows1 = @(
    [PSCustomObject]@{ name = 'alpha'; pid = 111; mib = 100.0; basaltTag = $null },
    [PSCustomObject]@{ name = 'beta';  pid = 222; gib = 1.5;   basaltTag = 'serve' }
)
Fill-GateRowList $flow $rows1
Check ($flow.Controls.Count -eq 2) 'the first fill adds one row per process'
Check ($flow.RowMap['222'].Label.Text -match 'beta \(pid 222\) - 1\.5 GiB\s+\[Basalt: serve\]') 'a Basalt-tagged row formats its GiB amount + tag'
$panelA = $flow.RowMap['111'].Panel   # captured BEFORE the second fill on purpose
$rows2 = @(
    [PSCustomObject]@{ name = 'alpha'; pid = 111; mib = 123.0; basaltTag = $null },
    [PSCustomObject]@{ name = 'gamma'; pid = 333; mib = 5.0;   basaltTag = $null }
)
Fill-GateRowList $flow $rows2
Check ($flow.Controls.Count -eq 2) 'the second fill: the dead pid is removed, the new pid appended (count stays right)'
Check ([object]::ReferenceEquals($panelA, $flow.RowMap['111'].Panel)) 'the surviving row keeps its EXISTING panel (in-place - the scroll position survives)'
Check ($flow.RowMap['111'].Label.Text -match 'alpha \(pid 111\) - 123 MiB') 'the surviving row refreshes its amount in place (100 -> 123 MiB)'
Check (-not $flow.RowMap.ContainsKey('222')) 'the dead pid leaves the row map'
Check ($flow.RowMap.ContainsKey('333')) 'the new pid joins the row map'

# ---- 3c: the tray's permanent GitHub item (Rebuild-Menu ran at dot-source;
# the 2026-12-29 declutter moved it into the 'Health & repair' group) ----
$ghGrp = @($script:cms.Items | Where-Object { $_ -is [System.Windows.Forms.ToolStripMenuItem] -and $_.Text -eq 'Health & repair' } | Select-Object -First 1)
$gitItems = @()
if ($ghGrp.Count -gt 0) { $gitItems = @($ghGrp[0].DropDownItems | Where-Object { $_ -is [System.Windows.Forms.ToolStripMenuItem] -and $_.Text -eq 'Basalt on GitHub' }) }
Check ($gitItems.Count -eq 1) 'the tray menu carries the permanent Basalt-on-GitHub item (Health & repair group)'

# ============================================================================
Write-Host ''
Write-Host ("RESULT: {0} passed, {1} failed" -f $script:harnessPass, $script:harnessFail)
if ($script:harnessFail -eq 0) {
    Remove-Item $TestRoot -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host 'test artifacts cleaned up'
    exit 0
}
Write-Host "test artifacts kept at: $TestRoot"
exit 1