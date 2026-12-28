# basalt-companion module: handoff UI glue (result-file tail, start handoff, base config) (entry: basalt-companion.ps1)
# Moved verbatim from the monolith (original lines 253-260 + 1298-1329) in the module-split refactor.
# The handoff runner itself is handoff.ps1 (separate, untouched).
# Dot-sourced by the entry script - never run standalone.
function Get-HoLastLine {
    try {
        if (-not (Test-Path $HoLogFile)) { return '' }
        $tail = (Get-Content $HoLogFile -Tail 1 -ErrorAction Stop)
        if ($tail -and $tail.Length -gt 150) { $tail = $tail.Substring(0, 150) }
        return $tail
    } catch { return '' }
}

function Get-HoPhase {
    # M8 (2026-12-13 wave 5): the newest phase marker in the CURRENT handoff
    # episode's log section - a MILESTONE name or a PROGRESS label, both tagged
    # lines handoff.ps1 writes. '' when the runner has not written any yet.
    # The "=== handoff" header line is the episode boundary (the log is
    # append-only across episodes, so an older episode's markers must not leak).
    try {
        if (-not (Test-Path $HoLogFile)) { return '' }
        $phase = ''
        foreach ($ln in @(Get-Content $HoLogFile -Tail 80 -ErrorAction Stop)) {
            if ($ln -match '=== handoff') { $phase = ''; continue }
            if ($ln -match 'MILESTONE (\S+)') { $phase = $matches[1] }
            elseif ($ln -match 'PROGRESS\s+(.+?)\s+elapsed=') { $phase = $matches[1] }
        }
        return $phase
    } catch { return '' }
}
# ---------- Wave B tolerant field readers (GC's snapshot projections) ----------
# The Wave B data layer (GC) publishes $script:gatewayAccess / $script:gatewayPeers /
# $script:gatewayAlert via status.ps1. They are $null until the worker's first probe,
# individual fields may be absent or null, and a hashtable read must work whether the
# value arrived as a hashtable or a PSCustomObject. These two readers are the ONE
# tolerant pattern every Wave B consumer (tray, timers, dashboard, dashboard-wv2,
# this file) uses - never throw, degrade to '-'.
function Get-SnapField($o, [string]$key) {
    if (-not $o) { return $null }
    try {
        if ($o -is [System.Collections.IDictionary]) { if ($o.Contains($key)) { return $o[$key] } return $null }
        $pr = $o.PSObject.Properties[$key]
        if ($pr) { return $pr.Value }
        return $null
    } catch { return $null }
}
function Get-OptInt($v) {
    # int coercion for the analytics counters: $null for absent/unparseable, never a throw.
    if ($null -eq $v) { return $null }
    $s = [string]$v
    if (-not $s) { return $null }
    $d = 0.0
    if ([double]::TryParse($s, [ref]$d)) { return [int]$d }
    return $null
}

function Get-HoRemoteSplitTxt {
    # Wave B S6: the remote/local in-flight split for the op-watch surfaces DURING a
    # handoff. GC's worker publishes gatewayAccess.remoteInFlight when the engine's
    # in_flight can be split by origin (access.log recency vs the engine's in_flight);
    # when the engine cannot distinguish (or the probe has not run yet) the brief's
    # explicit fallback applies: the TOTAL in_flight + today's remote volume as context.
    # '' when there is nothing to say (no status, no gateway probe yet).
    $total = $null
    try {
        if ($script:statusOk -and $script:status -and $script:status.activity -and $script:status.activity.PSObject.Properties['in_flight']) { $total = [int]$script:status.activity.in_flight }
    } catch { }
    $remote = Get-OptInt (Get-SnapField $script:gatewayAccess 'remoteInFlight')
    $remoteToday = Get-OptInt (Get-SnapField $script:gatewayAccess 'remoteToday')
    if ($null -eq $total -and $null -eq $remote -and $null -eq $remoteToday) { return '' }
    $tTxt = if ($null -ne $total) { "in flight $total" } else { 'in flight -' }
    if ($null -ne $remote) { return "$tTxt (remote $remote)" }
    if ($null -ne $remoteToday) { return "$tTxt (remote today $remoteToday)" }
    return $tTxt
}

