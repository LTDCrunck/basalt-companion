# test-notify-policy.ps1 - headless harness for the quickwins W1 notification
# policy (plan basalt-companion-quickwins-2026-12-28.md, 2026-12-28). Pins:
#   A) the pure policy functions (modules\notify.ps1): Parse-NotifyTime,
#      Get-NotifyPolicy normalization (defaults on garbage - the cost.ps1
#      pattern), Test-QuietNow incl. the MIDNIGHT WRAP + boundaries, the
#      one-shot mute marker.
#   B) the worker gate-announce damper (the REAL worker.ps1, cancel pre-set -
#      the test-gate-window pattern): a 20 s episode produces NO announce, a
#      45 s episode EXACTLY one, a re-episode inside the cooldown none, after
#      the cooldown + a >=30 s hold it announces again; the gate.hold/release
#      events + the health reasons fire on EVERY episode regardless; and the
#      knob-absent $Cfg shape keeps the pre-Wave-1 undamped edge (the
#      test-gate-window contract).
#   C) stop-aware alerts (#7): the intentional-stop marker suppresses the red
#      escalation (no alert, no ntfy, healthWhy carries " (stopped by user)"),
#      a launcher up / server up voids it, clearing re-arms; the ntfy stub
#      still counts every real fire.
#   D) the UI consumption (status.ps1 Update-FromSnapshot with stubbed
#      Toast/Show-GateWindow): quiet hours (or the mute) suppress the burst /
#      alert / gate-announce toasts + the gate-window auto-open, while the
#      worker-side alert still fires (ntfy stub count) - the cross-layer
#      pin: a remote alert is for the phone, not the room.
#   E) state schema v4 -> v6 on fixture copies: migration adds the
#      notifications + voice + suspend blocks with defaults, partial blocks
#      complete, Test-StateSchema rejects wrong types, the reseed carries the
#      blocks.
#   F) source contracts: the tray quiet/mute/schedule items + stop-marker
#      wiring, the timers mirror/scheduled-start/quiet gates, the worker-host
#      $Cfg forwarding, the entry-script dot-source order.
# Run:  pwsh -NoProfile -ExecutionPolicy Bypass -STA -File <repo>\test-notify-policy.ps1
# Exit: 0 = all green, 1 = at least one failure (test artifacts kept).
$ErrorActionPreference = 'Stop'

# WinForms types resolve inside status.ps1's redraw block; STA per the sibling
# harnesses (harmless headless - no real window is ever created).
$pwsh7 = 'C:\Program Files\PowerShell\7\pwsh.exe'
if (-not (Test-Path $pwsh7)) { $pwsh7 = (Get-Command pwsh -ErrorAction SilentlyContinue).Source }
if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne [System.Threading.ApartmentState]::STA) {
    Start-Process -FilePath $pwsh7 -NoNewWindow -Wait -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-STA','-File',$PSCommandPath)
    exit $LASTEXITCODE
}
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# CI-portable: prefer this script's own repo root; fall back to the fixed local path.
$repoRoot = $PSScriptRoot
if (-not (Test-Path (Join-Path $repoRoot 'modules\worker.ps1'))) {
    # three-step root resolution: own directory -> parent (tests\) -> production path
    $parent = Split-Path $PSScriptRoot -Parent
    if ($parent -and (Test-Path (Join-Path $parent 'modules\worker.ps1'))) { $repoRoot = $parent }
    elseif (Test-Path 'C:\Basalt\companion\modules\worker.ps1') { $repoRoot = 'C:\Basalt\companion' }
}
$ModDir = Join-Path $repoRoot 'modules'

