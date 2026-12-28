# basalt-companion module: UI-side status projection (entry: basalt-companion.ps1)
# 2026-12-13 UI-thread split: the polling itself (HTTP, nvidia-smi/CIM, log tails,
# sampling, health evaluation) moved to modules\worker.ps1 (background pipeline). What
# remains HERE is the read-only projection: apply the worker's snapshot to the $script:
# display state that every consumer (dashboard head, tray text, menu labels, charts,
# models, KV) keeps reading unchanged, plus the tiny formatters. Never run standalone.
#
# Wave A (2026-12-14): $script:gatewayState - the tailnet/gateway probe result (G1+G6)
# projected from the worker's snapshot 'gateway' field. $null until the worker's first
# slow-cadence probe lands (~60 s); every consumer MUST tolerate $null. The shape is
# the Get-GatewayStatus hashtable (modules\gateway.ps1): verdict/caddyUp/scopeOk/
# tokenOk/tailscaleUp/ipDrift/backendOk/detail/ip/port (+ liveIp, tokenFingerprint).
#
# Wave B (2026-12-14): three more projections, same discipline (Update-FromSnapshot
# is the ONLY writer; every consumer MUST tolerate $null):
#   $script:gatewayAccess - S1/S6: @{ remoteToday; localToday; unauth401;
#       lastRemoteAgo; remoteInFlight }. localToday and remoteInFlight are
#       $null when not derivable (engine down / attribution unknown).
#   $script:gatewayPeers  - S2: @(@{ dnsName; online; lastSeen }); $null until the
#       worker's first peer probe or on probe failure.
#   $script:gatewayAlert  - S5: the PERSISTENT gateway-alert message (one per
#       down/degraded episode sustained past 5 min, growing on each 30-min
#       re-alert, $null when the verdict recovers). status.ps1 PROJECTS it only -
#       the TOAST is timers.ps1's (GD reconciliation 2026-12-14: it toasts the
#       edge with its own change-detection).
#
# Cost comparison (2026-12-16): $script:costPower - the worker's today-GPU-energy
# integration from the analytics CSV (@{ rows; powerN; wh; coveredHours; avgW };
# $null until the first ~60 s cycle). dashboard-wv2.ps1 composes the full
# cloud-vs-local comparison from it + state.json (modules\cost.ps1 pure functions).
#
# Resource gates (2026-12-19): $script:gateState - the worker's RAM/VRAM/disk gate
# states projected from the snapshot's 'gates' field (each cell $null = inactive;
# $null itself until the first snapshot). The announce edge ($snap.gateAnnounce,
# set by the worker only on the tick a gate goes active) toasts + auto-opens the
# resource window (modules\gate-window.ps1) - once per episode, the burst pattern.
#
# Quickwins W1 (2026-12-28): the notification policy (modules\notify.ps1) gates
# the LOCAL toast consumption below - Test-NotifyQuiet suppresses the burst /
# alert / gate-announce toasts + the gate-window auto-open during quiet hours
# (or the one-shot mute). The projection itself is unchanged: every $script:
# field below stays exact regardless (the events + the ntfy POSTs keep firing;
# a remote alert is for the phone, not the room).
#
# Quickwins W3 (2026-12-28): $script:digest - the worker's composed digest for
# YESTERDAY (once daily after 00:30, marker-latched; $null until the first
# composition) projected from the snapshot's 'digest' field. The morning toast
# is a FOURTH Test-NotifyQuiet consumption site below (one per digest date,
# held during quiet hours - the W1 pattern). timers.ps1 posts the digest to
# the web dashboard as its own {type:'digest'} message (web\CONTRACT.md).

