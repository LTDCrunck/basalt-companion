# test-visibility.ps1 - headless probe for the quickwins W2 (2026-12-28) feature
# set (plan basalt-companion-quickwins-2026-12-28.md):
#   Section 1: config history (#24) - the restore round-trip is BYTE-IDENTICAL,
#     the diff renders as a +/- box, the prune keeps 20 (+ sidecars), a rejected
#     restore produces no snapshot, the 'restore' trigger note lands.
#   Section 2: the event viewer DATA layer (#16) - the tail reader spans the
#     rotations, caps, skips corrupt lines and returns newest-first; the class
#     map; the source/class/search/corr filters - all on a fixture events file;
#     plus the 2026-12-29 AAA helpers (grid row cells, severity, sort, the
#     within-time window) as pure headless checks.
#   Section 3: the event viewer WINDOW (#16, AAA rebuild 2026-12-29) -
#     gate-window-style headless probe: the columned grid renders, the filters
#     (source/class/within/corr) apply through the window, header-sort reorders
#     it, selection fills the LARGE wrapped detail pane (+ the corr link), the
#     refresh updates IN PLACE (the surviving row keeps its ListViewItem - the
#     scroll-jump lesson) and restores newest-first order, Copy works, close.
#   Section 4: the crash bundle (#9) - the REAL hidden runner over a stub tree:
#     the zip carries all eight members, summary.txt carries the (stubbed)
#     doctor exit code, the tails are capped, missing logs DEGRADE (never
#     throw), the prune keeps 10, crash.bundle events land.
# The config-history snapshot-on-write contract itself lives in
# verify-companion-robustness.ps1 section (xi) (the plan's split).
# Run:  pwsh -NoProfile -ExecutionPolicy Bypass -STA -File <this>
# Exit: 0 = all green, 1 = at least one failure (test artifacts kept).
$ErrorActionPreference = 'Stop'
$pwsh7 = 'C:\Program Files\PowerShell\7\pwsh.exe'
if (-not (Test-Path $pwsh7)) { $pwsh7 = (Get-Command pwsh -ErrorAction SilentlyContinue).Source }
if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne [System.Threading.ApartmentState]::STA) {
    Start-Process -FilePath $pwsh7 -NoNewWindow -Wait -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-STA','-File',$PSCommandPath)
    exit $LASTEXITCODE
}
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type @'
using System;
using System.Runtime.InteropServices;
public class W32VisibilityProbe {
  [DllImport("user32.dll")] public static extern IntPtr GetActiveWindow();
  [DllImport("user32.dll")] public static extern IntPtr GetWindow(IntPtr h, int direction);
}
'@

$repoRoot = $PSScriptRoot
if (-not (Test-Path (Join-Path $repoRoot 'modules\config-history.ps1'))) {
    # three-step root resolution: own directory -> parent (tests\) -> production path
    $parent = Split-Path $PSScriptRoot -Parent
    if ($parent -and (Test-Path (Join-Path $parent 'modules\config-history.ps1'))) { $repoRoot = $parent }
    elseif (Test-Path 'C:\Basalt\companion\modules\config-history.ps1') { $repoRoot = 'C:\Basalt\companion' }
}
$ModDir = Join-Path $repoRoot 'modules'
$TestRoot = Join-Path $env:TEMP ('basalt-visibility-probe-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + $PID)
New-Item -ItemType Directory -Path $TestRoot -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $TestRoot 'logs') -Force | Out-Null

$script:harnessPass = 0; $script:harnessFail = 0
function Check([bool]$cond, [string]$name) {
    if ($cond) { $script:harnessPass++; Write-Host "  PASS: $name" }
    else       { $script:harnessFail++; Write-Host "  FAIL: $name" }
}

# ---------- stub the entry script's path variables (the robustness-harness pattern) ----------
$Dir              = $TestRoot
$BasaltDir        = $TestRoot          # stand-in for C:\Basalt (basalt_config.json lives here)
$StateFile        = "$Dir\state.json"
$LogFile          = "$Dir\companion.log"
$FnSeedFile       = "$Dir\fn-local-sha.txt"
$StatusUrl        = 'http://127.0.0.1:8081/v1/status'
$RunLogDir        = "$BasaltDir\logs"
$LauncherPs1      = "$BasaltDir\run-basalt.ps1"
$PwshExe          = $pwsh7
$HandoffPs1       = "$Dir\handoff.ps1"
$HoResultFile     = "$Dir\handoff-result.json"
$HoLogFile        = "$Dir\handoff.log"
$HoEngineLog      = "$TestRoot\handoff.engine.log"
$StrataLaunchDir  = "$TestRoot\strata-launch"
$PinnedChatId     = 'Qwen4-35B-A3B'
$KvBytesPerToken  = @{ fp16 = 20480; int8 = 10560; fp8 = 10560; k8v4 = 8160; q4_0 = 5760; nvfp4 = 5760; k8v5 = 8160 }
$KvIndexerBytes   = 1280

