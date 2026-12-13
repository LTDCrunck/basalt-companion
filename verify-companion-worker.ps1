# verify-companion-worker.ps1 - headless harness for the worker's parsing + health +
# event contracts (M1 + M6 wave 2; M5 + M10 goldens wave 4). Dot-sources the REAL
# modules\worker.ps1 into this scope with 'cancel' pre-set (the main loop exits at its
# first check), then exercises:
#   A) parser contracts (M1): Tail-Logs over golden fixtures recorded from engine
#      0.7.3 on 2026-12-13 - run-log live/done lines, engine.log gap/RAM/expert-hit
#      lines (incl. the no-timestamp RAM quirk + a yesterday-dated gap line that must
#      NOT count), offset idempotence, the optional done-line pp-rate group, Strata
#      serve lines (the acc fix), engine-log cache discovery (EngineCacheRoot seam).
#   B) health-model goldens (M6): Get-HealthNew against recorded scenarios - red on
#      unreachable, green baseline, loading / low-RAM / queued / recent-gap / recent-
#      RAM triggers, the 10-min recency rule (the sticky-until-midnight bug), the
#      multi-reason join order, the mode=strata gap gate, and the M10 thermal-ceiling
#      trigger (B11/B12).
#   C) burst-alert goldens: one-message-per-episode, exact copy, reset at <=1 gap,
#      mode gate.
#   D) Add-Sample derivation: last_timings vs lastDone precedence, in-flight liveRate,
#      machine-block fallback (NOTE, not a failure, on GPU-less hosts), CSV persistence.
#   E) structured event log (M5): every events.jsonl line parses; worker.start/stop,
#      health transitions and burst episodes recorded; the M3 alert engine's contract
#      (sustain gates, one-fire-per-episode, re-alert window, op suppression).
# Fixtures are verbatim recordings; the __TODAY__/__YESTERDAY__ tokens are the only
# non-verbatim part (dates are re-based at runtime so the harness stays green on any
# day). If an engine update changes a log format, the matching check fails HERE first.
# Run:  pwsh -NoProfile -STA -File <repo>\verify-companion-worker.ps1
# Exit: 0 = all green, 1 = at least one failure (test artifacts kept for inspection).
$ErrorActionPreference = 'Stop'

# WinForms wants an STA thread; if launched without -STA, relaunch ourselves correctly.
$pwsh7 = 'C:\Program Files\PowerShell\7\pwsh.exe'
if (-not (Test-Path $pwsh7)) { $pwsh7 = (Get-Command pwsh -ErrorAction SilentlyContinue).Source }
if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne [System.Threading.ApartmentState]::STA) {
    Start-Process -FilePath $pwsh7 -NoNewWindow -Wait -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-STA','-File',$PSCommandPath)
    exit $LASTEXITCODE
}

# CI-portable: prefer this script's own repo root; fall back to the fixed local path.
$ModDir = if (Test-Path (Join-Path $PSScriptRoot 'modules\worker.ps1')) { Join-Path $PSScriptRoot 'modules' } else { 'C:\Basalt\companion\modules' }

