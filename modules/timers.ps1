# basalt-companion module: UI timers (entry: basalt-companion.ps1)
# 2026-12-13 UI-thread split: the poll tick no longer touches the network, nvidia-smi,
# CIM or the log files - it drains the worker's snapshot (modules\worker.ps1 does the
# I/O on its own pipeline, 10 s idle / 2 s during operations) and only APPLIES + RENDERS.
# The drain timer runs at a fixed 2 s so a fresh snapshot reaches the screen within 2 s;
# queue-empty ticks cost microseconds. The draw timer keeps its load-bearing
# Fix-Visibility watchdog but no longer force-invalidates every panel each second:
# repaints are event-driven (snapshot apply, hover, resize, show).
# Quickwins W3 #26 (2026-12-28): the poll tick also posts the daily digest to the
# web dashboard as its own {type:'digest'} message (Push-Wv2Digest below - the
# digest is NOT part of the Get-Wv2State enumeration; web\CONTRACT.md documents
# the message + the pending contract).
# ---------- timers ----------
# ---------- the daily digest push (quickwins W3 #26, 2026-12-28) ----------
# The digest rides its OWN message type - Get-Wv2State (modules\dashboard-wv2.ps1,
# outside the W3 file set) enumerates the state fields explicitly, so the worker's
# 'digest' snapshot field (projected to $script:digest by status.ps1) is posted
# here, right after the state push. Posting is deliberately EDGE-FREE: the page
# is stateless and can reload under a live window (the ghost-window rebuild
# path), so the digest re-arrives with the next tick instead of being lost
# until the next composition. One small ConvertTo-Json + one post per 2 s -
# the state message is orders of magnitude larger; this stays I/O-free.
function Push-Wv2Digest {
    if (-not $script:wv2Ready) { return }
    if (-not $script:wv2Win -or $script:wv2Win.IsDisposed -or -not $script:wv2Win.Visible) { return }
    try {
        $core = $script:wv2Ctrl.CoreWebView2
        if (-not $core) { return }
        $json = ConvertTo-Json @{ type = 'digest'; digest = $script:digest } -Depth 6 -Compress
        $core.PostWebMessageAsJson($json)
    } catch { Log-Throttled 'wv2 digest' $_.Exception.Message }
}
$script:pollTimer = New-Object System.Windows.Forms.Timer
$script:pollTimer.Interval = 2000
$script:pollTimer.Add_Tick({
    try {
        Test-Worker
        $snap = Read-WorkerSnapshots
        if ($snap) { Update-FromSnapshot $snap }
        # Voice companion (2026-12-15): project the sidecar's health verdict
        # (probe owned by the voice-health runspace; this call only reads the
        # shared dictionary + drives the respawn backoff - no blocking I/O here)
        # and keep the tray's 'Voice service' item fresh.
        try { Update-VoiceServiceState } catch { Log-Throttled 'voice svc' $_.Exception.Message }
        # last-active tracking (issue #5) reads the projected status; it reads one small
        # config file and writes it at most once per 60 s debounce - cheap enough to keep
        # on the UI thread (it also drives Save-State + config rewrites, UI-adjacent by design).
        if ($script:statusOk -and $script:status -and $script:mode -eq 'basalt') { Update-BasaltLastActive }
        # 2026-12-21: assign the tray icon only when the health level changes -
        # the per-tick reassignment recreated the tray icon every 2 s and closed
        # the open context menu (the reported menu-closing bug).
        if ($null -eq $script:lastTrayHealth -or $script:lastTrayHealth -ne $script:health) {
            $script:tray.Icon = $script:icons[$script:health]
            $script:lastTrayHealth = $script:health
        }
        if ($script:statusOk -and $script:status) {
            $s = $script:status
            $dec = if ($script:mode -eq 'strata') {
                if ($s.last_timings -and $s.last_timings.predicted_per_second) { $s.last_timings.predicted_per_second }
                elseif ($script:lastDone -and $script:lastDone.tg) { $script:lastDone.tg } else { $null }
            } else { if ($script:liveRate) { $script:liveRate } elseif ($s.last_timings) { $s.last_timings.predicted_per_second } else { $null } }
            $name = if ($script:mode -eq 'strata') { 'Strata' } else { 'Basalt' }
            # 2026-12-19: persistent update presence on the tray tooltip while an engine
            # update is pending (menu item + Windows notification are the other surfaces;
            # Set-TrayText caps at 127 chars).
            $updTxt = if ($script:state.engine -and $script:state.engine.notified) { "`nUpdate: Basalt $($script:state.engine.notified) available - see menu" } else { '' }
            Set-TrayText "$name $($s.model)`nDecode $(FmtNum $dec) t/s | gaps today $($script:gapToday)`n$(Get-MemTxt)$updTxt"
            if ($script:miHeader) { $script:miHeader.Text = "$name $($s.model) - decode $(FmtNum $dec) t/s" }
        } else {
            if ($script:op -eq 'handoff') {
                Set-TrayText "Handoff ($script:hoDirection) in progress...`n$(Get-HoOpInfo)"
            } else {
                Set-TrayText "Server NOT responding (127.0.0.1:8081, mode: $($script:mode))`nUse the menu to start it"
                if ($script:miHeader) { $script:miHeader.Text = 'server not responding' }
            }
        }
        # op watch (handoff / restart / stop), launcher-aware. Process presence comes from the
        # worker's snapshot counters (serveTreeCount/launcherCount) - no CIM query on this thread.
        if ($script:op) {
            $elapsed = ((Get-Date) - $script:opT0).TotalSeconds
            if ($script:op -eq 'handoff') {
                # handoff.ps1 always writes a result file when it ends - even on failure.
                # (Small one-shot file reads stay here: they run only while a handoff is
                # active, and Get-HoLastLine tails a few-KB log line - not the 2 MB tail I/O.)
                if ((Test-Path $HoResultFile) -and ((Get-Item $HoResultFile).LastWriteTime -ge $script:opT0.AddSeconds(-2))) {
                    try {
                        $res = Get-Content $HoResultFile -Raw | ConvertFrom-Json
                        Set-Mode ([string]$res.mode) "handoff result: $($res.message)"
                        # commit which Strata base profile is now serving (skipped on rollback:
                        # the machine runs the OLD profile then, which state already names)
                        if ([string]$res.mode -eq 'strata' -and -not $res.rolledBack -and $res.PSObject.Properties['base'] -and [string]$res.base) {
                            $script:state.strataProfile = [string]$res.base; Save-State
                        }
                        if ($res.ok) { Toast 'Handoff' "$($res.message)" 'Info' } else { Toast 'Handoff' "$($res.message)" 'Error' }
                        # M5: close the episode - same corr as handoff.start
                        Write-Event 'ui' 'handoff.result' @{ ok = [bool]$res.ok; mode = [string]$res.mode; rolledBack = [bool]$res.rolledBack; message = [string]$res.message; direction = [string]$script:hoDirection } ([string]$script:hoCorr)
                    } catch { Toast 'Handoff' "Result unreadable: $($_.Exception.Message) - check handoff.log" 'Error' }
                    $script:op = $null; $script:hoDirection = ''; $script:hoCorr = ''
                } elseif ($elapsed -gt 2700) {
                    Toast 'Handoff' 'No result after 45 min - the runner may be stuck; check handoff.log.' 'Error'
                    # M5: the stuck episode carries the same corr as its start
                    Write-Event 'ui' 'handoff.stuck' @{ elapsedMin = 45; direction = [string]$script:hoDirection } ([string]$script:hoCorr)
                    $script:op = $null; $script:hoDirection = ''; $script:hoCorr = ''
                } elseif ($script:miHeader) {
                    $script:miHeader.Text = "handoff: $(Get-HoOpInfo)"
                }
            } elseif ($script:op -eq 'restart') {
                if ($script:statusOk -and $script:status -and $script:status.loaded) {
                    Toast 'Basalt' "Server is back: $($script:status.model) loaded on engine $($script:status.engine)." 'Info'
                    $script:op = $null
                } elseif ($script:opPhase -eq 0 -and $elapsed -gt 150 -and $script:serveTreeCount -eq 0) {
                    Start-Launcher; $script:opPhase = 1; $script:opT0 = Get-Date
                    CLog 'no launcher detected within 150 s - companion started one'
                } elseif ($script:opPhase -eq 1 -and $elapsed -gt 420) {
                    Toast 'Basalt' 'Restart did not come back up - check the run-log and engine log.' 'Error'
                    $script:op = $null
                }
            } elseif ($script:op -eq 'stop') {
                # launcher-aware (issue #1): the click killed the loop AND the tree; retry both if
                # anything survived (taskkill stragglers, or a launcher started outside the companion)
                if (($script:serveTreeCount -gt 0) -or ($script:launcherCount -gt 0)) {
                    if ($script:opKills -lt 3 -and $elapsed -lt 150) {
                        Stop-Launchers | Out-Null; Stop-ServeTree | Out-Null; $script:opKills++
                    } else {
                        Toast 'Basalt' 'A launcher keeps restarting the server. Close the Basalt terminal window (or its launcher) to keep it stopped.' 'Warning'
                        $script:op = $null
                    }
                } elseif ($elapsed -gt 20) {
                    # 2026-12-29: a suspend's own op='stop' tail confirms with
                    # the suspend wording - the suspend block is still active
                    # until the user resumes (no new state: the normalized
                    # read decides; a harness tree without suspend.ps1
                    # degrades to the plain stop wording via the catch).
                    $susTxt = $false
                    try { $susTxt = Test-SuspendActive } catch { }
                    if ($susTxt) {
                        Toast 'Companion' 'Suspended - the engine stays down until you resume (the dashboard or the tray menu restores the last state).' 'Info'
                    } else {
                        Toast 'Basalt' 'Server stopped - the launcher ended too, so it stays down until you start it.' 'Info'
                    }
                    $script:op = $null
                }
            }
        }
        # keep the worker's cadence in step with operations (2 s while one runs)
        try { if ($script:workerCtl) { $script:workerCtl['op'] = [bool]$script:op } } catch {}
        # Wave B S4: the worker process carries its OWN $script:GatewayWanted (its
        # gateway.ps1 load); GC's probe reads $Ctl['gatewayWanted']. The per-tick
        # mirror keeps the two in step across toggles, worker respawns and companion
        # restarts - the marker-backed UI copy (tray.ps1) is the source of truth.
        # A dictionary set every 2 s costs microseconds; it must never throw.
        try { if ($script:workerCtl) { $script:workerCtl['gatewayWanted'] = $(if ($null -ne $script:GatewayWanted) { [bool]$script:GatewayWanted } else { $true }) } } catch {}
        # Quickwins W1 #7 (2026-12-28): the stop-aware marker - the S4
        # gatewayWanted pattern: the tray Stop handler sets $script:IntentionalStop
        # (+ persists notifications.stoppedAtUser), the per-tick mirror forwards
        # it to the worker's Ctl (separate runspaces), and the self-heal clears
        # it when the server is back UP with no op in flight (a manual start
        # outside the companion voids the "stays down until you start it"
        # premise). The worker's Invoke-AlertCheck suppresses the red escalation
        # while it is set; Start/Restart clear it (tray.ps1 Set-IntentionalStop).
        try {
            if ($script:IntentionalStop -and -not $script:op -and $script:statusOk) {
                Set-IntentionalStop $false 'server back up (self-heal)'
            }
            if ($script:workerCtl) { $script:workerCtl['intentionalStop'] = [bool]$script:IntentionalStop }
        } catch { Log-Throttled 'intentional stop mirror' $_.Exception.Message }
        # Quickwins W1 #7 OPTIONAL phase 2 (2026-12-28): the one-shot scheduled
        # start. When notifications.scheduledStart's clock has passed AND no op
        # runs, fire the Start path ONCE - the marker clears BEFORE the start
        # (the date-latch: one fire, ever; a crash mid-start cannot re-fire it,
        # and the modal disk prompt re-entering this tick finds it cleared),
        # the Start path toasts its own outcome, and server.scheduled-start
        # records the episode. A past-due schedule fires immediately (the user
        # wanted the server up); an already-running server degrades to the
        # Start path's "already running" toast.
        try {
            $sched = $null
            if ($script:state -and $script:state.PSObject.Properties['notifications'] -and
                $script:state.notifications -and $script:state.notifications.PSObject.Properties['scheduledStart']) {
                $sched = $script:state.notifications.scheduledStart
            }
            if ($sched -and -not $script:op) {
                $schedTarget = $null
                $dTxt = ''; $tTxt = ''
                try { $dTxt = [string]$sched.date } catch { }
                try { $tTxt = [string]$sched.time } catch { }
                if ($dTxt -match '^(\d{4})-(\d{2})-(\d{2})$') {
                    try {
                        $schedTarget = (Get-Date -Year ([int]$Matches[1]) -Month ([int]$Matches[2]) -Day ([int]$Matches[3])).Date
                        if ($tTxt -match '^(\d{1,2}):(\d{2})$') {
                            $schedTarget = $schedTarget.AddHours([int]$Matches[1]).AddMinutes([int]$Matches[2])
                        }
                    } catch { $schedTarget = $null }
                }
                if ($schedTarget -and (Get-Date) -ge $schedTarget) {
                    # clear the marker FIRST (the date-latch), then fire
                    $script:state.notifications.scheduledStart = $null; Save-State
                    Write-Event 'ui' 'server.scheduled-start' @{ target = ($schedTarget.ToString('yyyy-MM-dd HH:mm')); firedAt = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'); alreadyRunning = [bool]$script:statusOk } ''
                    try { Invoke-StartServer 'scheduled' } catch { Toast 'Basalt' "Scheduled start failed: $($_.Exception.Message)" 'Error' }
                }
            }
        } catch { Log-Throttled 'scheduled start' $_.Exception.Message }
        # Wave A (G4): the gateway-restart runner writes gateway-restart-result.json and
        # exits (fire-and-forget - the STA thread never blocks; the handoff pattern). One
        # correlation GUID from gateway.restart through gateway.restart.result/.stuck.
        # NB: this watch does NOT ride $script:op - the gateway is independent of the
        # backend op (a handoff never touches caddy), so it must survive one.
        if ($script:gwRestartCorr) {
            try {
                $grf = Join-Path $Dir 'gateway-restart-result.json'
                $grElapsed = ((Get-Date) - $script:gwRestartT0).TotalSeconds
                if ((Test-Path $grf) -and ((Get-Item $grf).LastWriteTime -ge $script:gwRestartT0.AddSeconds(-2))) {
                    try {
                        $gres = Get-Content $grf -Raw | ConvertFrom-Json
                        if ($gres.ok) { Toast 'Gateway' "$($gres.message)" 'Info' } else { Toast 'Gateway' "$($gres.message)" 'Error' }
                        Write-Event 'ui' 'gateway.restart.result' @{ ok = [bool]$gres.ok; stage = [string]$gres.stage; verifyExit = $(if ($null -ne $gres.verifyExit) { [int]$gres.verifyExit } else { $null }); message = [string]$gres.message } ([string]$script:gwRestartCorr)
                    } catch { Toast 'Gateway' "Restart result unreadable: $($_.Exception.Message) - check caddy-startup.log" 'Error' }
                    $script:gwRestartCorr = ''
                    try { Remove-Item $grf -Force -ErrorAction SilentlyContinue } catch {}
                } elseif ($grElapsed -gt 180) {
                    Toast 'Gateway' 'No gateway-restart result after 3 min - check caddy-startup.log and the tray menu.' 'Error'
                    Write-Event 'ui' 'gateway.restart.stuck' @{ elapsedSec = 180 } ([string]$script:gwRestartCorr)
                    $script:gwRestartCorr = ''
                }
            } catch { Log-Throttled 'gateway restart watch' $_.Exception.Message }
        }
        # Wave B (S3): the token-rotation runner writes gateway-rotate-result.json and
        # exits (fire-and-forget; the same pattern as the gateway restart above). One
        # correlation GUID from token.rotate through token.rotated / token.rotate.failed.
        # On success the NEW token is surfaced: read from the token file (the result
        # file carries only the fingerprint - secrets stay out of the repo directory),
        # copied to the clipboard and shown with the client-apiKey reminder
        # (Show-TokenRotated in tray.ps1 - modal; the tick resumes when it closes).
        if ($script:gwRotateCorr) {
            try {
                $grf2 = Join-Path $Dir 'gateway-rotate-result.json'
                $grElapsed = ((Get-Date) - $script:gwRotateT0).TotalSeconds
                if ((Test-Path $grf2) -and ((Get-Item $grf2).LastWriteTime -ge $script:gwRotateT0.AddSeconds(-2))) {
                    try {
                        $grot = Get-Content $grf2 -Raw | ConvertFrom-Json
                        if ($grot.ok) {
                            Write-Event 'ui' 'token.rotated' @{ fingerprint = [string]$grot.tokenFingerprint; tokenLength = $(if ($null -ne $grot.tokenLength) { [int]$grot.tokenLength } else { 0 }); message = [string]$grot.message } ([string]$script:gwRotateCorr)
                            $script:gwRotateCorr = ''
                            try { Remove-Item $grf2 -Force -ErrorAction SilentlyContinue } catch {}
                            try { Show-TokenRotated } catch { Log-Throttled 'token dialog' $_.Exception.Message }
                        } else {
                            Toast 'Gateway' "$($grot.message)" 'Error'
                            Write-Event 'ui' 'token.rotate.failed' @{ stage = [string]$grot.stage; message = [string]$grot.message } ([string]$script:gwRotateCorr)
                            $script:gwRotateCorr = ''
                            try { Remove-Item $grf2 -Force -ErrorAction SilentlyContinue } catch {}
                        }
                    } catch {
                        Toast 'Gateway' "Rotation result unreadable: $($_.Exception.Message) - check $(if ($GatewayTokenFile) { $GatewayTokenFile } else { 'the gateway token file' })" 'Error'
                        Write-Event 'ui' 'token.rotate.failed' @{ message = 'result unreadable' } ([string]$script:gwRotateCorr)
                        $script:gwRotateCorr = ''
                    }
                } elseif ($grElapsed -gt 180) {
                    Toast 'Gateway' "No token-rotation result after 3 min - check $(if ($GatewayTokenFile) { Split-Path -Parent $GatewayTokenFile } else { 'the gateway directory' }) and the tray menu." 'Error'
                    Write-Event 'ui' 'token.rotate.failed' @{ elapsedSec = 180 } ([string]$script:gwRotateCorr)
                    $script:gwRotateCorr = ''
                }
            } catch { Log-Throttled 'gateway rotate watch' $_.Exception.Message }
        }
        # Wave A (G2): one toast per remote-access verdict TRANSITION (the worker emits
        # the gateway.down/up events; this is the surface-side edge - the same one-toast-
        # per-episode pattern as the health/burst toasts). The first observation only
        # seeds the baseline (pending -> X stays silent).
        # Quickwins W1 #11 (2026-12-28): quiet hours HOLD the transition edge -
        # the tracker only advances when the toast actually fires, so the
        # verdict change surfaces after the window (the worker's gateway.down/
        # up events + the tray item stay exact meanwhile; the baseline seeding
        # stays silent as before).
        try {
            $gv = if ($script:gatewayState -and $script:gatewayState.verdict) { [string]$script:gatewayState.verdict } else { $null }
            if ($gv -and $gv -ne $script:gwLastVerdict) {
                if ($script:gwLastVerdict) {
                    if (Test-NotifyQuiet) {
                        Log-Throttled 'quiet' 'gateway transition toast held (quiet hours / mute)'
                    } else {
                        $gvKind = if ($gv -eq 'working') { 'Info' } else { 'Warning' }
                        Toast 'Gateway' "Remote access: $script:gwLastVerdict -> $gv - $($script:gatewayState.detail)" $gvKind
                        $script:gwLastVerdict = $gv
                    }
                } else {
                    $script:gwLastVerdict = $gv
                }
            }
        } catch { Log-Throttled 'gateway verdict edge' $_.Exception.Message }
        # Wave B (S5): ONE toast per gateway-alert episode. $script:gatewayAlert is
        # projected by status.ps1 from the worker's snapshot - an INDEPENDENT episode
        # latch (NOT M3's health engine: gateway-down != health-red, no op-suppression;
        # the worker fires it when the verdict stays down/degraded past 5 min and
        # clears it when the verdict recovers). Edge pattern: toast when the message
        # appears, re-toast only on a NEW message while the episode lasts, and clear
        # the tracker when it clears so the next episode toasts again. The alert.fire
        # event + ntfy POST are the worker's (M3 channel); this is the surface-side
        # toast only - the same one-toast-per-episode pattern as the burst/alert above.
        # Quickwins W1 #11: quiet hours HOLD this edge too (the tracker only
        # advances on a fired toast - the alert surfaces after the window;
        # the worker's alert.fire event + ntfy POST keep firing regardless).
        try {
            $gaMsg = if ($script:gatewayAlert) { [string]$script:gatewayAlert } else { $null }
            if ($gaMsg -and $gaMsg -ne $script:gwAlertLast) {
                if (Test-NotifyQuiet) {
                    Log-Throttled 'quiet' 'gateway alert toast held (quiet hours / mute)'
                } else {
                    Toast 'Gateway alert' $gaMsg 'Warning'
                    $script:gwAlertLast = $gaMsg
                }
            } elseif (-not $gaMsg -and $script:gwAlertLast) {
                $script:gwAlertLast = $null
            }
        } catch { Log-Throttled 'gateway alert edge' $_.Exception.Message }
        # Each label pass gets its own catch: a failure degrades that one label, the
        # tick still completes.
        try { Update-MenuLabels } catch { Log-Throttled 'menu labels' $_.Exception.Message }
        try { Update-DashboardHead } catch { Log-Throttled 'dashboard head' $_.Exception.Message }
        try { Push-Wv2State } catch { Log-Throttled 'wv2 push' $_.Exception.Message }
        # quickwins W3 #26: the daily digest rides its own message type (see
        # Push-Wv2Digest above - edge-free by design, the page is stateless).
        try { Push-Wv2Digest } catch { Log-Throttled 'wv2 digest' $_.Exception.Message }
    } catch { CLog "drain tick error: $($_.Exception.Message)" }
})
$script:pollTimer.Start()

$script:drawTimer = New-Object System.Windows.Forms.Timer
$script:drawTimer.Interval = 1000
$script:drawTimer.Add_Tick({
    try {
        # Visibility watchdog only (the WS_VISIBLE quirk is load-bearing, see AGENTS.md).
        # Panel repaints are event-driven: snapshot apply, hover, resize, show.
        if ($script:dashboard -and $script:dashboard.Visible) {
            Fix-Visibility $script:dashboard
        }
    } catch { Log-Throttled 'draw timer' $_.Exception.Message }
})
$script:drawTimer.Start()

$script:updateTimer = New-Object System.Windows.Forms.Timer
$script:updateTimer.Interval = 21600000   # 6 h
$script:updateTimer.Add_Tick({ try { Check-Updates } catch { CLog "update check error: $($_.Exception.Message)" } })
$script:updateTimer.Start()

$script:firstCheck = New-Object System.Windows.Forms.Timer
$script:firstCheck.Interval = 20000
$script:firstCheck.Add_Tick({ $script:firstCheck.Stop(); try { Check-Updates } catch { CLog "first check error: $($_.Exception.Message)" } })
$script:firstCheck.Start()
