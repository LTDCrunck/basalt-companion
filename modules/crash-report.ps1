# basalt-companion module: the crash-snapshot bundle (quickwins W2 #9, 2026-12-28)
# New-CrashBundle collects the post-incident evidence into ONE zip - the RUNBOOK's
# "If it's slow again" ritual in one click (the upstream-issue bundle):
#   C:\Basalt\crash-reports\crash-<yyyyMMdd-HHmmss>.zip  (keep newest 10, prune)
# members (eight): engine.log tail (~500 lines, the active log path via the
# EngineCacheRoot seam - $script:engineLog projected by the worker wins, the
# worker's own discovery pattern is the fallback), the newest launcher
# transcript (logs\launcher-*-pid*.log), handoff.log tail, companion.log tail
# (~200), events.jsonl tail, basalt_config.json + state.json copies and
# summary.txt (doctor exit code + free disk + engine version + GPU name).
#
# The doctor run is READ-ONLY and rides a HIDDEN RUNNER (the Start-GatewayRestart
# fire-and-forget pattern: env-var paths + result JSON + events - the STA thread
# never blocks); the zip is written when the runner finishes and the toast (a
# quiet-hours-aware site like every other) carries the path. A one-shot watch
# timer (the module's OWN - timers.ps1 is untouched) consumes the result file;
# a 10-minute bound declares it stuck. MISSING LOGS DEGRADE (a member the box
# does not have is skipped and summary.txt says so - the bundle never throws).
# Events: crash.bundle (action) -> crash.bundle.result / crash.bundle.stuck, all
# under ONE correlation GUID (the gateway.restart episode pattern).
# Zero load-time side effects beyond the mirrored constants; functions only.
# Dot-sourced by the entry script (after events.ps1, before tray.ps1). Never run
# standalone.
# Audit P1 (2026-12-29): the two mirrored constants resolve from the single
# config source - in production the entry script has ALREADY projected them
# (Initialize-CompanionPaths runs first), the guards below only serve partial
# dot-sources (harnesses), which keep pre-setting/overriding them as before.
if (-not $script:CrashReportDir) {
    $script:CrashReportDir = if ($script:CompanionConfig -and $script:CompanionConfig.CrashReportDir) { [string]$script:CompanionConfig.CrashReportDir }
                             elseif ($BasaltDir) { Join-Path $BasaltDir 'crash-reports' }
                             else { $null }
}
if (-not $script:CrashEngineCacheRoot) {
    $script:CrashEngineCacheRoot = if ($script:EngineCacheRoot) { [string]$script:EngineCacheRoot } else { "$env:USERPROFILE\.cache\basalt" }
}
$script:CrashKeepZips       = 10                                  # newest N bundles kept
$script:crashBundleCorr     = ''
$script:crashWatchTimer     = $null

function Get-CrashEngineLogPath {
    # The active engine.log: $script:engineLog (projected from the worker's
    # snapshot by status.ps1) wins; else the worker's discovery pattern - the
    # newest engine.log under the engine cache root. $null when nowhere to find.
    try {
        if ($script:engineLog -and (Test-Path $script:engineLog)) { return [string]$script:engineLog }
    } catch { }
    try {
        $root = if ($script:CrashEngineCacheRoot) { $script:CrashEngineCacheRoot } else { "$env:USERPROFILE\.cache\basalt" }
        $cand = @(Get-ChildItem $root -Directory -ErrorAction SilentlyContinue | ForEach-Object {
            $el = Join-Path $_.FullName 'engine.log'; if (Test-Path $el) { Get-Item $el }
        } | Sort-Object LastWriteTime -Descending | Select-Object -First 1)
        if ($cand.Count -gt 0) { return [string]$cand[0].FullName }
    } catch { }
    return $null
}

function Find-CrashLauncherTranscript {
    # The newest launcher transcript (logs\launcher-<date>-pid<N>.log - the
    # worker's Find-LauncherTranscript filter, one-shot). $null when none.
    try {
        $cand = Get-ChildItem $RunLogDir -Filter 'launcher-*.log' -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($cand) { return [string]$cand.FullName }
    } catch { }
    return $null
}

