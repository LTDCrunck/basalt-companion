# basalt-companion: voice sidecar health pipeline (NOT dot-sourced by the entry
# script - spawned by modules\voice-service.ps1 as its own runspace, exactly
# like worker.ps1 is spawned by worker-host.ps1).
#
# Owns the BLOCKING probing of the voice sidecar so the UI thread never waits:
# every ~4 s it GETs http://127.0.0.1:8378/health (2 s timeout) and publishes
# the verdict into the shared ConcurrentDictionary the UI reads each poll tick:
#   up / detail / engineModel / fails
# It never spawns or kills anything (the UI module owns the process handle);
# it only flags a dead process via the dictionary (the UI's respawn backoff in
# Update-VoiceServiceState acts on it). Ctl: $St['cancel'] ends the loop.
param($St, $Cfg)

$fails = 0
$tick = 0
while ($true) {
    try { if ($St['cancel']) { break } } catch { break }
    Start-Sleep -Milliseconds 500
    $tick++
    if ($tick -lt 8) { continue }          # ~4 s cadence
    $tick = 0

    $wanted = $false
    try { $wanted = [bool]$St['wanted'] } catch {}
    if (-not $wanted) { continue }

    # process liveness first: a dead sidecar is reported, never probed
    $proc = $null
    try { $proc = $St['proc'] } catch {}
    $dead = $true
    try { if ($proc -and -not $proc.HasExited) { $dead = $false } } catch {}
    if ($dead) {
        try {
            $St['up'] = $false
            $St['detail'] = 'process exited'
            $St['deadAt'] = (Get-Date)
        } catch {}
        continue
    }

    $url = 'http://127.0.0.1:8378/health'
    try { if ($Cfg.Url) { $url = [string]$Cfg.Url } } catch {}
    try {
        $h = Invoke-RestMethod -Uri $url -TimeoutSec 2
        if ($h.ok) {
            $fails = 0
            try {
                $St['up'] = $true
                $St['fails'] = 0
                $engine = if ($h.engine -and $h.engine.ok) { [string]$h.llmModel } else { '' }
                $St['engineModel'] = $engine
                $St['detail'] = $(if ($engine) { "up; engine model $engine" } else { 'up; engine not answering' })
            } catch {}
        } else { throw 'health payload not ok' }
    } catch {
        $fails++
        try {
            $St['fails'] = $fails
            $wasUp = $false
            try { $wasUp = [bool]$St['up'] } catch {}
            if ($fails -ge 3) { $St['up'] = $false }
            $St['detail'] = "not answering ($fails fails)"
        } catch {}
    }
}