# basalt-companion module: poll / draw / update timers (entry: basalt-companion.ps1)
# Moved verbatim from the monolith (original lines 1504-1634) in the module-split refactor.
# Dot-sourced by the entry script - never run standalone.
# ---------- timers ----------
$script:pollTimer = New-Object System.Windows.Forms.Timer
$script:pollTimer.Interval = 10000
$script:pollTimer.Add_Tick({
    try {
        $ok = Test-Status
        # mode follows the service field of whoever answers on 8081 (Basalt may not have one:
        # anything that is not "strata" is basalt)
        if ($ok) {
            # NB: guard $script:status itself - a null here used to abort the whole tick
            # (2026-12-09 model-switch burst); one missing field must degrade one label.
            if ($script:status -and $script:status.PSObject.Properties['service'] -and [string]$script:status.service -eq 'strata') { Set-Mode 'strata' '/v1/status service field' }
            else { Set-Mode 'basalt' '/v1/status service field' }
        }
        # last-active tracking (issue #5, 2026-12-09) moved to Update-BasaltLastActive in
        # models.ps1 (task t_87056bc1): debounced on the shared $ModelSwitchCooldownSec clock
        # so a router-driven model swap cannot spam models[0] rewrites + log lines. The
        # loaded/loading/model guards live inside the function.
        if ($ok -and $script:mode -eq 'basalt') { Update-BasaltLastActive }
        Add-Sample
        Tail-Logs
        $script:health = Get-Health
        $script:tray.Icon = $script:icons[$script:health]
        if ($script:statusOk -and $script:status) {
            $s = $script:status
            $dec = if ($script:mode -eq 'strata') {
                if ($s.last_timings -and $s.last_timings.predicted_per_second) { $s.last_timings.predicted_per_second }
                elseif ($script:lastDone -and $script:lastDone.tg) { $script:lastDone.tg } else { $null }
            } else { if ($script:liveRate) { $script:liveRate } elseif ($s.last_timings) { $s.last_timings.predicted_per_second } else { $null } }
            $name = if ($script:mode -eq 'strata') { 'Strata' } else { 'Basalt' }
            Set-TrayText "$name $($s.model)`nDecode $(FmtNum $dec) t/s | gaps today $($script:gapToday)`n$(Get-MemTxt)"
            if ($script:miHeader) { $script:miHeader.Text = "$name $($s.model) - decode $(FmtNum $dec) t/s" }
        } else {
            if ($script:op -eq 'handoff') {
                Set-TrayText "Handoff ($script:hoDirection) in progress...`n$(Get-HoLastLine)"
            } else {
                Set-TrayText "Server NOT responding (127.0.0.1:8081, mode: $($script:mode))`nUse the menu to start it"
                if ($script:miHeader) { $script:miHeader.Text = 'server not responding' }
            }
        }
        # op watch (handoff / restart / stop), launcher-aware
        if ($script:op) {
            $elapsed = ((Get-Date) - $script:opT0).TotalSeconds
            if ($script:op -eq 'handoff') {
                # handoff.ps1 always writes a result file when it ends - even on failure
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
                    } catch { Toast 'Handoff' "Result unreadable: $($_.Exception.Message) - check handoff.log" 'Error' }
                    $script:op = $null; $script:hoDirection = ''
                } elseif ($elapsed -gt 2700) {
                    Toast 'Handoff' 'No result after 45 min - the runner may be stuck; check handoff.log.' 'Error'
                    $script:op = $null; $script:hoDirection = ''
                } elseif ($script:miHeader) {
                    $script:miHeader.Text = "handoff: $(Get-HoLastLine)"
                }
            } elseif ($script:op -eq 'restart') {
                $roots = @(Get-ServeRoots)
                if ($ok -and $script:status -and $script:status.loaded) {
                    Toast 'Basalt' "Server is back: $($script:status.model) loaded on engine $($script:status.engine)." 'Info'
                    $script:op = $null
                } elseif ($script:opPhase -eq 0 -and $elapsed -gt 150 -and $roots.Count -eq 0) {
                    Start-Launcher; $script:opPhase = 1; $script:opT0 = Get-Date
                    CLog 'no launcher detected within 150 s - companion started one'
                } elseif ($script:opPhase -eq 1 -and $elapsed -gt 420) {
                    Toast 'Basalt' 'Restart did not come back up - check the run-log and engine log.' 'Error'
                    $script:op = $null
                }
            } elseif ($script:op -eq 'stop') {
                # launcher-aware (issue #1): the click killed the loop AND the tree; retry both if
                # anything survived (taskkill stragglers, or a launcher started outside the companion)
                $roots = @(Get-ServeRoots)
                $launchers = @(Get-LauncherRoots)
                if (($roots.Count -gt 0) -or ($launchers.Count -gt 0)) {
                    if ($script:opKills -lt 3 -and $elapsed -lt 150) {
                        Stop-Launchers | Out-Null; Stop-ServeTree | Out-Null; $script:opKills++
                    } else {
                        Toast 'Basalt' 'A launcher keeps restarting the server. Close the Basalt terminal window (or its launcher) to keep it stopped.' 'Warning'
                        $script:op = $null
                    }
                } elseif ($elapsed -gt 20) {
                    Toast 'Basalt' 'Server stopped - the launcher ended too, so it stays down until you start it.' 'Info'
                    $script:op = $null
                }
            }
        }
        # Each label pass gets its own catch: a failure degrades that one label, the
        # tick (and the adaptive interval below) still completes.
        try { Update-MenuLabels } catch { Log-Throttled 'menu labels' $_.Exception.Message }
        try { Update-DashboardHead } catch { Log-Throttled 'dashboard head' $_.Exception.Message }
        # Adaptive poll rate: 2 s while an operation runs (handoff/restart/stop progress
        # updates visibly), 10 s when idle. Setting Interval on a running WinForms Timer
        # is safe - the next tick simply fires at the new cadence.
        if ($script:op) { $script:pollTimer.Interval = 2000 } else { $script:pollTimer.Interval = 10000 }
    } catch { CLog "poll tick error: $($_.Exception.Message)" }
})
$script:pollTimer.Start()

$script:drawTimer = New-Object System.Windows.Forms.Timer
$script:drawTimer.Interval = 1000
$script:drawTimer.Add_Tick({
    try {
        if ($script:dashboard -and $script:dashboard.Visible) {
            Fix-Visibility $script:dashboard
            foreach ($c in @($script:chDecode, $script:chPrefill, $script:chAcc, $script:chHit, $script:chRam, $script:chVram, $script:tl)) { $c.Invalidate() }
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
