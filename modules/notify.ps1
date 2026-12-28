# basalt-companion module: notification policy (quickwins W1, 2026-12-28)
# Pure data + pure functions - ZERO load-time side effects (the cost.ps1/
# disk.ps1 pattern), so BOTH the UI process and the worker pipeline can
# dot-source it. Plan: basalt-companion-quickwins-2026-12-28.md, Wave 1.
#
# One coherent subsystem: a single policy layer between "something happened"
# and "the user is disturbed". Three jobs:
#   #8  GATE-ANNOUNCE DAMPER - Test-GateAnnounce is the worker's pure decision
#       (Invoke-GateCheck calls it per gate per tick): the announce edge fires
#       only once a gate has been CONTINUOUSLY active >= gateMinHoldSec AND the
#       cooldown since the gate's last release >= gateCooldownMin. The gate
#       STATES, the health reasons and the gate.hold/gate.release events stay
#       exact and undamped - only the toast + the gate-window auto-open wait.
#   #11 QUIET HOURS - Get-NotifyPolicy normalizes state.json's notifications
#       block (defaults on garbage, the cost.ps1 settings pattern);
#       Test-QuietNow is the midnight-wrap window test (+ the optional
#       "Mute for 1 hour" one-shot marker). When quiet, the LOCAL toasts +
#       the gate-window auto-open + the alert toasts are suppressed at every
#       consumption site (status.ps1 announce path, timers.ps1 toast sites);
#       the ntfy POSTs keep firing (a remote alert is for the phone, not the
#       room - the plan's deliberate decision).
#   #7  STOP-AWARE ALERTS - the knobs ride the same block (stopAwareAlerts,
#       stoppedAtUser); the suppression itself lives in the worker
#       (Invoke-AlertCheck) behind the Ctl 'intentionalStop' seam (the S4
#       gatewayWanted pattern - UI and worker are SEPARATE runspaces).
#
# state.json carries the knobs under 'notifications' (schema v5, migrated by
# state.ps1). Test-NotifyQuiet is the single UI-side consumption helper -
# every toast site calls it, no site re-implements the window test.

# ---------- defaults (the v5 reseed/migration defaults mirror these) ----------
$script:NotifyDefaults = @{
    gateMinHoldSec   = 30.0    # a gate must hold this long before it announces
    gateCooldownMin  = 10.0    # ...and waits this long after its last release
    stopAwareAlerts  = $true   # an intentional stop is not an incident
    quietEnabled     = $false
    quietStart       = '22:00'
    quietEnd         = '08:00'
}
# The "Mute for 1 hour" one-shot marker (tray item): a dated file OUTSIDE the
# repo (the GwOffMarker precedent - no .gitignore churn). Its presence with a
# future timestamp makes Test-QuietNow true regardless of the window.
$script:NotifyMuteMarker = Join-Path $env:LOCALAPPDATA 'BasaltCompanion\mute-until.marker'

# ---------- time parsing ----------
function Parse-NotifyTime([string]$s) {
    # "HH:MM" (1-2 digit hour, 24h) -> [TimeSpan]; $null on garbage (a wrong
    # format, 25:99, 'noon', a number). Pure - the harness pins it.
    if (-not $s) { return $null }
    $t = ([string]$s).Trim()
    if ($t -notmatch '^(\d{1,2}):(\d{2})$') { return $null }
    $h = [int]$Matches[1]; $m = [int]$Matches[2]
    if ($h -gt 23 -or $m -gt 59) { return $null }
    return (New-TimeSpan -Hours $h -Minutes $m)
}

function Format-NotifyTime([TimeSpan]$ts) {
    # Invariant 'HH:MM' (culture-independent digits - the worker's invariant-
    # culture discipline; a localized digit would corrupt the tray label).
    return $ts.ToString('hh\:mm', [System.Globalization.CultureInfo]::InvariantCulture)
}