# ---------- dot-source the real modules under test ----------
. "$ModDir\logging.ps1"
. "$ModDir\icon.ps1"
. "$ModDir\state.ps1"
. "$ModDir\models.ps1"
. "$ModDir\kv.ps1"
. "$ModDir\disk.ps1"
. "$ModDir\events.ps1"
. "$ModDir\config-history.ps1"
. "$ModDir\log-viewer.ps1"
. "$ModDir\crash-report.ps1"
Write-Host "probe root: $TestRoot"
Write-Host ''

# ============================================================================
Write-Host 'Section 1: config history - restore round-trip, diff, prune, rejection'
$cfgPath = "$BasaltDir\basalt_config.json"
@'
{
  "models": [
    { "model": "Qwen4-35B-A3B-NVFP4.basalt", "kv": "int8", "max-context": 1048576 },
    { "model": "Qwen4-35B-A3B-abliterated-NVFP4.basalt", "kv": "int8", "max-context": 1048576 },
    { "model": "Qwen3.8-FN-UD-IQ3_XXS.basalt", "kv": "int8" }
  ]
}
'@ | Set-Content -Path $cfgPath -Encoding UTF8

# ---- 1a: the snapshot holds the pre-write bytes; the restore round-trip is byte-identical ----
$snapV1 = Copy-ConfigSnapshot 'test-v1'
Check ($null -ne $snapV1 -and (Test-Path $snapV1)) 'Copy-ConfigSnapshot writes the snapshot file'
Check ((Test-Path "$snapV1.trigger")) 'the .trigger sidecar exists'
$v1Bytes = [System.IO.File]::ReadAllBytes($cfgPath)
$snapBytes = [System.IO.File]::ReadAllBytes($snapV1)
Check (@(Compare-Object $v1Bytes $snapBytes -SyncWindow 0).Count -eq 0) 'the snapshot is a byte copy of the live config'
# change the live config (v2), then restore v1
Set-BasaltKv 'Qwen4-35B-A3B-NVFP4.basalt' 'fp16' 0 524288
$j2 = Get-Content $cfgPath -Raw | ConvertFrom-Json
Check ([string](($j2.models | Where-Object { $_.model -eq 'Qwen4-35B-A3B-NVFP4.basalt' }).kv) -eq 'fp16') 'the live config changed (v2)'
$r = Restore-ConfigSnapshot $snapV1
$j3 = Get-Content $cfgPath -Raw | ConvertFrom-Json
Check ([string](($j3.models | Where-Object { $_.model -eq 'Qwen4-35B-A3B-NVFP4.basalt' }).kv) -eq 'int8') 'the restore brought v1 back (kv int8)'
$liveAfter = [System.IO.File]::ReadAllBytes($cfgPath)
Check (@(Compare-Object $snapBytes $liveAfter -SyncWindow 0).Count -eq 0) 'the restore round-trip is BYTE-IDENTICAL to the snapshot'
Check ($r.bytes -eq $snapBytes.Length) 'the restore reports the snapshot byte count'
# the pre-restore state was snapshotted as 'restore' (the undo point)
$restSnap = @(Get-ConfigHistory | Where-Object { $_.trigger -eq 'restore' } | Select-Object -First 1)
Check ($null -ne $restSnap) "the restore created its 'restore'-noted recovery snapshot"
# config.restore event
$evTxt = Get-Content (Join-Path $Dir 'events.jsonl') -Raw
Check ($evTxt -match '"config\.restore"') 'the config.restore event landed'
Check ($evTxt -match '"from"') 'the config.restore event carries the source snapshot'

# ---- 1b: a rejected restore (garbage snapshot) throws, touches nothing, snapshots nothing ----
$garbage = Join-Path $TestRoot 'garbage-snapshot.json'
Set-Content -Path $garbage -Value '{ this is not json' -NoNewline
$beforeCount = @(Get-ConfigHistory).Count
$threw = $false; try { Restore-ConfigSnapshot $garbage } catch { $threw = $true }
Check $threw 'a garbage snapshot throws on restore'
Check (@(Get-ConfigHistory).Count -eq $beforeCount) 'a rejected restore produces no snapshot'
Check (([string](($j3.models | Where-Object { $_.model -eq 'Qwen4-35B-A3B-NVFP4.basalt' }).kv)) -eq 'int8') 'a rejected restore leaves the live config untouched'
# a shape-invalid snapshot (parses but fails Assert-BasaltConfigShape) also throws
$badShape = Join-Path $TestRoot 'badshape-snapshot.json'
Set-Content -Path $badShape -Value '{"models": [{"model": "A.basalt"}, {"model": "A.basalt"}]}' -NoNewline
$threw = $false; try { Restore-ConfigSnapshot $badShape } catch { $threw = ($_.Exception.Message -match 'duplicate') }
Check $threw 'a shape-invalid snapshot fails the M12 validation on restore'