function Get-CrashLogTail([string]$path, [int]$count) {
    # The tail reader: $null when the file is missing/unreadable (the bundle
    # degrades - a missing member is skipped and summary.txt records it; the
    # bundle NEVER throws over an absent log).
    try {
        if (-not $path -or -not (Test-Path $path)) { return $null }
        return @(Get-Content $path -Tail $count -ErrorAction Stop)
    } catch { return $null }
}

function Copy-CrashFile([string]$src, [string]$destPath) {
    # Byte-copy a whole file into the staging dir; $true on success.
    try {
        if (-not $src -or -not (Test-Path $src)) { return $false }
        [System.IO.File]::Copy($src, $destPath, $true)
        return $true
    } catch { return $false }
}

function Write-CrashTailMember([string]$srcPath, [string]$destPath, [int]$lines) {
    # Tail a source log into a staging member; $true when written.
    $t = Get-CrashLogTail $srcPath $lines
    if ($null -eq $t) { return $false }
    try {
        [System.IO.File]::WriteAllLines($destPath, [string[]]$t, (New-Object System.Text.UTF8Encoding($false)))
        return $true
    } catch { return $false }
}

# ---------- the hidden runner (the Start-GatewayRestart pattern) ----------
# All paths arrive via environment variables; the runner runs doctor.ps1
# READ-ONLY, writes summary.txt, zips the staging dir, prunes old bundles,
# removes the staging dir and writes ONE result JSON (tmp + Move-Item, UTF-8
# no BOM). Exit code is always 0 - the result file carries the truth.
$script:crashRunnerPs = @'
# basalt-companion: the hidden crash-bundle runner (spawned by New-CrashBundle
# in modules\crash-report.ps1). Reads the staged members, runs doctor.ps1
# read-only, writes summary.txt + the zip + the result JSON. Never throws.
$ErrorActionPreference = 'Continue'
$staging   = $env:BASALT_CRASH_STAGING
$zipPath   = $env:BASALT_CRASH_ZIP
$resultFile = $env:BASALT_CRASH_RESULT
$doctorPs  = $env:BASALT_CRASH_DOCTOR
$pwshExe   = $env:BASALT_CRASH_PWSH
$stateFile = $env:BASALT_CRASH_STATEFILE
$basaltDir = $env:BASALT_CRASH_BASALTDIR

$stamp = ''
if ($zipPath) { if ($zipPath -match 'crash-(\d{8}-\d{6})\.zip$') { $stamp = $Matches[1] } }

function Write-CrashResult($r) {
    try {
        $tmp = "$resultFile.tmp"
        [System.IO.File]::WriteAllText($tmp, ($r | ConvertTo-Json -Depth 5), (New-Object System.Text.UTF8Encoding($false)))
        Move-Item $tmp $resultFile -Force
    } catch { }
}