$TestRoot = Join-Path $env:TEMP ('basalt-notify-verify-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + $PID)
foreach ($d in @('', 'runlog', 'cache\fakehash01')) { New-Item -ItemType Directory -Path (Join-Path $TestRoot $d) -Force | Out-Null }

$script:harnessPass = 0; $script:harnessFail = 0
function Check([bool]$cond, [string]$name) {
    if ($cond) { $script:harnessPass++; Write-Host "  PASS: $name" }
    else       { $script:harnessFail++; Write-Host "  FAIL: $name" }
}
# the entry script's path variables (stubbed - the harness root only)
$Dir          = $TestRoot
$BasaltDir    = $TestRoot
$StateFile    = "$TestRoot\state.json"
$LogFile      = "$TestRoot\companion.log"
$FnSeedFile   = "$TestRoot\fn-local-sha.txt"
$StatusUrl    = 'http://127.0.0.1:8081/v1/status'
$RunLogDir    = "$TestRoot\runlog"
$HoEngineLog  = "$TestRoot\strata\handoff.engine.log"
$ShowDashboard = $false
$EvFile = Join-Path $TestRoot 'events.jsonl'
function Get-EvCount([string]$match) {
    if (-not (Test-Path $EvFile)) { return 0 }
    return @((@(Get-Content $EvFile) | Where-Object { $_ -match $match })).Count
}

# ---------- the ntfy stub (defined BEFORE the worker dot-source: a function
# beats the cmdlet for every caller in this scope - Send-AlertNtfy counts here) ----------
$script:NtfyStubCalls = 0
$script:NtfyStubLastUri = $null
function Invoke-RestMethod {
    param($Method, $Uri, $Body, $TimeoutSec, $Headers)
    $script:NtfyStubCalls++
    $script:NtfyStubLastUri = [string]$Uri
    return $null
}

# ============================================================================
Write-Host ''
Write-Host 'Section A: pure policy functions (modules\notify.ps1)'
. "$ModDir\notify.ps1"
$script:NotifyMuteMarker = "$TestRoot\mute-until.marker"

# A1: the defaults
$pol = Get-NotifyPolicy $null
Check ($pol.gateMinHoldSec -eq 30.0 -and $pol.gateCooldownMin -eq 10.0 -and $pol.stopAwareAlerts -eq $true) 'absent block -> the shipped defaults (30 s / 10 min / stop-aware on)'
Check ($pol.quietEnabled -eq $false -and $pol.quietStart -eq '22:00' -and $pol.quietEnd -eq '08:00') 'quiet-hours defaults (off, 22:00-08:00)'
# A2: garbage -> defaults (the cost.ps1 normalization pattern)
$garbage = [PSCustomObject]@{ notifications = [PSCustomObject]@{
    quietHours = [PSCustomObject]@{ enabled = 'yes'; start = '25:99'; end = 42 }
    gateMinHoldSec = 'abc'; gateCooldownMin = -5; stopAwareAlerts = 'x' } }
$pol2 = Get-NotifyPolicy $garbage
Check ($pol2.quietEnabled -eq $false -and $pol2.quietStart -eq '22:00' -and $pol2.quietEnd -eq '08:00') 'garbage quietHours (string enabled, 25:99, numeric end) -> defaults'
Check ($pol2.gateMinHoldSec -eq 30.0 -and $pol2.gateCooldownMin -eq 10.0 -and $pol2.stopAwareAlerts -eq $true) 'garbage numeric/bool knobs -> defaults'
# A3: valid values pass through (and normalize format: '7:00' -> '07:00')
$valid = [PSCustomObject]@{ notifications = [PSCustomObject]@{
    quietHours = [PSCustomObject]@{ enabled = $true; start = '7:00'; end = '09:30' }
    gateMinHoldSec = 45; gateCooldownMin = 0; stopAwareAlerts = $false } }
$pol3 = Get-NotifyPolicy $valid
Check ($pol3.quietEnabled -eq $true -and $pol3.quietStart -eq '07:00' -and $pol3.quietEnd -eq '09:30') 'valid quietHours pass through (normalized HH:MM)'
Check ($pol3.gateMinHoldSec -eq 45.0 -and $pol3.gateCooldownMin -eq 0.0 -and $pol3.stopAwareAlerts -eq $false) 'valid knobs pass through (0 is a valid inert value)'
# A4: out-of-range numbers -> defaults
$oor = [PSCustomObject]@{ notifications = [PSCustomObject]@{ gateMinHoldSec = 99999; gateCooldownMin = -1 } }
$pol4 = Get-NotifyPolicy $oor
Check ($pol4.gateMinHoldSec -eq 30.0 -and $pol4.gateCooldownMin -eq 10.0) 'out-of-range knobs (99999 s, -1 min) -> defaults'
# A5: Parse-NotifyTime edges
Check ($null -ne (Parse-NotifyTime '22:00') -and (Parse-NotifyTime '0:05').TotalMinutes -eq 5) 'Parse-NotifyTime accepts HH:MM (1-digit hour too)'
Check ($null -eq (Parse-NotifyTime '24:00') -and ($null -eq (Parse-NotifyTime '12:60')) -and ($null -eq (Parse-NotifyTime 'noon')) -and ($null -eq (Parse-NotifyTime ''))) 'Parse-NotifyTime rejects garbage (24:00, 12:60, noon, empty)'
# A6: the quiet window incl. the midnight wrap + the exclusive end
$pOn = @{ quietEnabled = $true; quietStart = '22:00'; quietEnd = '08:00'; gateMinHoldSec = 30.0; gateCooldownMin = 10.0; stopAwareAlerts = $true }
Check (Test-QuietNow ([datetime]'2026-12-28 23:00') $pOn) '23:00 is quiet (inside 22:00-08:00)'
Check (Test-QuietNow ([datetime]'2026-12-28 22:00') $pOn) 'the start instant is quiet'
Check (-not (Test-QuietNow ([datetime]'2026-12-28 21:59') $pOn)) '21:59 is NOT quiet (start boundary)'
Check (Test-QuietNow ([datetime]'2026-12-28 03:00') $pOn) '03:00 is quiet (midnight wrap)'
Check (Test-QuietNow ([datetime]'2026-12-28 07:59') $pOn) '07:59 is quiet (wrap edge)'
Check (-not (Test-QuietNow ([datetime]'2026-12-28 08:00') $pOn)) '08:00 is NOT quiet (the end instant is exclusive)'
Check (-not (Test-QuietNow ([datetime]'2026-12-28 12:00') $pOn)) 'noon is not quiet'
# same-day window
$pDay = @{ quietEnabled = $true; quietStart = '09:00'; quietEnd = '17:00'; gateMinHoldSec = 30.0; gateCooldownMin = 10.0; stopAwareAlerts = $true }
Check (Test-QuietNow ([datetime]'2026-12-28 09:00') $pDay -and (Test-QuietNow ([datetime]'2026-12-28 16:59') $pDay) -and (-not (Test-QuietNow ([datetime]'2026-12-28 17:00') $pDay))) 'same-day window [09:00,17:00) boundaries exact'
# disabled / garbage times
$pOff = @{ quietEnabled = $false; quietStart = '22:00'; quietEnd = '08:00'; gateMinHoldSec = 30.0; gateCooldownMin = 10.0; stopAwareAlerts = $true }
Check (-not (Test-QuietNow ([datetime]'2026-12-28 23:00') $pOff)) 'disabled window never quiet'
$pBad = @{ quietEnabled = $true; quietStart = '25:99'; quietEnd = '08:00'; gateMinHoldSec = 30.0; gateCooldownMin = 10.0; stopAwareAlerts = $true }
Check (-not (Test-QuietNow ([datetime]'2026-12-28 23:00') $pBad)) 'unparseable times make the window inert (loud, not silent)'
# equal times = all day
$pAll = @{ quietEnabled = $true; quietStart = '00:00'; quietEnd = '00:00'; gateMinHoldSec = 30.0; gateCooldownMin = 10.0; stopAwareAlerts = $true }
Check (Test-QuietNow ([datetime]'2026-12-28 13:00') $pAll) 'equal start/end = a deliberate all-day quiet'
# A7: the one-shot mute marker
Check (-not (Test-NotifyMuteActive (Get-Date))) 'no marker -> not active'
Check (-not (Test-QuietNow (Get-Date) $pOff)) 'quietHours off + no marker -> loud'
Set-NotifyMute 60 | Out-Null
Check (Test-NotifyMuteActive (Get-Date)) 'Set-NotifyMute 60 writes an active marker'
Check (Test-QuietNow (Get-Date) $pOff) 'the mute is honoured even with quietHours off'
Check ($null -ne (Get-NotifyMuteUntil (Get-Date))) 'Get-NotifyMuteUntil returns the expiry'
Set-NotifyMute 0 | Out-Null
Check (-not (Test-NotifyMuteActive (Get-Date)) -and -not (Test-QuietNow (Get-Date) $pOff)) 'Set-NotifyMute 0 clears the marker (loud again)'
Set-Content -Path $script:NotifyMuteMarker -Value 'not-a-date' -NoNewline
Check (-not (Test-NotifyMuteActive (Get-Date))) 'garbage marker content degrades to not-muted (loud, never silent)'
Set-Content -Path $script:NotifyMuteMarker -Value ((Get-Date).AddMinutes(-5).ToString('yyyy-MM-dd HH:mm:ss')) -NoNewline
Check (-not (Test-NotifyMuteActive (Get-Date))) 'an expired marker is not active'
Remove-Item $script:NotifyMuteMarker -Force -ErrorAction SilentlyContinue

# ============================================================================
Write-Host ''
Write-Host 'Section B: the worker gate-announce damper (the REAL worker.ps1)'
# The worker is dot-sourced at the TOP LEVEL (twice - the knob-absent shape
# first, the production shape second): a dot-source inside a function would
# strand the worker's function definitions in the function's local scope.
# NB the knob-absent run: absent $Cfg keys = the pre-Wave-1 shape = every
# damper inert - the test-gate-window.ps1 contract (that harness's $Cfg has
# no notification keys and must stay green unmodified).
function New-WorkerCfg([bool]$withKnobs) {
    $c = @{
        Dir = $TestRoot; BasaltDir = $TestRoot; LogFile = "$TestRoot\companion.log"
        StatusUrl = $StatusUrl; RunLogDir = $RunLogDir; HoEngineLog = $HoEngineLog
        EngineCacheRoot = "$TestRoot\cache"; ModulesDir = $ModDir
        WorkerScript = Join-Path $ModDir 'worker.ps1'; Mode = 'basalt'
    }
    if ($withKnobs) {
        $c.GateMinHoldSec  = 30.0
        $c.GateCooldownMin = 10.0
        $c.StopAwareAlerts = $true
        $c.QuietHours = @{ enabled = $false; start = '22:00'; end = '08:00' }
    }
    return $c
}
# the VRAM-gate fixture: the model unloaded + 1003 MiB free < the 6144 floor
function Set-VramFixture([bool]$loaded) {
    $script:statusOk = $true
    $script:status = [PSCustomObject]@{ service = 'basalt'; loaded = $loaded; loading = $false
        machine = [PSCustomObject]@{ ram = [PSCustomObject]@{ used_gib = 30.0; total_gib = 63.8 }
                                     gpu = [PSCustomObject]@{ used_mib = 15300; total_mib = 16303; util_pct = 40 } } }
    $script:vramGateNeedAt = [datetime]::MinValue   # force the config re-read (absent -> floor)
}

# ---- B1: the knob-ABSENT $Cfg shape (the pre-Wave-1 harness contract) ----
$Cfg1 = New-WorkerCfg $false
$Ctl1 = New-Object 'System.Collections.Concurrent.ConcurrentDictionary[string,object]'
$null = $Ctl1.TryAdd('cancel', $true)   # the main loop exits at its first check
$Q1 = New-Object System.Collections.Concurrent.ConcurrentQueue[object]
. "$ModDir\worker.ps1" -Ctl $Ctl1 -Queue $Q1 -Cfg $Cfg1
Check ($script:GateMinHoldSec -eq 0 -and $script:GateCooldownMin -eq 0 -and $script:StopAwareAlerts -eq $false -and $null -eq $script:NotifyQuietHours) 'absent $Cfg keys -> every damper inert + stop-awareness off (the pre-Wave-1 shape)'
Set-VramFixture $false
$script:gateVram = $null; $script:gateVramFired = $false; $script:gateAnnounce = $null
Invoke-GateCheck 0
Check ($null -ne $script:gateVram -and $script:gateAnnounce -like '*the GPU is busy*') 'inert damper: the announce rides the transition tick (the test-gate-window contract)'
Invoke-GateCheck 0
Check ($null -eq $script:gateAnnounce -and $null -ne $script:gateVram) 'inert damper: the same episode does NOT re-announce (latched)'

# ---- B2: the damped shape (the production knobs) ----
$Cfg2 = New-WorkerCfg $true
$Ctl = New-Object 'System.Collections.Concurrent.ConcurrentDictionary[string,object]'
$null = $Ctl.TryAdd('cancel', $true)
$Q2 = New-Object System.Collections.Concurrent.ConcurrentQueue[object]
. "$ModDir\worker.ps1" -Ctl $Ctl -Queue $Q2 -Cfg $Cfg2
Check ($script:GateMinHoldSec -eq 30.0 -and $script:GateCooldownMin -eq 10.0 -and $script:StopAwareAlerts -eq $true) 'the $Cfg knobs land in the worker (30 s / 10 min / stop-aware on)'
$holdsBefore   = Get-EvCount '"gate\.hold"'
$releaseBefore = Get-EvCount '"gate\.release"'
Set-VramFixture $false
$script:gateVram = $null; $script:gateVramFired = $false; $script:gateAnnounce = $null
Invoke-GateCheck 0
Check ($null -ne $script:gateVram) 'the VRAM gate activates (the state stays exact)'
Check ($null -eq $script:gateAnnounce) 'a fresh episode produces NO announce yet (the hold must prove itself)'
Check ((Get-EvCount '"gate\.hold"') -gt $holdsBefore) 'the gate.hold event fires on the transition REGARDLESS of the damper'
# 20 s of continuous hold: still no announce
$script:gateHoldSince['vram'] = (Get-Date).AddSeconds(-20)
Invoke-GateCheck 0
Check ($null -eq $script:gateAnnounce) 'a 20 s episode (below the 30 s hold) produces NO announce'
# 45 s: exactly one, with the exact copy
$script:gateHoldSince['vram'] = (Get-Date).AddSeconds(-45)
Invoke-GateCheck 0
Check ($script:gateAnnounce -and $script:gateAnnounce -like '*the GPU is busy*') 'a 45 s episode produces exactly one announce (the exact copy)'
Invoke-GateCheck 0
Check ($null -eq $script:gateAnnounce -and $script:gateAnnounced['vram']) 'the same episode does NOT re-announce (the announce latch)'
# the episode ends: the release edge + lastRelease recorded
Set-VramFixture $true
Invoke-GateCheck 0
Check ($null -eq $script:gateVram -and -not $script:gateVramFired -and -not $script:gateAnnounced['vram']) 'the episode clears (the latches re-arm)'
Check ((Get-EvCount '"gate\.release"') -gt $releaseBefore) 'the gate.release event fires on the clear'
Check ($null -ne $script:gateLastRelease['vram']) 'lastRelease is recorded per gate (the cooldown clock)'
# a re-episode inside the cooldown: hold satisfied, cooldown NOT -> no announce
Set-VramFixture $false
Invoke-GateCheck 0
Check ($null -ne $script:gateVram) 'the re-episode activates (the state stays exact)'
$holdsAfter2 = Get-EvCount '"gate\.hold"'
Check ($holdsAfter2 -gt ($holdsBefore + 1)) 'the gate.hold event fires on EVERY episode (the events stay exact)'
$script:gateHoldSince['vram'] = (Get-Date).AddSeconds(-45)   # hold satisfied
Invoke-GateCheck 0
Check ($null -eq $script:gateAnnounce) 'a re-episode INSIDE the cooldown produces no announce (the flap damper)'
# the health reason is present while the announce was damped (exactness)
$hHealth = Get-HealthNew
Check ($hHealth.level -eq 'yellow' -and (@($hHealth.why) | Where-Object { $_ -like 'GPU gate:*' }).Count -eq 1) 'the health reasons carry the active gate regardless of the damper'
# cooldown elapsed but hold NOT satisfied -> still no announce (BOTH conditions)
Set-VramFixture $true
Invoke-GateCheck 0                                   # clear (lastRelease = now)
Set-VramFixture $false
Invoke-GateCheck 0                                   # new episode (holdSince = now)
$script:gateLastRelease['vram'] = (Get-Date).AddMinutes(-11)   # cooldown elapsed
$script:gateHoldSince['vram'] = (Get-Date).AddSeconds(-10)     # hold NOT satisfied
Invoke-GateCheck 0
Check ($null -eq $script:gateAnnounce) 'cooldown elapsed but a 10 s hold -> still no announce (both conditions required)'
# cooldown + >=30 s hold -> announces again
$script:gateHoldSince['vram'] = (Get-Date).AddSeconds(-45)
Invoke-GateCheck 0
Check ($script:gateAnnounce -like '*the GPU is busy*') 'after the cooldown + a >=30 s hold it announces again'

# ============================================================================
Write-Host ''
Write-Host 'Section C: stop-aware alerts (#7) + the ntfy channel'
# C1: the marker suppresses the red escalation about a user-created down state
$script:statusOk = $false; $script:status = $null
$script:AlertNtfyTopic = 'w1-ntfy-test'
$script:healthLevel = 'red'; $script:healthWhy = 'server not responding on 8081'
$script:alertLevel = 'red'; $script:alertSince = (Get-Date).AddMinutes(-10); $script:alertLastFire = $null
$script:alertSuppressUntil = $null
$alertFireBefore = Get-EvCount '"alert\.fire"'
$ntfyBefore = $script:NtfyStubCalls
$Ctl['intentionalStop'] = $true
$a1 = Invoke-AlertCheck 0
Check ($null -eq $a1) 'the intentional-stop marker suppresses the red episode (no message)'
Check ($script:NtfyStubCalls -eq $ntfyBefore) 'no ntfy POST while suppressed'
Check ((Get-EvCount '"alert\.fire"') -eq $alertFireBefore) 'no alert.fire event while suppressed'
$h2 = Get-HealthNew
Check ($h2.level -eq 'red' -and @($h2.why)[0] -eq 'server not responding on 8081 (stopped by user)') 'the chip stays red and healthWhy carries " (stopped by user)"'
# C2: a launcher coming up voids the suppression (the server is returning)
$script:alertLastFire = $null
$a2 = Invoke-AlertCheck 1
Check ($a2 -and $a2 -match 'Sustained red') 'a launcher up (count 1) voids the suppression - the episode escalates'
Check ($script:NtfyStubCalls -eq ($ntfyBefore + 1)) 'the ntfy POST fired for the real escalation'
Check ((Get-EvCount '"alert\.fire"') -eq ($alertFireBefore + 1)) 'the alert.fire event recorded the escalation'
# C3: the server UP voids it too (the marker only covers the down state)
$script:statusOk = $true
$script:status = [PSCustomObject]@{ service = 'basalt'; loaded = $true; loading = $false
    machine = [PSCustomObject]@{ ram = [PSCustomObject]@{ used_gib = 30.0; total_gib = 63.8 }
                                 gpu = [PSCustomObject]@{ used_mib = 9800; total_mib = 16303; util_pct = 23 } }
    concurrency = [PSCustomObject]@{ queued = 0 } }
$script:alertLastFire = $null
$a3 = Invoke-AlertCheck 0
Check ($a3 -and $a3 -match 'Sustained') 'the server up + the marker set -> no suppression (the marker covers the down state only)'
# C4: clearing the marker re-arms (the Start/Restart path)
$script:statusOk = $false; $script:status = $null
$script:alertLastFire = $null
$Ctl['intentionalStop'] = $false
$a4 = Invoke-AlertCheck 0
Check ($a4 -and $a4 -match 'Sustained red') 'clearing the marker (Start/Restart) re-arms the escalation'
$h5 = Get-HealthNew
Check (@($h5.why)[0] -eq 'server not responding on 8081') 'the healthWhy suffix disappears with the marker'
# C5: the knob off -> the marker alone never suppresses (pre-Wave-1 shape)
$script:StopAwareAlerts = $false
$script:alertLastFire = $null
$Ctl['intentionalStop'] = $true
$a6 = Invoke-AlertCheck 0
Check ($a6 -and $a6 -match 'Sustained red') 'StopAwareAlerts off: the marker alone never suppresses (the knob gate)'
$script:StopAwareAlerts = $true
$script:alertLastFire = $null
$a7 = Invoke-AlertCheck 0
Check ($null -eq $a7) 'StopAwareAlerts on + the marker: suppressed again (the re-arm)'
$Ctl['intentionalStop'] = $false

# ============================================================================
Write-Host ''
Write-Host 'Section D: the UI consumption (status.ps1) - quiet hours + the cross-layer ntfy pin'
. "$ModDir\logging.ps1"
. "$ModDir\state.ps1"
. "$ModDir\notify.ps1"
# the notify + state dot-sources above re-point the worker-copied knobs at the
# defaults: the mute marker back to the test root (the worker dot-source in B
# reset it to the real LOCALAPPDATA path - a stale mute there would poison
# every later harness run) and the ntfy topic back (state.ps1 re-reads it
# from the reseed, which carries '').
$script:NotifyMuteMarker = "$TestRoot\mute-until.marker"
$script:AlertNtfyTopic = 'w1-ntfy-test'
. "$ModDir\status.ps1"
# stubs: the real Toast/Show-GateWindow live in tray.ps1/gate-window.ps1 (never
# dot-sourced here - the count is the contract)
$script:ToastCalls = 0; $script:ToastTitles = @(); $script:GateAutoOpens = 0
function Toast([string]$title, [string]$text, [string]$kind = 'Info') { $script:ToastCalls++; $script:ToastTitles += $title }
function Show-GateWindow { param([switch]$autoOpen) $script:GateAutoOpens++ }
function New-Snap([string]$burst, [string]$alert, [string]$gateAnnounce) {
    return @{ type = 'snap'; seq = 1; ts = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        statusOk = $true; statusRaw = $null; modeDetected = $null
        samples = @(); gapToday = 0; ramToday = 0; gapEvents = @(); ramEvents = @()
        liveRate = $null; lastDone = $null; expertHit = $null; machineFb = $null; thermal = $null
        engineLog = $null; daily = @()
        gateway = $null; gatewayAccess = $null; gatewayPeers = $null; gatewayAlert = $null; costPower = $null
        gates = @{ ram = $null; vram = $null; disk = $null }
        serveTreeCount = 0; launcherCount = 0
        health = 'green'; healthWhy = ''; burst = $burst; alert = $alert; gateAnnounce = $gateAnnounce }
}
$script:health = 'green'
# D1: LOUD - every edge toasts + the window auto-opens
$script:state.notifications.quietHours.enabled = $false
Update-FromSnapshot (New-Snap 'B' 'A' 'G')
Check ($script:ToastCalls -eq 3 -and ($script:ToastTitles -join ',') -eq 'Engine gaps,Basalt alert,Load held') 'loud: the burst + alert + gate-announce toasts all fire (exact titles/order)'
Check ($script:GateAutoOpens -eq 1) 'loud: the gate window auto-opens once per announce edge'
# D2: QUIET - a window that always covers now (same-day or wrap) suppresses all
$inv = [System.Globalization.CultureInfo]::InvariantCulture
$qNow = Get-Date
if ($qNow.TimeOfDay -lt [timespan]::FromHours(12)) {
    $script:state.notifications.quietHours.start = '22:00'
    $script:state.notifications.quietHours.end   = $qNow.AddHours(1).ToString('HH:mm', $inv)
} else {
    $script:state.notifications.quietHours.start = $qNow.AddHours(-1).ToString('HH:mm', $inv)
    $script:state.notifications.quietHours.end   = '08:00'
}
$script:state.notifications.quietHours.enabled = $true
Check (Test-NotifyQuiet) 'the state window covers now -> Test-NotifyQuiet true'
$script:ToastCalls = 0; $script:ToastTitles = @(); $script:GateAutoOpens = 0
Update-FromSnapshot (New-Snap 'B' 'A' 'G')
Check ($script:ToastCalls -eq 0 -and $script:GateAutoOpens -eq 0) 'quiet: every local toast + the auto-open are suppressed'
# D3: the MIDNIGHT WRAP window suppresses too (deterministic at any wall clock:
# a wrapping window constructed to cover now)
if ($qNow.TimeOfDay -lt [timespan]::FromHours(12)) {
    $qs = '22:00'; $qe = $qNow.AddHours(1).ToString('HH:mm', $inv)
} else {
    $qs = $qNow.AddHours(-1).ToString('HH:mm', $inv); $qe = '08:00'
}
$script:state.notifications.quietHours.start = $qs
$script:state.notifications.quietHours.end   = $qe
$tsS = Parse-NotifyTime $qs; $tsE = Parse-NotifyTime $qe
Check ($tsS -gt $tsE) 'the D3 window wraps midnight by construction (start > end)'
Check (Test-NotifyQuiet) '...and Test-NotifyQuiet honours it (the wrap covers now)'
$script:ToastCalls = 0; $script:ToastTitles = @(); $script:GateAutoOpens = 0
Update-FromSnapshot (New-Snap 'B' 'A' 'G')
Check ($script:ToastCalls -eq 0 -and $script:GateAutoOpens -eq 0) 'quiet (midnight-wrap window): toasts + auto-open suppressed'
# D4: the cross-layer pin - the worker alert FIRES during quiet (ntfy counts)
# while the UI toast is suppressed
$script:state.notifications.quietHours.enabled = $false
Set-NotifyMute 60 | Out-Null
$script:AlertNtfyTopic = 'w1-ntfy-test'   # (re-set defensively; the D header already did)
$script:statusOk = $false; $script:status = $null
$script:healthLevel = 'red'
$script:alertLevel = 'red'; $script:alertSince = (Get-Date).AddMinutes(-10); $script:alertLastFire = $null; $script:alertSuppressUntil = $null
$ntfyBeforeD = $script:NtfyStubCalls
$alertMsg = Invoke-AlertCheck 0
Check ($alertMsg -and $alertMsg -match 'Sustained red') 'quiet hours do NOT touch the worker: the alert still fires'
Check ($script:NtfyStubCalls -eq ($ntfyBeforeD + 1)) '...and the ntfy POST still counts (a remote alert is for the phone, not the room)'
$script:ToastCalls = 0; $script:GateAutoOpens = 0
Update-FromSnapshot (New-Snap $null $alertMsg $null)
Check ($script:ToastCalls -eq 0) 'the fired alert reaches the UI during quiet -> the local toast is suppressed'
Set-NotifyMute 0 | Out-Null
# D5: loud again after the mute clears
$script:ToastCalls = 0; $script:ToastTitles = @()
Update-FromSnapshot (New-Snap $null $alertMsg $null)
Check ($script:ToastCalls -eq 1 -and ($script:ToastTitles -join ',') -eq 'Basalt alert') 'loud again: the alert toast fires'

# ============================================================================
Write-Host ''
Write-Host 'Section E: state schema v4 -> v7 (fixture copies)'
# E1: a v4 file (no notifications/voice) migrates with defaults
@{ mode = 'basalt'; modeSince = $null; schemaVersion = 4
   strataProfile = 'balanced-256k'; basaltAliasHolder = ''; lastActiveModel = ''; alertNtfyTopic = ''
   dashboardGeom = $null
   costCompare = [PSCustomObject]@{ selectedModel = ''; kwhRateEur = 0.34; fxUsdEur = 0.85; dailyTokensM = 20.0 }
   engine = [PSCustomObject]@{ installed = $null; latest = $null; notified = $null; url = $null; lastRemindAt = $null } } |
    ConvertTo-Json -Depth 6 | Set-Content -Path $StateFile
$stV4 = Load-State
Check ($stV4.schemaVersion -eq 7) 'a v4 file migrates to schemaVersion 7'
Check ($null -ne $stV4.notifications -and $stV4.notifications.gateMinHoldSec -eq 30 -and $stV4.notifications.gateCooldownMin -eq 10 -and $stV4.notifications.stopAwareAlerts -eq $true) 'the migration adds the notifications block with defaults'
Check ($stV4.notifications.quietHours.enabled -eq $false -and $stV4.notifications.quietHours.start -eq '22:00' -and $stV4.notifications.quietHours.end -eq '08:00') 'the migration adds quietHours with defaults'
Check ($null -eq $stV4.notifications.stoppedAtUser -and $null -eq $stV4.notifications.scheduledStart) 'stoppedAtUser/scheduledStart reseed as null'
Check ($stV4.voice.hotkey.enabled -eq $true -and $stV4.voice.hotkey.vk -eq 112 -and $stV4.voice.hotkey.modifiers -eq 'Ctrl') 'the migration adds voice.hotkey (vk 112 = 0x70 = F1, Ctrl)'
Check ($stV4.voice.PSObject.Properties['confirmActions'] -and $stV4.voice.confirmActions -eq $false) 'the migration adds voice.confirmActions (v7, audit P4 - OFF by default)'
Check ($null -ne $stV4.suspend -and $stV4.suspend.active -eq $false -and $stV4.suspend.engineWasUp -eq $false -and $null -eq $stV4.suspend.reclaimedGiB) 'the migration adds the suspend block with defaults (v6, 2026-12-29)'
Check ((@(Test-StateSchema $stV4)).Count -eq 0) 'the migrated v4 state passes schema validation'
Check ($stV4.mode -eq 'basalt' -and $stV4.strataProfile -eq 'balanced-256k') 'the migration preserves existing values'
# E2: a partial notifications block completes (the engine.lastRemindAt pattern)
$partial = [PSCustomObject]@{ mode = 'basalt'; schemaVersion = 4
    notifications = [PSCustomObject]@{ gateMinHoldSec = 45 }
    voice = [PSCustomObject]@{ hotkey = [PSCustomObject]@{ enabled = $true } } }
Migrate-State $partial
Check ($partial.notifications.gateMinHoldSec -eq 45) 'a partial block keeps its present value'
Check ($partial.notifications.gateCooldownMin -eq 10 -and $partial.notifications.stopAwareAlerts -eq $true -and $partial.notifications.quietHours.start -eq '22:00') 'the missing nested keys complete with defaults'
Check ($partial.voice.hotkey.vk -eq 112 -and $partial.voice.hotkey.modifiers -eq 'Ctrl') 'the partial voice block completes'
Check ($partial.voice.PSObject.Properties['confirmActions'] -and $partial.voice.confirmActions -eq $false) 'the partial voice block completes with confirmActions (v7)'
Check ((@(Test-StateSchema $partial)).Count -eq 0) 'the completed partial state passes schema validation'
# E3: wrong types are rejected (the .bad + reseed path)
$sBad1 = [PSCustomObject]@{ mode = 'basalt'; notifications = [PSCustomObject]@{ quietHours = [PSCustomObject]@{ enabled = 'yes' } } }
Check ((@(Test-StateSchema $sBad1) | Where-Object { $_ -match 'quietHours\.enabled' }).Count -ge 1) 'quietHours.enabled as a string is rejected'
$sBad2 = [PSCustomObject]@{ mode = 'basalt'; notifications = 'not-an-object' }
Check ((@(Test-StateSchema $sBad2) | Where-Object { $_ -match '^notifications must be' }).Count -ge 1) 'notifications as a string is rejected'
$sBad3 = [PSCustomObject]@{ mode = 'basalt'; notifications = [PSCustomObject]@{ gateMinHoldSec = 'abc' } }
Check ((@(Test-StateSchema $sBad3) | Where-Object { $_ -match 'gateMinHoldSec' }).Count -ge 1) 'gateMinHoldSec as a string is rejected'
$sBad4 = [PSCustomObject]@{ mode = 'basalt'; voice = [PSCustomObject]@{ hotkey = [PSCustomObject]@{ vk = 'F1' } } }
Check ((@(Test-StateSchema $sBad4) | Where-Object { $_ -match 'voice\.hotkey\.vk' }).Count -ge 1) 'voice.hotkey.vk as a string is rejected'
$sBad7 = [PSCustomObject]@{ mode = 'basalt'; voice = [PSCustomObject]@{ confirmActions = 'yes' } }
Check ((@(Test-StateSchema $sBad7) | Where-Object { $_ -match 'voice\.confirmActions' }).Count -ge 1) 'voice.confirmActions as a string is rejected (v7)'
$sBad5 = [PSCustomObject]@{ mode = 'basalt'; notifications = [PSCustomObject]@{ stoppedAtUser = 42; scheduledStart = 42 } }
Check ((@(Test-StateSchema $sBad5)).Count -ge 2) 'stoppedAtUser/scheduledStart as numbers are rejected'
$sBad6 = [PSCustomObject]@{ mode = 'basalt'; notifications = [PSCustomObject]@{ scheduledStart = [PSCustomObject]@{ date = 42; time = '07:00' } } }
Check ((@(Test-StateSchema $sBad6) | Where-Object { $_ -match 'scheduledStart\.date' }).Count -ge 1) 'scheduledStart.date as a number is rejected'
# a DateTime (the PS7 ConvertFrom-Json ISO-8601 lesson) is ACCEPTED
$sOkDt = [PSCustomObject]@{ mode = 'basalt'; notifications = [PSCustomObject]@{ stoppedAtUser = [datetime]'2026-12-28 21:24:00'; scheduledStart = [PSCustomObject]@{ date = [datetime]'2026-12-29'; time = '07:00' } } }
Check ((@(Test-StateSchema $sOkDt)).Count -eq 0) 'a DateTime in stoppedAtUser/scheduledStart.date passes (the lastRemindAt lesson)'
# E4: the corrupt-file reseed carries the current blocks
'{"mode": 42}' | Set-Content -Path $StateFile -NoNewline
$stReseed = Load-State
Check ($stReseed.schemaVersion -eq 7 -and $null -ne $stReseed.notifications -and $null -ne $stReseed.voice -and $null -ne $stReseed.suspend -and $stReseed.voice.confirmActions -eq $false) 'the reseed carries schemaVersion 7 + the notifications/voice/suspend blocks + the confirm knob'
Check ((Get-ChildItem "$StateFile.bad-*" -ErrorAction SilentlyContinue).Count -ge 1) 'the schema-invalid content was kept as a .bad copy'
# E5: the policy bridge - Get-NotifyPolicy over the migrated state
$polMig = Get-NotifyPolicy $stReseed
Check ($polMig.gateMinHoldSec -eq 30.0 -and $polMig.quietEnabled -eq $false -and $polMig.stopAwareAlerts -eq $true) 'Get-NotifyPolicy over a fresh reseed -> the defaults'

# ============================================================================
Write-Host ''
Write-Host 'Section F: source contracts (tray / timers / worker-host / entry)'
$traySrc    = Get-Content (Join-Path $ModDir 'tray.ps1') -Raw
$timersSrc  = Get-Content (Join-Path $ModDir 'timers.ps1') -Raw
$whSrc      = Get-Content (Join-Path $ModDir 'worker-host.ps1') -Raw
$statusSrc  = Get-Content (Join-Path $ModDir 'status.ps1') -Raw
$workerSrc  = Get-Content (Join-Path $ModDir 'worker.ps1') -Raw
$entrySrc   = Get-Content (Join-Path $repoRoot 'basalt-companion.ps1') -Raw
Check ($traySrc.Contains('Set-IntentionalStop $true')) 'the tray Stop handler sets the intentional-stop marker'
Check ($traySrc.Contains('Set-IntentionalStop $false')) 'the tray Start/Restart handlers clear it'
Check ($traySrc.Contains('miQuiet') -and $traySrc.Contains('miMute') -and $traySrc.Contains('miSchedStart')) 'the tray carries the quiet-hours + mute + schedule-start items'
Check ($traySrc.Contains('Show-QuietHoursSettings') -and $traySrc.Contains('ShowUpDown') -and $traySrc.Contains("CustomFormat = 'HH:mm'")) 'the quiet-hours settings form uses HH:mm time selectors'
Check ($traySrc.Contains('Show-ScheduleStartDialog') -and $traySrc.Contains('scheduledStart')) 'the schedule dialog writes notifications.scheduledStart'
Check ($traySrc.Contains('Set-NotifyMute 60')) 'the one-shot mute writes the marker'
Check ($timersSrc.Contains("intentionalStop")) 'the poll tick mirrors the intentional-stop marker to the Ctl'
Check ($timersSrc.Contains('Set-IntentionalStop $false') -and $timersSrc.Contains('self-heal')) 'the poll tick self-heals the marker when the server comes back'
Check ($timersSrc.Contains('server.scheduled-start') -and $timersSrc.Contains('Invoke-StartServer')) 'the poll tick fires the scheduled start once (server.scheduled-start)'
Check ([regex]::Matches($timersSrc, 'Test-NotifyQuiet').Count -ge 2) 'the timers toast sites consult the notify policy (>= 2 sites)'
Check ([regex]::Matches($statusSrc, 'Test-NotifyQuiet').Count -ge 3) 'the status announce/burst/alert sites consult the notify policy (>= 3 sites)'
Check ($whSrc.Contains('GateMinHoldSec') -and $whSrc.Contains('GateCooldownMin') -and $whSrc.Contains('StopAwareAlerts') -and $whSrc.Contains('QuietHours') -and $whSrc.Contains('Get-NotifyPolicy')) 'worker-host forwards the four notification keys'
Check ($workerSrc.Contains('. "$ModulesDir\notify.ps1"')) 'the worker dot-sources notify.ps1'
Check ($workerSrc.Contains('Test-GateAnnounce') -and $workerSrc.Contains('Test-IntentionalStop')) 'the worker uses the pure damper + the stop-aware marker'
$iNotify = $entrySrc.IndexOf('. "$PSScriptRoot\modules\notify.ps1"')
$iStatus = $entrySrc.IndexOf('. "$PSScriptRoot\modules\status.ps1"')
$iTray   = $entrySrc.IndexOf('. "$PSScriptRoot\modules\tray.ps1"')
$iTimers = $entrySrc.IndexOf('. "$PSScriptRoot\modules\timers.ps1"')
Check ($iNotify -ge 0 -and $iNotify -lt $iStatus -and $iNotify -lt $iTray -and $iNotify -lt $iTimers) 'the entry dot-sources notify.ps1 before its consumers (status/tray/timers)'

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
