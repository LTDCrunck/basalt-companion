# basalt-companion module: suspend / resume memory (entry: basalt-companion.ps1)
# The suspend/resume switch (2026-12-29 user request): "suspend" stops the
# engine (launcher + serve tree, or the Strata roots) AND the voice sidecar,
# reclaims their RAM/VRAM and RECORDS what was running (state.json's suspend
# block, schema v6); "resume" restores the last state exactly - the recorded
# backend through the normal start path, the recorded voice/overlay presence
# the way it was. The companion itself (and its worker) keep running - they
# are what serves the switch. Zero load-time side effects (the disk.ps1
# pattern): functions only.
#
# The alert-suppression seam is the EXISTING intentional-stop marker (quickwins
# W1 #7): suspend sets it, so the worker's red escalation stays suppressed and
# the health chip carries the "(stopped by user)" annotation; resume restores
# the marker's pre-suspend value (the suspend block records it - a resume must
# not silently clear a stop the user made BEFORE suspending). The gateway S5
# latch may still fire one "backend down" episode during a long suspend - the
# backend genuinely is down; accepted by design.

function Get-SuspendInfo {
    # state.json's suspend block normalized (the Get-NotifyPolicy / Get-CostSettings
    # pattern: garbage degrades to the v6 defaults, never throws).
    $info = @{
        active = $false; at = $null; mode = ''
        engineWasUp = $false; voiceWasUp = $false; overlayWasVisible = $false
        intentionalWas = $false; reclaimedGiB = $null
    }
    try {
        $sp = $null
        if ($script:state -and $script:state.PSObject.Properties['suspend'] -and $script:state.suspend) { $sp = $script:state.suspend }
        if ($sp) {
            if ($null -ne $sp.PSObject.Properties['active'] -and $null -ne $sp.active) { $info.active = [bool]$sp.active }
            if ($sp.PSObject.Properties['at'] -and $null -ne $sp.at) { $info.at = [string]$sp.at }
            if ($sp.PSObject.Properties['mode'] -and $null -ne $sp.mode) { $info.mode = [string]$sp.mode }
            if ($null -ne $sp.PSObject.Properties['engineWasUp'] -and $null -ne $sp.engineWasUp) { $info.engineWasUp = [bool]$sp.engineWasUp }
            if ($null -ne $sp.PSObject.Properties['voiceWasUp'] -and $null -ne $sp.voiceWasUp) { $info.voiceWasUp = [bool]$sp.voiceWasUp }
            if ($null -ne $sp.PSObject.Properties['overlayWasVisible'] -and $null -ne $sp.overlayWasVisible) { $info.overlayWasVisible = [bool]$sp.overlayWasVisible }
            if ($null -ne $sp.PSObject.Properties['intentionalWas'] -and $null -ne $sp.intentionalWas) { $info.intentionalWas = [bool]$sp.intentionalWas }
            if ($sp.PSObject.Properties['reclaimedGiB'] -and $null -ne $sp.reclaimedGiB) {
                try { $info.reclaimedGiB = [double]$sp.reclaimedGiB } catch { }
            }
        }
    } catch { }
    return $info
}

function Test-SuspendActive {
    # The single consumer-facing question (the tray label, the wv2 host, the
    # timers' stop-completion toast all route through it). Never throws.
    try { return [bool](Get-SuspendInfo).active } catch { return $false }
}

function Get-FreeRamGiB {
    # One-shot OS free-RAM measurement (the reclaim accounting). $null on
    # failure - a failed measurement degrades to no number, never blocks.
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        if ($os -and $null -ne $os.FreePhysicalMemory) {
            # FreePhysicalMemory is KiB; /1MB (1048576) -> GiB
            return [math]::Round([double]$os.FreePhysicalMemory / 1MB, 2)
        }
    } catch { }
    return $null
}

function Get-VoiceUpNow {
    # Is the voice sidecar alive RIGHT NOW (the suspend snapshot records it)?
    # The shared dict is authoritative (the health pipeline writes it; the
    # spawn path sets 'proc'); the UI projection is the pre-first-tick
    # fallback. Both may be absent (the sidecar is lazy by design).
    try {
        $d = Get-VoiceSvcDict
        $proc = $d['proc']
        if ($proc -and -not $proc.HasExited) { return $true }
    } catch { }
    try { if ($script:voiceSvcState -and $script:voiceSvcState.up) { return $true } } catch { }
    return $false
}

function Test-VoiceOverlayVisible {
    # The overlay window is a real form (close = HIDE, so a hidden overlay
    # stays alive); Visible is the honest "the user can see it" test.
    try { return [bool]($script:voiceOvWin -and -not $script:voiceOvWin.IsDisposed -and $script:voiceOvWin.Visible) } catch { return $false }
}