$TestRoot = Join-Path $env:TEMP ('basalt-worker-verify-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + $PID)
foreach ($d in @('', 'runlog', 'strata', 'cache\fakehash01')) { New-Item -ItemType Directory -Path (Join-Path $TestRoot $d) -Force | Out-Null }

# ---------- stub the worker's $Cfg and dot-source the real worker.ps1 ----------
$Cfg = @{
    Dir              = $TestRoot
    BasaltDir        = $TestRoot
    LogFile          = "$TestRoot\companion.log"
    StatusUrl        = 'http://127.0.0.1:8081/v1/status'
    RunLogDir        = "$TestRoot\runlog"
    HoEngineLog      = "$TestRoot\strata\handoff.engine.log"
    EngineCacheRoot  = "$TestRoot\cache"
    ModulesDir       = $ModDir
    WorkerScript     = Join-Path $ModDir 'worker.ps1'
    Mode             = 'basalt'
}
$Ctl = New-Object 'System.Collections.Concurrent.ConcurrentDictionary[string,object]'
$null = $Ctl.TryAdd('cancel', $true)   # the main loop exits at its first check
$Queue = New-Object System.Collections.Concurrent.ConcurrentQueue[object]
. "$ModDir\worker.ps1" -Ctl $Ctl -Queue $Queue -Cfg $Cfg
Write-Host "worker.ps1 dot-sourced (loop exited via cancel); harness root: $TestRoot"

# ---------- tiny test framework (same pattern as the sibling harnesses) ----------
$script:harnessPass = 0; $script:harnessFail = 0
function Check([bool]$cond, [string]$name) {
    if ($cond) { $script:harnessPass++; Write-Host "  PASS: $name" }
    else       { $script:harnessFail++; Write-Host "  FAIL: $name" }
}
function Write-Fixture([string]$path, [string[]]$lines) {
    $todayMD = (Get-Date).ToString('MM-dd')
    $ydayMD  = (Get-Date).AddDays(-1).ToString('MM-dd')
    ($lines -join "`r`n" + "`r`n") -replace '__TODAY__', $todayMD -replace '__YESTERDAY__', $ydayMD |
        Set-Content -Path $path -Encoding UTF8 -NoNewline
}

# ============================================================================
Write-Host ''
Write-Host 'Section A: parser contracts (M1) - Tail-Logs over golden fixtures'
# ---- A1: basalt phase. Recorded verbatim from engine 0.7.3 / run-log 2026-12-13. ----
$engineFixture = @(
    '__TODAY__ 02:40:51 basalt gap: warning: slot=0 cause=cpu_offload gap_ms=69.0 bar_ms=50 site=batch_window window_ms=56.9 round_ms=1.9 emit_ms=0.0 kv_ms=0.0 idle_ms=0.0 command_ms=0.1 gpu_wait_ms=8.9 cpu_offload_ms=47.5 host_ms=0.8 launch_ms=0.0 side_gpu_wait_ms=0.0 side_cpu_ms=0.0 t=23313068 suppressed=0',
    '__TODAY__ 02:40:52 basalt gap: warning: slot=0 cause=other gap_ms=56.1 bar_ms=50 site=batch_window window_ms=29.9 round_ms=1.5 emit_ms=0.0 kv_ms=0.0 idle_ms=0.0 command_ms=0.1 gpu_wait_ms=8.7 cpu_offload_ms=20.8 host_ms=0.6 launch_ms=0.0 side_gpu_wait_ms=0.0 side_cpu_ms=0.0 t=23313530 suppressed=0',
    '__TODAY__ 02:40:53 basalt gap: warning: slot=0 cause=cpu_offload gap_ms=103.9 bar_ms=50 site=batch_window window_ms=80.5 round_ms=1.7 emit_ms=0.0 kv_ms=0.0 idle_ms=0.0 command_ms=0.0 gpu_wait_ms=10.4 cpu_offload_ms=69.6 host_ms=0.4 launch_ms=0.0 side_gpu_wait_ms=0.0 side_cpu_ms=0.0 t=23314167 suppressed=8',
    '__YESTERDAY__ 14:14:38 basalt gap: warning: slot=0 cause=yesterday_cant_count gap_ms=999.9 bar_ms=50 t=23313068 suppressed=0',
    'basalt: warning: RAM low: 1450 MiB free < 2048 MiB guard',
    'basalt: error: RAM critical (997 MiB free < 1024 MiB hard floor): request stopped; other programs took 2243 MiB since the engine was ready',
    '__TODAY__ 03:17:24 basalt serve: decode expert cache hit rate: 59.7% (395780 hits / 662400 lookups)',
    '__TODAY__ 03:00:00 basalt serve: ready (noise - must not match)',
    '__TODAY__ 03:00:01 basalt gap: info: slot=0 cause=noise gap_ms=1.0 (info is not warning - must not match)'
)
$runLogFixture = @(
    '[server] live | s1 tg=7488/32000 206.7t/s | total 207t/s',
    '[server] live | s1 tg=8007/32000 209.3t/s | total 209t/s',
    '[server] s1 done  pp=214556/122890c 8.1s 11322t/s  tg=8011 209.2t/s acc=63% dl=2.3  ttft=8.4s  end=stop  hit=92.1%  pcie=0.0%'
)
$engineLogPath = "$TestRoot\cache\fakehash01\engine.log"
$runLogPath    = Join-Path $Cfg.RunLogDir ("run-" + (Get-Date -Format 'yyyyMMdd') + '.log')
Write-Fixture $engineLogPath $engineFixture
Write-Fixture $runLogPath $runLogFixture
$script:mode = 'basalt'
Tail-Logs
Check ($script:engineLog -like "*fakehash01*engine.log") 'engine-log discovery finds the fixture via the EngineCacheRoot seam'
Check ($script:gapToday -eq 3) 'gapToday counts only TODAY-dated gap lines (3, not 4)'
Check ($script:gapEvents.Count -eq 3) 'gapEvents holds one timestamp per today gap'
Check ($script:lastGapCause -eq 'cpu_offload') 'lastGapCause = the LAST today gap cause (yesterday line cannot overwrite)'
Check ($script:lastGapMs -eq 103.9) 'lastGapMs = the last today gap_ms (999.9 from yesterday ignored)'
Check ($script:ramToday -eq 2) 'RAM low + RAM critical both count'
Check ($script:ramEvents.Count -eq 2) 'RAM lines carry NO timestamp - M10 fix: they now land in ramEvents at observation time (the recency trigger was inert before)'
Check ($script:liveRate -eq 209.3) 'liveRate = the last live-line rate'
Check ($script:lastDone.tg -eq 8011 -and $script:lastDone.acc -eq 63 -and $script:lastDone.hit -eq 92.1) 'done line: tg/acc/hit parsed'
Check ($script:lastDone.ppRate -eq 11322) 'done line: optional pp-rate group parsed'
Check ($script:expertHit -eq 59.7) 'expert cache hit rate parsed from the serve line'
# ---- A1b: idempotence - a second Tail-Logs with no new bytes must not re-count ----
Tail-Logs
Check ($script:gapToday -eq 3 -and $script:ramToday -eq 2) 'offset tracking: re-tail with no new lines changes nothing'
# ---- A2: the optional pp-rate group absent (synthesized variant, documented) ----
Add-Content -Path $runLogPath -Value '[server] s1 done  pp=100/200c 1.5s  tg=500 100.0t/s acc=50% dl=1.0  ttft=1.5s  end=stop  hit=80.0%  pcie=0.0%'
Tail-Logs
Check ($null -eq $script:lastDone.ppRate) 'done line WITHOUT a pp-rate: optional group stays $null'
Check ($script:lastDone.tg -eq 500 -and $script:lastDone.acc -eq 50 -and $script:lastDone.hit -eq 80.0) 'done line without pp-rate: tg/acc/hit still parsed'
Check ($script:gapToday -eq 3) 'appending to the run-log does not disturb the engine-log counters'

# ---- A3: strata phase - serve-line contract (incl. the acc fix; was Infinity) ----
$script:mode = 'strata'
$script:lastDone = $null; $script:expertHit = $null
# NB: pass the path as a VARIABLE - member access does NOT expand inside
# double-quoted strings ("$Cfg.HoEngineLog" would write to a file literally named
# System.Collections.Hashtable.HoEngineLog in the CWD; it bit this harness once).
$hoPath = $Cfg.HoEngineLog
Write-Fixture $hoPath @(
    'strata serve: prompt 219428 tokens = 218098 reused + 1330 read in 4117 ms (323.0 tok/s), 2302 generated in 99181 ms (23.2 tok/s), drafts accepted 1064 of 1444, 6 checkpoints',
    'strata serve: decode expert cache hit rate: 79.4% (793918 hits / 1000215 lookups); 287145 more read by the GPU over PCIe or from another GPU (22.3% of all 1287360 routed)',
    'strata serve: KV streaming: 94.71% of 211455360 block reads hit VRAM, 45035.9 MiB read from RAM (noise - must not match)'
)
Check (Test-Path $hoPath) 'strata fixture written'
Tail-Logs
$expAcc = 100.0 * 1064 / 1444
Check ($null -ne $script:lastDone) 'strata serve line parsed into lastDone'
Check ($script:lastDone.tg -eq 23.2) 'strata lastDone.tg = the decode RATE (differs from basalt by design)'
Check ($script:lastDone.ppRate -eq 323.0) 'strata lastDone.ppRate = the prompt rate'
Check ([math]::Abs($script:lastDone.acc - $expAcc) -lt 1e-9) ('strata acc = accepted/of = {0:0.####}% (the pre-M1 code read a 6th nonexistent group -> Infinity)' -f $expAcc)
Check ($null -eq $script:lastDone.hit) 'strata lastDone.hit stays $null'
Check ($script:expertHit -eq 79.4) 'strata expert cache hit rate parsed'
$script:mode = 'basalt'

# ============================================================================
Write-Host ''
Write-Host 'Section B: health-model goldens (M6) - Get-HealthNew recorded scenarios'
function New-GoldenStatus {
    [PSCustomObject]@{
        service = 'basalt'; engine = '0.7.3'; model = 'Qwen4-35B-A3B-NVFP4'; loaded = $true; loading = $false
        # last_timings is part of the baseline: PSCustomObject property assignment only
        # works for PRE-EXISTING properties (D1 mutates activity.in_flight, not this).
        last_timings = [PSCustomObject]@{ predicted_per_second = 412.5; prompt_per_second = 9840.0; draft_n = 6; draft_n_accepted = 4 }
        machine     = [PSCustomObject]@{ ram = [PSCustomObject]@{ used_gib = 34.2; total_gib = 62.5 }; gpu = [PSCustomObject]@{ used_mib = 9800; total_mib = 16384; util_pct = 23 } }
        activity    = [PSCustomObject]@{ requests = 1287; in_flight = 0 }
        concurrency = [PSCustomObject]@{ serving = 1; queued = 0 }
    }
}
function Reset-HealthState {
    $script:statusOk = $true; $script:status = New-GoldenStatus
    $script:gapEvents.Clear(); $script:ramEvents.Clear()
    $script:lastGapMs = $null; $script:lastGapCause = $null
    $script:mode = 'basalt'; $script:burstFired = $false
    $script:thermal = $null; $script:lastHealthLevel = $null   # M10/M5 determinism
}
# B1: server unreachable -> red, exact reason
Reset-HealthState
$script:statusOk = $false
$h = Get-HealthNew
Check ($h.level -eq 'red' -and @($h.why)[0] -eq 'server not responding on 8081') 'red + exact reason when 8081 is unreachable'
# B2: clean baseline -> green, no reasons
Reset-HealthState
$h = Get-HealthNew
Check ($h.level -eq 'green' -and @($h.why).Count -eq 0) 'clean baseline -> green with no reasons'
# B3: loading
Reset-HealthState
$script:status.loading = $true
$h = Get-HealthNew
Check ($h.level -eq 'yellow' -and @($h.why)[0] -eq 'model loading') 'loading -> yellow "model loading"'
# B4: low free RAM (62.5 - 57.7 = 4.8)
Reset-HealthState
$script:status.machine.ram.used_gib = 57.7
$h = Get-HealthNew
Check ($h.level -eq 'yellow' -and (@($h.why) -contains 'free RAM 4.8 GiB < 6')) 'free RAM 4.8 -> yellow with the exact GiB string'
# B5: queued requests
Reset-HealthState
$script:status.concurrency.queued = 3
$h = Get-HealthNew
Check ($h.level -eq 'yellow' -and (@($h.why) -contains 'requests queued: 3')) 'queued 3 -> yellow "requests queued: 3"'
# B6: a gap INSIDE the 10-min window
Reset-HealthState
$script:gapEvents.Add((Get-Date).AddMinutes(-3))
$script:lastGapMs = 81.0; $script:lastGapCause = 'cpu_offload'
$h = Get-HealthNew
Check ($h.level -eq 'yellow' -and (@($h.why) -contains 'engine gaps: 1 in last 10 min (last 81 ms, cause cpu_offload)')) 'recent gap -> yellow with count + last-gap detail'
# B7: the SAME gap 30 min old must not degrade (the sticky-until-midnight bug)
Reset-HealthState
$script:gapEvents.Add((Get-Date).AddMinutes(-30))
$h = Get-HealthNew
Check ($h.level -eq 'green') 'a 30-min-old gap does NOT degrade the chip (recency rule)'
# B8: a RAM event inside the window
Reset-HealthState
$script:ramEvents.Add((Get-Date).AddMinutes(-5))
$h = Get-HealthNew
Check ($h.level -eq 'yellow' -and (@($h.why) -contains 'RAM warning in last 10 min')) 'recent RAM event -> yellow "RAM warning in last 10 min"'
# B9: multiple reasons - exact join order (RAM, queued, gaps, RAM event)
Reset-HealthState
$script:status.machine.ram.used_gib = 57.7
$script:status.concurrency.queued = 3
$script:gapEvents.Add((Get-Date).AddMinutes(-3))
$script:lastGapMs = 81.0; $script:lastGapCause = 'cpu_offload'
$script:ramEvents.Add((Get-Date).AddMinutes(-5))
$h = Get-HealthNew
$expectedWhy = 'free RAM 4.8 GiB < 6 - requests queued: 3 - engine gaps: 1 in last 10 min (last 81 ms, cause cpu_offload) - RAM warning in last 10 min'
Check ($h.level -eq 'yellow' -and ((@($h.why) -join ' - ') -eq $expectedWhy)) 'multi-reason yellow: exact reason order joined with " - "'
# B10: gaps are mode-gated - a recent gap in strata mode does not degrade
Reset-HealthState
$script:mode = 'strata'
$script:gapEvents.Add((Get-Date).AddMinutes(-3))
$h = Get-HealthNew
Check ($h.level -eq 'green') 'mode=strata: engine-gap events are not counted (basalt-only gate)'
# B11/B12 (M10): the thermal ceiling trigger
Reset-HealthState
$script:thermal = @{ gpuTempC = 75.0; gpuPowerW = 210.0 }
$h = Get-HealthNew
Check ($h.level -eq 'green') 'GPU 75 C: below the ceiling, no trigger (display-only)'
$script:thermal = @{ gpuTempC = 88.0; gpuPowerW = 260.0 }
$h = Get-HealthNew
Check ($h.level -eq 'yellow' -and (@($h.why) -contains 'GPU 88 C at the thermal ceiling')) 'GPU 88 C -> yellow at the thermal ceiling'

# ============================================================================
Write-Host ''
Write-Host 'Section C: burst-alert goldens - Get-BurstMessage one-per-episode'
$burstExpected = 'Decode stalls: 5 gaps over 50 ms in the last 10 min; last gap 81 ms, cause cpu_offload. The chat will feel stuttery while the expert cache settles; check the timeline in the dashboard.'
# C1: 5 gaps in the window -> the exact episode message, once
Reset-HealthState
for ($i = 1; $i -le 5; $i++) { $script:gapEvents.Add((Get-Date).AddMinutes(-$i)) }
$script:lastGapMs = 81.0; $script:lastGapCause = 'cpu_offload'
$m = Get-BurstMessage
Check ($m -eq $burstExpected) '5 gaps -> the exact burst message (copy pinned verbatim)'
Check ($script:burstFired) 'burstFired latches after the first message'
# C2: still latched -> no second message
$m = Get-BurstMessage
Check ($null -eq $m) 'a second call inside the same episode returns $null (one toast per episode)'
# C3: the episode ends at <=1 gap -> reset, then a NEW episode fires
Reset-HealthState
$script:gapEvents.Add((Get-Date).AddMinutes(-2))
$script:lastGapMs = 81.0; $script:lastGapCause = 'cpu_offload'
$m = Get-BurstMessage
Check ($null -eq $m -and -not $script:burstFired) 'gaps10 <= 1 resets the episode latch'
$script:gapEvents.Clear()
for ($i = 1; $i -le 5; $i++) { $script:gapEvents.Add((Get-Date).AddMinutes(-$i)) }
$m = Get-BurstMessage
Check ($m -eq $burstExpected) 'a new episode after the reset fires again'
# C4: mode gate
Reset-HealthState
$script:burstFired = $true
$script:mode = 'strata'
$m = Get-BurstMessage
Check ($null -eq $m -and -not $script:burstFired) 'mode=strata: no burst, latch reset'

# ============================================================================
Write-Host ''
Write-Host 'Section D: Add-Sample derivation + CSV persistence'
# D1: idle request -> last_timings decode + lastDone overrides for acc/hit/prefill
Reset-HealthState
$script:lastDone = @{ tg = 412.5; acc = 66.7; hit = 71.3; ppRate = 9999.0 }
$script:liveRate = 418.2
$script:thermal = @{ gpuTempC = 67.0; gpuPowerW = 210.5 }   # M10: deterministic on any host
$s1 = Add-Sample
Check ($s1.decode -eq 412.5) 'idle: decode from last_timings.predicted_per_second'
Check ($s1.prefill -eq 9999.0) 'idle: lastDone.ppRate OVERRIDES last_timings.prompt_per_second'
Check ($s1.acc -eq 66.7 -and $s1.hit -eq 71.3) 'idle: lastDone acc/hit override the draft-ratio values'
Check ($s1.ram -eq 34.2 -and $s1.ramTotal -eq 62.5) 'idle: RAM from the machine block'
Check ([math]::Abs($s1.vram - 9800 / 1024.0) -lt 1e-12 -and $s1.vramTotal -eq 16.0 -and $s1.gpu -eq 23) 'idle: VRAM/GPU from the machine block (MiB->GiB)'
Check ($s1.gpuTempC -eq 67.0 -and $s1.gpuPowerW -eq 210.5) 'the sample carries the thermal fields (M10)'
Check ($s1.tsE -is [long] -and $s1.tsE -gt 0) 'tsE precomputed as unix seconds (the compiled-handler binder workaround)'
$csv = Join-Path $AnalyticsDir ("basalt-samples-" + (Get-Date).ToString('yyyyMMdd') + '.csv')
Check (Test-Path $csv) 'the analytics CSV was written by the Add-Sample hook'
$csvLines = @(Get-Content $csv)
Check ($csvLines[0] -eq 'ts,mode,model,decode_tps,prefill_tps,acc_pct,hit_pct,ram_used_gib,ram_total_gib,vram_used_gib,vram_total_gib,gpu_pct,gap_today,gpu_temp_c,gpu_power_w') 'CSV header pinned (M10 appended gpu_temp_c,gpu_power_w AFTER gap_today - index readers keep working)'
Check ($csvLines.Count -ge 2 -and $csvLines[1] -match ',basalt,') 'CSV row appended (mode cell = basalt)'
# D2: in-flight request -> liveRate wins as decode
$script:status.activity.in_flight = 1
$s2 = Add-Sample
Check ($s2.decode -eq 418.2) 'in-flight: decode = liveRate (the run-log live line)'
# D3: machine block absent -> OS/GPU fallback (host-dependent; NOTE on GPU-less CI)
Reset-HealthState
$script:status = [PSCustomObject]@{ service = 'basalt'; model = 'X'; loaded = $true; loading = $false; activity = [PSCustomObject]@{ in_flight = 0 } }
$script:lastDone = $null; $script:liveRate = $null
$fb = Get-MemFallback
$s3 = Add-Sample
if ($fb) {
    Check ($null -ne $s3.ram -and $null -ne $s3.vram) 'machine block absent: the OS/nvidia-smi fallback fills ram/vram'
} else {
    Write-Host '  NOTE: no machine telemetry on this host (GPU-less CI?) - fallback path untested here'
}

# ============================================================================
Write-Host ''
Write-Host 'Section E: structured event log (M5)'
$evFile = Join-Path $Dir 'events.jsonl'
Check (Test-Path $evFile) 'events.jsonl written by the worker'
$evs = @(); $evOk = $true
foreach ($ln in @(Get-Content $evFile)) { if ($ln) { try { $evs += ($ln | ConvertFrom-Json) } catch { $evOk = $false } } }
Check $evOk 'every line parses as JSON'
$names = @($evs | ForEach-Object { [string]$_.event })
Check (($names -contains 'worker.start')) 'worker.start recorded'
Check (($names -contains 'worker.stop')) 'worker.stop recorded (the dot-sourced loop exited via cancel)'
Check (($names -contains 'health.transition')) 'health transitions recorded (section B changed levels)'
Check (($names -contains 'health.burst')) 'burst episodes recorded (section C)'
# M3: the alert engine's own contract (red 5 min / yellow 30 min sustained,
# one fire per episode, re-alert window, op suppression)
$script:alertLevel = 'red'; $script:alertSince = (Get-Date).AddMinutes(-10); $script:alertLastFire = $null; $script:alertSentLevel = ''
$script:alertSuppressUntil = $null
$script:healthLevel = 'red'; $script:healthWhy = 'fixture: server not responding on 8081'
$a1 = Invoke-AlertCheck
Check ($a1 -and $a1 -match 'Sustained red for 10 min') 'M3: sustained red fires one alert message on the edge'
$a2 = Invoke-AlertCheck
Check ($null -eq $a2) 'M3: the same episode does not re-fire inside the re-alert window'
$script:alertLastFire = $null                       # isolate: suppression, not the window
$script:alertSuppressUntil = (Get-Date).AddMinutes(5)
$a3 = Invoke-AlertCheck
Check ($null -eq $a3) 'M3: an op in flight (handoff/restart window) suppresses the alert'
$script:alertSuppressUntil = $null
$script:healthLevel = 'green'; $script:healthWhy = ''
$a4 = Invoke-AlertCheck
Check ($null -eq $a4) 'M3: green clears the episode (no alert, latch reset)'
$alerted = @(Get-Content (Join-Path $Dir 'events.jsonl') | Where-Object { $_ -match '"alert.fire"' }).Count
Check ($alerted -eq 1) 'M3: exactly one alert.fire event was recorded'
# M3 (user decision 2026-12-13): YELLOW escalation is a knob - the user picked
# RED-only; with the knob off a sustained yellow never fires.
$script:alertLevel = 'yellow'; $script:alertSince = (Get-Date).AddMinutes(-31); $script:alertLastFire = $null
$script:healthLevel = 'yellow'; $script:healthWhy = 'fixture: engine gaps: 7 in last 10 min'
$script:AlertYellowOn = $false
$c1 = Invoke-AlertCheck
Check ($null -eq $c1) 'M3: yellow escalation OFF - a sustained yellow never fires (RED-only decision)'
$script:AlertYellowOn = $true
$c2 = Invoke-AlertCheck
Check ($c2 -and $c2 -match 'Sustained yellow') 'M3: yellow escalation ON - fires past the 30-min gate'
$script:AlertYellowOn = $false   # restore the shipped default for anything later
$tr = @($evs | Where-Object { [string]$_.event -eq 'health.transition' })
Check (@($tr | Where-Object { $_.detail.from -and $_.detail.to }).Count -ge 1) 'transition events carry from/to'
$bu = @($evs | Where-Object { [string]$_.event -eq 'health.burst' })
Check (@($bu | Where-Object { $_.detail.gaps10 -ge 5 }).Count -ge 1) 'burst events carry the gap count'

# ============================================================================
Write-Host ''
Write-Host ("RESULT: {0} passed, {1} failed" -f $script:harnessPass, $script:harnessFail)
if ($script:harnessFail -eq 0) {
    Remove-Item $TestRoot -Recurse -Force
    Write-Host 'test artifacts cleaned up'
    exit 0
}
Write-Host "test artifacts kept at: $TestRoot"
exit 1