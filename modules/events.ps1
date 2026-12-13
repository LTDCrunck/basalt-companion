# basalt-companion module: structured event log (M5, 2026-12-13 MoSCoW wave 4)
# The machine-readable companion of companion.log: one JSON object per line in
# events.jsonl (gitignored), written by BOTH the UI process and the worker pipeline
# (append-only - the same two-writer pattern companion.log already proves safe).
# Human troubleshooting stays in companion.log; automation, post-incident review
# and the future doctor command (M9) read THIS.
# Line shape:
#   {"ts":"yyyy-MM-dd HH:mm:ss","seq":N,"pid":P,"source":"ui|worker","event":"handoff.start",
#    "corr":"<guid or empty>","detail":{...scalars only...}}
# Correlation: a handoff episode carries ONE guid from handoff.start through
# handoff.result / handoff.stuck (timers.ps1 op-watch), so an episode is traceable
# across processes. Other events (health.transition, health.burst, model.switch,
# disk.guard, config.reject, worker.start/stop) are self-identifying by time.
# Rotation: >5 MB -> events.jsonl.1/.2/.3 (checked every 20 writes, like WLog).
# Zero load-time side effects; functions only. Dot-sourced by the entry script
# (after logging/disk) AND by worker.ps1 (after analytics/process-tree).
$script:EventLogFile = $null
$script:eventSeq = 0
$script:eventWriteCount = 0
function Write-Event([string]$source, [string]$event, [hashtable]$detail, [string]$corr) {
    try {
        if (-not $script:EventLogFile) { $script:EventLogFile = Join-Path $Dir 'events.jsonl' }
        $file = $script:EventLogFile
        if (($script:eventWriteCount = ($script:eventWriteCount + 1)) % 20 -eq 0) {
            try {
                if ((Test-Path $file) -and ((Get-Item $file).Length -gt 5MB)) {
                    $e3 = "$file.3"; $e2 = "$file.2"; $e1 = "$file.1"
                    if (Test-Path $e3) { Remove-Item $e3 -Force -ErrorAction SilentlyContinue }
                    if (Test-Path $e2) { Move-Item $e2 $e3 -Force }
                    if (Test-Path $e1) { Move-Item $e1 $e2 -Force }
                    Move-Item $file $e1 -Force
                }
            } catch { }
        }
        $script:eventSeq++
        $obj = [ordered]@{
            ts     = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
            seq    = $script:eventSeq
            pid    = $PID
            source = $source
            event  = $event
            corr   = [string]$corr
            detail = $detail
        }
        [System.IO.File]::AppendAllText($file, ($obj | ConvertTo-Json -Depth 6 -Compress) + "`n", (New-Object System.Text.UTF8Encoding($false)))
    } catch { try { Log-Throttled 'events' $_.Exception.Message } catch { } }
}