# ---- 1c: the diff renders as a monospace +/- box ----
Set-BasaltKv 'Qwen4-35B-A3B-NVFP4.basalt' 'fp16' 0 524288   # live v2 again (vs the v1 snapshot)
$diffTxt = Get-ConfigDiffText $snapV1
Check ($diffTxt -match '(?m)^- ') 'the diff marks snapshot-only lines with -'
Check ($diffTxt -match '(?m)^\+ ') 'the diff marks live-only lines with +'
Check ($diffTxt -match 'fp16' -and $diffTxt -match 'int8') 'the diff shows the changed kv values'
Check ($diffTxt -match '--- snapshot ' -and $diffTxt -match '\+\+\+ live') 'the diff carries the ---/+++ header'
$identical = Get-ConfigDiffText $snapV1   # same call: the diff of v1 vs the v2 live is stable
Check (-not ($identical -match 'identical to the live')) 'a differing snapshot does not claim identity'
$snapNow = Copy-ConfigSnapshot 'test-identical'
$diffSame = Get-ConfigDiffText $snapNow
Check ($diffSame -match 'identical to the live config') 'an identical snapshot reports identity'

# ---- 1d: the prune keeps the newest 20 (+ sidecars) ----
for ($i = 0; $i -lt 25; $i++) { [void](Copy-ConfigSnapshot "prune-$i") }
$all = @(Get-ConfigHistory)
Check ($all.Count -eq 20) 'the history prunes to the newest 20 snapshots'
$sidecars = @(Get-ChildItem (Join-Path $Dir 'config-history') -Filter 'basalt_config.*.json.trigger' -ErrorAction SilentlyContinue)
Check ($sidecars.Count -eq 20) 'the pruned snapshots took their .trigger sidecars with them'
# newest first + the fields the window renders
Check ($all[0].time -ge $all[1].time) 'Get-ConfigHistory lists newest first'
Check (($null -ne $all[0].name) -and ($null -ne $all[0].trigger) -and ($all[0].bytes -ge 0) -and ($null -ne $all[0].stamp)) 'the history rows carry name/trigger/bytes/stamp'
Check (@($all | Where-Object { $_.trigger -like 'prune-*' }).Count -ge 15) 'the fresh prune snapshots are the newest'
Write-Host ''

# ============================================================================
Write-Host 'Section 2: the event viewer data layer (fixture events file)'
# ---- 2a: the fixture (two rotations, both sources, mixed classes, one corr
#         episode, one corrupt line) ----
$evDir = Join-Path $Dir 'events.jsonl'
@(
    '{"ts":"2026-12-27 10:00:00","seq":1,"pid":100,"source":"worker","event":"worker.start","corr":"","detail":{"why":"rotated"}}',
    '{"ts":"2026-12-27 10:01:00","seq":2,"pid":100,"source":"worker","event":"health.transition","corr":"","detail":{"from":"green","to":"yellow"}}'
) | Set-Content -Path "$evDir.1" -Encoding UTF8
@(
    '{"ts":"2026-12-28 10:00:00","seq":1,"pid":200,"source":"ui","event":"handoff.start","corr":"ep123abc","detail":{"direction":"ToBasalt"}}',
    '{"ts":"2026-12-28 10:00:05","seq":2,"pid":300,"source":"worker","event":"handoff.result","corr":"ep123abc","detail":{"ok":true}}',
    '{"ts":"2026-12-28 10:01:00","seq":3,"pid":200,"source":"ui","event":"model.switch","corr":"","detail":{"via":"menu","to":"X.basalt"}}',
    '{"ts":"2026-12-28 10:02:00","seq":4,"pid":300,"source":"worker","event":"gate.hold","corr":"","detail":{"resource":"ram"}}',
    '{"ts":"2026-12-28 10:03:00","seq":5,"pid":300,"source":"worker","event":"alert.fire","corr":"","detail":{"domain":"backend"}}',
    '{"ts":"2026-12-28 10:04:00","seq":6,"pid":200,"source":"ui","event":"voice.up","corr":"","detail":{}}',
    '{"ts":"2026-12-28 10:04:00","seq":6,"pid":200,"source":"ui","event":"voice.up","corr":"","detail":{}}',
    '{"ts":"2026-12-28 10:05:00","seq":7,"pid":300,"source":"worker","event":"gateway.down","corr":"","detail":{"verdict":"down"}}',
    '{"ts":"2026-12-28 10:06:00","seq":8,"pid":300,"source":"worker","event":"tailnet.ip-changed","corr":"","detail":{"ip":"100.69.92.43"}}',
    '{"ts":"2026-12-28 10:07:00","seq":9,',          # the corrupt line (a rotation mid-write)
    '{"ts":"2026-12-28 10:08:00","seq":10,"pid":200,"source":"ui","event":"config.backup","corr":"","detail":{"path":"x","trigger":"kv-apply int8"}}',
    '{"ts":"2026-12-28 10:09:00","seq":11,"pid":200,"source":"ui","event":"notify.mute","corr":"","detail":{"minutes":60}}',
    '{"ts":"2026-12-28 10:10:00","seq":12,"pid":300,"source":"worker","event":"digest.daily","corr":"","detail":{"day":"2026-12-27"}}'
) | Set-Content -Path $evDir -Encoding UTF8