$res = [ordered]@{ ok = $false; stage = 'collect'; message = ''; zip = ''; stamp = $stamp; doctorExit = $null; at = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') }
if (-not $staging -or -not (Test-Path $staging)) {
    $res.message = "staging directory missing: $staging"
    Write-CrashResult $res; exit 0
}

# ---- 1. the doctor run (READ-ONLY; its exit code is the health contract:
#         0 healthy / 1 degraded / 2 down) ----
$doctorExit = $null
$doctorTail = ''
try {
    if ($doctorPs -and (Test-Path $doctorPs) -and $pwshExe) {
        $out = ((& $pwshExe -NoProfile -ExecutionPolicy Bypass -STA -File $doctorPs 2>&1 | Out-String) -join "`n")
        $doctorExit = $LASTEXITCODE
        $nl = @(($out -split "`n") | Where-Object { $_.Trim() } | Select-Object -Last 4)
        $doctorTail = ($nl -join ' | ')
    } else {
        $doctorTail = 'doctor.ps1 not found - skipped'
    }
} catch { $doctorTail = "doctor run failed: $($_.Exception.Message)" }

# ---- 2. the summary measurements (every one degrades, none throws) ----
$freeTxt = 'n/a'
try {
    $qual = Split-Path -Qualifier $basaltDir -ErrorAction Stop
    $drv = New-Object -TypeName System.IO.DriveInfo -ArgumentList $qual
    $freeTxt = ('{0:N1} GiB free on {1}' -f ([double]$drv.AvailableFreeSpace / 1GB), $qual)
} catch { }
$engineVer = '-'
try {
    if ($stateFile -and (Test-Path $stateFile)) {
        $sj = Get-Content $stateFile -Raw -ErrorAction Stop | ConvertFrom-Json
        if ($sj.PSObject.Properties['engine'] -and $sj.engine.PSObject.Properties['installed']) {
            $engineVer = [string]$sj.engine.installed
        }
    }
} catch { }
$gpuName = 'nvidia-smi unavailable'
try {
    $gn = ((& nvidia-smi --query-gpu=name --format=csv,noheader 2>$null | Select-Object -First 1))
    if ($gn) { $gpuName = [string]$gn }
} catch { }

# ---- 3. summary.txt (the expected members are listed present/missing - the
#         bundle degrades visibly, never silently) ----
$expected = @('engine.log', 'launcher-transcript.log', 'handoff.log', 'companion.log',
              'events.jsonl', 'basalt_config.json', 'state.json')
$memberLines = New-Object System.Collections.Generic.List[string]
foreach ($m in $expected) {
    $mp = Join-Path $staging $m
    if (Test-Path $mp) { $memberLines.Add("  present : $m ($([math]::Round((Get-Item $mp).Length / 1KB, 1)) KiB)") }
    else               { $memberLines.Add("  MISSING : $m (degraded - the log was not on this box)") }
}
$summary = @"
Basalt companion - crash report bundle
created   : $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
bundle    : $stamp (the newest 10 bundles are kept - pruning happens in the runner after the zip)
doctor    : exit code $(if ($null -ne $doctorExit) { $doctorExit } else { 'n/a' })  (0 healthy / 1 degraded / 2 down; read-only)
            $(if ($doctorTail) { "last lines: $doctorTail" } else { '' })
free disk : $freeTxt
engine    : installed version $engineVer (state.json engine.installed)
GPU       : $gpuName
members:
$($memberLines -join "`n")
"@
try { [System.IO.File]::WriteAllText((Join-Path $staging 'summary.txt'), $summary, (New-Object System.Text.UTF8Encoding($false))) } catch { }

# ---- 4. zip the staging dir ----
try {
    $zipDir = Split-Path -Parent $zipPath
    if ($zipDir -and -not (Test-Path $zipDir)) { New-Item -ItemType Directory -Path $zipDir -Force | Out-Null }
    if (Test-Path $zipPath) { Remove-Item $zipPath -Force -ErrorAction SilentlyContinue }
    Compress-Archive -Path (Join-Path $staging '*') -DestinationPath $zipPath -CompressionLevel Optimal -ErrorAction Stop
    $res.ok = $true; $res.stage = 'done'; $res.zip = $zipPath; $res.doctorExit = $doctorExit
    $res.message = "Crash bundle ready: $zipPath"
} catch {
    $res.stage = 'zip'
    $res.message = "zipping failed: $($_.Exception.Message) - the staging directory is kept at $staging"
    Write-CrashResult $res; exit 0
}

# ---- 5. prune: keep the newest 10 crash-*.zip ----
try {
    $zdir = Split-Path -Parent $zipPath
    $all = @(Get-ChildItem $zdir -Filter 'crash-*.zip' -ErrorAction Stop | Sort-Object LastWriteTime -Descending)
    if ($all.Count -gt 10) {
        foreach ($old in @($all | Select-Object -Skip 10)) {
            try { Remove-Item $old.FullName -Force -ErrorAction SilentlyContinue } catch { }
        }
    }
} catch { }

# ---- 6. the staging directory's job is done (kept on failure above) ----
try { Remove-Item $staging -Recurse -Force -ErrorAction SilentlyContinue } catch { }

Write-CrashResult $res
exit 0
'@

function Start-CrashBundleWatch([string]$corr, [string]$resultFile, [string]$stamp) {
    # The one-shot watch timer (the module's OWN - timers.ps1 is untouched):
    # polls the result file every 5 s and toasts the zip path when the runner
    # finishes. A result whose stamp does not match THIS episode is ignored (a
    # late result of a previous, stuck episode must not close this one early).
    # 10 minutes without a result = stuck (the gateway-restart 3-min bound's
    # crash-bundle edition - doctor can legitimately run for a while).
    # The handler resolves through the sender (the closure trap); the episode
    # state hangs off the timer's Tag.
    try { if ($script:crashWatchTimer) { $script:crashWatchTimer.Stop(); $script:crashWatchTimer.Dispose() } } catch { }
    $tmr = New-Object System.Windows.Forms.Timer
    $tmr.Interval = 5000
    $tmr.Tag = @{ corr = $corr; resultFile = $resultFile; stamp = $stamp; deadline = (Get-Date).AddMinutes(10) }
    $tmr.Add_Tick({
        param($snd)
        $st = $snd.Tag
        try {
            if (Test-Path $st.resultFile) {
                $j = $null
                try { $j = Get-Content $st.resultFile -Raw -ErrorAction Stop | ConvertFrom-Json } catch { }
                if ($j) {
                    # only consume THIS episode's result
                    $zstamp = ''
                    if ([string]$j.zip -match 'crash-(\d{8}-\d{6})\.zip$') { $zstamp = $Matches[1] }
                    if ($zstamp -and $st.stamp -and ($zstamp -ne $st.stamp)) { return }
                    $snd.Stop(); $snd.Dispose()
                    if ($script:crashWatchTimer -eq $snd) { $script:crashWatchTimer = $null }
                    $script:crashBundleCorr = ''
                    $quiet = $false
                    try { if (Get-Command Test-NotifyQuiet -ErrorAction Stop) { $quiet = [bool](Test-NotifyQuiet) } } catch { }
                    if ($j.ok) {
                        try { Write-Event 'ui' 'crash.bundle.result' @{ zip = [string]$j.zip; doctorExit = $j.doctorExit; corr = [string]$st.corr } [string]$st.corr } catch { }
                        if (-not $quiet) {
                            try { Toast 'Crash report' "Bundle ready: $($j.zip)  (doctor exit $(if ($null -ne $j.doctorExit) { $j.doctorExit } else { 'n/a' }))" 'Info' } catch { }
                        } else { try { CLog "crash bundle ready (quiet - toast suppressed): $($j.zip)" } catch { } }
                    } else {
                        try { Write-Event 'ui' 'crash.bundle.result' @{ zip = ''; doctorExit = $j.doctorExit; message = [string]$j.message } [string]$st.corr } catch { }
                        if (-not $quiet) {
                            try { Toast 'Crash report' "Bundle failed at stage '$($j.stage)': $($j.message)" 'Warning' } catch { }
                        }
                    }
                    return
                }
            }
            if ((Get-Date) -gt $st.deadline) {
                $snd.Stop(); $snd.Dispose()
                if ($script:crashWatchTimer -eq $snd) { $script:crashWatchTimer = $null }
                $script:crashBundleCorr = ''
                try { Write-Event 'ui' 'crash.bundle.stuck' @{ waitedMin = 10 } [string]$st.corr } catch { }
                $quiet = $false
                try { if (Get-Command Test-NotifyQuiet -ErrorAction Stop) { $quiet = [bool](Test-NotifyQuiet) } } catch { }
                if (-not $quiet) {
                    try { Toast 'Crash report' 'The crash-bundle runner did not finish within 10 minutes - the staging directory is kept under C:\Basalt\crash-reports for inspection.' 'Warning' } catch { }
                }
            }
        } catch { }
    })
    $script:crashWatchTimer = $tmr
    $tmr.Start()
}

function New-CrashBundle([string]$trigger) {
    # The tray's "Create crash report bundle": stage the tails + config copies,
    # fire-and-forget the hidden runner (doctor + summary + zip + prune), watch
    # its result file and toast the path. Re-entrancy guard: one bundle at a
    # time. Never throws (a degraded box still gets a bundle or a loud toast).
    if ($script:crashBundleCorr) {
        try { Toast 'Crash report' 'A crash bundle is already being collected.' 'Info' } catch { }
        return
    }
    $corr = [guid]::NewGuid().ToString()
    try {
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $crashDir = [string]$script:CrashReportDir
        if (-not (Test-Path $crashDir)) { New-Item -ItemType Directory -Path $crashDir -Force | Out-Null }
        $stage = Join-Path $crashDir "crash-$stamp"
        New-Item -ItemType Directory -Path $stage -Force | Out-Null
        $zipPath = Join-Path $crashDir "crash-$stamp.zip"
        $resultFile = Join-Path $Dir 'crash-bundle-result.json'
        try { Remove-Item $resultFile -Force -ErrorAction SilentlyContinue } catch { }

        # M5: the action-point event; the result/stuck events close the episode
        # under the SAME corr (the gateway.restart pattern).
        Write-Event 'ui' 'crash.bundle' @{ trigger = [string]$trigger; stamp = $stamp; staging = $stage } $corr

        # stage the members - every one degrades silently (summary.txt records
        # what is missing; the bundle never throws over an absent log)
        $el = Get-CrashEngineLogPath
        [void](Write-CrashTailMember $el (Join-Path $stage 'engine.log') 500)
        $lt = Find-CrashLauncherTranscript
        [void](Write-CrashTailMember $lt (Join-Path $stage 'launcher-transcript.log') 2000)
        [void](Write-CrashTailMember $HoLogFile (Join-Path $stage 'handoff.log') 500)
        [void](Write-CrashTailMember $LogFile (Join-Path $stage 'companion.log') 200)
        [void](Write-CrashTailMember (Join-Path $Dir 'events.jsonl') (Join-Path $stage 'events.jsonl') 500)
        [void](Copy-CrashFile "$BasaltDir\basalt_config.json" (Join-Path $stage 'basalt_config.json'))
        [void](Copy-CrashFile "$Dir\state.json" (Join-Path $stage 'state.json'))

        # fire-and-forget the hidden runner (the toast lesson: never WaitForExit
        # on the UI thread)
        $runner = Join-Path $env:TEMP ('basalt-crash-' + [guid]::NewGuid().ToString('N') + '.ps1')
        [System.IO.File]::WriteAllText($runner, $script:crashRunnerPs, (New-Object System.Text.UTF8Encoding($false)))
        $env:BASALT_CRASH_STAGING   = $stage
        $env:BASALT_CRASH_ZIP       = $zipPath
        $env:BASALT_CRASH_RESULT    = $resultFile
        $env:BASALT_CRASH_DOCTOR    = Join-Path $Dir 'doctor.ps1'
        $env:BASALT_CRASH_PWSH      = $PwshExe
        $env:BASALT_CRASH_STATEFILE = Join-Path $Dir 'state.json'
        $env:BASALT_CRASH_BASALTDIR = $BasaltDir
        Start-Process -FilePath $PwshExe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $runner) -WindowStyle Hidden | Out-Null

        $script:crashBundleCorr = $corr
        Start-CrashBundleWatch $corr $resultFile $stamp
        try { CLog "crash bundle: staging $stage -> $zipPath (trigger '$trigger')" } catch { }
        $quiet = $false
        try { if (Get-Command Test-NotifyQuiet -ErrorAction Stop) { $quiet = [bool](Test-NotifyQuiet) } } catch { }
        if (-not $quiet) {
            try { Toast 'Crash report' "Collecting the crash bundle - log tails + a read-only doctor run (~30 s); the zip lands in $crashDir." 'Info' } catch { }
        }
    } catch {
        $script:crashBundleCorr = ''
        try { CLog "crash bundle failed to start: $($_.Exception.Message)" } catch { }
        try { Toast 'Crash report' "Could not start the crash bundle: $($_.Exception.Message)" 'Error' } catch { }
        try { Write-Event 'ui' 'crash.bundle.result' @{ zip = ''; message = [string]$_.Exception.Message; stage = 'spawn' } $corr } catch { }
    }
}
