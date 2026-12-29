# handoff.ps1 - Basalt <-> Strata handoff runner (launched hidden by the companion, or by hand)
# One model server fits this machine at a time, so a handoff is:
#   drain -> stop the current backend -> wait for RAM/VRAM/port to free
#   -> start the other backend -> verify -> write a result JSON.
# Result file: <repo>\handoff-result.json   Progress log: <repo>\handoff.log
# (the paths resolve from the single config source - audit P1, 2026-12-29)
# Exit code is always 0 by default; the result file carries the truth. The
# -ExitCode switch (audit P6, 2026-12-29) makes the PROCESS exit code honest
# too: 0 on ok, 1 on ok=false (rolledBack results included - the rollback is
# an annotation, the handoff still failed). The companion never reads the
# code (it polls handoff-result.json), so the default is untouched for it.
# M8 (2026-12-13 wave 5): the runner writes tagged MILESTONE lines to handoff.log at
# every phase boundary and mirrors the milestone list into the result JSON; with
# -Corr <guid> (the companion's handoff episode id) each milestone is also a
# handoff.milestone event in events.jsonl. A hidden progress pump writes PROGRESS
# lines every 60 s during the blocking engine loads (Strata cold load 15-20 min),
# so the companion's op-watch shows liveness + elapsed instead of a frozen log tail.
#
# Strata side facts this script relies on (verified 2026-12-08 against control 0.1.75.2):
#  - saved profiles live in %APPDATA%\Strata\profiles\<name>.json ({id, schema_version, source_config, overrides})
#  - `strata profile create <name> --from-config <run-config>` registers one; `profile use-config` re-points it
#  - `runtime start --wait N` blocks through loading->ready (ceiling 1800 s); this pack records engine_ready_s=1008
#  - `runtime stop` drains; `runtime verify` rechecks the API + one-token generation
#  - server.py answers config `aliases` (#297) so pinned clients keep resolving their model IDs
param(
    [Parameter(Mandatory)][ValidateSet('ToStrata', 'ToBasalt', 'RestartStrata', 'SwitchProfile')][string]$Direction,
    [switch]$LeaveDown,          # ToBasalt: stop Strata but do NOT start Basalt back
    [switch]$GenerateOnly,       # ToStrata: write the handoff config/profile, touch no servers
    [string]$BaseConfig,         # Strata base run config to serve ($LaunchDir\<stem>.json; default balanced-256k)
    [string]$FromProfile,        # SwitchProfile: saved profile running now (drain/stop target + rollback)
    [string]$Corr,               # M8: correlation GUID from the companion's handoff.start event;
                                 # '' on manual runs - milestones then live in handoff.log only
    [switch]$ExitCode            # P6: make the PROCESS exit code honest (0 on ok, 1 on
                                 # ok=false); default off keeps "exit code always 0"
)

$ErrorActionPreference = 'Continue'

# Audit P1 (2026-12-29): the machine paths resolve from the single config
# source (modules\paths.ps1 + companion.config.json). A missing module or
# config degrades to $PSScriptRoot-relative derivation - no literal is
# re-declared here.
if (Test-Path -LiteralPath "$PSScriptRoot\modules\paths.ps1") {
    try { . "$PSScriptRoot\modules\paths.ps1"; Initialize-CompanionPaths | Out-Null } catch { }
}
$StrataHome   = if ($script:StrataHome) { [string]$script:StrataHome } else { Join-Path $env:LOCALAPPDATA 'Strata' }
$StrataCmd    = "$StrataHome\terminal\current\bin\strata.cmd"
$LaunchDir    = if ($script:StrataLaunchDir) { [string]$script:StrataLaunchDir } else { Join-Path $StrataHome 'launch' }
# The base run config decides the handoff's profile names: <stem>-handoff.{json,.engine.log}.
# The companion passes -BaseConfig for the Strata model the tray's Models menu selected;
# the default is the surviving balanced-256k base (iq3_s-256k retired 2026-12-21, 7592bd8 -
# this manual-run default was a leftover of that wave; the old base file no longer exists).
if (-not $BaseConfig) { $BaseConfig = "$LaunchDir\balanced-256k.json" }
$baseStem     = [System.IO.Path]::GetFileNameWithoutExtension($BaseConfig)
$BaseCfgFile  = $BaseConfig
$HoCfgFile    = "$LaunchDir\$baseStem-handoff.json"
$HoProfile    = "$baseStem-handoff"                  # saved-profile name in %APPDATA%\Strata\profiles
$HoEngineLog  = "$LaunchDir\$baseStem-handoff.engine.log"
$HoResult     = if ($script:HoResultFile) { [string]$script:HoResultFile } else { Join-Path $PSScriptRoot 'handoff-result.json' }
$HoLog        = if ($script:HoLogFile)    { [string]$script:HoLogFile }    else { Join-Path $PSScriptRoot 'handoff.log' }
$BasaltDir    = if ($script:BasaltDir)    { [string]$script:BasaltDir }    else { Split-Path -Parent $PSScriptRoot }
$OpenCodeJson = if ($script:OpenCodeJson) { [string]$script:OpenCodeJson } else { Join-Path $env:USERPROFILE '.config\opencode\opencode.jsonc' }
$StrataPort   = 8081                                  # handoff: Strata takes Basalt's port so pinned clients survive
$PwshExe      = if ($script:PwshExe) { [string]$script:PwshExe } else { try { (Get-Process -Id $PID).Path } catch { 'pwsh.exe' } }
$StartWaitS   = 1500                                  # runtime start budget (ceiling 1800; recorded ready ~1008 s cold)