$rows = @(Get-EventLogTail $evDir 2000)
Check ($rows.Count -eq 13) "the tail spans both rotations and skips the corrupt line (13 rows, got $($rows.Count))"
Check (@($rows | Group-Object key | Where-Object { $_.Count -gt 1 }).Count -eq 0) 'duplicate keys collapse (the live file carries double-appended lines)'
Check ([string]$rows[0].event -eq 'digest.daily') 'the tail is NEWEST-FIRST'
Check ([string]$rows[0].raw -match 'digest\.daily') 'the newest row keeps its raw line'
Check (@($rows | Where-Object { [string]$_.event -eq 'worker.start' }).Count -eq 1) 'the rotated file contributes its rows (oldest)'
$capped = @(Get-EventLogTail $evDir 5)
Check ($capped.Count -eq 5 -and [string]$capped[0].event -eq 'digest.daily') 'the cap keeps the newest N (5)'
Check (@(Get-EventLogTail "$TestRoot\nosuchfile.jsonl" 100).Count -eq 0) 'a missing file yields no rows (never throws)'
$hoRow = @($rows | Where-Object { [string]$_.event -eq 'handoff.start' })[0]
Check ((Get-EventRowText $hoRow) -match 'direction=ToBasalt') 'the row label carries the detail-oneline (direction=ToBasalt)'
Check ((Get-EventRowText $hoRow) -match 'corr ep123abc') 'the row label marks the corr episode'

# ---- 2b: the class map ----
Check ((Get-EventClass 'health.transition') -eq 'health') 'class: health.* -> health'
Check ((Get-EventClass 'gate.hold') -eq 'gate') 'class: gate.* -> gate'
Check ((Get-EventClass 'alert.fire') -eq 'alert') 'class: alert.* -> alert'
Check ((Get-EventClass 'handoff.start') -eq 'handoff') 'class: handoff.* -> handoff'
Check ((Get-EventClass 'model.switch') -eq 'model') 'class: model.* -> model'
Check ((Get-EventClass 'voice.up') -eq 'voice') 'class: voice.* -> voice'
Check ((Get-EventClass 'gateway.down') -eq 'gateway') 'class: gateway.* -> gateway'
Check ((Get-EventClass 'token.rotated') -eq 'gateway') 'class: token.* -> gateway'
Check ((Get-EventClass 'tailnet.ip-changed') -eq 'gateway') 'class: tailnet.* -> gateway'
Check ((Get-EventClass 'cost.changed') -eq 'cost') 'class: cost.* -> cost'
Check ((Get-EventClass 'config.backup') -eq 'config') 'class: config.* -> config'
Check ((Get-EventClass 'digest.daily') -eq 'digest') 'class: digest.* -> digest'
Check ((Get-EventClass 'notify.mute') -eq 'notify') 'class: notify.* -> notify'
Check ((Get-EventClass 'worker.start') -eq 'other') 'class: anything else -> other'
Check ((@(Get-EventClasses)).Count -eq 12) 'the chip list carries the 12 classes'

# ---- 2c: the filters ----
Check (@($rows | Where-Object { Test-EventRowMatch $_ 'worker' '' '' '' }).Count -eq 8) 'the source filter keeps the worker rows (8 incl. the rotated file)'
Check (@($rows | Where-Object { Test-EventRowMatch $_ 'ui' '' '' '' }).Count -eq 5) 'the source filter keeps the ui rows (5)'
Check (@($rows | Where-Object { Test-EventRowMatch $_ '' 'handoff' '' '' }).Count -eq 2) 'the class filter keeps the handoff episode (2)'
Check (@($rows | Where-Object { Test-EventRowMatch $_ '' '' 'direction' '' }).Count -eq 1) 'the free-text search matches the raw line (case-insensitive)'
Check (@($rows | Where-Object { Test-EventRowMatch $_ '' '' 'DIRECTION' '' }).Count -eq 1) 'the free-text search is case-insensitive'
Check (@($rows | Where-Object { Test-EventRowMatch $_ '' '' '' 'ep123abc' }).Count -eq 2) 'the corr filter keeps exactly the episode (2)'
Check (@($rows | Where-Object { Test-EventRowMatch $_ '' '' '' 'nosuchcorr' }).Count -eq 0) 'an unknown corr filter keeps nothing'
Check (@($rows | Where-Object { Test-EventRowMatch $_ '' '' '' '' }).Count -eq 13) 'empty filters keep everything'

