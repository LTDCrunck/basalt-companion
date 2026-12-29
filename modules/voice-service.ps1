# basalt-companion module: voice sidecar lifecycle (entry: basalt-companion.ps1)
# The floating voice companion's brain: ONE resident Python process
# (voice\server.py, stdlib http.server - the Voice Playroom's proven shape) on
# port 8378 serving the overlay page, streaming STT (Nemotron), TTS (resident
# kokoro-sapi workers), the LLM SSE proxy to the Basalt engine on 8081 and the
# screen-context hook. This module owns its lifecycle in the worker-host
# pattern: spawn (Start-Process, hidden, log-redirected), a background health
# pipeline (modules\voice-health.ps1, own runspace - ALL blocking probing stays
# off the UI thread), respawn with a 30 s backoff (the poll tick drives it via
# Update-VoiceServiceState) and stop (taskkill /F /T takes the whole tree:
# sidecar + its resident TTS workers).
#
# Lifecycle events in events.jsonl: voice.start / voice.stop (this module, UI
# side), voice.up / voice.down (transition edges observed by the poll tick),
# voice.overlay (the overlay window open/show). Zero load-time side effects.
# Dot-sourced by the entry script after events.ps1; never run standalone.

$script:voiceSvcDict = $null          # ConcurrentDictionary[string,object] shared with the health pipeline
$script:voiceHlPS = $null             # the health pipeline runspace
$script:voiceHlAsync = $null
$script:voiceRespawnAt = [datetime]::MinValue
$script:voiceSvcState = $null         # UI-side projection (@{up; detail; engineModel; pid}) for the tray

function Get-VoiceSvcDict {
    # NB: the generic type name MUST be a single-quoted string (New-Object trap).
    if (-not $script:voiceSvcDict) {
        $script:voiceSvcDict = New-Object 'System.Collections.Concurrent.ConcurrentDictionary[string,object]'
        foreach ($k in @('proc', 'pid', 'wanted', 'up', 'detail', 'fails', 'engineModel', 'deadAt')) {
            [void]$script:voiceSvcDict.TryAdd($k, $null)
        }
    }
    return $script:voiceSvcDict
}

function Get-VoiceLogPath {
    $vdir = if ($script:VoiceDir) { [string]$script:VoiceDir } else { Join-Path $Dir 'voice' }
    if ($script:VoiceLogPath) { return [string]$script:VoiceLogPath }
    return (Join-Path $vdir 'voice-service.log')
}