function HLog([string]$m) {
    try { ("[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m) | Add-Content -Path $HoLog -Encoding UTF8 } catch {}
}
function Finish([bool]$ok, [string]$mode, [string]$message, [bool]$rolledBack = $false) {
    $obj = [ordered]@{ ok = $ok; mode = $mode; message = $message; rolledBack = $rolledBack; direction = $Direction; profile = $HoProfile; base = $baseStem; at = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'); milestones = @($script:hoMilestones.ToArray()) }
    try { [System.IO.File]::WriteAllText($HoResult, ($obj | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false))) } catch {}
    Stop-ProgressPump
    HLog "FINISH ok=$ok mode=$mode rolledBack=$rolledBack :: $message"
    # P6 (audit, 2026-12-29): -ExitCode makes the process exit code tell the
    # same truth the result file does. Default stays 0 for every caller that
    # polls handoff-result.json (the companion) or expects the old contract.
    if ($ExitCode) { if ($ok) { exit 0 } else { exit 1 } }
    exit 0
}
function Parse-JsonOrNone([string]$text) {
    try { return ($text | ConvertFrom-Json) } catch { return $null }
}
function Parse-JsonLine([string[]]$lines) {
    # Some subcommands (runtime restart) print --output json without a --json alias:
    # human lines may surround it; the first line that parses wins.
    foreach ($l in $lines) { $j = Parse-JsonOrNone $l; if ($j) { return $j } }
    return $null
}

# ---------- M8 milestone telemetry (2026-12-13 wave 5) ----------
# Tagged MILESTONE lines in handoff.log (the companion's Get-HoPhase turns them into
# the op-watch surfaces: tray tooltip, menu header, web opInfo) + mirrored into
# handoff-result.json by Finish ("the result file carries the truth"). When the
# companion passed -Corr, every milestone is ALSO a handoff.milestone event in
# events.jsonl under that correlation GUID - the episode is then traceable end to
# end. No new channel: the companion already tails both files. The progress pump
# gives liveness during the blocking `runtime start --wait` black box (Strata cold
# load 15-20 min): a hidden sibling writes PROGRESS lines every 60 s until stopped.
$Dir = if ($script:CompanionDir) { [string]$script:CompanionDir } else { $PSScriptRoot }
if (Test-Path "$PSScriptRoot\modules\events.ps1") { . "$PSScriptRoot\modules\events.ps1" }
$script:hoT0 = Get-Date
$script:hoMilestones = New-Object System.Collections.Generic.List[object]
function Mark-Milestone([string]$name) {
    $el = [int]((Get-Date) - $script:hoT0).TotalSeconds
    $script:hoMilestones.Add([pscustomobject]@{ name = $name; elapsedS = $el })
    HLog "MILESTONE $name (+${el}s)"
    if ($Corr) { try { Write-Event 'runner' 'handoff.milestone' @{ name = $name; elapsedS = $el; direction = $Direction } $Corr } catch {} }
}
$script:pumpFile = "$HoLog.pump"
function Start-ProgressPump([string]$what, [int]$budgetS) {
    Remove-Item $script:pumpFile -ErrorAction SilentlyContinue
    Set-Content -Path $script:pumpFile -Value '1' -Encoding UTF8
    $inner = "`$t0 = Get-Date; while ((Test-Path '$script:pumpFile') -and (((Get-Date) - `$t0).TotalSeconds -lt $budgetS)) { Start-Sleep -Seconds 60; if (-not (Test-Path '$script:pumpFile')) { break }; ('[{0}] PROGRESS {1} elapsed={2}s' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), '$what', [int]((Get-Date) - `$t0).TotalSeconds) | Add-Content -Path '$HoLog' -Encoding UTF8 }"
    try { Start-Process -FilePath $PwshExe -ArgumentList '-NoProfile', '-Command', $inner -WindowStyle Hidden } catch { }
}
function Stop-ProgressPump { Remove-Item $script:pumpFile -ErrorAction SilentlyContinue }

# ---------- process trees ----------
# The launcher loop (run-basalt.ps1) restarts the serve tree with backoff; during a handoff it
# must be ended first or Basalt resurrects mid-switch and fights Strata for RAM/VRAM/port.
function Get-LauncherRoots {
    @(Get-CimInstance Win32_Process -Filter "Name='pwsh.exe' OR Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match 'run-basalt\.ps1' })
}
function Get-BasaltRoots {
    $procs = Get-CimInstance Win32_Process -Filter "Name='basalt.exe' OR Name='python.exe' OR Name='pythonw.exe'" -ErrorAction SilentlyContinue
    $chain = @($procs | Where-Object {
        ($_.Name -eq 'basalt.exe' -and ($_.CommandLine -match '\sserve(\s|$)' -or $_.CommandLine -match '--serve')) -or
        ($_.Name -match '^pythonw?\.exe$' -and $_.CommandLine -match 'serve\.server' -and $_.CommandLine -notmatch '--engine\s+strata')
    })
    @($chain | Where-Object { $mine = $_.ProcessId; -not ($chain | Where-Object { $_.ParentProcessId -eq $mine }) })
}
function Get-StrataRoots {
    # The owned server runs as "python -m serve.server --engine strata ..." (runtime.py
    # L1083); its owner-host supervisor ("python -m strata_control.runtime --host ...")
    # is the parent and would otherwise resurrect what we kill. taskkill /T on either
    # covers the rest (strata.exe / strata-vision.exe are children of the server).
    $procs = Get-CimInstance Win32_Process -Filter "Name='python.exe'" -ErrorAction SilentlyContinue
    @($procs | Where-Object {
        ($_.CommandLine -match 'serve\.server' -and $_.CommandLine -match '--engine\s+strata') -or
        ($_.CommandLine -match 'strata_control\.runtime' -and $_.CommandLine -match '--host')
    })
}
function Stop-Tree($roots) {
    foreach ($r in @($roots)) {
        HLog "killing pid $($r.ProcessId) ($($r.Name))"
        & taskkill.exe /T /F /PID $r.ProcessId 2>$null | Out-Null
    }
}
function Test-PortListener([int]$port) {
    @(Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue).Count -gt 0
}

# ---------- memory / port watchers ----------
function Get-VramUsedMiB {
    try { return [double]((& nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits | Select-Object -First 1).Trim()) }
    catch { return -1.0 }
}
function Get-FreeRamGiB {
    try { return ((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1MB) } catch { return -1.0 }
}
function Wait-MemFree([string]$why) {
    # Strata wants ~14 GiB VRAM and ~32 GiB RAM; give the dying tree a moment to hand the GPU back.
    $deadline = (Get-Date).AddSeconds(90)
    while ((Get-Date) -lt $deadline) {
        $v = Get-VramUsedMiB; $f = Get-FreeRamGiB
        if ($v -ge 0 -and $v -le 2500 -and $f -ge 20) { HLog "memory free ($why): vram=$v MiB, ram free=$([math]::Round($f,1)) GiB"; return $true }
        Start-Sleep -Seconds 5
    }
    HLog "memory-free timeout ($why): vram=$(Get-VramUsedMiB) MiB, ram free=$([math]::Round((Get-FreeRamGiB),1)) GiB - continuing anyway"
    return $false
}
function Wait-PortFree([int]$port, [string]$why) {
    $deadline = (Get-Date).AddSeconds(60)
    while ((Get-Date) -lt $deadline) {
        if (-not (Test-PortListener $port)) { HLog "port $port free ($why)"; return $true }
        Start-Sleep -Seconds 2
    }
    HLog "port $port still has a listener ($why) - continuing anyway"
    return $false
}

# ---------- handoff run config + saved profile ----------
function Get-Aliases {
    $set = New-Object System.Collections.Generic.List[string]
    try {
        $m = Invoke-RestMethod 'http://127.0.0.1:8081/v1/models' -TimeoutSec 5
        foreach ($x in $m.data) { if ($x.id) { $set.Add([string]$x.id) } }
    } catch { HLog "basalt /v1/models unavailable for aliases: $($_.Exception.Message)" }
    try {
        foreach ($mm in ([regex]'"modelID"\s*:\s*"([^"]+)"').Matches((Get-Content $OpenCodeJson -Raw))) { $set.Add($mm.Groups[1].Value) }
    } catch { HLog "opencode.jsonc unreadable for aliases: $($_.Exception.Message)" }
    return $set
}
function Write-HandoffConfig {
    if (-not (Test-Path $BaseCfgFile)) { Finish $false 'basalt' "base config missing: $BaseCfgFile" }
    $base = Get-Content $BaseCfgFile -Raw | ConvertFrom-Json
    $base.port = $StrataPort
    $base.log = $HoEngineLog
    $aliases = @(Get-Aliases | Where-Object { $_ -and $_ -ne $base.model_name } | Select-Object -Unique)
    $base | Add-Member -NotePropertyName aliases -NotePropertyValue $aliases -Force
    $json = $base | ConvertTo-Json -Depth 12
    # UTF-8 no BOM - same lesson as basalt_config.json (Strata reads utf-8-sig, but keep it clean)
    [System.IO.File]::WriteAllText($HoCfgFile, $json, (New-Object System.Text.UTF8Encoding($false)))
    HLog "handoff run config written: $HoCfgFile (port $StrataPort, log $HoEngineLog, aliases: $($aliases -join ', '))"
}
function Ensure-HandoffProfile {
    # Saved profile = pointer {id, schema_version, source_config, overrides} in %APPDATA%\Strata\profiles.
    # Regenerate every handoff so config drift (aliases, log, port) can never accumulate.
    $show = & $StrataCmd profile show $HoProfile --json --quiet 2>&1 | Out-String
    if ($LASTEXITCODE -eq 0) {
        $r = Run-Strata @('profile', 'use-config', $HoProfile, '--from-config', $HoCfgFile, '--json', '--quiet')
        if ($r.code -ne 0) { Finish $false 'basalt' "profile use-config failed (exit $($r.code)): $(($r.out -split "`r?`n" | Select-Object -First 2) -join ' ')" }
        HLog "saved profile re-pointed: $HoProfile -> $HoCfgFile"
    } else {
        $r = Run-Strata @('profile', 'create', $HoProfile, '--from-config', $HoCfgFile, '--json', '--quiet')
        if ($r.code -ne 0) { Finish $false 'basalt' "profile create failed (exit $($r.code)): $(($r.out -split "`r?`n" | Select-Object -First 2) -join ' ')" }
        HLog "saved profile created: $HoProfile -> $HoCfgFile"
    }
}

# ---------- strata helpers ----------
function Run-Strata([string[]]$strataArgs) {
    HLog "strata: $($strataArgs -join ' ')"
    $out = & $StrataCmd @strataArgs 2>&1 | Out-String
    $code = $LASTEXITCODE
    HLog "strata exit=$code :: $((($out -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -First 3) -join ' | ')"
    return @{ code = $code; out = $out }
}
function Wait-StrataHealthy([int]$budgetS) {
    $deadline = (Get-Date).AddSeconds($budgetS)
    while ((Get-Date) -lt $deadline) {
        try {
            $h = Invoke-RestMethod "http://127.0.0.1:$StrataPort/health" -TimeoutSec 3
            if ($h.loaded) { HLog "strata healthy: $($h.model)"; return $true }
        } catch {}
        Start-Sleep -Seconds 5
    }
    return $false
}

# ---------- basalt helpers ----------
function Test-BasaltUp {
    try { return (Invoke-RestMethod 'http://127.0.0.1:8081/v1/status' -TimeoutSec 3) } catch { return $null }
}
function Drain-Basalt {
    $deadline = (Get-Date).AddSeconds(120)
    while ((Get-Date) -lt $deadline) {
        $s = Test-BasaltUp
        if (-not $s) { HLog 'drain: basalt not answering - treating as idle'; return }
        $q = 0; if ($s.concurrency) { $q = [int]$s.concurrency.queued }
        if ($s.activity.in_flight -eq 0 -and $q -eq 0) { HLog 'drain: basalt idle'; return }
        HLog "drain: waiting (in_flight=$($s.activity.in_flight) queued=$q)"
        Start-Sleep -Seconds 3
    }
    HLog 'drain: 120 s budget exhausted - proceeding anyway'
}
function Start-BasaltLauncher {
    HLog 'starting run-basalt.ps1 detached'
    Start-Process -FilePath $PwshExe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "$BasaltDir\run-basalt.ps1") -WindowStyle Hidden
}
function Wait-BasaltLoaded([int]$budgetS) {
    $deadline = (Get-Date).AddSeconds($budgetS)
    while ((Get-Date) -lt $deadline) {
        $s = Test-BasaltUp
        if ($s -and $s.loaded) { HLog "basalt loaded: $($s.model) on $($s.engine)"; return $true }
        Start-Sleep -Seconds 5
    }
    return $false
}

# ---------- main ----------
HLog "=== handoff $Direction (pid $PID) ==="
if (-not (Test-Path $StrataCmd)) { Finish $false 'basalt' "strata CLI not found at $StrataCmd" }

if ($Direction -eq 'ToStrata') {
    Write-HandoffConfig
    Ensure-HandoffProfile
    if ($GenerateOnly) { Finish $true 'basalt' "handoff config + profile generated (no servers touched)" }

    Mark-Milestone 'draining'
    Drain-Basalt
    Mark-Milestone 'drained'
    # End the launcher loop FIRST, then the serve tree - otherwise the loop resurrects Basalt
    # mid-handoff and fights Strata for RAM/VRAM/port 8081.
    $launchers = @(Get-LauncherRoots)
    if ($launchers.Count -gt 0) { HLog "ending launcher loop(s): $(($launchers | ForEach-Object { $_.ProcessId }) -join ', ')"; Stop-Tree $launchers }
    $roots = @(Get-BasaltRoots)
    if ($roots.Count -gt 0) { Stop-Tree $roots } else { HLog 'no basalt serve tree to stop' }
    # Safety: a Strata instance from an earlier handoff must not fight for RAM/VRAM/port 8081.
    $sRoots = @(Get-StrataRoots)
    if ($sRoots.Count -gt 0) { HLog 'safety: a Strata instance is still up - stopping it before the handoff'; Stop-Tree $sRoots }
    Mark-Milestone 'basalt-stopped'
    if (Wait-MemFree 'after basalt stop') { Mark-Milestone 'mem-free' }
    if (Wait-PortFree $StrataPort 'after basalt stop') { Mark-Milestone 'port-free' }

    Mark-Milestone 'strata-start'
    Start-ProgressPump 'strata engine load' $StartWaitS
    $r = Run-Strata @('runtime', 'start', '--profile', $HoProfile, '--wait', "$StartWaitS", '--json', '--quiet')
    $j = Parse-JsonOrNone $r.out
    $state = if ($j) { [string]$j.state } else { '' }
    if ($r.code -ne 0 -or $state -ne 'ready') {
        HLog "strata start not ready (exit $($r.code), state '$state') - rolling back to basalt"
        Start-BasaltLauncher
        Finish $false 'basalt' "strata start failed (exit $($r.code), state '$state'); basalt restarted as rollback" $true
    }
    Mark-Milestone 'strata-ready'
    Stop-ProgressPump
    if (-not (Wait-StrataHealthy 120)) {
        HLog 'strata did not answer /health loaded - rolling back to basalt'
        Run-Strata @('runtime', 'stop', '--profile', $HoProfile, '--wait', '60', '--json', '--quiet') | Out-Null
        Stop-Tree @(Get-StrataRoots)
        Wait-MemFree 'after strata rollback stop' | Out-Null
        Wait-PortFree $StrataPort 'after strata rollback stop' | Out-Null
        Start-BasaltLauncher
        Finish $false 'basalt' 'strata never became healthy; basalt restarted as rollback' $true
    }
    Mark-Milestone 'strata-healthy'
    # Soft check: one-token generation. A failure here does not roll back - /health loaded is authoritative.
    $v = Run-Strata @('runtime', 'verify', '--profile', $HoProfile, '--wait', '120', '--json', '--quiet')
    $vj = Parse-JsonOrNone $v.out
    $verifyTxt = if ($v.code -eq 0) { 'generation verified' } else { "verify warned (exit $($v.code)) - check $HoEngineLog" }
    Mark-Milestone 'done'
    Finish $true 'strata' "Strata $baseStem serving on port $StrataPort (profile $HoProfile); clients keep using 8081 via aliases; $verifyTxt"
}
elseif ($Direction -eq 'RestartStrata') {
    # Drain and rerun the owned Strata instance - no backend switch (the "Restart server"
    # menu action while a handoff is active). runtime restart takes --output json but no
    # --json/--quiet aliases, so scan the lines for the JSON result.
    # Regenerate the handoff config + profile from the base first, so edits made to the
    # base (KV tuning, model swap) apply to this restart instead of being stale.
    Write-HandoffConfig
    Ensure-HandoffProfile
    Mark-Milestone 'restart-start'
    Start-ProgressPump 'strata restart' $StartWaitS
    $r = Run-Strata @('runtime', 'restart', '--profile', $HoProfile, '--wait', "$StartWaitS", '--output', 'json')
    $j = Parse-JsonLine (($r.out -split "`r?`n") | Where-Object { $_.Trim() })
    $state = if ($j) { [string]$j.state } else { '' }
    if ($r.code -ne 0 -or $state -ne 'ready') {
        Finish $false 'strata' "strata restart failed (exit $($r.code), state '$state') - look at $HoEngineLog"
    }
    Mark-Milestone 'strata-ready'
    Stop-ProgressPump
    if (-not (Wait-StrataHealthy 120)) {
        Finish $false 'strata' 'strata restarted but /health never answered loaded - check the engine log'
    }
    Mark-Milestone 'strata-healthy'
    Mark-Milestone 'done'
    Finish $true 'strata' 'Strata restarted (drained + reloaded)'
}
elseif ($Direction -eq 'SwitchProfile') {
    # Strata -> Strata with a DIFFERENT base run config (the tray's Models menu): regenerate
    # the target config + profile, drain and stop the running profile's instance, start the
    # new one. Rollback on any failure: the old profile (or the balanced-256k default if unknown).
    if (-not $FromProfile) { Finish $false 'strata' 'SwitchProfile needs -FromProfile (the saved profile running now)' }
    Write-HandoffConfig
    Ensure-HandoffProfile
    HLog "switching Strata profile: $FromProfile -> $HoProfile (base $BaseCfgFile)"
    Mark-Milestone 'stop-old'
    $r = Run-Strata @('runtime', 'stop', '--profile', $FromProfile, '--wait', '120', '--json', '--quiet')
    if ($r.code -ne 0) {
        HLog "runtime stop ($FromProfile) failed (exit $($r.code)) - killing the strata tree directly"
        Stop-Tree @(Get-StrataRoots)
    }
    Start-Sleep -Seconds 3
    $left = @(Get-StrataRoots)
    if ($left.Count -gt 0) { Stop-Tree $left }
    Mark-Milestone 'old-stopped'
    if (Wait-MemFree 'after strata profile stop') { Mark-Milestone 'mem-free' }
    if (Wait-PortFree $StrataPort 'after strata profile stop') { Mark-Milestone 'port-free' }

    Mark-Milestone 'start-new'
    Start-ProgressPump 'strata engine load' $StartWaitS
    $r = Run-Strata @('runtime', 'start', '--profile', $HoProfile, '--wait', "$StartWaitS", '--json', '--quiet')
    $j = Parse-JsonOrNone $r.out
    $state = if ($j) { [string]$j.state } else { '' }
    # iq3_s-256k-handoff retired 2026-12-21 (its GGUF is deleted); balanced-256k-handoff comes
    # into existence on the first ToStrata handoff with the balanced base.
    $rollbackProfile = if ($FromProfile) { $FromProfile } else { 'balanced-256k-handoff' }
    if ($r.code -ne 0 -or $state -ne 'ready') {
        HLog "strata start ($HoProfile) not ready (exit $($r.code), state '$state') - rolling back to $rollbackProfile"
        Wait-MemFree 'before strata rollback start' | Out-Null
        Wait-PortFree $StrataPort 'before strata rollback start' | Out-Null
        $rb = Run-Strata @('runtime', 'start', '--profile', $rollbackProfile, '--wait', "$StartWaitS", '--json', '--quiet')
        $ok = ($rb.code -eq 0)
        Finish $ok $(if ($ok) { 'strata' } else { 'basalt' }) $(if ($ok) { "switch to $baseStem failed; $rollbackProfile restarted as rollback" } else { 'both profiles failed - start one by hand' }) $true
    }
    Mark-Milestone 'strata-ready'
    Stop-ProgressPump
    if (-not (Wait-StrataHealthy 120)) {
        HLog "strata ($HoProfile) did not answer /health loaded - rolling back to $rollbackProfile"
        Run-Strata @('runtime', 'stop', '--profile', $HoProfile, '--wait', '60', '--json', '--quiet') | Out-Null
        Stop-Tree @(Get-StrataRoots)
        Wait-MemFree 'after strata rollback stop' | Out-Null
        Wait-PortFree $StrataPort 'after strata rollback stop' | Out-Null
        $rb = Run-Strata @('runtime', 'start', '--profile', $rollbackProfile, '--wait', "$StartWaitS", '--json', '--quiet')
        $ok = ($rb.code -eq 0)
        Finish $ok $(if ($ok) { 'strata' } else { 'basalt' }) $(if ($ok) { "switch to $baseStem never became healthy; $rollbackProfile restarted as rollback" } else { 'both profiles failed - start one by hand' }) $true
    }
    Mark-Milestone 'strata-healthy'
    $v = Run-Strata @('runtime', 'verify', '--profile', $HoProfile, '--wait', '120', '--json', '--quiet')
    $verifyTxt = if ($v.code -eq 0) { 'generation verified' } else { "verify warned (exit $($v.code)) - check $HoEngineLog" }
    Mark-Milestone 'done'
    Finish $true 'strata' "Strata switched to $baseStem (profile $HoProfile) on port $StrataPort; clients keep using 8081 via aliases; $verifyTxt"
}
else {
    # ToBasalt
    if ($GenerateOnly) { Finish $true 'basalt' 'generate-only mode does nothing on ToBasalt' }
    $roots = @(Get-StrataRoots)
    $inst = Run-Strata @('runtime', 'status', '--profile', $HoProfile, '--json', '--quiet')
    $ij = Parse-JsonOrNone $inst.out
    $istate = if ($ij) { [string]$ij.state } else { 'unavailable' }
    HLog "strata instance state: $istate (roots: $(($roots | ForEach-Object { $_.ProcessId }) -join ', '))"
    if ($roots.Count -gt 0 -or $istate -ne 'stopped') {
        $r = Run-Strata @('runtime', 'stop', '--profile', $HoProfile, '--wait', '120', '--json', '--quiet')
        if ($r.code -ne 0) {
            HLog 'runtime stop failed - killing strata tree directly'
            Stop-Tree $roots
        }
        Start-Sleep -Seconds 3
        $left = @(Get-StrataRoots)
        if ($left.Count -gt 0) { Stop-Tree $left }
    } else { HLog 'no strata instance found' }
    Mark-Milestone 'strata-stopped'
    Wait-MemFree 'after strata stop' | Out-Null
    Wait-PortFree $StrataPort 'after strata stop' | Out-Null
    if ($LeaveDown) { Finish $true 'basalt' 'Strata stopped; Basalt left down (menu Stop)' }
    Mark-Milestone 'basalt-start'
    Start-BasaltLauncher
    Start-ProgressPump 'basalt model load' 300
    if (-not (Wait-BasaltLoaded 300)) {
        HLog 'basalt did not come back - restarting strata as rollback'
        Wait-MemFree 'before strata rollback start' | Out-Null
        Wait-PortFree $StrataPort 'before strata rollback start' | Out-Null
        $r = Run-Strata @('runtime', 'start', '--profile', $HoProfile, '--wait', "$StartWaitS", '--json', '--quiet')
        $ok = ($r.code -eq 0)
        Finish $ok 'strata' $(if ($ok) { 'basalt failed to load; strata restarted as rollback' } else { 'both backends failed - start one by hand' }) $true
    }
    Mark-Milestone 'basalt-loaded'
    Mark-Milestone 'done'
    Stop-ProgressPump
    Finish $true 'basalt' 'Basalt serving again on 8081; Strata stopped'
}