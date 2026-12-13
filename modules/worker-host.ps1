# basalt-companion module: worker pipeline host (entry: basalt-companion.ps1)
# Dot-sourced. Owns the background polling worker (modules\worker.ps1) that does ALL of
# the blocking I/O off the UI thread. This module only: spawns the pipeline, drains the
# snapshot queue, respawns a dead pipeline (30 s backoff) and stops it on exit.
# The worker shares this process (own PowerShell pipeline / runspace); snapshots cross
# as plain values / PSCustomObjects created once and never mutated after publishing.

function Start-Worker {
    if ($script:workerPS -and $script:workerPS.InvocationStateInfo.State -notin @('Failed', 'Completed')) { return }
    if ($script:workerPS) {
        # a previous pipeline ended (crash or cancel): tear the dead one down first
        try { $script:workerPS.Stop() } catch {}
        try { $script:workerPS.Dispose() } catch {}
        $script:workerPS = $null
    }
    # NB: the generic type name MUST be a single-quoted string - unquoted, the comma
    # inside [string, object] parses as an argument separator (the New-Object trap).
    if (-not $script:workerCtl) { $script:workerCtl = New-Object 'System.Collections.Concurrent.ConcurrentDictionary[string,object]' }
    [void]$script:workerCtl.TryAdd('mode', [string]$script:mode)
    [void]$script:workerCtl.TryAdd('op', $false)
    if (-not $script:workerQ) { $script:workerQ = New-Object System.Collections.Concurrent.ConcurrentQueue[object] }
    $cfg = @{
        Dir          = $Dir
        ModulesDir   = "$PSScriptRoot"
        BasaltDir    = $BasaltDir
        LogFile      = $LogFile
        StatusUrl    = $StatusUrl
        RunLogDir    = $RunLogDir
        HoEngineLog  = $HoEngineLog
        EngineCacheRoot = "$env:USERPROFILE\.cache\basalt"
        AlertNtfyTopic  = [string]$script:AlertNtfyTopic   # M3: empty = local-only alerts
        AlertRealertMin = $script:AlertRealertMin          # M3: re-alert window (minutes)
        AlertRedMin     = $script:AlertRedMin              # M3: red sustain gate (minutes)
        AlertYellowMin  = $script:AlertYellowMin           # M3: yellow sustain gate (minutes)
        AlertYellowOn   = [bool]$script:AlertYellowOn      # M3: yellow escalation knob (off: RED-only, user decision)
        WorkerScript = Join-Path $PSScriptRoot 'worker.ps1'
        Mode         = [string]$script:mode
    }
    try {
        $ps = [powershell]::Create()
        [void]$ps.AddScript('param($c, $q, $cfg) & $cfg.WorkerScript -Ctl $c -Queue $q -Cfg $cfg')
        [void]$ps.AddArgument($script:workerCtl)
        [void]$ps.AddArgument($script:workerQ)
        [void]$ps.AddArgument($cfg)
        $script:workerAsync = $ps.BeginInvoke()
        $script:workerPS = $ps
        $script:workerRespawnAt = [datetime]::MinValue
        CLog 'worker: pipeline spawned'
    } catch { CLog "worker spawn failed: $($_.Exception.Message)" }
}

function Read-WorkerSnapshots {
    # Drain everything and return only the NEWEST snapshot (they are full-state, never
    # diffs, so discarding older ones is loss-free). $null when the queue was empty.
    if (-not $script:workerQ) { return $null }
    $latest = $null
    $d = $null
    while ($script:workerQ.TryDequeue([ref]$d)) { if ($null -ne $d) { $latest = $d } }
    if ($latest) { $script:lastSnapAt = Get-Date }
    return $latest
}

function Test-Worker {
    # Respawn a dead pipeline with a 30 s backoff so a pathological crash loop cannot
    # spawn-storm. 'Running'/'Started' (BeginInvoke is async) and 'Disposed' are fine.
    if (-not $script:workerPS) {
        if ((Get-Date) -gt $script:workerRespawnAt) { Start-Worker; $script:workerRespawnAt = (Get-Date).AddSeconds(30) }
        return
    }
    $st = $script:workerPS.InvocationStateInfo.State
    if ($st -in @('Failed', 'Completed')) {
        if ((Get-Date) -gt $script:workerRespawnAt) {
            CLog "worker pipeline ended (state $st) - respawning"
            $script:workerRespawnAt = (Get-Date).AddSeconds(30)
            Start-Worker
        }
    }
}

function Request-WorkerPoll {
    # Ask the worker for an immediate sample (used by the web dashboard's Refresh cmd)
    try { $script:workerCtl['pollNow'] = (Get-Date) } catch {}
}

function Stop-Worker {
    try { if ($script:workerCtl) { $script:workerCtl['cancel'] = $true } } catch {}
    try {
        if ($script:workerPS) {
            $script:workerPS.Stop()
            $script:workerPS.Dispose()
            $script:workerPS = $null
        }
    } catch {}
}