# ---------- gateway/tailnet display state (Wave A G1; written ONLY by Update-FromSnapshot) ----------
$script:gatewayState = $null
# Wave B (2026-12-14): the S1/S2/S5 projections - same discipline (written ONLY by
# Update-FromSnapshot; every consumer tolerates $null before the worker's first
# slow-cadence cycle and on probe failure).
$script:gatewayAccess = $null   # S1/S6: remoteToday/localToday/unauth401/lastRemoteAgo/remoteInFlight
$script:gatewayPeers  = $null   # S2: @(@{ dnsName; online; lastSeen })
$script:gatewayAlert  = $null   # S5: the persistent gateway-alert message ($null = none)
# Cost comparison (2026-12-16): the worker's today-GPU-energy integration
# (@{ rows; powerN; wh; coveredHours; avgW }), written ONLY by Update-FromSnapshot.
# $null until the worker's first ~60 s cycle - the dashboard renders '-' until then.
$script:costPower = $null
# Daily digest (quickwins W3 #26, 2026-12-28): the worker's composed digest for
# YESTERDAY, written ONLY by Update-FromSnapshot ($null until the first
# composition - the null-until-first-probe contract; the worker composes once
# daily after 00:30 and latches it with the analytics marker file). The morning
# toast fires ONCE per digest date - digestToasted is the date tracker, and
# quiet hours HOLD the edge (the W1 gateway-transition pattern: the tracker
# advances only when the toast actually fires).
$script:digest = $null
$script:digestToasted = ''
# Resource gates (2026-12-19): $script:gateState - the worker's three gate states
# (@{ ram; vram; disk }, each cell $null (inactive) or @{ resource; freeAmount;
# neededAmount; detail; since }), projected from the snapshot's 'gates' field.
# Written ONLY by Update-FromSnapshot; every consumer MUST tolerate $null cells.
# The gate window (modules\gate-window.ps1) adapts to whichever gate is active.
$script:gateState = $null

# ---------- RAM/VRAM/GPU phrase (dashboard head + tray tooltip), from snapshot fields ----------
function Get-MemTxt {
    # One RAM/VRAM/GPU phrase for the dashboard head and the tray tooltip, either mode.
    $s = $script:status
    # M10: GPU temperature rides the same phrase when the worker reported it.
    $th = ''
    if ($script:thermal -and $null -ne $script:thermal.gpuTempC) { $th = "  -  GPU $([math]::Round([double]$script:thermal.gpuTempC)) C" }
    if ($s -and $s.machine -and $s.machine.ram -and $s.machine.gpu) {
        return "RAM $([math]::Round([double]$s.machine.ram.used_gib,1))/$($s.machine.ram.total_gib) GiB  -  VRAM $([math]::Round([double]$s.machine.gpu.used_mib/1024.0,1))/$([math]::Round([double]$s.machine.gpu.total_mib/1024.0,1)) GiB  -  GPU $($s.machine.gpu.util_pct)%$th"
    }
    $fb = $script:memFb
    if ($fb) {
        return "RAM $([math]::Round($fb.ramUsed,1))/$([math]::Round($fb.ramTotal,1)) GiB  -  VRAM $([math]::Round($fb.vramGiB,1))/$([math]::Round($fb.vramTotalGiB,1)) GiB  -  GPU $([math]::Round($fb.gpuPct))%$th"
    }
    return ''
}

# ---------- mode (basalt | strata) ----------
function Set-Mode([string]$m, [string]$why) {
    if ($m -ne 'basalt' -and $m -ne 'strata') { return }
    if ($m -eq $script:mode) { return }
    $script:mode = $m
    # per-request metrics from the old backend are stale the moment the mode flips
    # (the worker resets its copies on its own next tick - this mirrors them away NOW
    # so no label shows a cross-backend rate in the meantime)
    $script:liveRate = $null; $script:lastDone = $null; $script:expertHit = $null
    if ($script:chHit -and $script:chHit.Tag) {
        $script:chHit.Tag.Title = if ($m -eq 'strata') { 'expert cache hit' } else { 'conversation cache hit' }
    }
    $script:state.mode = $m
    $script:state.modeSince = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    Save-State
    try { if ($script:workerCtl) { $script:workerCtl['mode'] = $m } } catch {}
    CLog "mode -> $m ($why)"
}

