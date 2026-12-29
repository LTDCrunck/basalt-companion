# modules\worker.ps1 - background polling worker for the basalt companion.
# NOT dot-sourced by the entry script: spawned by modules\worker-host.ps1 into its own
# PowerShell pipeline (own runspace, same process). That is the 2026-12-13 UI-thread
# split: every blocking operation (Invoke-RestMethod, nvidia-smi/Get-CimInstance, the
# engine.log/run-log tails, process-tree CIM queries, analytics CSV writes) runs HERE,
# and the UI thread only drains snapshots from $Queue and renders.
#
# Params (all created by worker-host.ps1 on the UI thread):
#   $Ctl    ConcurrentDictionary[string,object] - control flags:
#             'mode'    basalt|strata  (gates the run-log tail; set by Set-Mode)
#             'op'      bool           (true while handoff/restart/stop runs -> 2 s cadence)
#             'cancel'  bool           (exit the loop)
#             'pollNow' anything       (skips the remaining sleep - immediate next sample)
#             'intentionalStop' bool   (quickwins W1 #7: the UI's tray Stop handler
#                                       set it - the S4 gatewayWanted pattern; the
#                                       red-episode suppression in Invoke-AlertCheck
#                                       reads it via Get-Ctl)
#   $Queue  ConcurrentQueue[object] - snapshots published here; the UI keeps only the
#           newest and discards older ones (a snapshot is always the FULL state, never a
#           diff, so discarding can never lose data).
#   $Cfg    hashtable of paths/config: Dir, ModulesDir, BasaltDir, LogFile, StatusUrl,
#           RunLogDir, HoEngineLog, EngineCacheRoot, WorkerScript (unused here, kept
#           for symmetry), AlertNtfyTopic + AlertRealertMin (M3; ContainsKey-guarded),
#           GatewayRepoDir/GatewayCaddyfile/GatewayTokenFile/GatewayAccessLog/
#           GatewayStartupLog/GatewayAutostart/GatewayVerifyPs/GatewayRotatePs
#           (Wave A G1; ContainsKey-guarded - absent keys fall back to the defaults
#           modules\gateway.ps1 sets at load), GatewayAlertSustainMin (Wave B S5;
#           ContainsKey-guarded - default 5 min, M3-consistent per design decision 5;
#           the S5 re-alert window reuses AlertRealertMin and the ntfy channel
#           reuses AlertNtfyTopic - deliberate M3 plumbing reuse),
#           GateMinHoldSec/GateCooldownMin/StopAwareAlerts/QuietHours (quickwins
#           W1 2026-12-28; ContainsKey-guarded - ABSENT keys = the pre-Wave-1
#           shape = every damper inert + stop-awareness off; production forwards
#           them from state.json's notifications block via worker-host.ps1)
#
# Snapshot shape (plain values / hashtables / PSCustomObjects - created once per sample
# and never mutated after publishing, so crossing the runspace boundary is safe):
#   seq, ts(string), statusOk(bool), statusRaw(JSON string|$null), modeDetected(string),
#   samples(PSCustomObject[] with DateTime ts + decode/prefill/acc/hit/ram/vram/gpu/
#           ramTotal/vramTotal/gpuTempC/gpuPowerW), gapToday, ramToday(int),
#           gapEvents/ramEvents(long[] unix epochs local), health('green|yellow|red'),
#           healthWhy(string), burst(string|$null), alert(string|$null),
#   serveTreeCount, launcherCount(int), liveRate($null|double), lastDone($null|hashtable),
#   expertHit($null|double), machineFb($null|hashtable), thermal($null|hashtable),
#   engineLog(string), daily(array),
#   gateway($null|hashtable - Wave A G1: the Get-GatewayStatus verdict; $null
#   until the first slow-cadence probe lands, then refreshed every ~60 s),
#   gatewayAccess($null|hashtable - Wave B S1/S6: @{ remoteToday; localToday;
#           unauth401; lastRemoteAgo; remoteInFlight }; $null before the first
#           slow-cadence access-log cycle),
#   gatewayPeers($null|array - Wave B S2: @(@{ dnsName; online; lastSeen });
#           $null until the first peer probe or on probe failure),
#   gatewayAlert(string|$null - Wave B S5: the persistent gateway-alert message;
#           one message per down/degraded episode sustained past the sustain
#           gate, re-alerting every AlertRealertMin, cleared on recovery),
#   costPower($null|hashtable - cost comparison 2026-12-16: @{ rows; powerN; wh;
#           coveredHours; avgW } - today's GPU-energy integration from the analytics
#           CSV; $null until the first ~60 s cycle or on read failure)
#   gates(@{ ram; vram; disk } - resource gates 2026-12-19: each cell $null
#           (inactive) or @{ resource; freeAmount; neededAmount; detail; since } -
#           the RAM/VRAM/disk gate states, evaluated EVERY tick; the UI projects
#           them (status.ps1) and the gate window (modules\gate-window.ps1)
#           adapts to whichever gate holds the load)
#   gateAnnounce(string|$null - the gate announcement, set ONLY on the tick a gate
#           goes active (the burst/alert edge pattern); the UI toasts it + auto-
#           opens the resource window exactly once per episode. Quickwins W1 #8
#           (2026-12-28): the edge is DAMPED - the announcement waits for the
#           hold (>= GateMinHoldSec continuously active) + the cooldown (>=
#           GateCooldownMin since the gate's last release); the gate STATES,
#           the health reasons and the gate.hold/release events stay exact)
#   digest($null|hashtable - quickwins W3 #26 (2026-12-28): the composed digest
#           for YESTERDAY, once per day (first slow tick after 00:30 local,
#           latched by the analytics\digest-<yyyyMMdd>.sent marker file - which
#           ALSO carries the digest JSON, so a worker respawn restores it
#           instead of recomposing). $null until the first composition (the
#           null-until-first-probe contract); every field may individually be
#           null (a day without data) - consumers render '-'. The UI toasts the
#           one-liner once per digest date (quiet-hours held) + timers.ps1
#           posts it to the web dashboard as {type:'digest'})

param([object]$Ctl, [object]$Queue, [hashtable]$Cfg)
$ErrorActionPreference = 'Continue'

# ---------- worker-side paths + minimal logging (WLog) ----------
$Dir         = [string]$Cfg.Dir
$BasaltDir   = [string]$Cfg.BasaltDir
$LogFile     = [string]$Cfg.LogFile
$StatusUrl   = [string]$Cfg.StatusUrl
$RunLogDir   = [string]$Cfg.RunLogDir
$HoEngineLog = [string]$Cfg.HoEngineLog
$ModulesDir  = [string]$Cfg.ModulesDir
# Engine-log cache root (M1 seam, 2026-12-13): production passes the real one from
# worker-host; the M1 harness stubs it. The ContainsKey guard keeps older $Cfg shapes
# (any caller that predates the seam) working.
$script:engineCacheRoot = if ($Cfg.ContainsKey('EngineCacheRoot') -and $Cfg.EngineCacheRoot) { [string]$Cfg.EngineCacheRoot } else { "$env:USERPROFILE\.cache\basalt" }
# M3 alert config (2026-12-13 wave 5): same ContainsKey-guarded seam - empty topic
# means local-only alerts (toast + events.jsonl), no ntfy POST. The sustain gates
# default to the wave-5 proposal (red 5 min / yellow 30 min) until the user picks.
$script:AlertNtfyTopic   = if ($Cfg.ContainsKey('AlertNtfyTopic'))   { [string]$Cfg.AlertNtfyTopic }   else { '' }
$script:AlertRealertMin  = if ($Cfg.ContainsKey('AlertRealertMin'))  { [double]$Cfg.AlertRealertMin }  else { 30.0 }
$script:AlertRedMin      = if ($Cfg.ContainsKey('AlertRedMin'))      { [double]$Cfg.AlertRedMin }      else { 5.0 }
$script:AlertYellowMin   = if ($Cfg.ContainsKey('AlertYellowMin'))   { [double]$Cfg.AlertYellowMin }   else { 30.0 }
# $true for $Cfg shapes that predate the knob (the harness stubs it); production
# passes $false explicitly - USER DECISION 2026-12-13: only RED escalates.
$script:AlertYellowOn    = if ($Cfg.ContainsKey('AlertYellowOn'))    { [bool]$Cfg.AlertYellowOn }      else { $true }
# Wave A (2026-12-14): gateway/tailnet path constants - the same ContainsKey-guarded
# seam as EngineCacheRoot above. Absent keys fall back to the defaults
# modules\gateway.ps1 sets at load (config-aware since the P1 audit pass,
# 2026-12-29; the worker-host $Cfg forward wins there because it arrives via
# this loop BEFORE gateway.ps1 is dot-sourced).
foreach ($gk in @('GatewayRepoDir','GatewayCaddyfile','GatewayTokenFile','GatewayAccessLog','GatewayStartupLog','GatewayAutostart','GatewayVerifyPs','GatewayRotatePs','TailscaleExe')) {
    if ($Cfg.ContainsKey($gk) -and $Cfg[$gk]) { Set-Variable -Name $gk -Scope Script -Value ([string]$Cfg[$gk]) }
}
# Wave B S5 (2026-12-14): the gateway-alert sustain gate (minutes) - the same
# ContainsKey-guarded seam. worker-host.ps1 does not forward it (the lead can add
# it), so production runs the default: 5 min, M3-consistent per design decision 5.
# The S5 re-alert window reuses $script:AlertRealertMin (30) and the ntfy channel
# reuses $script:AlertNtfyTopic - both already forwarded by worker-host.
$script:GatewayAlertSustainMin = if ($Cfg.ContainsKey('GatewayAlertSustainMin')) { [double]$Cfg.GatewayAlertSustainMin } else { 5.0 }
# Quickwins W1 (2026-12-28): the notification-policy knobs (plan
# basalt-companion-quickwins-2026-12-28.md) - the gate-announce damper (#8)
# and the stop-aware alerts (#7). The same ContainsKey-guarded seam: ABSENT
# keys = the pre-Wave-1 $Cfg shape = every damper inert and stop-awareness
# off (the harness stubs in test-gate-window.ps1 / verify-companion-worker.ps1
# pin those exact shapes); production forwards them from state.json's
# notifications block via worker-host.ps1 (Get-NotifyPolicy normalizes -
# defaults on garbage). 0 is a VALID damper value (0 = that half is inert).
$script:GateMinHoldSec   = if ($Cfg.ContainsKey('GateMinHoldSec'))  { [double]$Cfg.GateMinHoldSec }  else { 0 }
$script:GateCooldownMin  = if ($Cfg.ContainsKey('GateCooldownMin')) { [double]$Cfg.GateCooldownMin } else { 0 }
$script:StopAwareAlerts  = if ($Cfg.ContainsKey('StopAwareAlerts')) { [bool]$Cfg.StopAwareAlerts }   else { $false }
# The quiet-hours block rides along for the contract's completeness (the plan
# lists it among the forwarded keys); the worker never toasts, so nothing
# consumes it here - the UI (status.ps1/timers.ps1) enforces quiet hours
# from state.json directly via modules\notify.ps1.
$script:NotifyQuietHours = if ($Cfg.ContainsKey('QuietHours')) { $Cfg.QuietHours } else { $null }
# Resource gates (2026-12-19): the companion announces + surfaces the moment a
# resource gate holds the model load. $script:RamGateGiB MIRRORS run-basalt.ps1's
# $RamGateGiB (OBSERVE-ONLY - the launcher's gate logic is never touched); the
# VRAM floor is the free-VRAM level below which no Basalt model load can start on
# this 16 GiB card - the default entry's min-free-vram-mib from basalt_config.json
# wins when set (Get-VramGateNeedMiB; the server's own knob, OFF by default); the
# disk threshold arrives via the dot-sourced disk.ps1 ($script:DiskGuardMinGiB).
# NB: the FLOOR constant is deliberately named differently from the $script:
# vramGate* state variables below - PowerShell names are case-INSENSITIVE, so a
# $script:VramGateNeedMiB constant would be the SAME variable as a
# $script:vramGateNeedMiB state initialization and would get wiped by it (this
# bit the first build of this feature - found by test-gate-window.ps1).
$script:RamGateGiB       = 35.0
$script:VramGateFloorMiB = 6144