# ---- 2d: the AAA-rebuild pure helpers (2026-12-29) ----
$cells = @(Get-EventRowCells $hoRow)
Check ($cells.Count -eq 6) 'the grid row carries six cells (time/source/class/event/corr/detail)'
Check (($cells[0] -eq '2026-12-28 10:00:00') -and ($cells[1] -eq 'ui') -and ($cells[2] -eq 'handoff') -and ($cells[3] -eq 'handoff.start')) 'the cells are in column order with the class mapped'
Check ($cells[4] -match '^ep123abc$') 'the corr cell carries the episode id'
Check ($cells[5] -match 'direction=ToBasalt') 'the detail cell carries the oneline phrase'
Check ((Get-EventSeverity $hoRow) -eq '') 'severity: a plain handoff.start is neutral'
$alertRow = @($rows | Where-Object { [string]$_.event -eq 'alert.fire' })[0]
Check ((Get-EventSeverity $alertRow) -eq 'crit') 'severity: alert.fire is crit'
$gateRow = @($rows | Where-Object { [string]$_.event -eq 'gate.hold' })[0]
Check ((Get-EventSeverity $gateRow) -eq 'warn') 'severity: gate.hold is warn'
$htRow = @($rows | Where-Object { [string]$_.event -eq 'health.transition' })[0]
Check ((Get-EventSeverity $htRow) -eq 'warn') 'severity: health.transition to yellow is warn'
$vuRow = @($rows | Where-Object { [string]$_.event -eq 'voice.up' })[0]
Check ((Get-EventSeverity $vuRow) -eq 'ok') 'severity: voice.up is ok'
Check ((Get-EventSeverity $null) -eq '') 'severity: a missing row is neutral (never throws)'
$asc = @(Sort-EventRows $rows 'event' $false)
Check ([string]$asc[0].event -eq 'alert.fire') 'sort: ascending by event puts alert.fire first'
$desc = @(Sort-EventRows $rows 'event' $true)
Check ([string]$desc[0].event -eq 'worker.start') 'sort: descending by event puts worker.start first'
Check (@(Sort-EventRows @($rows[0]) 'time' $true).Count -eq 1) 'sort: a single row survives (no pipeline unroll)'
$now = [datetime]'2026-12-28 10:30:00'
Check (Test-EventRowSince $vuRow $now 1) 'since: a row 20 min old passes a 1-hour window'
Check (-not (Test-EventRowSince $vuRow $now 0.25)) 'since: a row 20 min old fails a 15-minute window'
Check (Test-EventRowSince $vuRow $now 0) 'since: a zero window passes everything'
$badTs = [PSCustomObject]@{ ts = 'not-a-time'; key = 'x' }
Check (Test-EventRowSince $badTs $now 1) 'since: an unparseable ts is kept (never hides unreadable rows)'
Write-Host ''