# ---------- formatters ----------
function Format-Ago($epochSec) {
    try {
        if ($null -eq $epochSec) { return 'n/a' }   # missing field degrades this one label
        $t = [DateTimeOffset]::FromUnixTimeSeconds([double]$epochSec).LocalDateTime
        $d = (Get-Date) - $t
        if ($d.TotalSeconds -lt 90) { return "$([math]::Round($d.TotalSeconds))s ago" }
        if ($d.TotalMinutes -lt 90) { return "$([math]::Round($d.TotalMinutes))m ago" }
        return "$([math]::Round($d.TotalHours,1))h ago"
    } catch { return 'n/a' }
}
function FmtNum($v) { if ($null -eq $v) { return '-' } return ('{0:0.##}' -f [double]$v) }

# ---------- snapshot application (the ONLY writer of the display state below) ----------
function Update-FromSnapshot($snap) {
    try {
        $prevHealth = $script:health
        $script:statusOk = [bool]$snap.statusOk
        if ($snap.statusRaw) {
            try { $script:status = $snap.statusRaw | ConvertFrom-Json } catch { Log-Throttled 'status-json-ui' $_.Exception.Message }
        } else {
            $script:status = $null
        }
        if ($snap.modeDetected) { Set-Mode ([string]$snap.modeDetected) '/v1/status service field (worker)' }

        # full sample window each snapshot (full-state snapshots -> loss-free discards)
        $script:samples.Clear()
        foreach ($s in @($snap.samples)) { $script:samples.Add($s) }

        $script:gapToday = [int]$snap.gapToday
        $script:ramToday = [int]$snap.ramToday
        $script:gapEvents.Clear()
        foreach ($e in @($snap.gapEvents)) { $script:gapEvents.Add([DateTimeOffset]::FromUnixTimeSeconds([long]$e).LocalDateTime) }
        $script:ramEvents.Clear()
        foreach ($e in @($snap.ramEvents)) { $script:ramEvents.Add([DateTimeOffset]::FromUnixTimeSeconds([long]$e).LocalDateTime) }
        # raw epoch arrays for the web page (no UI-side re-conversion - see dashboard-wv2)
        $script:gapEpoch = @($snap.gapEvents)
        $script:ramEpoch = @($snap.ramEvents)

        $script:liveRate = $snap.liveRate
        $script:lastDone = $snap.lastDone
        $script:expertHit = $snap.expertHit
        $script:memFb = $snap.machineFb
        $script:thermal = $snap.thermal   # M10: GPU temp/power (null on GPU-less hosts)
        # Wave A G1: the gateway/tailnet probe result. Full-state snapshots carry the
        # key on every snapshot ($null before the worker's first ~60 s probe) - assign
        # unconditionally so a stale verdict can never outlive the worker's own state.
        $script:gatewayState = $snap.gateway
        # Wave B S1/S2/S5: the same unconditional-assign discipline (a missing key
        # projects $null - the pre-first-cycle window and the legacy-shape tolerance).
        $script:gatewayAccess = $snap.gatewayAccess
        $script:gatewayPeers  = $snap.gatewayPeers
        # S5: PROJECT ONLY - the toast belongs to timers.ps1 (GD reconciliation
        # 2026-12-14: timers.ps1 toasts the gatewayAlert edge with its own
        # change-detection; a toast here double-fired every episode).
        $script:gatewayAlert = $snap.gatewayAlert
        # Cost comparison (2026-12-16): the worker's today-GPU-energy integration.
        # Same unconditional-assign discipline (a missing key projects $null - the
        # pre-first-cycle window and the legacy-shape tolerance).
        $script:costPower = $snap.costPower
        # Daily digest (quickwins W3 #26): the same unconditional-assign
        # discipline - a missing key projects $null (the pre-first-composition
        # window and the legacy-shape tolerance).
        $script:digest = $snap.digest
        # Resource gates (2026-12-19): the same unconditional-assign discipline -
        # a missing key projects $null (the pre-first-snapshot window and the
        # legacy-shape tolerance). The gate window reads $script:gateState.
        $script:gateState = $snap.gates
        $script:serveTreeCount = [int]$snap.serveTreeCount
        $script:launcherCount = [int]$snap.launcherCount
        if ($snap.engineLog) { $script:engineLog = [string]$snap.engineLog }
        if (@($snap.daily).Count -gt 0) { $script:dailyAgg = @($snap.daily) }
        $script:health = [string]$snap.health
        $script:healthWhy = [string]$snap.healthWhy
        if ($script:health -ne $prevHealth) { CLog "health: $prevHealth -> $script:health$(if ($script:healthWhy) { " ($($script:healthWhy))" })" }

        # Quickwins W1 #11 (2026-12-28): quiet hours (modules\notify.ps1 -
        # Test-NotifyQuiet is THE consumption helper; no site re-implements the
        # window test) suppress the LOCAL toasts + the gate-window auto-open.
        # The worker's events + the ntfy POSTs keep firing regardless (a remote
        # alert is for the phone, not the room - the plan's decision); the
        # health chip + the tray items stay exact. Prompted (click-driven)
        # toasts - the tray's own - are NOT suppressed (the user asked for
        # that feedback); the unprompted status-driven edges below are.
        # one toast per gap-burst episode (the worker fires the episode edge only)
        if ($snap.burst) {
            if (Test-NotifyQuiet) { Log-Throttled 'quiet' 'burst toast suppressed (quiet hours / mute)' }
            else { try { Toast 'Engine gaps' ([string]$snap.burst) 'Warning' } catch {} }
        }

        # M3: one toast per sustained-alert episode - same edge pattern (the worker
        # returns the message only on the fire edge; re-alerts ride a new edge)
        if ($snap.alert) {
            if (Test-NotifyQuiet) { Log-Throttled 'quiet' 'alert toast suppressed (quiet hours / mute) - the alert.fire event + ntfy keep firing' }
            else { try { Toast 'Basalt alert' ([string]$snap.alert) 'Warning' } catch {} }
        }

        # Resource gates (2026-12-19): ONE toast + the resource window auto-open
        # per gate episode (the burst/alert edge pattern - the worker sets
        # gateAnnounce only on the tick a gate goes active, so this never spams).
        # Show-GateWindow is modal (the Show-TokenRotated precedent: the modal loop
        # keeps pumping the poll timer); a second trigger while it is open just
        # re-activates it (the window guards re-entrancy itself).
        # Quickwins W1 #11: quiet hours suppress BOTH the toast and the
        # auto-open here (the tray's 'Memory and resource usage...' item opens
        # the window any time); quickwins W1 #8 damps the edge upstream (hold +
        # cooldown) - one consumption point covers both.
        if ($snap.gateAnnounce) {
            if (Test-NotifyQuiet) { Log-Throttled 'quiet' 'gate announce toast + auto-open suppressed (quiet hours / mute)' }
            else {
                try { Toast 'Load held' ([string]$snap.gateAnnounce) 'Warning' } catch {}
                try { Show-GateWindow -autoOpen } catch { CLog "gate window auto-open: $($_.Exception.Message)" }
            }
        }

        # Daily digest (quickwins W3 #26): ONE morning toast per digest date -
        # the worker composes it after 00:30; the edge is the digest's DATE
        # appearing in the projection that the toast has not covered yet.
        # Quiet hours HOLD it (the W1 gateway-transition pattern: the tracker
        # advances only when the toast actually fires, so the digest surfaces
        # after the window). The worker's ntfy POST + digest.daily event keep
        # firing regardless (a remote digest is for the phone, not the room -
        # the W1 decision applies to every notification channel).
        if ($script:digest -and $script:digest.date -and ([string]$script:digest.date -ne $script:digestToasted)) {
            if (Test-NotifyQuiet) {
                Log-Throttled 'quiet' 'digest toast held (quiet hours / mute)'
            } else {
                try { Toast 'Daily digest' ([string]$script:digest.savedLine) 'Info' } catch {}
                $script:digestToasted = [string]$script:digest.date
            }
        }

        # redraw the classic charts on the data change: the bitmap cache keys on the
        # sample window, so a repaint after this point costs a blit unless data moved.
        if ($script:dashboard -and $script:dashboard -is [System.Windows.Forms.Form] -and $script:dashboard.Visible) {
            foreach ($c in @($script:chDecode, $script:chPrefill, $script:chAcc, $script:chHit, $script:chRam, $script:chVram, $script:tl)) {
                if ($c -is [System.Windows.Forms.Control]) { $c.Invalidate() }
            }
        }
    } catch { CLog "snapshot apply: $($_.Exception.Message)" }
}