function Get-HoOpInfo {
    # M8: milestone + elapsed + the usual-duration note for the op-watch surfaces
    # (tray tooltip, menu header, web opInfo). Phases come from handoff.log's
    # tagged lines (Get-HoPhase); elapsed from $script:opT0; the duration note is
    # per-direction from the recorded loads (Strata cold ~1008 s recorded
    # 2026-12-08; basalt a few minutes). No new channel - the runner writes,
    # the UI reads the log it already tails.
    # Wave B S6: the remote/local in-flight split rides the same phrase (Get-
    # HoRemoteSplitTxt - '' until the gateway probe lands, so the label never changes
    # shape before the data exists).
    $phase = Get-HoPhase
    if (-not $phase) { $phase = 'starting' }
    $elapsedMin = [math]::Round(((Get-Date) - $script:opT0).TotalMinutes)
    if ($elapsedMin -lt 0) { $elapsedMin = 0 }
    $usual = if ($script:hoDirection -eq 'ToStrata' -or $script:hoDirection -eq 'SwitchProfile') {
        'Strata cold load usually runs 15-20 min'
    } else {
        'usually a few minutes'
    }
    $split = Get-HoRemoteSplitTxt
    if ($split) { return "$phase - ${elapsedMin}m elapsed; $usual  -  $split" }
    return "$phase - ${elapsedMin}m elapsed; $usual"
}

function Start-Handoff([string]$direction, [switch]$leaveDown, [string]$baseConfig, [string]$fromProfile) {
    if ($script:op) { Toast 'Companion' 'Another operation is already running.' 'Warning'; return }
    if (-not (Test-Path $HandoffPs1)) { Toast 'Companion' "handoff runner missing: $HandoffPs1" 'Error'; return }
    if (-not (Confirm-DiskSpace "the $direction handoff")) { return }   # M7 disk guard (wave 3)
    # M5: one correlation GUID per handoff episode - handoff.result / handoff.stuck
    # (timers.ps1 op-watch) carry the SAME corr, so the episode is traceable.
    $script:hoCorr = (New-Guid).ToString('N')
    Write-Event 'ui' 'handoff.start' @{ direction = $direction; baseConfig = [string]$baseConfig; fromProfile = [string]$fromProfile; leaveDown = [bool]$leaveDown } $script:hoCorr
    if (Test-Path $HoResultFile) { Remove-Item $HoResultFile -Force -ErrorAction SilentlyContinue }
    if ($direction -eq 'ToBasalt') { Set-BasaltDefaultOrder -Via 'handoff-to-basalt' }   # handoff.ps1 launches run-basalt.ps1: default model must be models[0] (quickwins W2 #24: the snapshot's trigger names the caller)
    $hoArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $HandoffPs1, '-Direction', $direction)
    if ($leaveDown)   { $hoArgs += '-LeaveDown' }
    if ($baseConfig)  { $hoArgs += @('-BaseConfig', $baseConfig) }
    if ($fromProfile) { $hoArgs += @('-FromProfile', $fromProfile) }
    if ($script:hoCorr) { $hoArgs += @('-Corr', [string]$script:hoCorr) }   # M8: milestone events join the episode
    CLog "starting handoff $direction (hidden, LeaveDown=$leaveDown, BaseConfig=$baseConfig, FromProfile=$fromProfile)"
    Start-Process -FilePath $PwshExe -ArgumentList $hoArgs -WindowStyle Hidden
    $script:op = 'handoff'; $script:hoDirection = $direction; $script:opT0 = Get-Date; $script:opPhase = 0
    $what = if ($direction -eq 'ToStrata') {
        $stem = if ($baseConfig) { [System.IO.Path]::GetFileNameWithoutExtension($baseConfig) } else { 'balanced-256k' }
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
    if (-not $stem) { $stem = 'balanced-256k' }
    $p = Join-Path $StrataLaunchDir "$stem.json"
    if (Test-Path $p) { return $p }
    return $null
}