function Start-Suspend([string]$trigger) {
    # The suspend op (the dashboard's MEMORY toggle + the tray Server-group
    # item): record -> mark -> drain -> stop voice -> stop the backend ->
    # persist -> event + toast. Refuses while another op runs (op='stop' is
    # allowed - it IS a stop in flight) or while already suspended (the
    # button label carries the state; idempotent by design).
    if ($script:op -and $script:op -ne 'stop') {
        Toast 'Companion' "Another operation is already running ($($script:op))." 'Warning'
        return $false
    }
    if (Test-SuspendActive) {
        Toast 'Companion' 'Already suspended - use Resume to restore the last state.' 'Info'
        return $false
    }

    # 1) record what is running (the restore recipe)
    $engUp = $false
    try {
        $engUp = [bool]$script:statusOk -or (@(Get-ServeRoots).Count -gt 0) -or (@(Get-LauncherRoots).Count -gt 0)
    } catch { try { $engUp = [bool]$script:statusOk } catch { } }
    $voiceUp = Get-VoiceUpNow
    $ovVisible = Test-VoiceOverlayVisible
    $freeBefore = Get-FreeRamGiB

    # 2) the intentional-stop marker FIRST (the tray Stop's order): the worker
    #    sees the user-created down state the moment it lands and suppresses
    #    the red escalation. The previous marker state is recorded so the
    #    resume restores it EXACTLY (a stop the user made before suspending
    #    must not be silently cleared by the resume).
    $intWas = $false
    try { $intWas = [bool]$script:IntentionalStop } catch { }
    Set-IntentionalStop $true "suspend ($trigger)"

    # 3) a polite drain: an in-flight generation gets up to 4 s to finish (the
    #    handoff's drain, capped - suspend is an explicit reclaim, not a
    #    maintenance window). $script:status is the worker's snapshot (<=2 s
    #    old); Request-WorkerPoll keeps it fresh.
    if ($engUp) {
        try {
            $deadline = (Get-Date).AddSeconds(4)
            while ((Get-Date) -lt $deadline) {
                $fl = 0
                if ($script:statusOk -and $script:status -and $script:status.activity -and
                    $script:status.activity.PSObject.Properties['in_flight']) { $fl = [int]$script:status.activity.in_flight }
                if ($fl -le 0) { break }
                Start-Sleep -Milliseconds 400
                Request-WorkerPoll
            }
        } catch { }
    }

    # 4) voice: hide the overlay, then stop the sidecar (the recorded presence
    #    drives the restore - a headless sidecar comes back via
    #    Start-VoiceService, a visible one via Show-VoiceOverlay).
    if ($ovVisible) { try { $script:voiceOvWin.Hide() } catch { } }
    if ($voiceUp) { try { Stop-VoiceService "suspend ($trigger)" } catch { Log-Throttled 'suspend voice stop' $_.Exception.Message } }

    # 5) the backend: launcher FIRST (handoff.ps1's order - its crash-guard
    #    loop resurrects the serve tree with a 3 s backoff), then the tree.
    #    Strata: the owned server + its supervisor host (Get-StrataRoots -
    #    the host would otherwise resurrect whatever we kill), direct kill:
    #    a suspend is not a handoff, and the drain above already covered the
    #    in-flight work.
    if ($engUp) {
        if ($script:mode -eq 'strata') {
            foreach ($r in @(Get-StrataRoots)) {
                CLog "suspend: killing strata root pid $($r.ProcessId) ($($r.Name))"
                try { & taskkill.exe /T /F /PID $r.ProcessId 2>$null | Out-Null } catch { }
            }
        } else {
            Stop-Launchers | Out-Null
            Stop-ServeTree | Out-Null
        }
    }

    # 6) the reclaim accounting (best effort - a failed measurement degrades
    #    to no number, never blocks). 2 s lets the OS finish releasing the
    #    killed trees' pages.
    $reclaimed = $null
    if ($engUp -or $voiceUp) {
        Start-Sleep -Seconds 2
        $freeAfter = Get-FreeRamGiB
        if ($null -ne $freeBefore -and $null -ne $freeAfter) {
            $reclaimed = [math]::Round($freeAfter - $freeBefore, 2)
            if ($reclaimed -lt 0) { $reclaimed = 0 }
        }
    }

    # 7) persist + event + the op watch + the toast
    Set-StateField $script:state 'suspend' ([PSCustomObject]@{
        active = $true; at = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'); mode = [string]$script:mode
        engineWasUp = $engUp; voiceWasUp = $voiceUp; overlayWasVisible = $ovVisible
        intentionalWas = $intWas; reclaimedGiB = $reclaimed
    })
    Save-State
    Write-Event 'ui' 'server.suspend' @{
        trigger = [string]$trigger; mode = [string]$script:mode
        engineWasUp = $engUp; voiceWasUp = $voiceUp; overlayWasVisible = $ovVisible
        reclaimedGiB = $reclaimed
    } ''
    if ($engUp) {
        # the SAME op='stop' watch the tray Stop uses (the straggler-retry +
        # the 20 s completion live in timers.ps1; its completion toast routes
        # through Test-SuspendActive to the suspend wording - no new state).
        $script:op = 'stop'; $script:opT0 = Get-Date; $script:opPhase = 0; $script:opKills = 1
    }
    CLog "suspend: mode=$($script:mode) engine=$engUp voice=$voiceUp overlay=$ovVisible reclaimed=$reclaimed GiB (trigger $trigger)"
    $parts = @()
    if ($engUp) { $parts += $(if ($script:mode -eq 'strata') { 'Strata' } else { 'the engine' }) }
    if ($voiceUp) { $parts += 'the voice sidecar' }
    $what = if ($parts.Count) { ($parts -join ' + ') } else { 'nothing was running' }
    $rec = if ($null -ne $reclaimed) { " Reclaimed ~$reclaimed GiB." } else { '' }
    Toast 'Companion' "Suspended - stopped: $what.$rec Resume from the dashboard or the tray menu; it restores the last state." 'Info'
    try { Update-MenuLabels } catch { }
    return $true
}