# ============================================================================
Write-Host 'Section 3: the event viewer WINDOW (headless probe)'
$script:probeAt = (Get-Date).AddMilliseconds(1600)
$pump = New-Object System.Windows.Forms.Timer
$pump.Interval = 300
$pump.Add_Tick({
    if ((Get-Date) -lt $script:probeAt) { return }
    $pump.Stop()
    try {
        $w = $script:eventViewerWin
        if (-not $w -or $w.IsDisposed) { Check $false 'the viewer window opened'; [System.Windows.Forms.Application]::ExitThread(); return }
        Check ($w.Text -like 'Event log*') 'the window title'
        Check ([W32VisibilityProbe]::GetActiveWindow() -eq $w.Handle) 'the viewer is the active window when opened'
        Check (-not $w.TopMost) 'the viewer never uses TopMost to cover its opener'
        Check ($w.FormBorderStyle -eq [System.Windows.Forms.FormBorderStyle]::Sizable) 'the window is resizable (the AAA rebuild)'
        Check ($w.EvRows.View -eq [System.Windows.Forms.View]::Details) 'the grid is a Details-view ListView'
        Check ($w.EvRows.Columns.Count -eq 6) 'the grid carries six columns'
        $heads = @($w.EvRows.Columns | ForEach-Object { $_.Text })
        Check (($heads -join ',') -eq 'Time,Source,Class,Event,Corr,Detail') "the column headers read ($($heads -join ','))"
        Check ($w.EvRows.Items.Count -eq 13) "the window renders the fixture rows ($($w.EvRows.Items.Count))"
        Check ($w.EvRows.RowMap.Count -eq 13) 'the row map keys every rendered row'
        Check ($w.EvCount.Text -match '13 of 13') "the count label reports the fixture set (got [$($w.EvCount.Text)])"
        # ---- open-on-newest: the detail pane is never empty on open ----
        Check ($null -ne $w.EvSelected) 'the newest event is selected on open'
        Check ($w.EvDetail.Text -match 'digest\.daily') 'the detail pane shows the newest event (pretty JSON)'
        Check ($w.EvDetail.WordWrap) 'the detail pane wraps (long values stay readable)'
        Check ($w.EvDetail.Width -gt 500) "the detail pane is wide ($($w.EvDetail.Width) px)"
        Check ($w.EvDetail.Height -gt 150) "the detail pane is tall ($($w.EvDetail.Height) px)"
        # ---- the source filter through the window ----
        $w.EvSource.SelectedItem = 'worker'
        Update-EventViewerLive $w
        Check ($w.EvRows.Items.Count -eq 8) "the source filter narrows the list (8, got $($w.EvRows.Items.Count))"
        $w.EvSource.SelectedItem = 'all'
        Update-EventViewerLive $w
        Check ($w.EvRows.Items.Count -eq 13) 'back to all rows'
        # ---- the within-time filter through the window ----
        $w.EvSince.SelectedItem = '15 minutes'
        Update-EventViewerLive $w
        Check ($w.EvRows.Items.Count -eq 0) "the 15-minute window keeps nothing of the fixture (got $($w.EvRows.Items.Count))"
        Check ($w.EvCount.Text -match 'within 15 minutes') 'the count label marks the time window'
        $w.EvSince.SelectedItem = 'all'
        Update-EventViewerLive $w
        Check ($w.EvRows.Items.Count -eq 13) 'clearing the time window restores the list'
        # ---- sort: the header-click state drives the order ----
        $w.EvSortCol = 'event'; $w.EvSortDesc = $false
        Update-EventViewerLive $w
        Check ([string]$w.EvRows.Items[0].SubItems[3].Text -eq 'alert.fire') 'sorting by event ascending reorders the grid'
        $w.EvSortCol = 'time'; $w.EvSortDesc = $true
        Update-EventViewerLive $w
        Check ([string]$w.EvRows.Items[0].SubItems[0].Text -eq '2026-12-28 10:10:00') 'sorting by time descending restores newest-first'
        # ---- selection -> the detail pane ----
        $keys = @($w.EvRows.RowMap.Keys)
        $targetKey = $null
        # the fixture carries TWO rows in the ep123abc episode - pick the
        # handoff.start one deterministically (hashtable order is not stable)
        foreach ($k in $keys) { $t = $w.EvRows.RowMap[$k].Item.Tag; if (($t.corr -eq 'ep123abc') -and ($t.event -eq 'handoff.start')) { $targetKey = $k; break } }
        Check ($null -ne $targetKey) 'a corr-carrying row exists in the list'
        Select-EventRow $w $w.EvRows.RowMap[$targetKey].Item.Tag
        Check ($w.EvDetail.Text -match '"event"') 'the detail pane pretty-prints the selected event'
        Check ($w.EvDetailHeader.Text -match 'handoff\.start') 'the detail header names the selected event'
        Check ($w.EvCorrLink.Visible) 'the corr link shows for a corr-carrying event'
        Check ($w.EvCorrLink.Text -match 'ep123abc') 'the corr link names the episode'
        # ---- the corr filter (the click path, programmatic) ----
        $w.EvCorr = 'ep123abc'
        Update-EventViewerLive $w
        Check ($w.EvRows.Items.Count -eq 2) "the corr filter keeps the episode only (2, got $($w.EvRows.Items.Count))"
        Check ($w.EvCount.Text -match 'corr episode') 'the count label marks the corr episode'
        Check ($w.EvCorrClear.Visible) 'the clear-corr button shows while the filter is active'
        $w.EvCorr = ''
        Update-EventViewerLive $w
        Check ($w.EvRows.Items.Count -eq 13) 'clearing the corr filter restores the list'
        # ---- the IN-PLACE refresh (the scroll-jump lesson) ----
        $keepKey = @($w.EvRows.RowMap.Keys)[0]
        $itemBefore = $w.EvRows.RowMap[$keepKey].Item
        Add-Content -Path (Join-Path $Dir 'events.jsonl') -Value '{"ts":"2026-12-28 11:00:00","seq":99,"pid":200,"source":"ui","event":"digest.daily","corr":"","detail":{"day":"appended"}}' -Encoding UTF8
        Update-EventViewerLive $w
        Check ($w.EvRows.RowMap[$keepKey].Item -eq $itemBefore) 'the surviving row keeps its EXISTING ListViewItem (in-place refresh)'
        Check ($w.EvRows.Items.Count -eq 14) 'the appended event joins the list (14)'
        Check ([string]$w.EvRows.Items[0].SubItems[0].Text -eq '2026-12-28 11:00:00') 'the appended event lands at the TOP (newest-first order restored)'
        # ---- the Copy button ----
        $w.EvDetail.Text = '{"copied":"probe"}'
        $w.EvCopy.PerformClick()
        Start-Sleep -Milliseconds 200
        $clip = ''
        try { $clip = [System.Windows.Forms.Clipboard]::GetText() } catch { }
        Check ($clip -match 'copied') 'the Copy button puts the detail on the clipboard'
        # ---- the filtered-rows copy (TSV) ----
        $w.EvCopyList.PerformClick()
        Start-Sleep -Milliseconds 200
        $clip2 = ''
        try { $clip2 = [System.Windows.Forms.Clipboard]::GetText() } catch { }
        Check ($clip2 -match 'handoff\.start') 'the filtered-rows copy carries the filtered rows'
        $w.Close()
    } catch { Check $false "window probe: $($_.Exception.Message)" }
    [System.Windows.Forms.Application]::ExitThread()
})
$pump.Start()
Show-EventViewer
Check ($null -eq $script:eventViewerWin) 'the window closed cleanly (eventViewerWin cleared)'
Write-Host ''