function Get-NotifyBool($v, [bool]$def) {
    # STRICT bool: only [bool] instances win. A string/number in a bool knob is
    # hand-edit corruption -> the default (the cost.ps1 normalization
    # discipline, tightened for types the schema already validates).
    if ($null -eq $v) { return $def }
    if ($v -is [bool]) { return $v }
    return $def
}

function Get-NotifyNum($v, [double]$def, [double]$lo, [double]$hi) {
    # Present + numeric + in range wins; anything else keeps the default (the
    # cost.ps1 pattern exactly - a garbage value degrades to the default,
    # never to a broken number). 0 is a VALID value for both damper knobs
    # (0 = that half of the damper is inert).
    if ($null -eq $v) { return $def }
    try {
        $x = [double]$v
        if ($x -ge $lo -and $x -le $hi) { return $x }
    } catch { }
    return $def
}

# ---------- policy normalization ----------
function Get-NotifyPolicy($state) {
    # Reads state.json's 'notifications' block (missing/partial/garbage-safe)
    # and returns a normalized hashtable: quietEnabled, quietStart, quietEnd,
    # gateMinHoldSec, gateCooldownMin, stopAwareAlerts. Pure - the harness
    # pins the normalization. The stoppedAtUser/scheduledStart markers are
    # NOT policy (the UI reads them directly); they ride the same block.
    $d = $script:NotifyDefaults
    $pol = @{
        quietEnabled    = [bool]$d.quietEnabled
        quietStart      = [string]$d.quietStart
        quietEnd        = [string]$d.quietEnd
        gateMinHoldSec  = [double]$d.gateMinHoldSec
        gateCooldownMin = [double]$d.gateCooldownMin
        stopAwareAlerts = [bool]$d.stopAwareAlerts
    }
    $n = $null
    if ($state -and $state.PSObject.Properties['notifications']) { $n = $state.notifications }
    if ($n -and $n -isnot [string]) {
        $qh = $null
        if ($n.PSObject.Properties['quietHours']) { $qh = $n.quietHours }
        if ($qh -and $qh -isnot [string]) {
            if ($qh.PSObject.Properties['enabled']) { $pol.quietEnabled = Get-NotifyBool $qh.enabled $pol.quietEnabled }
            if ($qh.PSObject.Properties['start']) {
                $ts = Parse-NotifyTime ([string]$qh.start)
                if ($ts) { $pol.quietStart = Format-NotifyTime $ts }
            }
            if ($qh.PSObject.Properties['end']) {
                $ts = Parse-NotifyTime ([string]$qh.end)
                if ($ts) { $pol.quietEnd = Format-NotifyTime $ts }
            }
        }
        if ($n.PSObject.Properties['gateMinHoldSec'])  { $pol.gateMinHoldSec  = Get-NotifyNum $n.gateMinHoldSec  $pol.gateMinHoldSec  0.0 3600.0 }
        if ($n.PSObject.Properties['gateCooldownMin']) { $pol.gateCooldownMin = Get-NotifyNum $n.gateCooldownMin $pol.gateCooldownMin 0.0 1440.0 }
        if ($n.PSObject.Properties['stopAwareAlerts']) { $pol.stopAwareAlerts = Get-NotifyBool $n.stopAwareAlerts $pol.stopAwareAlerts }
    }
    return $pol
}

