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

function Start-Handoff([string]$direction, [switch]$leaveDown, [string]$baseConfig, [string]$fromProfile) {
    if ($script:op) { Toast 'Companion' 'Another operation is already running.' 'Warning'; return }
    if (-not (Test-Path $HandoffPs1)) { Toast 'Companion' "handoff runner missing: $HandoffPs1" 'Error'; return }
    if (-not (Confirm-DiskSpace "the $direction handoff")) { return }   # M7 disk guard (wave 3)
    # M5: one correlation GUID per handoff episode - handoff.result / handoff.stuck
    # (timers.ps1 op-watch) carry the SAME corr, so the episode is traceable.
    $script:hoCorr = (New-Guid).ToString('N')
    Write-Event 'ui' 'handoff.start' @{ direction = $direction; baseConfig = [string]$baseConfig; fromProfile = [string]$fromProfile; leaveDown = [bool]$leaveDown } $script:hoCorr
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