# ============================================================================
Write-Host 'Section 4: the crash bundle (the REAL hidden runner over a stub tree)'
# ---- 4a: a COMPLETE box: every member present ----
$cacheRoot = Join-Path $TestRoot 'cache'
New-Item -ItemType Directory -Path (Join-Path $cacheRoot 'fakehash01') -Force | Out-Null
$engineLog = Join-Path $cacheRoot 'fakehash01\engine.log'
1..600 | ForEach-Object { "ENGINE-LINE-$_" } | Set-Content -Path $engineLog -Encoding UTF8
$script:engineLog = $engineLog
$script:CrashEngineCacheRoot = $cacheRoot
$script:CrashReportDir = Join-Path $TestRoot 'crash-reports'
1..300 | ForEach-Object { "COMPANION-LINE-$_" } | Set-Content -Path $LogFile -Encoding UTF8
'stub handoff line one' | Set-Content -Path $HoLogFile -Encoding UTF8
'[basalt-ps1] test transcript line' | Set-Content -Path (Join-Path $RunLogDir 'launcher-20991231-pid4242.log') -Encoding UTF8
@{ mode = 'basalt'; engine = @{ installed = '9.9.9-test' } } | ConvertTo-Json -Depth 4 | Set-Content -Path $StateFile -Encoding UTF8
# the stub doctor: exits 3 - the summary must carry the REAL exit code
@'
Write-Host 'stub doctor ran'
exit 3
'@ | Set-Content -Path "$Dir\doctor.ps1" -Encoding UTF8

$resultFile = Join-Path $Dir 'crash-bundle-result.json'
New-CrashBundle 'harness'
Check ([bool]$script:crashBundleCorr) 'the bundle episode opened (corr set - re-entrancy armed)'
# the second call while one runs is a no-op (the guard)
$stageCountBefore = @(Get-ChildItem $script:CrashReportDir -Directory -ErrorAction SilentlyContinue).Count
New-CrashBundle 'harness-again'
Check (@(Get-ChildItem $script:CrashReportDir -Directory -ErrorAction SilentlyContinue).Count -eq $stageCountBefore) 'a second call while the bundle runs stages nothing (the guard)'
# wait for the runner (fire-and-forget: the result file carries the truth)
$deadline = (Get-Date).AddSeconds(120)
while (-not (Test-Path $resultFile) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 500 }
Check (Test-Path $resultFile) 'the hidden runner wrote the result file'
$j = $null
try { $j = Get-Content $resultFile -Raw -ErrorAction Stop | ConvertFrom-Json } catch { }
Check ($null -ne $j -and $j.ok) "the bundle succeeded$(if ($j) { " (stage '$($j.stage)': $($j.message))" })"
Check ($null -ne $j -and (Test-Path $j.zip)) 'the zip exists at the reported path'
Check ($j.zip -match [regex]::Escape($script:CrashReportDir)) 'the zip lands in the crash-reports directory'

# ---- 4b: the zip members + the summary ----
Add-Type -AssemblyName System.IO.Compression.FileSystem
function Read-ZipEntry([string]$zipPath, [string]$memberName) {
    $z = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
    try {
        $e = $z.GetEntry($memberName)
        if (-not $e) { return $null }
        $sr = New-Object System.IO.StreamReader($e.Open())
        try { return $sr.ReadToEnd() } finally { $sr.Dispose() }
    } finally { $z.Dispose() }
}
function Get-ZipMembers([string]$zipPath) {
    $z = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
    try { return @($z.Entries | ForEach-Object { $_.FullName }) } finally { $z.Dispose() }
}
$members = Get-ZipMembers $j.zip
$expected = @('engine.log', 'launcher-transcript.log', 'handoff.log', 'companion.log', 'events.jsonl', 'basalt_config.json', 'state.json', 'summary.txt')
$missing = @($expected | Where-Object { $members -notcontains $_ })
Check ($missing.Count -eq 0) "the zip carries all eight members$(if ($missing.Count) { " (missing: $($missing -join ', '))" })"
$summaryTxt = Read-ZipEntry $j.zip 'summary.txt'
Check ($summaryTxt -match 'exit code 3') 'summary.txt carries the stubbed doctor exit code (3)'
Check ($summaryTxt -match '9\.9\.9-test') 'summary.txt carries the engine version from state.json'
Check ($summaryTxt -match 'free') 'summary.txt carries the free-disk measurement'
$engineMember = Read-ZipEntry $j.zip 'engine.log'
$engineLines = @($engineMember -split "`r?`n" | Where-Object { $_.Trim() })
Check ($engineLines.Count -eq 500) "the engine.log member is capped at ~500 lines ($($engineLines.Count))"
Check (($engineLines -contains 'ENGINE-LINE-600') -and ($engineLines -notcontains 'ENGINE-LINE-100')) 'the engine tail is the NEWEST 500 lines'
$compMember = Read-ZipEntry $j.zip 'companion.log'
Check (@($compMember -split "`r?`n" | Where-Object { $_.Trim() }).Count -eq 200) 'the companion.log member is capped at ~200 lines'
$cfgMember = Read-ZipEntry $j.zip 'basalt_config.json'
Check ($cfgMember -match 'Qwen4-35B-A3B-NVFP4') 'the basalt_config.json member is the live config'
# the staging directory is cleaned up after the zip
$stageDir = Join-Path $script:CrashReportDir ("crash-" + ([regex]::Match($j.zip, 'crash-(\d{8}-\d{6})\.zip').Groups[1].Value))
Check (-not (Test-Path $stageDir)) 'the staging directory is removed after the zip'
# the crash.bundle event (the action point)
$evAll = Get-Content (Join-Path $Dir 'events.jsonl') -Raw
Check ($evAll -match '"crash\.bundle"') 'the crash.bundle event landed'
Check ($evAll -match '"trigger"\s*:\s*"harness"') 'the crash.bundle event carries the trigger'
$script:crashBundleCorr = ''   # the harness has no message loop: the watch timer never fired - clear the guard by hand
Write-Host ''

