# worker-gates.ps1 - the worker's resource-gate evaluation (audit P8d split, 2026-12-29).
# Extracted verbatim from worker.ps1 (the 2026-12-19 resource-gates section): the
# RAM/VRAM/disk gate detectors, the held-load announcement edges and the gate
# holder summaries. DOT-SOURCED BY worker.ps1 (its shared-logic section) into the
# worker scope - every $script:/Cfg/WLog reference below resolves there exactly as
# it did inside worker.ps1. Not dot-sourced by the UI (the gate WINDOW lives in
# modules\gate-window.ps1). Zero load-time side effects beyond the definitions.
#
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