$script:wdLastErr = [datetime]::MinValue   # Log-Throttled's shared throttle clock
function WLog([string]$m) {
    # Same file, same line format as the UI's CLog (logging.ps1) - the watchdog proves
    # two processes writing companion.log is fine; two threads in one process likewise.
    # Size rotation is checked here too so the file still rotates when only the worker logs.
    try {
        if (($script:wdLogCount = ($script:wdLogCount + 1)) % 20 -eq 0) {
            try {
                if ((Test-Path $LogFile) -and ((Get-Item $LogFile).Length -gt 5MB)) {
                    $l3 = "$LogFile.3"; $l2 = "$LogFile.2"; $l1 = "$LogFile.1"
                    if (Test-Path $l3) { Remove-Item $l3 -Force -ErrorAction SilentlyContinue }
                    if (Test-Path $l2) { Move-Item $l2 $l3 -Force }
                    if (Test-Path $l1) { Move-Item $l1 $l2 -Force }
                    Move-Item $LogFile $l1 -Force
                }
            } catch {}
        }
        ("[{0}] worker: {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m) | Add-Content -Path $LogFile -Encoding UTF8
    } catch {}
}
function Log-Throttled([string]$tag, [string]$msg) {
    $now = Get-Date
    if (($now - $script:wdLastErr).TotalSeconds -gt 60) { $script:wdLastErr = $now; WLog "$tag : $msg" }
}

# ---------- shared logic, dot-sourced into THIS (worker) scope ----------
# analytics.ps1, process-tree.ps1, events.ps1, gateway.ps1 and cost.ps1 carry no
# load-time side effects that matter here: analytics defines $AnalyticsDir from $Dir
# (set above) and Write-AnalyticsSample, which reads $script:mode / $script:statusOk /
# $script:status / $script:gapToday - all of them exist in this scope below.
# process-tree provides Get-ServeRoots / Get-LauncherRoots (their Stop-*/Start-* halves
# are never called from this runspace). disk.ps1 (M7) provides Get-FreeDiskGiB +
# $script:DiskGuardMinGiB for the resource-gate evaluation (2026-12-19); its
# Confirm-DiskSpace/Confirm-DiskPrompt halves stay UI-side. events.ps1 (M5)
# provides Write-Event -> events.jsonl. gateway.ps1 (Wave A G1+G6, 2026-12-14)
# provides Get-GatewayStatus + the probe helpers; its path defaults only fill what
# the $Cfg seam above did not set. cost.ps1 (2026-12-16) provides the pure
# cost-comparison functions; the worker uses Get-GpuEnergyFromSamples for the
# daily GPU-energy integration only. notify.ps1 (quickwins W1, 2026-12-28)
# provides the pure notification-policy functions; the worker uses
# Test-GateAnnounce for the damped announce edge (#8) - the quiet-hours and
# stop-aware sides live in the UI / the Ctl seam respectively.
$script:mode       = [string]$Cfg.Mode
$script:statusOk   = $false
$script:status     = $null
$script:gapToday   = 0
. "$ModulesDir\analytics.ps1"
. "$ModulesDir\process-tree.ps1"
. "$ModulesDir\disk.ps1"
. "$ModulesDir\events.ps1"
. "$ModulesDir\gateway.ps1"
. "$ModulesDir\cost.ps1"
. "$ModulesDir\notify.ps1"
WLog "worker started (pid $PID, own runspace, mode=$($script:mode))"

# ---------- sampling / telemetry state (worker-owned) ----------
$script:samples   = New-Object System.Collections.Generic.List[object]
$script:liveRate  = $null
$script:lastDone  = $null
$script:expertHit = $null
$script:memCache  = $null
$script:thermalCache    = $null   # M10: GPU temperature/power, 10 s cache (failures cached too)
$script:thermal         = $null   # the current thermal reading (null = unavailable)
$script:lastHealthLevel = $null   # M5: previous health level - drives transition events
$script:ramToday  = 0
$script:gapEvents = New-Object System.Collections.Generic.List[datetime]
$script:ramEvents = New-Object System.Collections.Generic.List[datetime]
$script:logDate   = Get-Date -Format 'yyyyMMdd'
$script:logOffsets = @{}
$script:engineLog  = $null
$script:engineScan = [datetime]::MinValue
$script:lastErrLog = [datetime]::MinValue
$script:lastGapCause = $null
$script:lastGapMs    = $null
$script:burstFired   = $false
$script:dailyAgg     = $null
$script:dailyAt      = [datetime]::MinValue
$script:seq          = 0
# M3 escalating alerts (wave 5): the current level/reasons are set by New-HealthResult;
# the alert engine tracks episode state below.
$script:healthLevel  = 'green'
$script:healthWhy    = ''
$script:alertLevel        = 'green'
$script:alertSince        = $null
$script:alertLastFire     = $null
$script:alertSentLevel    = ''
$script:alertSuppressUntil = $null
# Wave A (2026-12-14): gateway/tailnet probe (G1+G6) - slow cadence (~60 s), the
# worker owns the blocking I/O. gatewayState rides every snapshot as 'gateway';
# the Last* fields drive the transition events (one per episode, the burst edge).
$script:gatewayState       = $null
$script:gatewayProbeAt     = (Get-Date).AddSeconds(15)   # first probe ~15 s in: the
                           # first snapshots (2-4 s) paint without waiting on it
$script:gatewayLastVerdict = $null
$script:gatewayLastLiveIp  = $null
# Wave B (2026-12-14): the data-layer fields - S1 access-log analytics, S2 peer
# visibility, S5 the independent gateway-alert latch, S6 the remote-in-flight
# heuristic. They ride the snapshots as gatewayAccess/gatewayPeers/gatewayAlert;
# status.ps1 projects them and every consumer tolerates $null before the first
# slow-cadence cycle (~15 s in).
$script:gwAccessDate   = Get-Date -Format 'yyyyMMdd'
$script:gwAccessStats  = @{ remoteToday = 0; gatewayToday = 0; proxiedToday = 0; unauth401 = 0; lastRemoteAt = $null }
$script:gwAccessTailed = $false   # $false until the first access-log cycle ran (the contract's $null window)
$script:gwEngBaseline  = $null    # activity.requests at the day baseline (S1 localToday)
$script:gwEngPrev      = $null    # previous cycle's engine requests (S6 delta input)
$script:gwProxiedPrev  = $null    # previous cycle's gateway-proxied count (S6 delta input)
$script:gwLocalRecent  = $null    # S6: non-gateway engine requests seen in the last cycle interval
$script:gatewayPeers   = $null    # S2: $null until the first peer probe (and on probe failure)
$script:gatewayAlert   = $null    # S5: the persistent alert message ($null = none)
$script:gwAlertEpisode  = $false
$script:gwAlertSince    = $null
$script:gwAlertLastFire = $null
$script:gwAlertFired    = $false
# Cost comparison (2026-12-16): the worker owns the ONLY full-day power measurement -
# the in-memory sample window is ~67 min, the analytics CSV is the day. Get-CostPowerAgg
# integrates today's gpu_power_w column on the ~60 s slow cadence (60 s cache inside);
# the result rides every snapshot as 'costPower' ($null until the first cycle - the
# same null-until-first-probe contract as the gateway fields). The UI (status.ps1 ->
# dashboard-wv2.ps1) composes the cloud-side numbers from state.json + modules\cost.ps1;
# the worker never needs the cost settings (it only measures).
$script:costPowerAgg = $null
$script:costPowerAt  = [datetime]::MinValue
# Daily digest (quickwins W3 #26, 2026-12-28): the composed digest for YESTERDAY
# rides every snapshot as 'digest' ($null until the first composition - the
# null-until-first-probe contract). The marker file
# (analytics\digest-<yyyyMMdd>.sent, its content the digest JSON) is the
# cross-restart idempotency latch AND the restore source - NOT a $script:
# variable (the UI and the worker are separate runspaces, and the worker
# itself can be respawned). See the digest section below.
$script:digest = $null
# Resource gates (2026-12-19): the three gate states + the episode latches. Each
# gate state is a hashtable { resource; freeAmount; neededAmount; detail; since }
# or $null (inactive); they ride every snapshot as 'gates' and the announce edge
# rides 'gateAnnounce' (the burst/alert pattern: set ONLY on the tick a gate goes
# inactive->active, so the UI toasts + auto-opens the resource window once per
# episode). Quickwins W1 #8 damps the announce edge (hold + cooldown - see the
# $Cfg knobs above); the states + the events stay exact. The RAM gate's evidence
# is the launcher transcript's "waiting for RAM"
# lines (Update-RamGateEvidence; a launcher-up/serve-start epoch pair in the
# run-log drives the state fallback); the VRAM gate compares free VRAM to the
# model's need (a GpuBusy log line enriches it best-effort); the disk gate reads
# the same threshold disk.ps1 guards with, plus the UI's prompt marker in the Ctl.
$script:gateRam       = $null
$script:gateVram      = $null
$script:gateDisk      = $null
$script:gateRamFired  = $false
$script:gateVramFired = $false
$script:gateDiskFired = $false
$script:gateAnyActive = $false
$script:gateAnnounce  = $null
# Quickwins W1 #8 (2026-12-28): the announce damper's per-gate tracking.
# gateHoldSince[g] = the CURRENT continuous episode's start (set on every
# inactive->active edge - flapping restarts the hold clock); gateLastRelease[g]
# = the previous episode's end (the cooldown clock); gateAnnounced[g] = the
# announce fired for the current episode (the re-announce guard). The event
# latch (gateXFired) stays exact and undamped: the gate.hold/gate.release
# events and the health reasons fire on EVERY episode regardless - only the
# toast + the gate-window auto-open wait (the plan). Reset on worker respawn
# is fine - announce state is best-effort by design (the plan). NB: these
# names are case-insensitively distinct from $script:gateAnnounce above.
$script:gateHoldSince   = @{ ram = $null; vram = $null; disk = $null }
$script:gateLastRelease = @{ ram = $null; vram = $null; disk = $null }
$script:gateAnnounced   = @{ ram = $false; vram = $false; disk = $false }
$script:ramGateSeenAt   = $null   # last "waiting for RAM" transcript line (25 s freshness)
$script:ramGateFreeGiB  = $null
$script:ramGateNeedGiB  = $null
$script:vramGateSeenAt  = $null   # last GpuBusy log line (120 s freshness; best-effort)
$script:vramGateFreeMiB = $null
$script:vramGateNeedSeenMiB = $null   # the need last observed (status/logs); record only
$script:vramGateHolders = $null
$script:vramGateNeedAt  = [datetime]::MinValue   # 60 s cache of the config read
$script:vramGateNeedCfg = $null                   # $null = no min-free-vram-mib set
$script:vramHolderAt    = [datetime]::MinValue   # 60 s cadence of the holder probe
$script:launcherTranscript = $null   # the newest launcher-*.log being tailed
$script:transcriptScan     = [datetime]::MinValue
$script:lastLauncherUp     = $null   # run-log epoch: last "==== launcher up" line
$script:lastServeStart     = $null   # run-log epoch: last "==== start" line

# ---------- RAM/VRAM/GPU from the OS (only when the status JSON lacks the machine block) ----------
function Get-MemFallback {
    $now = Get-Date
    if ($script:memCache -and $script:memCache.val -and (($now - $script:memCache.ts).TotalSeconds -lt 10)) {
        return $script:memCache.val
    }
    try {
        $os = Get-CimInstance Win32_OperatingSystem
        $row = (& nvidia-smi --query-gpu=memory.used,memory.total,utilization.gpu --format=csv,noheader,nounits | Select-Object -First 1)
        $f = ($row -split ',')
        $val = @{
            ramUsed      = [double]$os.TotalVisibleMemorySize / 1MB - [double]$os.FreePhysicalMemory / 1MB
            ramTotal     = [double]$os.TotalVisibleMemorySize / 1MB
            vramGiB      = [double]$f[0].Trim() / 1024.0
            vramTotalGiB = [double]$f[1].Trim() / 1024.0
            gpuPct       = [double]$f[2].Trim()
        }
        $script:memCache = @{ ts = $now; val = $val }
        return $val
    } catch { return $null }
}

function Get-GpuThermal {
    # M10 (2026-12-13 wave 4): GPU temperature + power draw, on the same 10 s cache
    # discipline as the mem fallback. Failures are cached too: a GPU-less host (CI)
    # must not spawn-storm.
    # 2026-12-24 (0.11 alignment 1.4): the stale M10 claim is WRONG - the engine's
    # /v1/status machine block DOES report thermal (machine.gpu.temp_c + power_w,
    # live-verified on 0.10.0). The engine-reported values are preferred when the
    # status path answered on THIS tick ($script:statusOk - $script:status is then
    # fresh, never a stale survivor); nvidia-smi stays the fallback and the ONLY
    # thermal source when the engine is down. The sample/CSV contract
    # (gpu_temp_c/gpu_power_w) is unchanged.
    $now = Get-Date
    if ($script:thermalCache -and (($now - $script:thermalCache.ts).TotalSeconds -lt 10)) { return $script:thermalCache.val }
    $val = $null
    if ($script:statusOk -and $script:status -and $script:status.PSObject.Properties['machine'] -and $script:status.machine -and $script:status.machine.PSObject.Properties['gpu'] -and $script:status.machine.gpu) {
        $t = $null; $p = $null
        if ($script:status.machine.gpu.PSObject.Properties['temp_c']) { try { $t = [double]$script:status.machine.gpu.temp_c } catch { } }
        if ($script:status.machine.gpu.PSObject.Properties['power_w']) { try { $p = [double]$script:status.machine.gpu.power_w } catch { } }
        if ($null -ne $t -or $null -ne $p) { $val = @{ gpuTempC = $t; gpuPowerW = $p } }
    }
    if ($null -eq $val) {
        try {
            $row = (& nvidia-smi --query-gpu=temperature.gpu,power.draw --format=csv,noheader,nounits | Select-Object -First 1)
            $f = ($row -split ',')
            $temp = $null; try { $temp = [double]$f[0].Trim() } catch { }
            $power = $null; try { $power = [double]$f[1].Trim() } catch { }   # 'N/A' on some drivers
            if ($null -ne $temp -or $null -ne $power) { $val = @{ gpuTempC = $temp; gpuPowerW = $power } }
        } catch { }
    }
    $script:thermalCache = @{ ts = $now; val = $val }
    return $val
}

function Test-Status {
    try {
        $s = Invoke-RestMethod $StatusUrl -TimeoutSec 2
        $script:status = $s; $script:statusOk = $true
        return $true
    } catch {
        $script:statusOk = $false
        if (((Get-Date) - $script:lastErrLog).TotalSeconds -gt 120) {
            $script:lastErrLog = Get-Date
            WLog "status unreachable: $($_.Exception.Message)"
        }
        return $false
    }
}

# ---------- log tailing (identical rules to the pre-split status.ps1) ----------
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
        $script:burstFired = $false
        WLog 'new day - counters reset'
    }
    # launcher run-log (today's file) - Basalt mode only (mode-gated exactly as before:
    # re-reading it in Strata mode poisoned samples with stale Basalt rates)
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
            # no gap counting here - the run-log is a tee of the engine's own output
            # (counting it here too double-counted every event; engine.log-only since 2026-12)
            # Resource gates (2026-12-19): the launcher's phase epochs. "====
            # launcher up" opens the RAM-gate state fallback's window (a fresh
            # launch); "==== start" (written AFTER Wait-RamBack returns) closes it
            # - the serve loop is starting, the RAM gate has passed this launch.
            if ($line -match '==== launcher up pid (\d+)') {
                $script:lastLauncherUp = Get-Date
                $script:lastServeStart = $null
            }
            elseif ($line -match '==== start ') { $script:lastServeStart = Get-Date }
        }
    }
    # newest engine.log under the cache (rescan every 60 s), NOT mode-gated: the day's
    # gap/RAM history is recounted from the log on attach even in Strata mode.
    if ((Get-Date) -gt $script:engineScan -or -not $script:engineLog -or -not (Test-Path $script:engineLog)) {
        $script:engineScan = (Get-Date).AddSeconds(60)
        $cand = Get-ChildItem $script:engineCacheRoot -Directory -ErrorAction SilentlyContinue | ForEach-Object {
            $el = Join-Path $_.FullName 'engine.log'; if (Test-Path $el) { Get-Item $el }
        } | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($cand -and $cand.FullName -ne $script:engineLog) {
            $script:engineLog = $cand.FullName
            $script:logOffsets[$script:engineLog] = @{ offset = 0 }   # read the whole file; date filter below
            WLog "engine log now: $($script:engineLog)"
        }
    }
    if ($script:engineLog -and (Test-Path $script:engineLog)) {
        foreach ($line in (Read-NewLines $script:engineLog $script:logOffsets)) {
            $isToday = $true
            $ts = Parse-EngineTs $line
            if ($ts) { $isToday = ($ts.ToString('yyyyMMdd') -eq $today) }
            if ($line -match 'basalt gap: warning: slot=\d+') {
                if ($isToday) {
                    $script:gapToday++
                    if ($ts) { $script:gapEvents.Add($ts) }
                    # NB: separate -match statements - in `A -and B` both match but
                    # $Matches only holds B's groups (this shipped once and printed
                    # "cause 75.9", the gap_ms value, instead of the cause name).
                    if ($line -match 'cause=(\S+)') { $script:lastGapCause = $Matches[1] }
                    if ($line -match 'gap_ms=([\d.]+)') { $script:lastGapMs = [double]$Matches[1] }
                }
            }
            # 2026-12-19 (0.10 alignment): tightened from the loose 'RAM low|RAM
            # critical|left VRAM dropped' - 0.9/0.10 add warning lines that merely
            # CONTAIN "RAM" (#3161 idle-sleep unload, #3108 elastic-KV room), which
            # the loose pattern could inflate ramToday/ramEvents with. Confirmed
            # prefixes only (live engine.log + the M1 fixtures): the harness lines
            # at verify-companion-worker.ps1:84-85 still match.
            if ($line -match 'basalt: \w+: RAM (low|critical)|basalt serve: RAM low|left VRAM dropped') {
                if ($isToday) {
                    $script:ramToday++
                    # M10: engine RAM lines carry NO timestamp - without this the event
                    # never landed in ramEvents and the "RAM warning in last 10 min"
                    # health trigger was inert (M1 fixtures found it; wave 2 flagged it).
                    if ($ts) { $script:ramEvents.Add($ts) } else { $script:ramEvents.Add((Get-Date)) }
                }
            }
            # Resource gates (2026-12-19): the server's GpuBusy refusal text
            # (service_load.py _ensure_loaded: "the GPU is in use by another program:
            # X MiB of VRAM free, the model needs Y (min_free_vram_mib); held by Z -
            # it stays unloaded until that is free"). It is returned as a 503 body,
            # NOT logged, so this is best-effort enrichment - the state comparison
            # in Invoke-GateCheck is the real detector. The numbers ride the gate
            # until fresher ones arrive.
            if ($line -match 'the GPU is in use by another program: (\d+) MiB of VRAM free, the model needs (\d+)') {
                $script:vramGateSeenAt = Get-Date
                $script:vramGateFreeMiB = [double]$Matches[1]
                $script:vramGateNeedSeenMiB = [double]$Matches[2]
                if ($line -match 'held by (.+?) - it stays unloaded') { $script:vramGateHolders = $Matches[1].Trim() }
            }
            if ($script:mode -eq 'basalt' -and $line -match 'decode expert cache hit rate: ([\d.]+)%') { $script:expertHit = [double]$Matches[1] }
        }
    }
    # Strata mode: the handoff instance's own engine log carries the serve lines
    if ($script:mode -eq 'strata' -and (Test-Path $HoEngineLog)) {
        foreach ($line in (Read-NewLines $HoEngineLog $script:logOffsets)) {
            if ($line -match 'strata serve: prompt .* in [\d.]+ ms \(([\d.]+) tok/s\), (\d+) generated in [\d.]+ ms \(([\d.]+) tok/s\), drafts accepted (\d+) of (\d+)') {
                # acc = drafts accepted / total. The regex has FIVE groups (prompt rate,
                # generated count, decode rate, accepted, total): the pre-M1 code read
                # $Matches[6] - nonexistent, so acc was 100*total/0 = Infinity in Strata
                # mode. Found by the M1 contract fixtures 2026-12-13. tg stays the decode
                # RATE here (basalt's tg is a token COUNT - the two lastDone shapes differ
                # by design; Add-Sample consumes .tg as the in-flight decode fallback).
                $den = [double]$Matches[5]
                $accStrata = if ($den -gt 0) { 100.0 * [double]$Matches[4] / $den } else { $null }
                $script:lastDone = @{ tg = [double]$Matches[3]; acc = $accStrata; ppRate = [double]$Matches[1]; hit = $null }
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
    $ramTotal = $null; $vramTotal = $null
    if ($script:statusOk -and $script:status) {
        $s = $script:status
        $inFlight = 0
        if ($s.activity -and $s.activity.PSObject.Properties['in_flight']) { $inFlight = [int]$s.activity.in_flight }
        if ($inFlight -gt 0) {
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
        if ($null -eq $hit -and $script:mode -eq 'strata' -and $null -ne $script:expertHit) { $hit = $script:expertHit }
        if ($s.machine) {
            if ($s.machine.ram) { $ram = [double]$s.machine.ram.used_gib; if ($s.machine.ram.PSObject.Properties['total_gib']) { $ramTotal = [double]$s.machine.ram.total_gib } }
            if ($s.machine.gpu) { $vram = [double]$s.machine.gpu.used_mib / 1024.0; $gpu = [double]$s.machine.gpu.util_pct; if ($s.machine.gpu.PSObject.Properties['total_mib']) { $vramTotal = [double]$s.machine.gpu.total_mib / 1024.0 } }
        }
    }
    if ($null -eq $ram -or $null -eq $vram) {
        $fb = Get-MemFallback
        if ($fb) {
            if ($null -eq $ram)  { $ram  = $fb.ramUsed }
            if ($null -eq $vram) { $vram = $fb.vramGiB }
            if ($null -eq $gpu)  { $gpu  = $fb.gpuPct }
            if ($null -eq $ramTotal)  { $ramTotal  = $fb.ramTotal }
            if ($null -eq $vramTotal) { $vramTotal = $fb.vramTotalGiB }
        }
    }
    $now = Get-Date
    # tsE = precomputed unix seconds. The WebView2 push runs inside compiled event/timer
    # handlers where the ::new constructor binder throws "Argument types do not match"
    # (PS7 LINQ-expression call-site bug; [DateTimeOffset]::FromUnixTimeSeconds works
    # there). The worker scope is plain, so the epoch is computed once HERE instead.
    # M10: thermal rides along on every sample (null on GPU-less hosts) - the CSV, the
    # web dashboard and post-hoc RCA all read the same window.
    $gpuTempC = $null; $gpuPowerW = $null
    if ($script:thermal) { $gpuTempC = $script:thermal.gpuTempC; $gpuPowerW = $script:thermal.gpuPowerW }
    $sample = [PSCustomObject]@{ ts = $now; tsE = [DateTimeOffset]::new($now).ToUnixTimeSeconds(); decode = $decode; prefill = $prefill; acc = $acc; hit = $hit; ram = $ram; vram = $vram; gpu = $gpu; ramTotal = $ramTotal; vramTotal = $vramTotal; gpuTempC = $gpuTempC; gpuPowerW = $gpuPowerW }
    $script:samples.Add($sample)
    while ($script:samples.Count -gt 400) { $script:samples.RemoveAt(0) }
    Write-AnalyticsSample $sample
    return $sample
}

# ---------- health (recency-weighted, with reasons) ----------
# REDESIGN 2026-12-13: the old rule ("any gap TODAY -> yellow until midnight") made the
# chip uninformative. Now: gaps count for the last 10 minutes only; every trigger carries
# a human reason the UI shows in the chip tooltip / header. gapToday/ramToday stay for
# DISPLAY (timeline, menu, web dashboard), they no longer drive the colour by themselves.
# M5 (2026-12-13 wave 4): New-HealthResult emits a transition event whenever the level
# CHANGES - the worker is the only evaluator (the UI projects snapshots and never
# re-evaluates), so every transition lands in events.jsonl exactly once.
function Test-IntentionalStop {
    # Quickwins W1 #7 (2026-12-28): the stop-aware marker (the S4 gatewayWanted
    # pattern - the UI's tray Stop handler sets it; the worker is a SEPARATE
    # runspace, so the Ctl key is the seam, never a $script: assignment). An
    # ABSENT key (never toggled; harness stubs) is $false - inert.
    try { return [bool](Get-Ctl 'intentionalStop') } catch { return $false }
}
function New-HealthResult([string]$level, [string[]]$whyList) {
    if ($null -ne $script:lastHealthLevel -and $script:lastHealthLevel -ne $level) {
        Write-Event 'worker' 'health.transition' @{ from = $script:lastHealthLevel; to = $level; why = (@($whyList) -join ' - ') } ''
    }
    $script:lastHealthLevel = $level
    # M3: the alert engine reads the current level + joined reasons from here (the
    # evaluator is the single funnel - every health result passes through this function)
    $script:healthLevel = $level
    $script:healthWhy = (@($whyList) -join ' - ')
    return @{ level = $level; why = $whyList }
}
function Add-GateReasons($whyList) {
    # Resource gates (2026-12-19): an active gate IS a load held up - it rides the
    # health reasons so the chip tooltip/head explain it (the worker's gate states
    # are $null unless a gate holds, so the harness goldens keep their exact copy).
    if ($script:gateRam)  { $whyList.Add(('memory gate: {0:N1} of {1:N0} GiB free' -f $script:gateRam.freeAmount, $script:gateRam.neededAmount)) }
    if ($script:gateVram) { $whyList.Add(('GPU gate: {0:N0} of {1:N0} MiB free' -f $(if ($null -ne $script:gateVram.freeAmount) { [double]$script:gateVram.freeAmount } else { 0 }), [double]$script:gateVram.neededAmount)) }
    if ($script:gateDisk) { $whyList.Add(('disk gate: {0:N1} of {1:N0} GiB free' -f $script:gateDisk.freeAmount, $script:gateDisk.neededAmount)) }
}
function Get-HealthNew {
    $why = New-Object System.Collections.Generic.List[string]
    if (-not $script:statusOk) {
        # Resource gates (2026-12-19): an active gate is exactly WHY the server is
        # not answering (e.g. the hidden launcher waiting for RAM) - the red reasons
        # carry it so the user sees the hold instead of a bare "not responding".
        $whyRed = New-Object System.Collections.Generic.List[string]
        $whyRed.Add('server not responding on 8081')
        Add-GateReasons $whyRed
        # Quickwins W1 #7: an intentional stop is a user-created state - the
        # reason carries it so the chip explains itself. The CHIP stays red
        # (the health logic is untouched; the plan: least invasive) - only the
        # ESCALATION is suppressed (Invoke-AlertCheck), never the colour.
        if ($script:StopAwareAlerts -and (Test-IntentionalStop)) { $whyRed[0] = [string]$whyRed[0] + ' (stopped by user)' }
        return New-HealthResult 'red' @($whyRed)
    }
    $s = $script:status
    if ($s.loading) { $why.Add('model loading') }
    $freeGiB = $null
    if ($s.machine -and $s.machine.ram) { $freeGiB = [double]$s.machine.ram.total_gib - [double]$s.machine.ram.used_gib }
    else { $fb = Get-MemFallback; if ($fb) { $freeGiB = $fb.ramTotal - $fb.ramUsed } }
    $queued = 0
    if ($s.concurrency -and $s.concurrency.PSObject.Properties['queued']) { $queued = [int]$s.concurrency.queued }
    if ($null -ne $freeGiB -and $freeGiB -lt 6) { $why.Add(('free RAM {0:0.0} GiB < 6' -f $freeGiB)) }
    if ($queued -gt 0) { $why.Add("requests queued: $queued") }
    $cut = (Get-Date).AddMinutes(-10)
    $gaps10 = 0; if ($script:mode -eq 'basalt') { foreach ($ev in $script:gapEvents) { if ($ev -gt $cut) { $gaps10++ } } }
    if ($gaps10 -gt 0) {
        $tail = ''; if ($script:lastGapMs) { $tail = (' (last {0:0} ms, cause {1})' -f $script:lastGapMs, $script:lastGapCause) }
        $why.Add("engine gaps: $gaps10 in last 10 min$tail")
    }
    foreach ($ev in $script:ramEvents) { if ($ev -gt $cut) { $why.Add('RAM warning in last 10 min'); break } }
    # M10: the thermal ceiling - the 5070 Ti throttles around 88-90 C; at/above it the
    # machine is the problem. Below that, thermal is display-only (sample + web page).
    if ($script:thermal -and $null -ne $script:thermal.gpuTempC -and $script:thermal.gpuTempC -ge 88) {
        $why.Add(('GPU {0:0} C at the thermal ceiling' -f $script:thermal.gpuTempC))
    }
    # Resource gates (2026-12-19): an active gate is a load held up - it belongs
    # in the human reasons (appended last; the goldens' order holds because the
    # gate states are $null unless a gate holds).
    Add-GateReasons $why
    if ($why.Count -gt 0) { return New-HealthResult 'yellow' @($why) }
    return New-HealthResult 'green' @()
}

# ---------- burst alert (throttled to one per episode) ----------
# 5+ gaps inside 10 min is a real episode (the 2026-12-13 incident: 284 gaps, no alert
# ever). The worker emits the message ONCE per episode; the UI toasts it. The episode
# ends when the last-10-min count falls to <= 1.
function Get-BurstMessage {
    if ($script:mode -ne 'basalt') { $script:burstFired = $false; return $null }
    $cut = (Get-Date).AddMinutes(-10)
    $gaps10 = 0; foreach ($ev in $script:gapEvents) { if ($ev -gt $cut) { $gaps10++ } }
    if ($gaps10 -ge 5 -and -not $script:burstFired) {
        $script:burstFired = $true
        $tail = ''; if ($script:lastGapMs) { $tail = ('; last gap {0:0} ms, cause {1}' -f $script:lastGapMs, $script:lastGapCause) }
        $msg = "Decode stalls: $gaps10 gaps over 50 ms in the last 10 min$tail. The chat will feel stuttery while the expert cache settles; check the timeline in the dashboard."
        # M5: the episode edge is the event (the UI toasts the returned message once)
        Write-Event 'worker' 'health.burst' @{ gaps10 = $gaps10; lastGapMs = $script:lastGapMs; cause = [string]$script:lastGapCause; message = $msg } ''
        return $msg
    }
    if ($gaps10 -le 1) { $script:burstFired = $false }
    return $null
}

# ---------- escalating alerts (M3, 2026-12-13 wave 5) ----------
# A non-green health level that PERSISTS fires one alert episode: an alert.fire
# event + an optional ntfy push + a message the UI toasts via the snapshot's alert
# field (the same edge pattern as burst - the message is returned ONLY on the fire
# edge, so the UI toasts exactly once). Re-alerts at most once per
# $AlertRealertMin while the trouble persists; suppressed entirely while a
# handoff/restart op is in flight (a deliberate switch is not an incident).
# Sustain gates: red $AlertRedMin (5), yellow $AlertYellowMin (30) - defaults per
# the wave-5 proposal; $Cfg-overridable. The ntfy topic arrives via $Cfg
# (worker-host); empty = local-only.
function Send-AlertNtfy([string]$title, [string]$body) {
    if (-not $script:AlertNtfyTopic) { return }
    try {
        Invoke-RestMethod -Method Post -Uri ('https://ntfy.sh/' + $script:AlertNtfyTopic) -Body $body -TimeoutSec 5 -Headers @{ Title = $title; Priority = '3'; Tags = 'rotating_light' } | Out-Null
    } catch { try { Log-Throttled 'ntfy' $_.Exception.Message } catch { } }
}
function Invoke-AlertCheck([int]$launchCount) {
    # Returns the alert MESSAGE on the fire edge (one per episode), else $null.
    # $launchCount: the launcher count the main loop already computed - the
    # stop-aware suppression needs it. A harness calling without it gets 0
    # (the PowerShell default); the marker gate makes the value irrelevant
    # whenever no intentional stop is set.
    $lvl = [string]$script:healthLevel
    $now = Get-Date
    if ($lvl -ne $script:alertLevel) { $script:alertLevel = $lvl; $script:alertSince = $now; $script:alertLastFire = $null }
    if ($lvl -eq 'green') { $script:alertSentLevel = ''; return $null }
    $opInFlight = $false
    try { $opInFlight = [bool](Get-Ctl 'op') } catch { }
    if ($opInFlight) { return $null }
    # Quickwins W1 #7 (stop-aware alerts, 2026-12-28): while the user's
    # intentional-stop marker is set AND the server is down with no launcher
    # coming up AND no op runs (the check above), the red episode does NOT
    # escalate - no alert.fire, no ntfy, no toast. Evidence: the 2026-12-28
    # 21:24 intentional Stop produced "Sustained red for 5 min" + "35 min"
    # alerts about a state the user created. The chip stays red; healthWhy
    # carries " (stopped by user)" (Get-HealthNew). Start/Restart clear the
    # marker and re-arm escalation. The knob is inert without production
    # forwarding ($Cfg absent = the pre-Wave-1 shape).
    if ($script:StopAwareAlerts -and (Test-IntentionalStop) -and (-not $script:statusOk) -and ($launchCount -le 0)) {
        return $null
    }
    if ($script:alertSuppressUntil -and $now -lt $script:alertSuppressUntil) { return $null }
    if (-not $script:alertSince) { $script:alertSince = $now }
    $sustain = ($now - $script:alertSince).TotalMinutes
    if ($lvl -eq 'yellow') {
        if (-not $script:AlertYellowOn) { return $null }   # RED-only escalation (user decision 2026-12-13)
        $need = $script:AlertYellowMin
    } else {
        $need = $script:AlertRedMin
    }
    if ($sustain -lt $need) { return $null }
    if ($script:alertLastFire -and (($now - $script:alertLastFire).TotalMinutes -lt $script:AlertRealertMin)) { return $null }
    $why = [string]$script:healthWhy
    if (-not $why) { $why = "health $lvl" }
    $script:alertLastFire = $now
    $script:alertSentLevel = $lvl
    $msg = "Sustained $lvl for $([math]::Round($sustain)) min - $why"
    Write-Event 'worker' 'alert.fire' @{ level = $lvl; sustainedMin = [math]::Round($sustain); why = $why; channel = [string]$script:AlertNtfyTopic } ''
    Send-AlertNtfy 'Basalt companion' "Sustained $lvl on ${env:COMPUTERNAME}: $why"
    return $msg
}

# ---------- gateway/tailnet probe (Wave A G1+G6, 2026-12-14) ----------
# Slow cadence (~60 s, driven from the main loop): the blocking gateway I/O
# (tailscale.exe, the curl.exe 401/200 gauntlet, Get-NetTCPConnection, the token ACL)
# runs HERE - the 2 s status poll stays the fast path and never waits on the gateway.
# The result rides every snapshot as the 'gateway' field (full-state snapshots: the
# UI projects it in status.ps1 and never re-probes). Transition events follow the
# burst edge pattern: gateway.down ONCE entering 'down', gateway.up ONCE leaving it
# (the detail carries the verdict it landed on), tailnet.ip-changed on every change
# of the live tailscale IPv4 (drift OR a plain renumber). The token never crosses a
# boundary in clear - Get-GatewayStatus only ever exposes a fingerprint.
function Invoke-GatewayProbe {
    $gw = $null
    try { $gw = Get-GatewayStatus ([bool]$script:statusOk) }
    catch { Log-Throttled 'gateway-probe' $_.Exception.Message; return }
    if (-not $gw) { return }
    $script:gatewayState = $gw
    $verdict = [string]$gw.verdict
    if ($verdict -and ($verdict -ne $script:gatewayLastVerdict)) {
        if ($verdict -eq 'down') {
            Write-Event 'worker' 'gateway.down' @{ reason = [string]$gw.detail; ip = [string]$gw.ip; port = [int]$gw.port } ''
        } elseif ($script:gatewayLastVerdict -eq 'down') {
            Write-Event 'worker' 'gateway.up' @{ verdict = $verdict; reason = [string]$gw.detail } ''
        }
        $script:gatewayLastVerdict = $verdict
    }
    # tailnet IP changes: baseline the FIRST observation silently, event on changes
    if ($gw.liveIp) {
        if ($script:gatewayLastLiveIp -and ($gw.liveIp -ne $script:gatewayLastLiveIp)) {
            Write-Event 'worker' 'tailnet.ip-changed' @{ from = [string]$script:gatewayLastLiveIp; to = [string]$gw.liveIp; ipDrift = [bool]$gw.ipDrift } ''
        }
        $script:gatewayLastLiveIp = [string]$gw.liveIp
    }
}

# ---------- Wave B S1: gateway access-log analytics (2026-12-14) ----------
# The worker tails Caddy's access.log (JSON lines, epoch float `ts`) on the SAME
# ~60 s slow cadence as the gateway probe, using the repo's existing log-tail
# pattern: Read-NewLines keyed by full path in $script:logOffsets (so caddy's
# 10MiB rolls - length shrink - reset the offset cleanly, exactly like engine.log).
# Classification rules (the contract, with the own-IP refinement):
#   remote  = non-loopback remote_ip AND NOT this machine's own tailscale IP.
#             The refinement matters because the gateway binds the Tailscale
#             interface ONLY: even this box's own probes (the worker's 401/200
#             gauntlet) arrive with remote_ip = the box's tailnet IP - counting them as
#             "remote" would drown the real remote traffic (~36 req/hr) in the
#             probe cadence (~2 req/min). Own-IP identification rides the
#             freshest probe result (gatewayState.liveIp, fallback .ip).
#   401     = counted for unauth401 REGARDLESS of source (the contract's
#             token-mismatch/probe signal), and a 401 never reaches the engine
#             (Caddy's respond block), so it is excluded from proxiedToday.
#   local   = engine requests that did NOT pass through the gateway, best
#             effort: today's cumulative activity.requests delta minus
#             proxiedToday (see Get-GatewayAccessSnapshot).
function Parse-GatewayAccessLine([string]$line) {
    # PURE parse (the M1 testable half): a Caddy JSON access line ->
    # @{ epoch=[double]; remoteIp=[string]; status=[int]|$null }, $null on junk.
    if ([string]::IsNullOrWhiteSpace($line)) { return $null }
    $o = $null
    try { $o = $line | ConvertFrom-Json -ErrorAction Stop } catch { return $null }
    if ($null -eq $o) { return $null }
    $epoch = $null
    if ($o.PSObject.Properties['ts']) { try { $epoch = [double]$o.ts } catch { $epoch = $null } }
    $remoteIp = $null
    if ($o.PSObject.Properties['request'] -and $null -ne $o.request -and $o.request.PSObject.Properties['remote_ip']) {
        $remoteIp = [string]$o.request.remote_ip
    }
    $status = $null
    if ($o.PSObject.Properties['status']) { try { $status = [int]$o.status } catch { $status = $null } }
    if ($null -eq $epoch -or -not $remoteIp) { return $null }
    return @{ epoch = $epoch; remoteIp = $remoteIp; status = $status }
}
function Add-GatewayAccessLine([string]$line, [datetime]$now, [string]$ownIp) {
    # The ONE counter funnel (parse + classify + increment): parses $line, filters
    # to $now's day, classifies the source and updates $script:gwAccessStats.
    # Returns the classification tag ('remote'/'own'/'loopback'/'old'/...) or
    # $null for a junk line - the harness pins the tags AND the counters.
    $p = Parse-GatewayAccessLine $line
    if (-not $p) { return $null }
    $dt = $null
    try { $dt = [DateTimeOffset]::FromUnixTimeSeconds([long][math]::Floor($p.epoch)).LocalDateTime } catch { return $null }
    if ($dt.ToString('yyyyMMdd') -ne $now.ToString('yyyyMMdd')) { return 'old' }
    $script:gwAccessStats.gatewayToday++
    if ($null -ne $p.status -and $p.status -eq 401) {
        $script:gwAccessStats.unauth401++     # a 401 is Caddy-level: never proxied
    } else {
        $script:gwAccessStats.proxiedToday++  # best effort: anything else reached the engine
    }
    $ip = [string]$p.remoteIp
    if ($ip -like '127.*' -or $ip -eq '::1') { return 'loopback' }
    if ($ownIp -and ($ip -eq $ownIp)) { return 'own' }
    $script:gwAccessStats.remoteToday++
    if ($null -eq $script:gwAccessStats.lastRemoteAt -or $dt -gt $script:gwAccessStats.lastRemoteAt) {
        $script:gwAccessStats.lastRemoteAt = $dt
    }
    return 'remote'
}
function Get-EngineRequests {
    # The engine's cumulative activity.requests ($null when unavailable). It
    # counts API requests served since engine start (the 2 s /v1/status polls
    # themselves do NOT count - verified against the live counter).
    if ($script:statusOk -and $script:status -and $script:status.PSObject.Properties['activity']) {
        $a = $script:status.activity
        if ($a.PSObject.Properties['requests']) { try { return [int]$a.requests } catch { return $null } }
    }
    return $null
}
function Read-GatewayAccessLog {
    # The slow-cadence I/O wrapper (the main loop calls it right after
    # Invoke-GatewayProbe): day-boundary reset, the access.log tail, and the
    # S6 per-cycle engine/proxied deltas. Own-IP classification uses the
    # freshest probe result (gatewayState.liveIp, fallback .ip = the caddyfile
    # bind IP, which is this box's tailscale IP on the tailscale-only bind).
    $today = Get-Date -Format 'yyyyMMdd'
    if ($today -ne $script:gwAccessDate) {
        $script:gwAccessDate  = $today
        $script:gwAccessStats = @{ remoteToday = 0; gatewayToday = 0; proxiedToday = 0; unauth401 = 0; lastRemoteAt = $null }
        $script:gwEngBaseline = Get-EngineRequests   # re-baseline for the new day
        $script:gwEngPrev     = $null
        $script:gwProxiedPrev = $null
        $script:gwLocalRecent = $null
        WLog 'gateway access stats: new day - counters reset'
    }
    $script:gwAccessTailed = $true
    $ownIp = $null
    if ($script:gatewayState -and $script:gatewayState.liveIp) { $ownIp = [string]$script:gatewayState.liveIp }
    elseif ($script:gatewayState -and $script:gatewayState.ip)  { $ownIp = [string]$script:gatewayState.ip }
    if ($script:GatewayAccessLog -and (Test-Path $script:GatewayAccessLog)) {
        $now = Get-Date
        foreach ($line in (Read-NewLines $script:GatewayAccessLog $script:logOffsets)) {
            Add-GatewayAccessLine $line $now $ownIp | Out-Null
        }
    }
    # S6 inputs: the engine-vs-gateway request deltas since the last cycle
    # (localRecent = non-gateway engine requests arrived in the interval)
    $engNow = Get-EngineRequests
    if ($null -ne $engNow) {
        if ($null -eq $script:gwEngBaseline) { $script:gwEngBaseline = $engNow }
        elseif ($engNow -lt $script:gwEngBaseline) { $script:gwEngBaseline = $engNow }   # engine restart
        if ($null -ne $script:gwEngPrev) {
            $dEng = $engNow - $script:gwEngPrev
            $dPrx = $script:gwAccessStats.proxiedToday - $script:gwProxiedPrev
            $script:gwLocalRecent = (($dEng - $dPrx) -gt 0)
        }
        $script:gwEngPrev     = $engNow
        $script:gwProxiedPrev = $script:gwAccessStats.proxiedToday
    }
}
function Get-GatewayAccessSnapshot {
    # Builds the contract hashtable for the snapshot 'gatewayAccess' field:
    #   @{ remoteToday = int; localToday = int|$null; unauth401 = int;
    #      lastRemoteAgo = string|$null; remoteInFlight = int|$null }
    # $null before the first slow-cadence cycle (the contract's pre-probe
    # window). localToday is $null when the engine is unreachable (best
    # effort - the contract's int assumes a live engine; GD must tolerate
    # $null like every other field).
    if (-not $script:gwAccessTailed) { return $null }
    $st = $script:gwAccessStats
    $localToday = $null
    $er = Get-EngineRequests
    if ($null -ne $er -and $null -ne $script:gwEngBaseline) {
        $engineToday = [math]::Max(0, $er - $script:gwEngBaseline)
        # the 401s never reached the engine, so proxiedToday - not gatewayToday -
        # is the right subtrahend for "requests that did NOT pass the gateway"
        $localToday = [math]::Max(0, $engineToday - $st.proxiedToday)
    }
    # S6 remote-in-flight heuristic (BEST EFFORT - the engine's activity block
    # carries NO source field, verified on engine 0.7.3: remote vs local
    # in-flight is NOT directly distinguishable, and Caddy logs requests only
    # on completion, so neither side can see the current in-flight's origin):
    #   in_flight == 0                                        -> 0
    #   in_flight > 0 AND a remote gateway completion within
    #     the last 10 min AND no non-gateway engine requests
    #     in the last cycle interval                          -> in_flight
    #   otherwise                                             -> $null
    #     (attribution unknown - GD shows total in_flight +
    #      remoteToday context instead, per the contract)
    $remoteInFlight = $null
    $inFlight = $null
    if ($script:statusOk -and $script:status -and $script:status.PSObject.Properties['activity'] -and $script:status.activity.PSObject.Properties['in_flight']) {
        try { $inFlight = [int]$script:status.activity.in_flight } catch { $inFlight = $null }
    }
    if ($null -ne $inFlight) {
        if ($inFlight -le 0) { $remoteInFlight = 0 }
        else {
            $remoteRecent = ($st.lastRemoteAt -and (((Get-Date) - $st.lastRemoteAt).TotalMinutes -lt 10))
            if ($remoteRecent -and ($script:gwLocalRecent -eq $false)) { $remoteInFlight = $inFlight }
        }
    }
    $lastRemoteAgo = $null
    if ($st.lastRemoteAt) {
        $d = (Get-Date) - $st.lastRemoteAt
        if ($d.TotalSeconds -lt 90)     { $lastRemoteAgo = "$([math]::Round($d.TotalSeconds))s ago" }
        elseif ($d.TotalMinutes -lt 90) { $lastRemoteAgo = "$([math]::Round($d.TotalMinutes))m ago" }
        else                            { $lastRemoteAgo = "$([math]::Round($d.TotalHours,1))h ago" }
    }
    return @{
        remoteToday    = [int]$st.remoteToday
        localToday     = $localToday
        unauth401      = [int]$st.unauth401
        lastRemoteAgo  = $lastRemoteAgo
        remoteInFlight = $remoteInFlight
    }
}

# ---------- Wave B S5: the gateway-alert episode latch (2026-12-14) ----------
# Design decision 5 (plan 2026-12-14): the gateway gets its OWN alert trigger -
# an INDEPENDENT episode latch, NOT M3's health engine (gateway-down is a
# different failure domain from health-red, and a handoff never touches
# caddy/tailscale, so there is deliberately NO op-suppression here - the one
# difference from Invoke-AlertCheck). Semantics (the task contract):
#   down/degraded sustained >= $script:GatewayAlertSustainMin (default 5,
#   M3-consistent) -> ONE message per episode, published PERSISTENTLY as
#   $script:gatewayAlert (the snapshot carries it until the verdict recovers);
#   re-alert at most once per $script:AlertRealertMin (30 - M3 plumbing reuse:
#   the same ntfy POST via Send-AlertNtfy, the same ContainsKey-guarded $Cfg
#   knobs); 'working' or 'off' recovers -> the message clears ('off' is the
#   deliberate stop, S4 - it never alerts).
# The message freezes the sustain minutes at the fire edge and GROWS on each
# re-alert, so the UI's change-detection (status.ps1 toasts on message change)
# re-toasts exactly on the fire + re-alert edges and never mid-episode.
# M3 overlap note: a backend-down (8081 dark) degrades the gateway verdict too,
# so M3's alert and the gateway alert can both fire for it - by design (two
# independent failure-domain latches; the plan pins gateway-down != health-red).
function Invoke-GatewayAlertCheck([string]$verdict, [string]$detail) {
    # Returns the current published message ($null = none) after applying one
    # latch step; the main loop ignores the return (it reads
    # $script:gatewayAlert for the snapshot), the harness pins both.
    $now = Get-Date
    $bad = ($verdict -eq 'down' -or $verdict -eq 'degraded')
    if (-not $bad) {
        # recovered (or deliberately off): clear the episode + the published message
        $script:gwAlertEpisode  = $false
        $script:gwAlertSince    = $null
        $script:gwAlertLastFire = $null
        $script:gwAlertFired    = $false
        $script:gatewayAlert    = $null
        return $null
    }
    if (-not $script:gwAlertEpisode) {
        $script:gwAlertEpisode  = $true
        $script:gwAlertSince    = $now
        $script:gwAlertLastFire = $null
        $script:gwAlertFired    = $false
    }
    $sustain = ($now - $script:gwAlertSince).TotalMinutes
    if ($sustain -lt $script:GatewayAlertSustainMin) { return $script:gatewayAlert }
    if ($script:gwAlertLastFire -and (($now - $script:gwAlertLastFire).TotalMinutes -lt $script:AlertRealertMin)) { return $script:gatewayAlert }
    $script:gwAlertLastFire = $now
    $script:gwAlertFired    = $true
    $mins = [math]::Round($sustain)
    $msg = "Gateway {0} sustained {1} min - {2}" -f $verdict, $mins, $detail
    $script:gatewayAlert = $msg
    Write-Event 'worker' 'alert.fire' @{ domain = 'gateway'; verdict = $verdict; sustainedMin = $mins; why = [string]$detail; channel = [string]$script:AlertNtfyTopic } ''
    Send-AlertNtfy 'Basalt gateway' "Remote access $verdict on $env:COMPUTERNAME (sustained $mins min): $detail"
    return $msg
}
# ---------- Wave B S4 seam: the remote enable/disable control key (2026-12-14) ----------
# GD reconciliation: the S4 tray toggle lives in the UI PROCESS and writes
# workerCtl['gatewayWanted']; the worker is a SEPARATE runspace, so a UI-side
# variable assignment alone never propagates. This sync runs before every
# slow-cadence probe: the Ctl key (when present) drives $script:GatewayWanted -
# the flag modules\gateway.ps1 reads for the 'off' verdict branch. An ABSENT key
# (never toggled) is a no-op - the flag keeps its load-time default ($true).
function Sync-GatewayWanted {
    $wv = Get-Ctl 'gatewayWanted'
    if ($null -ne $wv) { $script:GatewayWanted = [bool]$wv }
}

# ---------- resource gates (2026-12-19): RAM / GPU-VRAM / disk ----------
# The model load can be held up by a resource gate the companion used to sit out
# in silence (the RAM gate especially: the hidden launcher waits up to 3 min with
# no visible cue - the user just stares at a spinner). These functions evaluate
# the three gates every tick, latch ONE announcement per episode (the burst/alert
# edge pattern) and publish the states on every snapshot as 'gates' + the edge
# message as 'gateAnnounce'. The UI projects them (status.ps1: toast + auto-open
# of modules\gate-window.ps1); the worker never touches the UI.
function Find-LauncherTranscript {
    # The newest launcher transcript (logs\launcher-<date>-pid<N>.log - run-basalt.ps1's
    # Start-Transcript): the RAM gate's "waiting for RAM" lines live THERE, not in
    # the run-log the worker already tails. 60 s rescan, newest wins (the
    # engine-log discovery pattern). A NEW path attaches at the file's END: only
    # lines written after the attach count - the transcript carries no per-line
    # timestamps, so a stale episode's lines must never announce a gate the
    # worker never saw start (the state fallback in Invoke-GateCheck covers an
    # episode already in flight at companion start).
    $now = Get-Date
    if ($now -lt $script:transcriptScan) { return }
    $script:transcriptScan = $now.AddSeconds(60)
    try {
        $cand = Get-ChildItem $RunLogDir -Filter 'launcher-*.log' -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($cand -and $cand.FullName -ne $script:launcherTranscript) {
            $script:launcherTranscript = $cand.FullName
            $script:logOffsets[$cand.FullName] = @{ offset = $cand.Length }
            WLog "launcher transcript now: $($cand.FullName)"
        }
    } catch { Log-Throttled 'transcript-scan' $_.Exception.Message }
}
function Update-RamGateEvidence {
    # Tail the newest launcher transcript for the RAM gate's lines. Wait-RamBack
    # (run-basalt.ps1 - OBSERVE-ONLY, its logic is never touched) writes
    # "[basalt-ps1] waiting for RAM: X GiB free (want >= Y)" every 10 s WHILE it
    # waits, then either the gate passes silently or it writes "WARNING: starting
    # with only X GiB free" and starts anyway. Freshness: the gate is active only
    # while a waiting line was seen within 25 s (the launcher's own cadence is
    # 10 s) - a transcript that goes quiet ends the episode.
    Find-LauncherTranscript
    if (-not $script:launcherTranscript) { return }
    foreach ($line in (Read-NewLines $script:launcherTranscript $script:logOffsets)) {
        if ($line -match 'waiting for RAM: ([\d.]+) GiB free \(want >= (\d+)\)') {
            $script:ramGateFreeGiB = [double]$Matches[1]
            $script:ramGateNeedGiB = [double]$Matches[2]
            $script:ramGateSeenAt = Get-Date
        }
        elseif ($line -match 'WARNING: starting with only ([\d.]+) GiB free') {
            $script:ramGateSeenAt = $null   # the gate gave up waiting: the episode ends
        }
    }
}
function Get-GateFreeRamGiB {
    # Free RAM GiB for the gate checks: the status machine block when it answers,
    # else the OS/nvidia-smi fallback (10 s cache - no spawn storm). $null = unknown.
    if ($script:statusOk -and $script:status -and $script:status.machine -and $script:status.machine.ram) {
        try { return [double]$script:status.machine.ram.total_gib - [double]$script:status.machine.ram.used_gib } catch { }
    }
    $fb = Get-MemFallback
    if ($fb) { try { return $fb.ramTotal - $fb.ramUsed } catch { } }
    return $null
}
function Get-GateFreeVramMiB {
    # Free VRAM MiB for the gate checks: same source discipline as the RAM helper.
    if ($script:statusOk -and $script:status -and $script:status.machine -and $script:status.machine.gpu -and
        $script:status.machine.gpu.PSObject.Properties['total_mib']) {
        try { return [double]$script:status.machine.gpu.total_mib - [double]$script:status.machine.gpu.used_mib } catch { }
    }
    $fb = Get-MemFallback
    if ($fb -and $null -ne $fb.vramTotalGiB) { try { return ($fb.vramTotalGiB - $fb.vramGiB) * 1024 } catch { } }
    return $null
}
function Get-VramGateNeedMiB {
    # The VRAM a model load needs: the default entry's (models[0] - the preload)
    # min-free-vram-mib from basalt_config.json when set (the server's own gate
    # knob, OFF by default - service_core.py), else the companion-side floor
    # ($script:VramGateFloorMiB). 60 s cache; a broken config degrades to the floor.
    $now = Get-Date
    if ($now -lt $script:vramGateNeedAt) { return $script:vramGateNeedCfg }
    $script:vramGateNeedAt = $now.AddSeconds(60)
    $cfgNeed = $null
    try {
        $cfgPath = Join-Path $BasaltDir 'basalt_config.json'
        if (Test-Path $cfgPath) {
            $j = Get-Content $cfgPath -Raw -ErrorAction Stop | ConvertFrom-Json
            $m0 = @($j.models)[0]
            if ($m0 -and $m0.PSObject.Properties['min-free-vram-mib']) { try { $cfgNeed = [int]$m0.'min-free-vram-mib' } catch { $cfgNeed = $null } }
        }
    } catch { Log-Throttled 'vram-need-config' $_.Exception.Message }
    $script:vramGateNeedCfg = $cfgNeed
    return $cfgNeed
}
function Get-VramHolderSummary {
    # Best-effort VRAM holders for the announcement detail: nvidia-smi's compute-app
    # PIDs mapped to process names. On Windows (WDDM) NVML reports the PIDs but NOT
    # the per-process amounts (verified 2026-12-19: every row is [N/A]) - the list
    # still says WHO holds the card, which is what the announcement needs. Top 3 +
    # a count; the gate window lists them all. $null on failure. The worker owns
    # this blocking I/O (the UI thread never runs nvidia-smi for the announcement).
    try {
        $rows = @(& nvidia-smi --query-compute-apps=pid --format=csv,noheader,nounits 2>$null)
        if ($rows.Count -eq 0) { return $null }
        $names = @{}
        foreach ($p in @(Get-Process -ErrorAction SilentlyContinue)) { try { $names[[int]$p.Id] = $p.ProcessName } catch { } }
        $out = New-Object System.Collections.Generic.List[string]
        foreach ($r in $rows) {
            $c = ([string]$r) -split ','
            $procId = 0
            if ($c.Count -lt 1 -or -not [int]::TryParse($c[0].Trim(), [ref]$procId)) { continue }
            $nm = if ($names.ContainsKey($procId)) { $names[$procId] } else { 'pid' }
            $out.Add("$nm ($procId)")
        }
        $all = $out.ToArray()
        if ($all.Count -eq 0) { return $null }
        $tail = if ($all.Count -gt 3) { " +$($all.Count - 3) more" } else { '' }
        return (($all | Select-Object -First 3) -join ', ') + $tail
    } catch { return $null }
}
function Invoke-GateCheck([int]$launchCount) {
    # Evaluate the three resource gates + drive the announce/release edges. Runs
    # EVERY tick (the 2 s op / 10 s idle cadence - a gate must not wait on the
    # 60 s slow path). $launchCount is the launcher count the main loop already
    # computed (Get-LauncherRoots). Publishes $script:gateRam/gateVram/gateDisk +
    # $script:gateAnnounce (the message rides the snapshot ONLY on an edge tick,
    # so the UI toasts + auto-opens exactly once per episode).
    $now = Get-Date
    Update-RamGateEvidence

    # --- RAM gate: the launcher's Wait-RamBack (observe-only) ---
    $ramActive = $false
    if ($script:ramGateSeenAt -and (($now - $script:ramGateSeenAt).TotalSeconds -lt 25)) {
        $ramActive = $true   # transcript evidence: the launcher is waiting NOW
    }
    elseif ($launchCount -gt 0 -and -not $script:statusOk -and $script:lastLauncherUp -and $null -eq $script:lastServeStart) {
        # state fallback (transcript unavailable): a launcher is up, the server is
        # not answering, and the serve loop has NOT started since this launch (the
        # "==== start" epoch) - the launcher sits before Wait-RamBack's exit. The
        # free-RAM check below keeps it honest.
        $freeRam = Get-GateFreeRamGiB
        if ($null -ne $freeRam -and $freeRam -lt $script:RamGateGiB) {
            $ramActive = $true
            $script:ramGateFreeGiB = $freeRam
            $script:ramGateNeedGiB = $script:RamGateGiB
        }
    }
    if ($ramActive -and $null -ne $script:ramGateFreeGiB) {
        $script:gateRam = @{ resource = 'ram'; freeAmount = [math]::Round($script:ramGateFreeGiB, 1); neededAmount = $script:ramGateNeedGiB
                             detail = ('waiting for RAM: {0:N1} of {1:N0} GiB free' -f $script:ramGateFreeGiB, $script:ramGateNeedGiB)
                             since = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') }
    }
    else { $script:gateRam = $null }

    # --- GPU/VRAM gate: free VRAM below the model's need while it is unloaded ---
    $vramActive = $false
    $needMiB = Get-VramGateNeedMiB
    if ($null -eq $needMiB) { $needMiB = $script:VramGateFloorMiB }
    if ($script:statusOk -and $script:status) {
        $modelLoaded = $false
        if ($script:status.PSObject.Properties['loaded']) { $modelLoaded = [bool]$script:status.loaded }
        if (-not $modelLoaded) {
            $freeMiB = Get-GateFreeVramMiB
            if ($null -ne $freeMiB) { $script:vramGateFreeMiB = $freeMiB }
            $script:vramGateNeedSeenMiB = $needMiB
            $lineFresh = ($script:vramGateSeenAt -and (($now - $script:vramGateSeenAt).TotalSeconds -lt 120))
            if (($null -ne $freeMiB -and $freeMiB -lt $needMiB) -or $lineFresh) { $vramActive = $true }
        }
    }
    if ($vramActive) {
        $script:gateVram = @{ resource = 'vram'
                              freeAmount = $(if ($null -ne $script:vramGateFreeMiB) { [math]::Round($script:vramGateFreeMiB) } else { $null })
                              neededAmount = [math]::Round($needMiB)
                              holders = [string]$script:vramGateHolders
                              detail = $(if ($script:vramGateHolders) { "GPU held by $($script:vramGateHolders)" } else { 'GPU held by another program' })
                              since = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') }
    }
    else { $script:gateVram = $null }

    # --- disk gate: free space at/below the guard threshold while something wants
    # to start (the UI's prompt marker in the Ctl - disk.ps1 sets it when the
    # Confirm-DiskSpace prompt fires - or a launcher coming up with the disk low) ---
    $diskActive = $false
    $freeDisk = Get-FreeDiskGiB $Dir
    if ($null -ne $freeDisk -and $freeDisk -le $script:DiskGuardMinGiB) {
        $guardPrompt = $null
        try { $guardPrompt = Get-Ctl 'diskGate' } catch { }
        $startingUp = ($launchCount -gt 0 -and -not $script:statusOk)
        if ($guardPrompt -or $startingUp) {
            $diskActive = $true
            if ($guardPrompt -and $null -ne $guardPrompt.freeGiB) {
                try { $freeDisk = [double]$guardPrompt.freeGiB } catch { }
            }
            $script:gateDisk = @{ resource = 'disk'; freeAmount = [math]::Round($freeDisk, 1); neededAmount = $script:DiskGuardMinGiB
                                  detail = ('{0:N1} GiB free - below the {1:N0} GiB headroom the engine wants' -f $freeDisk, $script:DiskGuardMinGiB)
                                  since = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') }
        }
    }
    if (-not $diskActive) { $script:gateDisk = $null }

    # --- announce edges (the burst/alert pattern: the message rides the snapshot
    # ONLY on the tick a gate goes active; each latch re-arms when it clears) ---
    # Quickwins W1 #8 (2026-12-28): the ANNOUNCE edge is DAMPED - the
    # gate.hold/gate.release EVENTS (the transition + release edges below) and
    # the health reasons (Add-GateReasons) stay EXACT and fire on every
    # episode regardless; only the toast + the gate-window auto-open wait for
    # (a) the gate to be CONTINUOUSLY active >= $script:GateMinHoldSec (the
    # hold must prove itself - today's flap episodes mostly lasted 7-40 s) and
    # (b) the cooldown since the gate's LAST release >= $script:GateCooldownMin
    # (free VRAM hovering around the floor must not re-pop the window every
    # flap). Test-GateAnnounce (modules\notify.ps1) is the pure decision. The
    # knobs arrive via $Cfg; absent = 0 = inert (the pre-Wave-1 shape - the
    # harness stubs pin the undamped edges). The event latch (gateXFired) and
    # the announce latch (gateAnnounced) are SEPARATE from here on.
    $announces = New-Object System.Collections.Generic.List[string]
    if ($script:gateRam -and -not $script:gateRamFired) {
        $script:gateRamFired = $true
        $script:gateHoldSince['ram'] = $now
        $script:gateAnnounced['ram'] = $false
        Write-Event 'worker' 'gate.hold' @{ resource = 'ram'; freeGiB = $script:gateRam.freeAmount; needGiB = $script:gateRam.neededAmount; detail = [string]$script:gateRam.detail } ''
    }
    if ($script:gateRam -and -not $script:gateAnnounced['ram'] -and
        (Test-GateAnnounce 'ram' $script:gateHoldSince['ram'] $script:gateLastRelease['ram'] $now $script:GateMinHoldSec $script:GateCooldownMin)) {
        $script:gateAnnounced['ram'] = $true
        $announces.Add(('Load held - waiting for memory: {0:N1} of {1:N0} GiB free (the launcher waits up to 3 min, then starts with experts on SSD)' -f $script:gateRam.freeAmount, $script:gateRam.neededAmount))
    }
    if (-not $script:gateRam) {
        if ($script:gateRamFired) { $script:gateLastRelease['ram'] = $now }
        $script:gateRamFired = $false
        $script:gateAnnounced['ram'] = $false
    }
    if ($script:gateVram -and -not $script:gateVramFired) {
        $script:gateVramFired = $true
        $script:gateHoldSince['vram'] = $now
        $script:gateAnnounced['vram'] = $false
        if (-not $script:vramGateHolders) {
            $script:vramGateHolders = Get-VramHolderSummary   # blocking I/O rides the worker
            $script:vramHolderAt = $now
            if ($script:vramGateHolders) {
                $script:gateVram.holders = [string]$script:vramGateHolders
                $script:gateVram.detail = "GPU held by $($script:vramGateHolders)"
            }
        }
        Write-Event 'worker' 'gate.hold' @{ resource = 'vram'; freeMiB = $script:gateVram.freeAmount; needMiB = $script:gateVram.neededAmount; holders = [string]$script:vramGateHolders; detail = [string]$script:gateVram.detail } ''
    }
    if ($script:gateVram -and -not $script:gateAnnounced['vram'] -and
        (Test-GateAnnounce 'vram' $script:gateHoldSince['vram'] $script:gateLastRelease['vram'] $now $script:GateMinHoldSec $script:GateCooldownMin)) {
        $script:gateAnnounced['vram'] = $true
        # the announce composes HERE (a damped episode announces on a later
        # tick): the holder detail the transition/60 s-refresh kept fresh is
        # the same copy the undamped edge produces.
        if (-not $script:vramGateHolders) {
            $script:vramGateHolders = Get-VramHolderSummary
            $script:vramHolderAt = $now
            if ($script:vramGateHolders) {
                $script:gateVram.holders = [string]$script:vramGateHolders
                $script:gateVram.detail = "GPU held by $($script:vramGateHolders)"
            }
        }
        $held = if ($script:vramGateHolders) { "; held by $($script:vramGateHolders)" } else { '' }
        $announces.Add(("Load held - the GPU is busy: {0:N0} of {1:N0} MiB VRAM free, the model needs that much$held" -f $(if ($null -ne $script:gateVram.freeAmount) { [double]$script:gateVram.freeAmount } else { 0 }), [double]$script:gateVram.neededAmount))
    }
    if (-not $script:gateVram) {
        if ($script:gateVramFired) { $script:gateLastRelease['vram'] = $now }
        $script:gateVramFired = $false
        $script:gateAnnounced['vram'] = $false
    }
    if ($script:gateDisk -and -not $script:gateDiskFired) {
        $script:gateDiskFired = $true
        $script:gateHoldSince['disk'] = $now
        $script:gateAnnounced['disk'] = $false
        Write-Event 'worker' 'gate.hold' @{ resource = 'disk'; freeGiB = $script:gateDisk.freeAmount; needGiB = $script:gateDisk.neededAmount; detail = [string]$script:gateDisk.detail } ''
    }
    if ($script:gateDisk -and -not $script:gateAnnounced['disk'] -and
        (Test-GateAnnounce 'disk' $script:gateHoldSince['disk'] $script:gateLastRelease['disk'] $now $script:GateMinHoldSec $script:GateCooldownMin)) {
        $script:gateAnnounced['disk'] = $true
        $announces.Add(('Load held - disk low: {0:N1} of {1:N0} GiB free (the engine wants that headroom for logs, KV spill and caches)' -f $script:gateDisk.freeAmount, $script:gateDisk.neededAmount))
    }
    if (-not $script:gateDisk) {
        if ($script:gateDiskFired) { $script:gateLastRelease['disk'] = $now }
        $script:gateDiskFired = $false
        $script:gateAnnounced['disk'] = $false
    }
    # keep the VRAM gate's holder detail fresh while it stays active (the 60 s
    # cadence keeps the nvidia-smi call cheap; the window + the events read it)
    if ($script:gateVram -and (($now - $script:vramHolderAt).TotalSeconds -ge 60)) {
        $script:vramHolderAt = $now
        $h = Get-VramHolderSummary
        if ($h -and $h -ne [string]$script:gateVram.holders) {
            $script:vramGateHolders = $h
            $script:gateVram.holders = $h
            $script:gateVram.detail = "GPU held by $h"
        }
    }
    $script:gateAnnounce = if ($announces.Count -gt 0) { $announces -join '  /  ' } else { $null }

    # --- the release edge: every gate cleared after at least one was active ---
    $anyActive = [bool]$script:gateRam -or [bool]$script:gateVram -or [bool]$script:gateDisk
    if ($anyActive) { $script:gateAnyActive = $true }
    elseif ($script:gateAnyActive) {
        $script:gateAnyActive = $false
        Write-Event 'worker' 'gate.release' @{ message = 'all resource gates cleared' } ''
    }
}

# ---------- daily analytics aggregates (for the web sparklines + the cost row) ----------
# One row per retained daily CSV, newest first: gaps = the last gap_today cell (the
# counter is monotone within a day), decodeAvg = mean of the non-empty decode_tps cells.
# Streamed line-by-line; recomputed at most every 30 min (worker thread only).
# 2026-12-16 user follow-up: each row ALSO carries the per-day cost-comparison inputs -
#   energyWh  = the gpu_power_w integration (Get-GpuEnergyFromSamples, the same method
#               as the headline number; gaps > 300 s not attributed)
#   tokOutM   = estimated completion tokens: SUM decode_tPS x interval over consecutive
#               observations while the decode cell is present (decode is non-null only
#               while the engine is in flight), same 300 s gap cap. The UI turns these
#               into EUR per day (modules\cost.ps1 Get-DailyCostRows) against the
#               selected hosted model - the in-memory window (~67 min) cannot see a
#               whole day, the daily CSV is the truth.
# Quickwins W3 #26 (2026-12-28): two more ADDITIVE fields feed the daily digest
# (Get-DailyCostRows and every existing consumer ignore them):
#   firstTs/lastTs  = the day's first/last sample unix epoch seconds ($null when the
#                     file has no parseable row) - the digest's uptime % is their span
#                     over 86400 s (the companion's own sampling coverage of the day)
#   prefillAvg      = mean of the non-empty prefill_tps cells (the decodeAvg twin)
function Get-DailyAgg {
    try {
        $out = @()
        $inv = [System.Globalization.CultureInfo]::InvariantCulture
        $files = @(Get-ChildItem $AnalyticsDir -Filter 'basalt-samples-*.csv' -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 7)
        foreach ($f in $files) {
            $gaps = $null; $decSum = 0.0; $decN = 0; $preSum = 0.0; $preN = 0
            $firstTs = $null; $lastTs = $null
            $daySamples = New-Object System.Collections.Generic.List[object]
            $lines = [System.IO.File]::ReadAllLines($f.FullName)
            foreach ($ln in $lines) {
                if ($ln -like 'ts,*') { continue }   # header row - not data
                $c = $ln.Split(',')
                if ($c.Length -lt 13) { continue }
                if ($c[3]) { $decSum += [double]$c[3]; $decN++ }
                if ($c[4]) { $preSum += [double]$c[4]; $preN++ }
                if ($c[12] -ne '') { $gaps = [int]$c[12] }
                $ts = $null
                try { $ts = [datetime]::ParseExact($c[0], 'yyyy-MM-dd HH:mm:ss', $inv) } catch { continue }
                $tsE = [DateTimeOffset]::new($ts).ToUnixTimeSeconds()
                if ($null -eq $firstTs) { $firstTs = $tsE }
                $lastTs = $tsE
                $dec = $null
                if ($c.Length -ge 15 -and $c[3]) { try { $dec = [double]$c[3] } catch { $dec = $null } }
                $pw = $null
                if ($c.Length -ge 15 -and $c[14]) { try { $pw = [double]$c[14] } catch { $pw = $null } }
                $daySamples.Add([PSCustomObject]@{ tsE = $tsE; gpuPowerW = $pw; decode = $dec })
            }
            $energy = Get-GpuEnergyFromSamples $daySamples.ToArray()
            $tok = 0.0
            $prevTs = -1.0; $prevDec = -1.0
            foreach ($s in $daySamples) {
                if ($null -eq $s.decode) { $prevTs = -1.0; continue }
                if ($prevTs -ge 0) {
                    $dt = $s.tsE - $prevTs
                    if ($dt -gt 0 -and $dt -le 300) { $tok += $prevDec * $dt }
                }
                $prevTs = $s.tsE; $prevDec = [double]$s.decode
            }
            $d = $f.BaseName -replace '^basalt-samples-', ''
            $out += @{
                date      = ('{0}-{1}-{2}' -f $d.Substring(0,4), $d.Substring(4,2), $d.Substring(6,2))
                gaps      = $gaps
                decodeAvg = $(if ($decN -gt 0) { [math]::Round($decSum / $decN, 1) } else { $null })
                prefillAvg = $(if ($preN -gt 0) { [math]::Round($preSum / $preN, 1) } else { $null })
                energyWh  = $energy.wh
                tokOutM   = $(if ($daySamples.Count -gt 0) { [math]::Round($tok / 1e6, 3) } else { $null })
                firstTs   = $firstTs
                lastTs    = $lastTs
            }
        }
        return $out
    } catch { Log-Throttled 'daily-agg' $_.Exception.Message; return $script:dailyAgg }
}

# ---------- cost comparison: today's GPU-energy integration (2026-12-16) ----------
# Reads TODAY's analytics CSV (column contract: ts = 0, gpu_power_w = 14 - the M10
# columns appended AFTER gap_today, so index-based readers keep working) and integrates
# power into energy with Get-GpuEnergyFromSamples (modules\cost.ps1, pure). 60 s cache
# inside; called from the ~60 s slow-cadence branch only. Rows without a power cell
# (engine down / GPU-less host) leave wh/avgW $null - the page renders '-'. The
# $script:costPowerAgg result rides every snapshot as 'costPower'; the UI composes the
# rest (cloud side + savings) from state.json - the worker never needs the settings.
function Get-CostPowerAgg {
    try {
        $now = Get-Date
        if ($script:costPowerAgg -and (($now - $script:costPowerAt).TotalSeconds -lt 60)) { return $script:costPowerAgg }
        $agg = @{ rows = 0; powerN = 0; wh = $null; coveredHours = $null; avgW = $null }
        $file = Join-Path $AnalyticsDir ("basalt-samples-" + $now.ToString('yyyyMMdd') + ".csv")
        if (Test-Path $file) {
            $samples = New-Object System.Collections.Generic.List[object]
            $inv = [System.Globalization.CultureInfo]::InvariantCulture
            foreach ($ln in [System.IO.File]::ReadAllLines($file)) {
                if ($ln -like 'ts,*' -or -not $ln) { continue }   # header row / blank - not data
                $c = $ln.Split(',')
                if ($c.Length -lt 15) { continue }
                $ts = $null
                try { $ts = [datetime]::ParseExact($c[0], 'yyyy-MM-dd HH:mm:ss', $inv) } catch { continue }
                $w = $null
                if ($c[14]) { try { $w = [double]$c[14] } catch { $w = $null } }
                $samples.Add([PSCustomObject]@{ tsE = [DateTimeOffset]::new($ts).ToUnixTimeSeconds(); gpuPowerW = $w })
            }
            $agg = Get-GpuEnergyFromSamples $samples.ToArray()
        }
        $script:costPowerAgg = $agg
        $script:costPowerAt  = $now
        return $agg
    } catch {
        Log-Throttled 'cost-power' $_.Exception.Message
        return $script:costPowerAgg
    }
}

# ---------- daily digest (quickwins W3 #26, 2026-12-28) ----------
# The worker composes YESTERDAY's digest once per day - the first slow-cadence
# tick after 00:30 local - and latches it with a marker file
# (analytics\digest-<yyyyMMdd>.sent, keyed by the TARGET day; gitignored with
# the rest of analytics\). The marker's CONTENT is the composed digest JSON, so
# a worker respawn or a companion restart RESTORES it instead of recomposing -
# the marker file is the cross-restart latch, NOT a $script: variable (the UI
# and the worker are separate runspaces; the worker can be respawned).
# Composition reuses the EXISTING pure functions ONLY (no new I/O models):
#   Get-DailyAgg            - the per-day gaps/decodeAvg/prefillAvg/energyWh/
#                             tokOutM/firstTs/lastTs aggregates
#   cost.ps1 Get-CostSettings/Get-DailyCostRows - the per-day EUR (local/
#                             cloud/saved at the state's cost settings)
#   the events.jsonl tail   - yesterday's alert.fire/gate.hold/health.burst
#                             episode counts
#   state.json              - the engine update flags (raw read; the worker
#                             never dot-sources state.ps1)
# Delivery: the ntfy POST (the M3 channel - empty topic = local-only), the
# digest.daily event, and the snapshot's 'digest' field (null until the first
# composition). The UI side: status.ps1 toasts the one-liner ONCE per digest
# date (quiet-hours HELD - the W1 gateway-transition pattern) and timers.ps1
# posts the digest to the web dashboard as its own {type:'digest'} message
# (web\CONTRACT.md documents the shape; the page renders '-' per null field).
function Get-DigestMarkerPath([datetime]$day) {
    # The idempotency latch for one digest day: analytics\digest-<yyyyMMdd>.sent
    # keyed by the TARGET day (the digest composed at 00:30 on the 28th for the
    # 27th is digest-<the 27th>.sent - the name says WHICH day it reports).
    return (Join-Path $AnalyticsDir ('digest-' + $day.ToString('yyyyMMdd') + '.sent'))
}
function Read-DigestMarker([string]$path) {
    # The composed digest from the marker's content ($null on absence/garbage -
    # a corrupt marker degrades to "no digest", never to a throw; the file is
    # one small JSON object).
    try {
        if (-not (Test-Path $path)) { return $null }
        $raw = ([string](Get-Content $path -Raw -ErrorAction Stop)).Trim()
        if (-not $raw) { return $null }
        $d = $raw | ConvertFrom-Json
        if ($d -isnot [System.Management.Automation.PSCustomObject]) { return $null }
        return $d
    } catch { return $null }
}
function Write-DigestMarker([string]$path, $digest) {
    # Writes the digest JSON as the marker's content (existence = composed;
    # content = restorable). Best-effort with ONE deliberate hard rule: a
    # FAILED write defers the whole delivery (no event, no ntfy, no in-memory
    # digest) so a persistently unwritable disk can never duplicate the daily
    # event/ntfy - the next tick simply retries. $true when written.
    try {
        $dir = Split-Path -Parent $path
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        [System.IO.File]::WriteAllText($path, ($digest | ConvertTo-Json -Depth 6 -Compress), (New-Object System.Text.UTF8Encoding($false)))
        return $true
    } catch { return $false }
}
function Read-DigestEvents([datetime]$day) {
    # The target day's events from events.jsonl. Rotation makes >5 MB copies
    # .1/.2/.3 - the current file + .1 cover any day boundary (a day older
    # than that degrades to zero counts, never to a throw). The cheap date
    # filter runs on the raw line before the JSON parse.
    $out = New-Object System.Collections.Generic.List[object]
    $prefix = $day.ToString('yyyy-MM-dd')
    $evFile = Join-Path $Dir 'events.jsonl'
    foreach ($f in @($evFile, "$evFile.1")) {
        try {
            if (-not (Test-Path $f)) { continue }
            foreach ($ln in [System.IO.File]::ReadAllLines($f)) {
                if (-not $ln) { continue }
                if ($ln.IndexOf('"ts":"' + $prefix) -lt 0) { continue }
                try { $o = $ln | ConvertFrom-Json; if ($o) { $out.Add($o) } } catch { }
            }
        } catch { }
    }
    return $out.ToArray()
}
function Read-DigestState {
    # state.json parsed for the digest (the engine update flags + the cost
    # settings). Absence/garbage degrades to $null (null update flags + the
    # default cost settings downstream - never a throw).
    try {
        $p = Join-Path $Dir 'state.json'
        if (-not (Test-Path $p)) { return $null }
        $st = Get-Content $p -Raw -ErrorAction Stop | ConvertFrom-Json
        if ($st -is [System.Management.Automation.PSCustomObject]) { return $st }
        return $null
    } catch { return $null }
}
function Format-DigestSavedLine($d) {
    # The ONE-LINE morning toast copy (the plan's example: "Yesterday: saved
    # EUR X, N gaps, all quiet"). Pure; the harness pins every variant.
    # saved/gaps degrade to '-' per null field; the incident tail lists the
    # NON-ZERO alert/gate/burst counts, else "all quiet".
    $saved = if ($null -ne $d.savedEur) { 'saved EUR {0:0.##}' -f [double]$d.savedEur } else { 'saved -' }
    $gaps  = if ($null -ne $d.gaps)     { '{0} gaps' -f [int]$d.gaps } else { 'gaps -' }
    $inc = @()
    if ([int]$d.alerts -gt 0) { $inc += ('{0} alert{1}'   -f [int]$d.alerts, $(if ([int]$d.alerts -gt 1) { 's' } else { '' })) }
    if ([int]$d.gates  -gt 0) { $inc += ('{0} gate hold{1}' -f [int]$d.gates,  $(if ([int]$d.gates  -gt 1) { 's' } else { '' })) }
    if ([int]$d.bursts -gt 0) { $inc += ('{0} burst{1}'   -f [int]$d.bursts, $(if ([int]$d.bursts -gt 1) { 's' } else { '' })) }
    $tail = if ($inc.Count -gt 0) { $inc -join ', ' } else { 'all quiet' }
    return ('Yesterday: {0}, {1}, {2}' -f $saved, $gaps, $tail)
}
function Compose-Digest($dailyRows, $events, $stateObj, [datetime]$day, [datetime]$now) {
    # The PURE composition - every input is an explicit parameter (the harness
    # feeds fixtures; the production driver is Invoke-DigestCheck). Never
    # throws; every field may individually be $null (a day without data) and
    # renders '-' downstream. uptimePct = the target day's SAMPLED SPAN
    # ((lastTs-firstTs)/86400, capped at 100, 0.1 resolution) - the
    # companion's own sampling coverage of that day; a day the companion never
    # ran has no row -> every data field null (the counts stay honest zeros).
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $dayStr = $day.ToString('yyyy-MM-dd', $inv)
    # the target day's aggregate row (Get-DailyAgg shape; the date read goes
    # through Get-CostAggField - the hashtable/PSCustomObject trap)
    $row = $null
    foreach ($r in @($dailyRows)) {
        if (-not $r) { continue }
        if ((Get-CostAggField $r 'date') -eq $dayStr) { $row = $r; break }
    }
    $gaps = $null; $decAvg = $null; $preAvg = $null; $wh = $null; $tok = $null; $upPct = $null
    if ($row) {
        $v = Get-CostAggField $row 'gaps';        if ($null -ne $v) { $gaps = [int]$v }
        $v = Get-CostAggField $row 'decodeAvg';   if ($null -ne $v) { $decAvg = [double]$v }
        $v = Get-CostAggField $row 'prefillAvg';  if ($null -ne $v) { $preAvg = [double]$v }
        $v = Get-CostAggField $row 'energyWh';    if ($null -ne $v) { $wh = [double]$v }
        $v = Get-CostAggField $row 'tokOutM';     if ($null -ne $v) { $tok = [double]$v }
        $fTs = Get-CostAggField $row 'firstTs'; $lTs = Get-CostAggField $row 'lastTs'
        if ($null -ne $fTs -and $null -ne $lTs -and [double]$lTs -gt [double]$fTs) {
            $upPct = [math]::Round(100.0 * ([double]$lTs - [double]$fTs) / 86400.0, 1)
            if ($upPct -gt 100.0) { $upPct = 100.0 }
        }
    }
    # the per-day EUR via the EXISTING pure composition (Get-DailyCostRows at
    # the state's cost settings; defaults on absence - Get-CostSettings). NB the
    # comma-return trap (the cost.ps1 contract): Get-DailyCostRows returns
    # ,$array - wrapping it in @() would NEST it (one element = the inner
    # array), so the result is iterated directly.
    $set = Get-CostSettings $stateObj
    $crow = $null
    foreach ($r in (Get-DailyCostRows @($dailyRows) $null $set)) {
        if ($r -and (Get-CostAggField $r 'date') -eq $dayStr) { $crow = $r; break }
    }
    $locEur = $null; $cloEur = $null; $savEur = $null
    if ($crow) {
        $v = Get-CostAggField $crow 'localEur'; if ($null -ne $v) { $locEur = [double]$v }
        $v = Get-CostAggField $crow 'cloudEur'; if ($null -ne $v) { $cloEur = [double]$v }
        $v = Get-CostAggField $crow 'savedEur'; if ($null -ne $v) { $savEur = [double]$v }
    }
    # the target day's episode counts (the events tail; the date filter is the
    # ts prefix - both the PSCustomObject (events.jsonl parse) and the
    # hashtable shapes read tolerantly)
    $alerts = 0; $gates = 0; $bursts = 0
    foreach ($ev in @($events)) {
        if (-not $ev) { continue }
        $ts = $null; $name = $null
        if ($ev -is [System.Collections.IDictionary]) {
            if ($ev.Contains('ts'))    { $ts = [string]$ev['ts'] }
            if ($ev.Contains('event')) { $name = [string]$ev['event'] }
        } else {
            if ($ev.PSObject.Properties['ts'])    { $ts = [string]$ev.ts }
            if ($ev.PSObject.Properties['event']) { $name = [string]$ev.event }
        }
        if (-not $ts -or $ts.Length -lt 10 -or $ts.Substring(0, 10) -ne $dayStr) { continue }
        switch ($name) {
            'alert.fire'   { $alerts++ }
            'gate.hold'    { $gates++ }
            'health.burst' { $bursts++ }
        }
    }
    # the engine update flags from state (installed/latest; available = a
    # different latest present)
    $engUpd = $null
    if ($stateObj -and $stateObj.PSObject.Properties['engine']) {
        $eng = $stateObj.engine
        if ($eng -and $eng -isnot [string]) {
            $inst = $null; $lat = $null
            if ($eng.PSObject.Properties['installed'] -and $eng.installed) { $inst = [string]$eng.installed }
            if ($eng.PSObject.Properties['latest']    -and $eng.latest)    { $lat = [string]$eng.latest }
            $engUpd = @{ installed = $inst; latest = $lat; available = [bool]($lat -and ($lat -ne $inst)) }
        }
    }
    $d = @{
        date         = $dayStr
        composedAt   = $now.ToString('yyyy-MM-dd HH:mm:ss', $inv)
        uptimePct    = $upPct
        gaps         = $gaps
        decodeAvg    = $decAvg
        prefillAvg   = $preAvg
        tokOutM      = $tok
        energyWh     = $wh
        energyEur    = $locEur
        cloudEur     = $cloEur
        savedEur     = $savEur
        alerts       = $alerts
        gates        = $gates
        bursts       = $bursts
        engineUpdate = $engUpd
    }
    $d.savedLine = Format-DigestSavedLine $d
    return $d
}
function Send-DigestNtfy([string]$title, [string]$body) {
    # The digest push on the M3 ntfy channel (the SAME topic the alerts use -
    # empty = local-only). Priority 3 like the alerts; the tag sets the tone
    # (a daily report, not a siren).
    if (-not $script:AlertNtfyTopic) { return }
    try {
        Invoke-RestMethod -Method Post -Uri ('https://ntfy.sh/' + $script:AlertNtfyTopic) -Body $body -TimeoutSec 5 -Headers @{ Title = $title; Priority = '3'; Tags = 'chart_increasing' } | Out-Null
    } catch { try { Log-Throttled 'digest-ntfy' $_.Exception.Message } catch { } }
}
function Invoke-DigestCheck {
    # The per-tick driver - called from the ~60 s slow-cadence block (the
    # worker owns the blocking I/O; the digest is not urgent). Latch
    # semantics: an EXISTING marker with no in-memory digest RESTORES it (a
    # respawn never recomposes - and the dashboard line survives); otherwise
    # the first tick after 00:30 local whose target-day marker is absent
    # COMPOSES + delivers (marker write first - a failed write defers
    # everything, no duplicates). The optional $now parameter is the harness
    # seam (the production call passes nothing).
    param($now)
    try {
        if (-not $now) { $now = Get-Date }
        $yday = $now.AddDays(-1).Date
        $marker = Get-DigestMarkerPath $yday
        if (Test-Path $marker) {
            if (-not $script:digest) { $script:digest = Read-DigestMarker $marker }
            return
        }
        $gate = $now.Date.AddHours(0).AddMinutes(30)
        if ($now -lt $gate) { return }   # before 00:30: the day has not settled
        $rows = Get-DailyAgg
        $events = Read-DigestEvents $yday
        $st = Read-DigestState
        $d = Compose-Digest $rows $events $st $yday $now
        if (-not (Write-DigestMarker $marker $d)) {
            Log-Throttled 'digest' 'the marker write failed - delivery deferred (retry next tick)'
            return
        }
        Write-Event 'worker' 'digest.daily' @{ date = [string]$d.date; uptimePct = $d.uptimePct; gaps = $d.gaps; decodeAvg = $d.decodeAvg; prefillAvg = $d.prefillAvg; tokOutM = $d.tokOutM; energyWh = $d.energyWh; energyEur = $d.energyEur; cloudEur = $d.cloudEur; savedEur = $d.savedEur; alerts = $d.alerts; gates = $d.gates; bursts = $d.bursts; message = [string]$d.savedLine } ''
        Send-DigestNtfy 'Basalt daily digest' ("{0} - see the dashboard daily row." -f [string]$d.savedLine)
        $script:digest = $d
        WLog "digest: composed for $($d.date) ($($d.savedLine))"
    } catch { Log-Throttled 'digest' $_.Exception.Message }
}

# ---------- main loop ----------
function Get-Ctl($k) {
    # ConcurrentDictionary's indexer THROWS KeyNotFoundException on a missing key (unlike
    # a hashtable's $null), so every control read goes through TryGetValue.
    $v = $null; if ($Ctl.TryGetValue($k, [ref]$v)) { $v }
}
$script:wdLogCount = 0
WLog 'worker loop starting'
Write-Event 'worker' 'worker.start' @{ pid = $PID; mode = [string]$script:mode } ''
while ($true) {
    try {
        if ([bool](Get-Ctl 'cancel')) { break }

        $ok = Test-Status
        $modeDetected = $null
        if ($ok -and $script:status -and $script:status.PSObject.Properties['service'] -and [string]$script:status.service -eq 'strata') { $modeDetected = 'strata' }
        elseif ($ok) { $modeDetected = 'basalt' }
        # keep the run-log/serve-line gating in sync with whatever the UI committed
        try { $script:mode = [string](Get-Ctl 'mode') } catch {}

        Tail-Logs
        $script:thermal = Get-GpuThermal   # M10: thermal probe on the 10 s cache
        Add-Sample | Out-Null

        # process-tree counts ride the gate checks too (they were snapshot-only;
        # moving them up costs nothing - the worker owns the CIM queries)
        $serveCount = 0; $launchCount = 0
        try { $serveCount = @(Get-ServeRoots).Count } catch { Log-Throttled 'serve-count' $_.Exception.Message }
        try { $launchCount = @(Get-LauncherRoots).Count } catch { Log-Throttled 'launcher-count' $_.Exception.Message }

        # Resource gates (2026-12-19): the RAM/VRAM/disk gate evaluation + the
        # announce edge ride EVERY tick (the 2 s op / 10 s idle cadence - a gate
        # must not wait on the 60 s slow path). The states ride the snapshots as
        # 'gates'; the announcement rides 'gateAnnounce' on the edge tick only.
        # Quickwins W1 #8 (2026-12-28): the announce edge is DAMPED (hold +
        # cooldown via the $Cfg knobs) - the gate states, the health reasons
        # and the gate.hold/release events stay exact on every tick.
        Invoke-GateCheck $launchCount

        $health = Get-HealthNew
        $burst  = Get-BurstMessage
        # M3: sustained-level escalation (edge -> snapshot.alert). Quickwins
        # W1 #7: $launchCount feeds the stop-aware suppression (an intentional
        # stop with no launcher up does not escalate).
        $alert  = Invoke-AlertCheck $launchCount

        # Wave A: the slow-cadence gateway/tailnet probe (~60 s; the 2 s fast path
        # above never waits on it). First run ~15 s after start so the first
        # snapshots paint without it; $script:gatewayState stays $null until then.
        # Wave B rides the SAME cadence: S5 the alert latch on the fresh verdict,
        # S2 the peer probe, S1 the access-log tail (+ the S6 delta inputs).
        if ((Get-Date) -ge $script:gatewayProbeAt) {
            $script:gatewayProbeAt = (Get-Date).AddSeconds(60)
            Sync-GatewayWanted        # S4 seam: the Ctl toggle drives GatewayWanted BEFORE the probe
            Invoke-GatewayProbe
            # S5: the independent gateway-alert latch (design decision 5: NOT
            # op-suppressed - a handoff never touches caddy/tailscale; it is a
            # different failure domain from M3's health engine).
            if ($script:gatewayState) {
                Invoke-GatewayAlertCheck ([string]$script:gatewayState.verdict) ([string]$script:gatewayState.detail) | Out-Null
            }
            # S2: tailnet peer visibility - $null on probe failure (the contract;
            # assigned unconditionally so a stale list can never outlive a failed probe)
            $script:gatewayPeers = Get-TailscalePeers
            # S1: the access-log tail + the S6 engine/proxied delta inputs
            Read-GatewayAccessLog
            # Cost comparison (2026-12-16): today's GPU-energy integration from the
            # analytics CSV (60 s cache inside the function); rides the snapshots as
            # 'costPower' until the next cycle refreshes it.
            $script:costPowerAgg = Get-CostPowerAgg
            # Daily digest (quickwins W3 #26, 2026-12-28): compose YESTERDAY's
            # digest once per day (the first tick after 00:30 local; the
            # analytics\digest-<yyyyMMdd>.sent marker file is the idempotency
            # latch AND the restore source - a respawn never recomposes).
            # Rides the snapshots as 'digest' ($null until the first
            # composition - the null-until-first-probe contract).
            Invoke-DigestCheck
        }

        if ((Get-Date) -gt $script:dailyAt.AddMinutes(30) -or $null -eq $script:dailyAgg) {
            $script:dailyAgg = Get-DailyAgg; $script:dailyAt = Get-Date
        }

        $machineFb = $null
        if (-not ($script:statusOk -and $script:status -and $script:status.machine -and $script:status.machine.ram -and $script:status.machine.gpu)) {
            $machineFb = Get-MemFallback
        }

        $statusRaw = $null
        if ($script:status) { try { $statusRaw = ConvertTo-Json $script:status -Compress -Depth 10 } catch { Log-Throttled 'status-json' $_.Exception.Message } }

        $epoch = { param($l) $o = New-Object System.Collections.Generic.List[long]; foreach ($e in $l) { $o.Add([DateTimeOffset]::new($e).ToUnixTimeSeconds()) }; $o.ToArray() }

        $script:seq++
        $snap = @{
            type = 'snap'; seq = $script:seq; ts = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
            statusOk = [bool]$script:statusOk; statusRaw = $statusRaw; modeDetected = $modeDetected
            samples  = @($script:samples.ToArray())
            gapToday = [int]$script:gapToday; ramToday = [int]$script:ramToday
            gapEvents = & $epoch $script:gapEvents; ramEvents = & $epoch $script:ramEvents
            health = [string]$health.level; healthWhy = (@($health.why) -join ' - ')
            burst = $burst
            alert = $alert
            serveTreeCount = [int]$serveCount; launcherCount = [int]$launchCount
            liveRate = $script:liveRate; lastDone = $script:lastDone; expertHit = $script:expertHit
            machineFb = $machineFb; thermal = $script:thermal; engineLog = $script:engineLog; daily = @($script:dailyAgg)
            gateway = $script:gatewayState   # Wave A G1: $null until the first ~60 s probe
            gatewayAccess = (Get-GatewayAccessSnapshot)   # Wave B S1/S6: $null before the first cycle
            gatewayPeers = $script:gatewayPeers           # Wave B S2: $null until the first peer probe
            gatewayAlert = $script:gatewayAlert           # Wave B S5: persistent message, $null = none
            costPower = $script:costPowerAgg              # cost comparison (2026-12-16): today's GPU-energy integration, $null until the first ~60 s cycle
            digest = $script:digest                       # quickwins W3 #26 (2026-12-28): yesterday's composed digest, $null until the first composition (once daily after 00:30, marker-latched)
            gates = @{ ram = $script:gateRam; vram = $script:gateVram; disk = $script:gateDisk }   # resource gates (2026-12-19): each $null (inactive) or the gate state
            gateAnnounce = $script:gateAnnounce           # the announcement, ONLY on the tick a gate goes active (the burst/alert edge pattern); quickwins W1 #8 damps it (hold + cooldown) - the states/events stay exact
        }
        if ($Queue.Count -gt 40) { $Queue.Clear() }   # UI stopped draining - never grow unbounded
        $Queue.Enqueue($snap)
    } catch {
        # a broken tick must never kill the loop; the UI respawns the pipeline if it ever ends
        Log-Throttled 'worker tick' $_.Exception.Message
    }

    # sleep to the next cadence target, wake-able by 'cancel' / 'pollNow'
    $targetMs = 10000; try { if ([bool](Get-Ctl 'op')) { $targetMs = 2000 } } catch {}
    $t0 = Get-Date
    while ($true) {
        if ([bool](Get-Ctl 'cancel')) { break }
        $rm = $null
        if ($Ctl.ContainsKey('pollNow') -and $Ctl.TryRemove('pollNow', [ref]$rm)) { break }
        if (((Get-Date) - $t0).TotalMilliseconds -ge $targetMs) { break }
        Start-Sleep -Milliseconds 120
    }
    if ([bool](Get-Ctl 'cancel')) { break }
}
Write-Event 'worker' 'worker.stop' @{ pid = $PID } ''
WLog 'worker loop ended (cancel)'