# ---------- the one-shot mute marker ("Mute for 1 hour", tray item) ----------
function Get-NotifyMuteUntil([datetime]$now) {
    # The marker's expiry ($null = not muted). A read failure or garbage
    # content degrades to $null - the policy never goes silently quiet on a
    # broken file (loud, not silent, is the failure direction).
    try {
        if (-not (Test-Path $script:NotifyMuteMarker)) { return $null }
        $txt = ([string](Get-Content $script:NotifyMuteMarker -Raw -ErrorAction Stop)).Trim()
        $until = [datetime]::MinValue
        if (-not [datetime]::TryParse($txt, [ref]$until)) { return $null }
        if ($now -lt $until) { return $until }
        return $null
    } catch { return $null }
}
function Test-NotifyMuteActive([datetime]$now) {
    return ($null -ne (Get-NotifyMuteUntil $now))
}
function Set-NotifyMute([int]$minutes) {
    # Writes (or, with <= 0, clears) the marker. Best-effort: a failure only
    # degrades to "no mute" (loud), never to an error dialog. Returns $true
    # when the marker state was written/cleared as asked.
    try {
        if ($minutes -le 0) { Remove-Item $script:NotifyMuteMarker -Force -ErrorAction SilentlyContinue; return $true }
        $md = Split-Path -Parent $script:NotifyMuteMarker
        if (-not (Test-Path $md)) { New-Item -ItemType Directory -Path $md -Force | Out-Null }
        Set-Content -Path $script:NotifyMuteMarker -Value ((Get-Date).AddMinutes($minutes).ToString('yyyy-MM-dd HH:mm:ss')) -NoNewline -ErrorAction Stop
        return $true
    } catch { return $false }
}

# ---------- the quiet window ----------
function Test-QuietNow([datetime]$now, $policy) {
    # Quiet = the quiet-hours window is active OR the one-shot mute is active.
    # The window test includes the MIDNIGHT WRAP (start 22:00 end 08:00):
    #   start < end  : [start, end)          - the end instant is NOT quiet
    #   start > end  : wrap - [start,24:00) U [00:00,end)
    #   start == end : all day (a deliberate 24h quiet)
    # Garbage/unparseable times make the window INERT (loud, not silent).
    # $policy absent -> normalized defaults (the mute marker still honoured).
    if (-not $policy) { $policy = Get-NotifyPolicy $null }
    if (Test-NotifyMuteActive $now) { return $true }
    if (-not $policy.quietEnabled) { return $false }
    $s = Parse-NotifyTime $policy.quietStart
    $e = Parse-NotifyTime $policy.quietEnd
    if (-not $s -or -not $e) { return $false }
    $t = $now.TimeOfDay
    if ($s -eq $e) { return $true }
    if ($s -lt $e) { return ($t -ge $s -and $t -lt $e) }
    return ($t -ge $s -or $t -lt $e)
}

function Test-NotifyQuiet {
    # THE single UI-side consumption helper: reads the CURRENT state.json block
    # ($script:state - the UI's in-memory copy) and tests the window + the mute
    # marker. Every UI toast site calls this - none re-implements the test.
    # In the worker scope $script:state is absent -> $null -> the defaults
    # (loud): the worker never toasts, quiet hours are the UI's concern; the
    # worker's damper (#8) and stop-awareness (#7) are separate seams.
    return (Test-QuietNow (Get-Date) (Get-NotifyPolicy $script:state))
}

# ---------- the gate-announce damper decision (#8) ----------
function Test-GateAnnounce([string]$gateId, $firstActive, $lastRelease, [datetime]$now, [double]$minHoldSec, [double]$cooldownMin) {
    # The worker's pure per-gate decision (Invoke-GateCheck calls it per gate
    # per tick). Announce when BOTH:
    #   - the gate has been CONTINUOUSLY active >= $minHoldSec: $firstActive is
    #     the CURRENT episode's start (the worker resets it on every
    #     inactive->active edge, so flapping restarts the hold clock); $null =
    #     no episode -> $false.
    #   - the cooldown since the gate's LAST release has passed: $lastRelease
    #     is the previous episode's end; $null = never released -> pass.
    # $gateId names the gate for symmetry/future per-gate knobs - the decision
    # itself reads only the passed state. The timestamps share $now's clock
    # (the worker's local Get-Date throughout; the plan's 'Utc' naming is
    # loose). Pure - the harness pins every edge.
    if ($null -eq $firstActive) { return $false }
    $hold = ($now - $firstActive).TotalSeconds
    if ($hold -lt [math]::Max(0.0, $minHoldSec)) { return $false }
    if ($null -ne $lastRelease) {
        $since = ($now - $lastRelease).TotalMinutes
        if ($since -lt [math]::Max(0.0, $cooldownMin)) { return $false }
    }
    return $true
}