function Resume-Suspend([string]$trigger) {
    # The resume op: restore the LAST STATE exactly. The recorded backend
    # comes back through the normal start path (Invoke-StartServer routes the
    # mode + the disk guard + the default order; the strata path is the same
    # handoff the tray Start uses); the recorded voice/overlay presence comes
    # back the way it was. The suspend block clears FIRST - a failed start
    # below (the disk prompt cancelled, say) must not leave the switch stuck
    # on "Resume"; the plain Start item remains for retries.
    $info = Get-SuspendInfo
    if (-not $info.active) {
        Toast 'Companion' 'Not suspended - nothing to resume.' 'Info'
        return $false
    }
    if ($script:op -and $script:op -notin @('stop')) {
        Toast 'Companion' "Another operation is already running ($($script:op))." 'Warning'
        return $false
    }

    Set-StateField $script:state 'suspend' ([PSCustomObject]@{
        active = $false; at = $null; mode = ''
        engineWasUp = $false; voiceWasUp = $false; overlayWasVisible = $false
        intentionalWas = $false; reclaimedGiB = $null
    })
    Save-State
    Write-Event 'ui' 'server.resume' @{
        trigger = [string]$trigger; mode = [string]$info.mode
        engineWasUp = $info.engineWasUp; voiceWasUp = $info.voiceWasUp
        overlayWasVisible = $info.overlayWasVisible
    } ''
    CLog "resume: mode=$($script:mode) engine=$($info.engineWasUp) voice=$($info.voiceWasUp) overlay=$($info.overlayWasVisible) (trigger $trigger)"

    # 1) the backend (the recorded engine presence decides; the CURRENT mode
    #    is what Invoke-StartServer routes on - a handoff since the suspend
    #    would already have brought the other backend up, and the resume then
    #    correctly reports "already running").
    if ($info.engineWasUp) {
        # let the worker's last 'up' snapshot expire so Invoke-StartServer's
        # already-running guard cannot false-positive on a stale
        # $script:statusOk (the suspend kill just happened; the next snapshot
        # lands within ~2 s).
        $settle = (Get-Date).AddSeconds(3)
        while ($script:statusOk -and (Get-Date) -lt $settle) { Start-Sleep -Milliseconds 250; Request-WorkerPoll }
        Invoke-StartServer "resume-suspend ($trigger)"
    } else {
        # the engine was ALREADY down at suspend time: restore the exact
        # pre-suspend marker state (the suspend force-set it).
        Set-IntentionalStop ([bool]$info.intentionalWas) 'resume (restore the pre-suspend marker)'
    }

    # 2) the voice sidecar + the overlay (the recorded presence, the recorded
    #    way): Show-VoiceOverlay re-shows AND (re)starts the sidecar (the lazy
    #    start is idempotent); a headless sidecar comes back through
    #    Start-VoiceService (also idempotent - a live process is kept).
    if ($info.overlayWasVisible) {
        try { Show-VoiceOverlay "resume-suspend ($trigger)" } catch { Log-Throttled 'suspend resume overlay' $_.Exception.Message }
    } elseif ($info.voiceWasUp) {
        try { Start-VoiceService "resume-suspend ($trigger)" } catch { Log-Throttled 'suspend resume voice' $_.Exception.Message }
    }

    $what = @()
    if ($info.engineWasUp) { $what += $(if ($info.mode -eq 'strata') { 'Strata' } else { 'the engine' }) }
    if ($info.voiceWasUp) { $what += 'the voice sidecar' }
    if ($what.Count) {
        $loadNote = if ($info.engineWasUp) { '; the model load takes a few minutes.' } else { '.' }
        Toast 'Companion' "Resuming - restoring $($what -join ' + ')$loadNote" 'Info'
    }
    try { Update-MenuLabels } catch { }
    return $true
}