# ---- 4c: a DEGRADED box: missing logs degrade, never throw ----
$script:engineLog = $null
$script:CrashEngineCacheRoot = Join-Path $TestRoot 'emptycache'
New-Item -ItemType Directory -Path $script:CrashEngineCacheRoot -Force | Out-Null
Remove-Item (Join-Path $RunLogDir 'launcher-20991231-pid4242.log') -Force -ErrorAction SilentlyContinue
Remove-Item $HoLogFile -Force -ErrorAction SilentlyContinue
Remove-Item $resultFile -Force -ErrorAction SilentlyContinue
$threw = $false
try { New-CrashBundle 'harness-degraded' } catch { $threw = $_.Exception.Message }
Check (-not $threw) "the degraded bundle never throws$(if ($threw) { " ($threw)" })"
$deadline = (Get-Date).AddSeconds(120)
while (-not (Test-Path $resultFile) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 500 }
Check (Test-Path $resultFile) 'the degraded bundle still produced a result'
$j2 = $null
try { $j2 = Get-Content $resultFile -Raw -ErrorAction Stop | ConvertFrom-Json } catch { }
Check ($null -ne $j2 -and $j2.ok) 'the degraded bundle succeeded (degradation is visible, not fatal)'
if ($j2 -and $j2.ok) {
    $members2 = Get-ZipMembers $j2.zip
    Check (($members2 -notcontains 'engine.log') -and ($members2 -notcontains 'handoff.log') -and ($members2 -notcontains 'launcher-transcript.log')) 'the missing logs are absent from the zip (degraded)'
    $summary2 = Read-ZipEntry $j2.zip 'summary.txt'
    Check ($summary2 -match 'MISSING : engine\.log') 'summary.txt records the missing engine.log'
    Check ($summary2 -match 'MISSING : handoff\.log') 'summary.txt records the missing handoff.log'
    Check ($members2 -contains 'companion.log') 'the present members are still bundled'
}
$script:crashBundleCorr = ''
Write-Host ''

# ---- 4d: the prune keeps 10 ----
1..12 | ForEach-Object {
    $p = Join-Path $script:CrashReportDir ('crash-20260101-{0:d2}0000.zip' -f $_)
    Set-Content -Path $p -Value 'fake old bundle' -Encoding UTF8
    (Get-Item $p).LastWriteTime = (Get-Date).AddDays(-1).AddSeconds($_)
}
Remove-Item $resultFile -Force -ErrorAction SilentlyContinue
New-CrashBundle 'harness-prune'
$deadline = (Get-Date).AddSeconds(120)
while (-not (Test-Path $resultFile) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 500 }
$j3 = $null
try { $j3 = Get-Content $resultFile -Raw -ErrorAction Stop | ConvertFrom-Json } catch { }
Check ($null -ne $j3 -and $j3.ok) 'the prune-run bundle succeeded'
$zipCount = @(Get-ChildItem $script:CrashReportDir -Filter 'crash-*.zip' -ErrorAction SilentlyContinue).Count
Check ($zipCount -eq 10) "the crash-reports directory prunes to the newest 10 zips ($zipCount)"
Check ($null -ne $j3 -and (Test-Path $j3.zip)) 'the newest (fresh) zip survived the prune'
$script:crashBundleCorr = ''
Write-Host ''

# ============================================================================
Write-Host ''
Write-Host ("RESULT: {0} passed, {1} failed" -f $script:harnessPass, $script:harnessFail)
if ($script:harnessFail -eq 0) {
    Remove-Item $TestRoot -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host 'test artifacts cleaned up'
    exit 0
}
Write-Host "test artifacts kept at: $TestRoot"
exit 1