function Start-VoiceService([string]$trigger) {
    # Idempotent: a live process is kept (and re-marked wanted). A listener on
    # the port that already answers /health is ADOPTED (an orphan from a
    # previous companion run, or the verify harness's own instance - no
    # double-spawn); anything else holding the port is a stale zombie and gets
    # killed first so the new sidecar can bind (the playroom's
    # _kill_port_holder pattern).
    $d = Get-VoiceSvcDict
    $proc = $null
    try { $proc = $d['proc'] } catch {}
    if ($proc -and -not $proc.HasExited) {
        try { $d['wanted'] = $true } catch {}
        return
    }
    $port = 8378
    try { if ($script:VoiceSvcPort) { $port = [int]$script:VoiceSvcPort } } catch {}
    try {
        foreach ($l in @(Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue)) {
            $lid = [int]$l.OwningProcess
            if ($lid -eq $PID) { continue }
            $adopted = $false
            try {
                $h = Invoke-RestMethod "http://127.0.0.1:$port/health" -TimeoutSec 2
                if ($h.ok) { $adopted = $true }
            } catch { }
            if ($adopted) {
                $p = Get-Process -Id $lid -ErrorAction SilentlyContinue
                if ($p) {
                    try {
                        $d['proc'] = $p; $d['pid'] = $lid
                        $d['wanted'] = $true; $d['up'] = $false; $d['detail'] = 'adopted'; $d['fails'] = 0
                    } catch { }
                    CLog "voice-service: adopted healthy sidecar pid $lid (trigger $trigger)"
                    Write-Event 'ui' 'voice.start' @{ trigger = [string]$trigger; port = $port; pid = $lid; adopted = $true } ''
                    Start-VoiceHealthPipeline
                    return
                }
            }
            CLog "voice-service: killing stale port-$port holder pid $lid"
            try { & taskkill /F /T /PID $lid 2>&1 | Out-Null } catch {}
        }
    } catch { Log-Throttled 'voice-service stale-port probe' $_.Exception.Message }
    # rotate the service log at >2 MB (one generation kept, like companion.log)
    $logPath = Get-VoiceLogPath
    try {
        if ((Test-Path $logPath) -and ((Get-Item $logPath).Length -gt 2MB)) {
            Move-Item -Force $logPath "$logPath.1"
        }
    } catch {}
    $py = if ($script:VoiceServerPy) { [string]$script:VoiceServerPy } else { Join-Path (Split-Path $logPath -Parent) 'server.py' }
    if (-not (Test-Path $py)) {
        CLog "voice-service: $py missing - cannot start"
        return
    }
    try {
        # Audit P4c (2026-12-29): a per-startup token for the sidecar - the
        # loopback guard against stray/cross-origin requests (NOT a secret
        # from local users; the threat model is documented in
        # voice\README.md). It rides the sidecar's command line (--token=)
        # and is mirrored to voice\.voice-token so selftest.py / manual
        # clients can authenticate; the overlay page receives it through the
        # sidecar's HTML injection. An ADOPTED sidecar keeps the token of
        # whoever spawned it - the next spawn overwrites the file.
        $voiceToken = [guid]::NewGuid().ToString('N')
        try {
            Set-Content -Path (Join-Path (Split-Path $logPath -Parent) '.voice-token') `
                -Value $voiceToken -Encoding ascii -NoNewline -ErrorAction Stop
        } catch { Log-Throttled 'voice token file' $_.Exception.Message }
        # cmd /c + append redirection keeps ONE log across restarts; the captured
        # pid is cmd's, but taskkill /F /T kills the whole tree (python + TTS
        # workers) on stop/respawn.
        $p = Start-Process -FilePath 'cmd.exe' `
            -ArgumentList '/c', 'python', "`"$py`"", "$port", "--token=$voiceToken", '>>', "`"$logPath`"", '2>&1' `
            -WindowStyle Hidden -PassThru
        $d['proc'] = $p
        try { $d['pid'] = [int]$p.Id } catch {}
        try { $d['wanted'] = $true; $d['up'] = $false; $d['detail'] = 'starting'; $d['fails'] = 0; $d['engineModel'] = $null } catch {}
        CLog "voice-service: spawned (trigger $trigger, cmd pid $($p.Id), port $port, log $logPath)"
        Write-Event 'ui' 'voice.start' @{ trigger = [string]$trigger; port = $port; pid = [int]$p.Id } ''
    } catch {
        CLog "voice-service: spawn failed: $($_.Exception.Message)"
        return
    }
    Start-VoiceHealthPipeline
}

function Stop-VoiceService([string]$trigger) {
    $d = $script:voiceSvcDict
    if (-not $d) { return }
    try { $d['wanted'] = $false } catch {}
    $proc = $null
    try { $proc = $d['proc'] } catch {}
    if ($proc -and -not $proc.HasExited) {
        try { & taskkill /F /T /PID $proc.Id 2>&1 | Out-Null } catch {}
        CLog "voice-service: stopped (trigger $trigger, pid $($proc.Id))"
        Write-Event 'ui' 'voice.stop' @{ trigger = [string]$trigger; pid = [int]$proc.Id } ''
    } else {
        CLog "voice-service: stop requested (trigger $trigger) - not running"
    }
    try { $d['up'] = $false; $d['detail'] = 'off' } catch {}
    $script:voiceSvcState = $null
    Stop-VoiceHealthPipeline
}

function Stop-VoiceHealthPipeline {
    # The probe pipeline is a runspace in THIS process: without an explicit
    # stop it can outlive a deliberate service stop (and keep a host process
    # alive at exit). Same dispose discipline as worker-host's Stop-Worker.
    try {
        if ($script:voiceHlPS) {
            $d = $script:voiceSvcDict
            if ($d) { try { $d['cancel'] = $true } catch {} }
            try { $script:voiceHlPS.Stop() } catch {}
            try { $script:voiceHlPS.Dispose() } catch {}
            $script:voiceHlPS = $null
            $script:voiceHlAsync = $null
        }
    } catch {}
}

function Start-VoiceHealthPipeline {
    # The worker-host pattern for a separate process: a dedicated runspace that
    # owns the BLOCKING health probing (modules\voice-health.ps1), publishing its
    # verdict into the shared dictionary the UI reads every poll tick.
    if ($script:voiceHlPS) {
        try {
            $st = $script:voiceHlPS.InvocationStateInfo.State
            if ($st -notin @('Failed', 'Completed')) { return }
            try { $script:voiceHlPS.Stop() } catch {}
            try { $script:voiceHlPS.Dispose() } catch {}
            $script:voiceHlPS = $null
        } catch { $script:voiceHlPS = $null }
    }
    $d = Get-VoiceSvcDict
    try {
        $ps = [powershell]::Create()
        $hlScript = if ($script:VoiceHealthScript) { [string]$script:VoiceHealthScript } else { Join-Path $PSScriptRoot 'voice-health.ps1' }
        [void]$ps.AddScript('param($st, $cfg) & $cfg.VoiceHealthScript -St $st -Cfg $cfg')
        [void]$ps.AddArgument($d)
        [void]$ps.AddArgument(@{ VoiceHealthScript = $hlScript })
        $script:voiceHlAsync = $ps.BeginInvoke()
        $script:voiceHlPS = $ps
        CLog 'voice-service: health pipeline spawned'
    } catch { CLog "voice-service: health pipeline spawn failed: $($_.Exception.Message)" }
}

function Update-VoiceServiceState {
    # Called from the UI poll tick (timers.ps1): NON-blocking only - reads the
    # shared dictionary (the health pipeline does the probing), drives the
    # respawn backoff and projects the verdict onto the tray menu item.
    $d = $script:voiceSvcDict
    if (-not $d) { return }
    $wanted = $false
    try { $wanted = [bool]$d['wanted'] } catch {}
    if (-not $wanted) {
        $script:voiceSvcState = $null
        if ($script:miVoiceSvc) {
            try { $script:miVoiceSvc.Text = 'Voice service: off'; $script:miVoiceSvc.ToolTipText = 'starts on the first overlay open (tray: Voice companion)' } catch {}
        }
        return
    }
    # process liveness (cheap - no HTTP on this thread)
    $proc = $null
    try { $proc = $d['proc'] } catch {}
    $dead = $true
    try { if ($proc -and -not $proc.HasExited) { $dead = $false } } catch {}
    if ($dead) {
        if ((Get-Date) -gt $script:voiceRespawnAt) {
            $script:voiceRespawnAt = (Get-Date).AddSeconds(30)
            CLog 'voice-service: process gone - respawning'
            Write-Event 'ui' 'voice.down' @{ reason = 'process exited' } ''
            Start-VoiceService -trigger 'respawn'
        }
        return
    }
    # project the health pipeline's verdict
    $up = $false; $detail = ''; $engineModel = $null; $pid2 = 0
    try {
        $up = [bool]$d['up']
        if ($d['detail']) { $detail = [string]$d['detail'] }
        if ($d['engineModel']) { $engineModel = [string]$d['engineModel'] }
        if ($d['pid']) { $pid2 = [int]$d['pid'] }
    } catch {}
    $prev = $script:voiceSvcState
    $script:voiceSvcState = @{ up = $up; detail = $detail; engineModel = $engineModel; pid = $pid2 }
    if ($null -eq $prev -or [bool]$prev.up -ne $up) {
        if ($up) { Write-Event 'ui' 'voice.up' @{ detail = $detail; engineModel = $engineModel } '' }
        # NB: the 'starting' phase is NOT a down episode (voice.start already
        # opened it; a respawn must not toast a second failure edge).
        elseif ($detail -ne 'starting') { Write-Event 'ui' 'voice.down' @{ detail = $detail } '' }
    }
    if ($script:miVoiceSvc) {
        try {
            if ($up) {
                $script:miVoiceSvc.Text = $(if ($engineModel) { "Voice service: up ($engineModel)" } else { 'Voice service: up' })
                $script:miVoiceSvc.ToolTipText = $detail
            } else {
                $script:miVoiceSvc.Text = 'Voice service: starting...'
                $script:miVoiceSvc.ToolTipText = $detail
            }
        } catch { Log-Throttled 'voice menu item' $_.Exception.Message }
    }
}