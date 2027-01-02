# verify-companion-fidelity.ps1 - STA headless harness for the 2026-12-12 visual-fidelity
# pass (dashboard.ps1 / tray.ps1 / state.ps1 $Col block). Mirrors the entry script's
# setup: path variables, W32Show, EnableVisualStyles + SetHighDpiMode(PerMonitorV2),
# dot-sources the modules in the entry's order (timers SKIPPED so no timers run).
# Uses a TEMP copy of state.json + a temp log so the live companion is undisturbed.
# Renders fidelity-dashboard.png + fidelity-icon-{green,yellow,red}.png next to this
# script and asserts the fidelity contract. Exit 0 = green.
$ErrorActionPreference = 'Continue'
# CI-portable (M2): %TEMP%\opencode wherever it lives; created if missing.
$HarnessDir = Join-Path $env:TEMP 'opencode'
if (-not (Test-Path $HarnessDir)) { New-Item -ItemType Directory -Path $HarnessDir -Force | Out-Null }
# CI-portable (M2): prefer this script's own repo root; fall back to the fixed local path.
$RepoRoot = $PSScriptRoot
if (-not (Test-Path (Join-Path $RepoRoot 'modules\state.ps1'))) {
    # three-step root resolution: own directory -> parent (tests\) -> production path
    $parent = Split-Path $PSScriptRoot -Parent
    if ($parent -and (Test-Path (Join-Path $parent 'modules\state.ps1'))) { $RepoRoot = $parent }
    elseif (Test-Path 'C:\Basalt\companion\modules\state.ps1') { $RepoRoot = 'C:\Basalt\companion' }
}
$fail = New-Object System.Collections.Generic.List[string]
$ok   = New-Object System.Collections.Generic.List[string]
function Assert($cond, [string]$what) {
    if ($cond) { $ok.Add($what); Write-Host "  OK   $what" }
    else { $fail.Add($what); Write-Host "  FAIL $what" }
}

Write-Host "== 1. parse checks (files I touched: zero errors required) =="
$mine = @(
    (Join-Path $RepoRoot 'basalt-companion.ps1'),
    (Join-Path $RepoRoot 'modules\icon.ps1'),
    (Join-Path $RepoRoot 'modules\state.ps1'),
    (Join-Path $RepoRoot 'modules\dashboard.ps1'),
    (Join-Path $RepoRoot 'modules\dashboard-wv2.ps1'),
    (Join-Path $RepoRoot 'modules\tray.ps1'),
    (Join-Path $RepoRoot 'modules\about.ps1')
)
foreach ($fp in $mine) {
    $tokens = $null; $errors = $null
    [System.Management.Automation.Language.Parser]::ParseFile($fp, [ref]$tokens, [ref]$errors) | Out-Null
    # NB: ParseFile yields an EMPTY array (not $null) when there are no errors.
    Assert (@($errors).Count -eq 0) ("parse zero-error: " + (Split-Path $fp -Leaf))
    if ($errors) { foreach ($er in $errors) { Write-Host "       line $($er.Extent.StartLineNumber): $($er.Message)" } }
}
# informational: the rest of the tree (agent R is editing in parallel)
foreach ($fp in (Get-ChildItem "$RepoRoot\modules\*.ps1" | Where-Object { $mine -notcontains $_.FullName }).FullName) {
    $tokens = $null; $errors = $null
    [System.Management.Automation.Language.Parser]::ParseFile($fp, [ref]$tokens, [ref]$errors) | Out-Null
    if ($errors -and $errors.Count) { Write-Host "  note: $(Split-Path $fp -Leaf) has $($errors.Count) parse error(s) (R's file?)" }
}
if ($fail.Count) { Write-Host "`nABORT: parse failures above"; exit 1 }

Write-Host "== 2. entry-script setup (as in basalt-companion.ps1) =="
# --- path variables: exact list from the entry script ---
$Dir         = $RepoRoot
$BasaltDir   = Split-Path -Parent $Dir
$StateFile   = "$Dir\state.json"
$LogFile     = "$Dir\companion.log"
$FnSeedFile  = "$Dir\fn-local-sha.txt"
$StatusUrl   = "http://127.0.0.1:8081/v1/status"
$RunLogDir   = "$BasaltDir\logs"
$LauncherPs1 = "$BasaltDir\run-basalt.ps1"
$PwshExe     = 'C:\Program Files\PowerShell\7\pwsh.exe'
# handoff (Basalt <-> Strata) pieces
$HandoffPs1   = "$Dir\handoff.ps1"
$HoResultFile = "$Dir\handoff-result.json"
$HoLogFile    = "$Dir\handoff.log"
$HoEngineLog  = "$env:USERPROFILE\AppData\Local\Strata\launch\iq3_s-256k-handoff.engine.log"
# model selector + KV pieces
$StrataLaunchDir   = "$env:USERPROFILE\AppData\Local\Strata\launch"
$PinnedChatId      = 'Qwen4-35B-A3B'
# 2026-12-24 (0.11 alignment 1.1): + nvfp4 (q4_0's old Basalt spelling) + k8v5 = 8160
# PROVISIONAL (mirrors k8v4; experimental, no published per-token cost) - see the entry script.
$KvBytesPerToken   = @{ fp16 = 20480; int8 = 10560; fp8 = 10560; k8v4 = 8160; q4_0 = 5760; nvfp4 = 5760; k8v5 = 8160 }
$KvIndexerBytes    = 1280
$ShowDashboard     = $false    # logging.ps1's startup line references it

# TEMP copies so the harness never disturbs the live state.json / companion.log
$liveStateHashBefore = $null
if (Test-Path $StateFile) { $liveStateHashBefore = (Get-FileHash $StateFile -ErrorAction SilentlyContinue).Hash }
Copy-Item $StateFile "$HarnessDir\fidelity-state.json" -Force -ErrorAction SilentlyContinue
if (-not (Test-Path "$HarnessDir\fidelity-state.json")) { '{"mode":"basalt"}' | Set-Content "$HarnessDir\fidelity-state.json" -Encoding UTF8 }
$StateFile = "$HarnessDir\fidelity-state.json"
$LogFile   = "$HarnessDir\fidelity-companion.log"

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type @'
using System;
using System.Runtime.InteropServices;
public class W32Show {
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int nCmdShow);
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
  [DllImport("user32.dll")] public static extern IntPtr GetWindow(IntPtr h, int direction);
  [DllImport("user32.dll")] public static extern IntPtr GetActiveWindow();
}
'@
try { [System.Windows.Forms.Application]::SetHighDpiMode([System.Windows.Forms.HighDpiMode]::PerMonitorV2) }
catch { Write-Host "  note: SetHighDpiMode failed: $($_.Exception.Message)" }
[System.Windows.Forms.Application]::EnableVisualStyles()

Write-Host "== 3. dot-source modules (entry order, timers skipped) =="
foreach ($m in @('logging', 'icon', 'state', 'analytics', 'process-tree', 'disk', 'events', 'cost', 'dashboard-geom', 'status', 'updates', 'dashboard', 'models', 'kv', 'handoff-ui', 'suspend', 'tray-voice', 'notify', 'about', 'tray')) {
    try { . (Join-Path $RepoRoot "modules\$m.ps1"); Write-Host "  sourced: $m" }
    catch { Assert $false "dot-source $m`: $($_.Exception.Message)" }
}
Assert ($null -ne $script:icons -and $null -ne $script:icons.green -and $null -ne $script:icons.yellow -and $null -ne $script:icons.red) 'tray icons hashtable built (green/yellow/red)'
Assert ($script:icons.green.Handle -ne [IntPtr]::Zero -and $script:icons.red.Handle -ne [IntPtr]::Zero) 'icon handles valid (multi-size ICO loaded)'
# the ICO on disk must be a real multi-size ICONDIR: reserved=0, type=1, count=4
$icoFiles = @(Get-ChildItem $env:TEMP -Filter 'basalt-tray-*.ico' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1)
if ($icoFiles.Count -gt 0) {
    $b = [System.IO.File]::ReadAllBytes($icoFiles[0].FullName)
    Assert (($b.Length -gt 20) -and ([BitConverter]::ToUInt16($b, 0) -eq 0) -and ([BitConverter]::ToUInt16($b, 2) -eq 1) -and ([BitConverter]::ToUInt16($b, 4) -eq 4)) 'ICO file format valid (4 PNG entries)'
} else { Assert $false 'ICO temp file found' }

Write-Host "== 3b. dedicated application icon + taskbar identity =="
$appIcoPath = Join-Path $RepoRoot 'assets\basalt-icon.ico'
Assert (Test-Path $appIcoPath) 'committed assets\basalt-icon.ico exists'
try {
    $appIcoBytes = [System.IO.File]::ReadAllBytes($appIcoPath)
    Assert (($appIcoBytes.Length -gt 22) -and ([BitConverter]::ToUInt16($appIcoBytes, 0) -eq 0) -and
            ([BitConverter]::ToUInt16($appIcoBytes, 2) -eq 1)) 'application ICONDIR header is valid'
    $appIcoCount = [BitConverter]::ToUInt16($appIcoBytes, 4)
    $appIcoSizes = @()
    $appIcoPngsOk = $true
    for ($i = 0; $i -lt $appIcoCount; $i++) {
        $entry = 6 + 16 * $i
        $width = [int]$appIcoBytes[$entry]
        if ($width -eq 0) { $width = 256 }
        $appIcoSizes += $width
        $height = [int]$appIcoBytes[$entry + 2]
        if ($height -eq 0) { $height = 256 }
        $dataOffset = [BitConverter]::ToUInt32($appIcoBytes, $entry + 12)
        $dataSize = [BitConverter]::ToUInt32($appIcoBytes, $entry + 8)
        if (($dataOffset + $dataSize) -gt $appIcoBytes.Length) { $appIcoPngsOk = $false }
        $pngOffset = [int]$dataOffset
        if ($dataSize -lt 8 -or $appIcoBytes[$pngOffset] -ne 137 -or $appIcoBytes[$pngOffset + 1] -ne 80 -or
            $appIcoBytes[$pngOffset + 2] -ne 78 -or $appIcoBytes[$pngOffset + 3] -ne 71) { $appIcoPngsOk = $false }
    }
    foreach ($required in @(16, 24, 32, 48, 64, 256)) {
        Assert ($appIcoSizes -contains $required) "application ICO includes ${required}px entry"
    }
    Assert $appIcoPngsOk 'every application ICO entry has bounded PNG data'
    $testAppIcon = Get-BasaltAppIcon
    Assert ($null -ne $testAppIcon -and $testAppIcon.Handle -ne [IntPtr]::Zero) 'application icon loads with a valid Win32 handle'
    $appBitmap = New-Object System.Drawing.Bitmap(32, 32)
    $appGraphics = [System.Drawing.Graphics]::FromImage($appBitmap)
    $appGraphics.DrawIcon($testAppIcon, 0, 0)
    $appGraphics.Dispose()
    Assert ($appBitmap.GetPixel(16, 16).A -gt 200) 'application icon has an opaque faceted center'
    $appTopPixel = $appBitmap.GetPixel(16, 6)
    Assert ($appTopPixel.A -gt 200 -and $appTopPixel.G -gt 150) 'application icon has a closed rounded north corner'
    $appRightPixel = $appBitmap.GetPixel(24, 16)
    Assert ($appRightPixel.A -gt 200 -and $appRightPixel.G -gt 150) 'application icon has a closed east flat side'
    Assert ($appBitmap.GetPixel(1, 1).A -eq 0) 'application icon preserves transparent corners'
    $appBitmap.Dispose()
} catch { Assert $false "application ICO inspection: $($_.Exception.Message)" }

$entrySource = Get-Content (Join-Path $RepoRoot 'basalt-companion.ps1') -Raw
Assert ($entrySource -match [regex]::Escape('. "$PSScriptRoot\modules\icon.ps1"')) 'entry dot-sources icon.ps1'
Assert ($entrySource -match 'Initialize-BasaltAppIdentity') 'entry initializes the companion process identity'
$iconSource = Get-Content (Join-Path $RepoRoot 'modules\icon.ps1') -Raw
Assert ($iconSource -match "SetCurrentProcessExplicitAppUserModelID\('Basalt\.Companion'\)") 'process identity is Basalt Companion'
Initialize-BasaltAppIdentity
Assert ($null -ne ('BasaltCompanion.W32AppIdentity' -as [type])) 'native taskbar identity helper compiles and is available'
$iconContractFiles = @('modules\dashboard.ps1', 'modules\dashboard-wv2.ps1', 'modules\voice-overlay.ps1',
    'modules\gate-window.ps1', 'modules\log-viewer.ps1', 'modules\config-history.ps1', 'modules\kv.ps1',
    'modules\tray.ps1', 'modules\tray-voice.ps1')
foreach ($relative in $iconContractFiles) {
    $source = Get-Content (Join-Path $RepoRoot $relative) -Raw
    $titledForms = ([regex]::Matches($source, '(?m)^\s*\$f\s*=\s*New-Object\s+System\.Windows\.Forms\.Form')).Count
    $iconAssignments = ([regex]::Matches($source, '(?m)^\s*Set-BasaltFormIcon\s+\$f')).Count
    Assert ($titledForms -gt 0 -and $titledForms -eq $iconAssignments) "$relative assigns the app icon to every titled form ($iconAssignments/$titledForms)"
}

Write-Host "== 4. seed realistic state =="
$now = Get-Date
$script:samples.Clear()
for ($i = 0; $i -lt 40; $i++) {
    $ts = $now.AddSeconds(-3600 + $i * 90)
    $w = [math]::Sin($i / 3.0)
    $script:samples.Add([PSCustomObject]@{
        ts      = $ts
        decode  = [double](380 + 60 * $w + 15 * [math]::Sin($i / 1.7))
        prefill = [double](9000 + 2200 * [math]::Cos($i / 5.0))
        acc     = [double](62 + 18 * $w)
        hit     = [double](71 + 14 * [math]::Sin($i / 6.0))
        ram     = [double](31 + 7 * [math]::Sin($i / 8.0) + $i * 0.08)
        vram    = [double](9.5 + 2.8 * [math]::Sin($i / 7.0))
        gpu     = [double](23 + 10 * $w)
        ramTotal = 62.5
        vramTotal = 16.0
    })
}
$script:gapEvents.Add($now.AddHours(-3.2))
$script:gapEvents.Add($now.AddHours(-1.1))
$script:ramEvents.Add($now.AddHours(-5.5))
$script:ramEvents.Add($now.AddHours(-0.4))
$script:gapToday = 2
$script:ramToday = 2
$script:mode = 'basalt'
$script:statusOk = $true
$script:status = [PSCustomObject]@{
    service = 'basalt'; engine = '0.7.3'; model = 'Qwen4-35B-A3B-NVFP4'; loaded = $true; loading = $false
    last_timings = [PSCustomObject]@{ predicted_per_second = 412.5; prompt_per_second = 9840.0; draft_n = 6; draft_n_accepted = 4 }
    machine      = [PSCustomObject]@{
        ram = [PSCustomObject]@{ used_gib = 34.2; total_gib = 62.5 }
        gpu = [PSCustomObject]@{ used_mib = 9800; total_mib = 16384; util_pct = 23 }
    }
    activity    = [PSCustomObject]@{ requests = 1287; last_request_at = [DateTimeOffset]::Now.ToUnixTimeSeconds() - 42; in_flight = 1 }
    concurrency = [PSCustomObject]@{ serving = 1; queued = 0 }
}
$script:liveRate  = 418.2
$script:lastDone  = @{ tg = 412.5; acc = 66.7; hit = 71.3; ppRate = 9840.0 }
$script:expertHit = 64.0
$script:health    = 'green'
Write-Host "  seeded 40 samples, 2 gap events, 2 RAM events, healthy status"

Write-Host "== 5. build + show dashboard off-screen, update head =="
try {
    $script:dashboard = New-Dashboard
    $script:dashboard.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
    $script:dashboard.Location = New-Object System.Drawing.Point(-3000, -3000)
    $script:dashboard.Show()
    Layout-Dashboard $script:dashboard
    Update-DashboardHead
    Assert $true 'New-Dashboard + Show + Layout + Update-DashboardHead ran'
    Assert ($null -ne $script:dashboard.Icon -and $script:dashboard.Icon.Handle -eq $testAppIcon.Handle) 'classic dashboard uses the dedicated application icon'
} catch { Assert $false "dashboard build/show: $($_.Exception.Message) | $($_.ScriptStackTrace)" }

$panels = @{
    chDecode = $script:chDecode; chPrefill = $script:chPrefill; chAcc = $script:chAcc
    chHit = $script:chHit; chRam = $script:chRam; chVram = $script:chVram; tl = $script:tl
}
foreach ($k in $panels.Keys) { Assert ($null -ne $panels[$k].Region) "rounded Region on $k" }
Assert ($null -ne $script:statusChip -and $script:statusChip.Parent -eq $script:dashboard) 'status chip exists on the form'

# the spline itself must draw (AddBezier overload bug was caught in the live log):
# 3 synthetic samples -> start point + bezier segments -> PointCount well above 3.
try {
    $sp = New-Object System.Drawing.Drawing2D.GraphicsPath
    $spts = [System.Drawing.PointF[]]::new(3)
    $spts[0] = New-Object System.Drawing.PointF(10.0, 50.0)
    $spts[1] = New-Object System.Drawing.PointF(60.0, 20.0)
    $spts[2] = New-Object System.Drawing.PointF(110.0, 40.0)
    Add-CatmullRomSpline $sp $spts
    Assert ($sp.PointCount -gt 3) "Catmull-Rom spline draws curve points (PointCount=$($sp.PointCount))"
    $sp.Dispose()
} catch { Assert $false "Add-CatmullRomSpline: $($_.Exception.Message)" }

Write-Host "== 6. status chip reflects health =="
foreach ($case in @(
    @{ h = 'green';  txt = 'HEALTHY';  back = $Col.chipOk },
    @{ h = 'yellow'; txt = 'DEGRADED'; back = $Col.chipWarn },
    @{ h = 'red';    txt = 'DOWN';     back = $Col.chipDown }
)) {
    $script:health = $case.h
    Update-DashboardHead
    Assert ($script:statusChip.Text -eq $case.txt -and $script:statusChip.BackColor -eq $case.back) "chip $($case.h) -> $($case.txt) + fill"
}
# and on the not-responding branch (chip must not be skipped by branch logic)
$script:statusOk = $false; $script:health = 'red'
Update-DashboardHead
Assert ($script:statusChip.Text -eq 'DOWN') 'chip DOWN on the not-responding branch'
$script:statusOk = $true; $script:health = 'green'
Update-DashboardHead

Write-Host "== 7. timeline header text (grep contract) =="
$dashSrc = Get-Content (Join-Path $RepoRoot 'modules\dashboard.ps1') -Raw
Assert ($dashSrc -match 'decode-gap warnings today') 'timeline header text "decode-gap warnings today" present'
Assert ($script:tl.Width -gt 100) 'timeline sized by layout'

Write-Host "== 8. render PNGs =="
try {
    $f = $script:dashboard
    # render the client area only: drop the window chrome for the capture so the
    # PNG is a faithful picture of the content (no title bar, no transparent band)
    $f.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
    $bmp = New-Object System.Drawing.Bitmap($f.ClientSize.Width, $f.ClientSize.Height)
    $f.DrawToBitmap($bmp, $f.ClientRectangle)
    $bmp.Save("$HarnessDir\fidelity-dashboard.png", [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
    $f.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::Sizable
    Assert (Test-Path "$HarnessDir\fidelity-dashboard.png") 'fidelity-dashboard.png saved'
    # hard gate: the decode chart's CURVE pixels must exist in the PNG
    # (decode panel sits at (10,84) 475x112 under the 980x590 layout; scan the
    # left of the panel so the green value-chip text cannot mask a missing curve)
    $pngBmp = New-Object System.Drawing.Bitmap("$HarnessDir\fidelity-dashboard.png")
    $greenPx = 0
    for ($y = 90; $y -lt 192; $y += 1) {
        for ($x = 30; $x -lt 340; $x += 1) {
            $c = $pngBmp.GetPixel($x, $y)
            if ($c.G -gt 140 -and $c.G -gt $c.R + 30 -and $c.G -gt $c.B + 10) { $greenPx++ }
        }
    }
    $pngBmp.Dispose()
    Assert ($greenPx -gt 200) "decode chart curve pixels present in PNG ($greenPx)"
} catch { Assert $false "dashboard render: $($_.Exception.Message)" }
foreach ($pair in @(@('green', $Col.green), @('yellow', $Col.amber), @('red', $Col.red))) {
    try {
        $mb = Render-BasaltMaster $pair[1]
        $mb.Save("$HarnessDir\fidelity-icon-$($pair[0]).png", [System.Drawing.Imaging.ImageFormat]::Png)
        $mb.Dispose()
        Assert (Test-Path "$HarnessDir\fidelity-icon-$($pair[0]).png") "fidelity-icon-$($pair[0]).png saved"
    } catch { Assert $false "icon render $($pair[0]): $($_.Exception.Message)" }
}

Write-Host "== 9. toast (native or fallback, must not throw) =="
try {
    Toast 'Test' 'fidelity check' 'Info'
    Assert $true 'Toast(...) did not throw'
    $logTxt = Get-Content $LogFile -Raw -ErrorAction SilentlyContinue
    Assert ($logTxt -match 'TOAST \[Info\] Test :: fidelity check') 'CLog toast line written'
} catch { Assert $false "Toast: $($_.Exception.Message)" }

Write-Host "== 10. menu structure (3 actions + 7 groups, including Help & about) =="
$items = @($script:cms.Items)
$byText = @{}
for ($i = 0; $i -lt $items.Count; $i++) { if ($items[$i] -is [System.Windows.Forms.ToolStripMenuItem]) { $byText[$items[$i].Text] = $i } }
# top level: the status header, the three primary actions, the seven groups,
# the gap status line, exit - and NOTHING else (the declutter contract: every
# other item lives in a group's dropdown). Prefix-match the gap line (its
# counts are dynamic); everything else keeps its exact text.
$topOrder = @('(status)', 'Open dashboard', 'Voice companion', 'Memory and resource usage...', 'Server', 'Voice', 'Remote access', 'Notifications', 'Files & logs', 'Health & repair', 'Help & about')
$idx = -1; $ordered = $true
foreach ($t in $topOrder) {
    $pos = -1
    if ($byText.ContainsKey($t)) { $pos = $byText[$t] }
    else {
        for ($k = 0; $k -lt $items.Count; $k++) {
            $it = $items[$k]
            if ($it -is [System.Windows.Forms.ToolStripMenuItem] -and $it.Text -like "$t*") { $pos = $k; break }
        }
    }
    if ($pos -lt 0) { $ordered = $false; Write-Host "       missing: $t"; continue }
    if ($pos -lt $idx) { $ordered = $false; Write-Host "       out of order: $t" }
    $idx = $pos
}
Assert $ordered 'top-level structure order preserved (header..help group)'
$gapIdx = -1
for ($k = 0; $k -lt $items.Count; $k++) { if ($items[$k] -is [System.Windows.Forms.ToolStripMenuItem] -and $items[$k].Text -like 'gap warnings today*') { $gapIdx = $k } }
Assert (($gapIdx -ge 0) -and ($byText.ContainsKey('Exit companion')) -and ($gapIdx -lt $byText['Exit companion'])) 'the gap status line + exit close the menu'
# group membership (prefix-match where Update-MenuLabels rewrites the label)
function Find-GroupItem([string]$groupText, [string]$prefix) {
    $g = $script:cms.Items | Where-Object { $_ -is [System.Windows.Forms.ToolStripMenuItem] -and $_.Text -eq $groupText } | Select-Object -First 1
    if (-not $g) { return $null }
    foreach ($it in @($g.DropDownItems)) { if ($it -is [System.Windows.Forms.ToolStripMenuItem] -and $it.Text -like "$prefix*") { return $it } }
    return $null
}
Assert ($null -ne (Find-GroupItem 'Server' 'Start server')) 'Server group: Start server'
Assert ($null -ne (Find-GroupItem 'Server' 'Restart server')) 'Server group: Restart server'
Assert ($null -ne (Find-GroupItem 'Server' 'Stop server')) 'Server group: Stop server'
Assert ((($null -ne (Find-GroupItem 'Server' 'Suspend memory')) -or ($null -ne (Find-GroupItem 'Server' 'Resume - restore')))) 'Server group: the suspend/resume item (2026-12-29)'
Assert ($null -ne (Find-GroupItem 'Server' 'Schedule start')) 'Server group: Schedule start'
Assert ($null -ne (Find-GroupItem 'Server' 'Handoff')) 'Server group: Handoff'
Assert ($null -ne (Find-GroupItem 'Server' 'Models')) 'Server group: Models'
Assert ($null -ne (Find-GroupItem 'Server' 'KV cache')) 'Server group: KV cache'
Assert ($null -ne (Find-GroupItem 'Server' 'Open classic dashboard')) 'Server group: Open classic dashboard'
Assert ($null -ne (Find-GroupItem 'Server' 'Open website')) 'Server group: Open website (web UI)'
Assert ($null -ne (Find-GroupItem 'Voice' 'Hide voice overlay')) 'Voice group: Hide voice overlay'
Assert ($null -ne (Find-GroupItem 'Voice' 'Voice service:')) 'Voice group: the service status item'
Assert ($null -ne (Find-GroupItem 'Voice' 'Voice: set push-to-talk key')) 'Voice group: the PTT key item'
Assert ($null -ne (Find-GroupItem 'Voice' 'Voice quick prompts')) 'Voice group: quick prompts'
Assert ($null -ne (Find-GroupItem 'Remote access' 'Gateway:')) 'Remote access group: the verdict item'
Assert ($null -ne (Find-GroupItem 'Remote access' 'Restart gateway')) 'Remote access group: Restart gateway'
Assert ($null -ne (Find-GroupItem 'Remote access' 'Remote access:')) 'Remote access group: the on/off toggle'
Assert ($null -ne (Find-GroupItem 'Remote access' 'Rotate token')) 'Remote access group: Rotate token'
Assert ($null -ne (Find-GroupItem 'Notifications' 'Quiet hours')) 'Notifications group: quiet hours'
Assert ($null -ne (Find-GroupItem 'Notifications' 'Mute')) 'Notifications group: mute'
Assert ($null -ne (Find-GroupItem 'Files & logs' 'View event log')) 'Files & logs group: View event log'
Assert ($null -ne (Find-GroupItem 'Files & logs' "Open today's run-log")) 'Files & logs group: run-log'
Assert ($null -ne (Find-GroupItem 'Files & logs' 'Open engine log')) 'Files & logs group: engine log'
Assert ($null -ne (Find-GroupItem 'Files & logs' 'Open basalt_config.json')) 'Files & logs group: config'
Assert ($null -ne (Find-GroupItem 'Files & logs' 'Open analytics folder')) 'Files & logs group: analytics folder'
Assert ($null -ne (Find-GroupItem 'Files & logs' 'Open RUNBOOK.md')) 'Files & logs group: RUNBOOK'
Assert ($null -ne (Find-GroupItem 'Health & repair' 'Companion health')) 'Health & repair group: Companion health'
Assert ($null -ne (Find-GroupItem 'Health & repair' 'Run doctor')) 'Health & repair group: doctor'
Assert ($null -ne (Find-GroupItem 'Health & repair' 'Create crash report bundle')) 'Health & repair group: crash bundle'
Assert ($null -ne (Find-GroupItem 'Health & repair' 'Config history')) 'Health & repair group: config history'
Assert ($null -ne (Find-GroupItem 'Health & repair' 'Check for updates')) 'Health & repair group: check updates'
Assert ($null -ne (Find-GroupItem 'Health & repair' 'Basalt on GitHub')) 'Health & repair group: Basalt on GitHub'
$gAbout = @($script:cms.Items | Where-Object { $_ -is [System.Windows.Forms.ToolStripMenuItem] -and $_.Text -eq 'Help & about' } | Select-Object -First 1)
Assert ($gAbout.Count -eq 1) 'Help & about group exists'
$aboutItems = if ($gAbout.Count -eq 1) { @($gAbout[0].DropDownItems | Where-Object { $_ -is [System.Windows.Forms.ToolStripMenuItem] }) } else { @() }
Assert (($aboutItems.Count -eq 1) -and ($aboutItems[0].Text -eq 'About Basalt Companion...') -and [object]::ReferenceEquals($aboutItems[0], $script:miAbout)) 'About item is in Help & about and projected as $script:miAbout'
# the declutter itself: none of the moved items is left at top level
$moved = @('Start server', 'Stop server', 'Companion health', 'Run doctor (self-diagnostic)', 'Basalt on GitHub', 'View event log...', 'Open analytics folder', 'Quiet hours: off', 'Restart gateway', 'Rotate token', 'Open classic dashboard', 'Open website (web UI)')
$leaked = @($moved | Where-Object { $byText.ContainsKey($_) })
Assert ($leaked.Count -eq 0) "no moved item is left at top level$(if ($leaked.Count) { ' -> ' + ($leaked -join ', ') })"

Write-Host "== 10b. About metadata, tabs, readability, and actions =="
$aboutSource = Get-Content (Join-Path $RepoRoot 'modules\about.ps1') -Raw
$entrySource = Get-Content (Join-Path $RepoRoot 'basalt-companion.ps1') -Raw
$iAbout = $entrySource.IndexOf('. "$PSScriptRoot\modules\about.ps1"')
$iTray = $entrySource.IndexOf('. "$PSScriptRoot\modules\tray.ps1"')
Assert (($iAbout -ge 0) -and ($iTray -gt $iAbout)) 'entry dot-sources about.ps1 before tray.ps1'
$aboutRelease = Get-AboutReleaseVersion (Join-Path $RepoRoot 'CHANGELOG.md')
$aboutInfo = Get-AboutOverview
Assert ($aboutRelease -ne 'Unreleased' -and $aboutRelease -match '^\d') 'About release comes from the changelog, not Unreleased'
Assert ($aboutInfo.Version -eq $aboutRelease) 'About overview carries the release version'
Assert ($aboutInfo.Model -eq [string]$script:status.model) 'About active model comes from live status'
Assert ($aboutInfo.Health -eq 'HEALTHY') 'About maps the internal green health level to its user-facing label'
Assert ($aboutInfo.CompanionPath -eq $RepoRoot) 'About repository path is the checkout root, not modules'
Assert ($aboutInfo.StatePath -eq $StateFile) 'About state path is the active state file'
Assert ((Get-AboutBuildLabel 'v1.1.0-6-ga516c78-dirty') -eq 'a516c78-dirty') 'About build badge is shortened to commit + dirty state'
foreach ($needle in @('Show-CompanionHealth', 'Show-EventViewer', 'Show-GateWindow', 'Show-VoiceOverlay', 'Show-ConfigHistoryWindow', 'New-CrashBundle', 'Check-Updates')) {
    Assert ($aboutSource.Contains($needle)) "About wires action: $needle"
}
foreach ($needle in @('bug_report.yml', 'feature_request.yml', 'RUNBOOK.md', 'THIRD_PARTY_LICENSES')) {
    Assert ($aboutSource.Contains($needle)) "About exposes help target: $needle"
}
Assert (-not ($aboutSource -match 'BASALT_VOICE_TOKEN|voice-token|apiKey')) 'About source never reads voice tokens or API keys'

function Get-AboutAllLabels($Parent) {
    $labels = @()
    foreach ($child in $Parent.Controls) {
        if ($child -is [System.Windows.Forms.Label] -or $child -is [System.Windows.Forms.LinkLabel] -or $child -is [System.Windows.Forms.Button]) { $labels += $child }
        $labels += @(Get-AboutAllLabels $child)
    }
    return $labels
}
$aboutForm = $null
$aboutFormFound = $false
$aboutClosed = $false
$aboutTabNames = @()
$aboutTabText = @{}
$aboutTabControl = $null
$aboutModelLabel = $null
$aboutLocationLabel = $null
$aboutOverviewLabels = @()
$aboutFormSize = [System.Drawing.Size]::Empty
$aboutCloser = New-Object System.Windows.Forms.Timer
$aboutCloser.Interval = 1200
$aboutCloser.Add_Tick({
    try {
        $forms = @([System.Windows.Forms.Application]::OpenForms | Where-Object { $_.Text -eq 'About Basalt Companion' })
        if ($forms.Count -gt 0) {
            $script:aboutForm = $forms[0]
            $script:aboutFormFound = $true
            $script:aboutFormSize = $forms[0].ClientSize
            $tabs = @($forms[0].Controls | Where-Object { $_ -is [System.Windows.Forms.TabControl] } | Select-Object -First 1)
            if ($tabs) {
                $script:aboutTabControl = $tabs[0]
                $script:aboutTabNames = @($tabs[0].TabPages | ForEach-Object { $_.Text.Trim() })
                foreach ($page in $tabs[0].TabPages) {
                    $tabs[0].SelectTab($page)
                    [System.Windows.Forms.Application]::DoEvents()
                    $script:aboutTabText[$page.Text.Trim()] = @(Get-AboutAllLabels $page | ForEach-Object { $_.Text })
                }
                $tabs[0].SelectTab(0)
                [System.Windows.Forms.Application]::DoEvents()
                $labels = @(Get-AboutAllLabels $tabs[0].TabPages[0])
                $script:aboutOverviewLabels = $labels
                $script:aboutModelLabel = $labels | Where-Object { $_.Text -eq [string]$script:status.model } | Select-Object -First 1
                $script:aboutLocationLabel = $labels | Where-Object { $_.Text -like 'Location' } | Select-Object -First 1
            }
            $forms[0].Close()
        } else {
            $script:aboutClosed = $true
            $aboutCloser.Stop()
        }
    } catch {
        $script:aboutClosed = $true
        $aboutCloser.Stop()
    } finally {
        $aboutCloser.Dispose()
    }
})
$aboutCloser.Start()
Show-AboutWindow
$aboutCloser.Dispose()
# ShowDialog is synchronous: returning here means the timer closed it (or no
# form ever appeared). The first tick can run before the modal form exists,
# so completion is asserted from this post-return boundary, not the first tick.
$script:aboutClosed = $true
Assert ($aboutFormFound -and $aboutClosed) 'About form opens and closes cleanly'
Assert ($null -eq $script:aboutWindow -and $aboutForm.IsDisposed) 'About form reference and controls are disposed after close'
Assert ($aboutFormSize.Width -eq 780 -and $aboutFormSize.Height -eq 740) 'About has a spacious fixed dialog size'
Assert ($aboutTabNames.Count -eq 4 -and ($aboutTabNames -contains 'Overview') -and ($aboutTabNames -contains 'Support') -and ($aboutTabNames -contains 'Privacy & data') -and ($aboutTabNames -contains 'Legal & credits')) 'About exposes four readable tabs'
$aboutSupport = ($aboutTabText['Support'] -join "`n")
$aboutPrivacy = ($aboutTabText['Privacy & data'] -join "`n")
$aboutLegal = ($aboutTabText['Legal & credits'] -join "`n")
Assert ($aboutSupport -match 'Run doctor' -and $aboutSupport -match 'Getting started' -and $aboutSupport -match 'Report a bug') 'Support tab contains actions and documentation links'
Assert ($aboutPrivacy -match 'Network activity' -and $aboutPrivacy -match 'Your data' -and $aboutPrivacy -match 'Before sharing') 'Privacy tab explains network, data, and sharing'
Assert ($aboutLegal -match 'MIT licensed' -and $aboutLegal -match 'THIRD_PARTY_LICENSES' -and $aboutLegal -match 'Built on') 'Legal tab contains license, notices, and credits'
Assert ($null -ne $aboutModelLabel -and $aboutModelLabel.Visible -and $aboutModelLabel.Width -gt 100) 'Overview live model value is visible and has readable width'
Assert ($null -ne $aboutLocationLabel -and $aboutLocationLabel.Visible) 'Overview location content is attached and visible'
$aboutAll = @($script:aboutOverviewLabels)
$aboutPaths = @($aboutAll | Where-Object { $_.Text -like 'Companion:*' })
Assert ($aboutPaths.Count -eq 1) 'Overview exposes one companion location'
Assert ($aboutPaths[0].Text -eq "Companion:  $RepoRoot") 'Overview companion path uses the checkout root'
Assert ($aboutPaths[0].Visible -and $aboutPaths[0].Width -gt 100) 'Overview location content is attached and readable'
$aboutOverviewValues = @($aboutAll | Where-Object { $_.Width -gt 0 -and $_.Height -gt 0 })
Assert ($aboutOverviewValues.Count -ge 12) 'Overview key/value labels and locations retain readable layout bounds'

# Real event-path regression: implicit $sender was null in the original handlers,
# so every About button/link failed before its callback or target was reached.
$script:aboutButtonActionRan = $false
$aboutActionForm = New-Object System.Windows.Forms.Form
$aboutActionForm.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
$aboutActionForm.Location = New-Object System.Drawing.Point(-3000, -3000)
$aboutActionButton = New-Object System.Windows.Forms.Button
$aboutActionForm.Controls.Add($aboutActionButton)
Add-AboutButtonAction $aboutActionButton { $script:aboutButtonActionRan = $true }
$aboutActionForm.Show()
[System.Windows.Forms.Application]::DoEvents()
$aboutActionButton.PerformClick()
Assert $script:aboutButtonActionRan 'About button Click has a non-null sender and executes its callback'
if (-not $aboutActionForm.IsDisposed) { $aboutActionForm.Dispose() }

$script:aboutLinkTarget = $null
$aboutLinkForm = New-Object System.Windows.Forms.Form
$aboutLinkForm.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
$aboutLinkForm.Location = New-Object System.Drawing.Point(-3000, -3000)
$aboutLink = New-AboutLink 'Test external link' 'https://example.invalid/about-click'
$aboutLinkForm.Controls.Add($aboutLink)
function Start-Process { param([string]$FilePath) $script:aboutLinkTarget = $FilePath }
try {
    $aboutLinkForm.Show()
    [System.Windows.Forms.Application]::DoEvents()
    # LinkLabel.PerformClick does not raise Click on this WinForms build; OnClick
    # is the protected event path used by real pointer clicks.
    $onClick = $aboutLink.GetType().GetMethod('OnClick', [System.Reflection.BindingFlags]'NonPublic,Instance')
    $null = $onClick.Invoke($aboutLink, @([System.EventArgs]::Empty))
    Assert ($script:aboutLinkTarget -eq 'https://example.invalid/about-click') 'About link Click has a non-null sender and opens its external target'
} finally {
    Remove-Item function:Start-Process -Force -ErrorAction SilentlyContinue
    if (-not $aboutLinkForm.IsDisposed) { $aboutLinkForm.Dispose() }
}

Write-Host "== 10c. About launchpad keeps its target active and unobstructed =="
# A real About modal launches a modal target. About must remain visible and
# non-topmost; the target must be active and directly above About in the native
# z-order. This is the exact regression that left Event Log behind About.
$script:aboutLaunchForm = $null
$script:aboutLaunchTarget = $null
$script:aboutLaunchTargetActive = $false
$script:aboutLaunchAboutVisible = $false
$script:aboutLaunchAboutTopMost = $true
$script:aboutLaunchTargetAbove = $false
$script:aboutLaunchPhase = 'about'
$script:aboutLaunchError = $null
function Get-AboutAllControls($Parent) {
    foreach ($child in $Parent.Controls) {
        $child
        Get-AboutAllControls $child
    }
}
function Show-EventViewer {
    $target = New-Object System.Windows.Forms.Form
    $target.Text = 'About launch test target'
    $target.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
    $target.ClientSize = New-Object System.Drawing.Size(520, 360)
    $target.ShowInTaskbar = $false
    $target.Add_Shown({
        try {
            $script:aboutLaunchTarget = $this
            $this.BringToFront()
            $this.Activate()
            $script:aboutLaunchTargetActive = ([W32Show]::GetActiveWindow() -eq $this.Handle)
            $script:aboutLaunchAboutVisible = $script:aboutWindow.Visible
            $script:aboutLaunchAboutTopMost = $script:aboutWindow.TopMost
            $script:aboutLaunchTargetAbove = ([W32Show]::GetWindow($this.Handle, 2) -eq $script:aboutWindow.Handle)
            $this.Close()
        } catch { $script:aboutLaunchError = $_.Exception.Message }
    })
    $target.Add_FormClosed({ param($s) $script:aboutLaunchTarget = $null })
    [void]$target.ShowDialog()
}
$aboutLaunchTimer = New-Object System.Windows.Forms.Timer
$aboutLaunchTimer.Interval = 300
$aboutLaunchTimer.Add_Tick({
    try {
        $about = $script:aboutWindow
        if ($script:aboutLaunchPhase -eq 'about' -and $about -and -not $about.IsDisposed -and $about.Visible) {
            $script:aboutLaunchForm = $about
            $about.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
            $about.Location = New-Object System.Drawing.Point(100, 100)
            $tabs = @($about.Controls | Where-Object { $_ -is [System.Windows.Forms.TabControl] } | Select-Object -First 1)
            $tabs[0].SelectTab(1)
            [System.Windows.Forms.Application]::DoEvents()
            $controls = @(Get-AboutAllControls $about)
            $button = @($controls | Where-Object { $_ -is [System.Windows.Forms.Button] -and $_.Text -eq 'View event log' } | Select-Object -First 1)[0]
            if ($null -eq $button) { throw 'View event log button was not found' }
            $script:aboutLaunchPhase = 'clicking'
            $button.PerformClick()
        } elseif ($script:aboutLaunchPhase -eq 'clicking') {
            if ($null -eq $script:aboutLaunchTarget -and -not $about.IsDisposed) { $about.Close() }
            $script:aboutLaunchPhase = 'done'
        } elseif ($script:aboutLaunchPhase -eq 'done' -and $about -and -not $about.IsDisposed) {
            $about.Close()
        } else {
            $aboutLaunchTimer.Stop()
        }
    } catch {
        $script:aboutLaunchError = $_.Exception.Message
        $aboutLaunchTimer.Stop()
        try { if ($script:aboutWindow -and -not $script:aboutWindow.IsDisposed) { $script:aboutWindow.Close() } } catch { }
    }
})
$aboutLaunchTimer.Start()
Show-AboutWindow
$aboutLaunchTimer.Dispose()
Remove-Item function:Show-EventViewer -Force -ErrorAction SilentlyContinue
Assert ($null -eq $script:aboutLaunchError) "About launchpad completed without errors$(if ($script:aboutLaunchError) { ': ' + $script:aboutLaunchError })"
Assert ($script:aboutLaunchAboutVisible -and -not $script:aboutLaunchAboutTopMost) 'About stays visible and non-topmost while an action window is open'
Assert ($script:aboutLaunchTargetActive -and $script:aboutLaunchTargetAbove) 'About action target is active and directly above About in native z-order'

Write-Host "== 11. health panel opens and closes =="
try {
    $closer = New-Object System.Windows.Forms.Timer
    $closer.Interval = 900
    $closer.Add_Tick({
        try {
            $hf = @([System.Windows.Forms.Application]::OpenForms | Where-Object { $_.Text -eq 'Companion health' } | Select-Object -First 1)
            if ($hf.Count -gt 0) { $hf[0].Close(); $closer.Stop() }
        } catch { }
    })
    $closer.Start()
    Show-CompanionHealth
    $closer.Dispose()
    Assert $true 'Show-CompanionHealth opened + closed cleanly'
} catch { Assert $false "health panel: $($_.Exception.Message)" }

Write-Host "== 12. live state.json untouched =="
if ($liveStateHashBefore) {
    $liveStateHashAfter = (Get-FileHash $StateFile -ErrorAction SilentlyContinue).Hash
    # note: $StateFile now points at the temp copy; re-check the LIVE path explicitly
    $liveStateHashAfter = (Get-FileHash "$Dir\state.json" -ErrorAction SilentlyContinue).Hash
    Assert ($liveStateHashAfter -eq $liveStateHashBefore) 'live state.json byte-identical (the live companion may also have written - check note if it fails)'
}

Write-Host "== 12b. dashboard geometry preservation (final feature) =="
try {
    $vs = [System.Windows.Forms.SystemInformation]::VirtualScreen
    # a valid record inside the virtual screen restores on window creation
    $script:state.dashboardGeom = [PSCustomObject]@{ wv2 = $null; classic = [PSCustomObject]@{ x = ($vs.X + 40); y = ($vs.Y + 40); w = 900; h = 560 } }
    $gf = New-Dashboard
    Assert (($gf.Location.X -eq ($vs.X + 40)) -and ($gf.Location.Y -eq ($vs.Y + 40)) -and ($gf.Size.Width -eq 900) -and ($gf.Size.Height -eq 560)) 'saved geometry restores on New-Dashboard'
    Assert ($gf.StartPosition -eq [System.Windows.Forms.FormStartPosition]::Manual) 'restored geometry switches StartPosition to Manual'
    $gf.Dispose()
    # an off-screen record is ignored - CenterScreen stands
    $script:state.dashboardGeom = [PSCustomObject]@{ wv2 = $null; classic = [PSCustomObject]@{ x = 99999; y = 99999; w = 900; h = 560 } }
    $gf2 = New-Dashboard
    Assert ($gf2.StartPosition -eq [System.Windows.Forms.FormStartPosition]::CenterScreen) 'off-screen geometry ignored - the window centers'
    $gf2.Dispose()
    # garbage geometry is ignored too
    $script:state.dashboardGeom = [PSCustomObject]@{ wv2 = $null; classic = [PSCustomObject]@{ x = 'abc'; y = 1; w = 2; h = 3 } }
    $gf3 = New-Dashboard
    Assert ($gf3.StartPosition -eq [System.Windows.Forms.FormStartPosition]::CenterScreen) 'garbage geometry ignored'
    $gf3.Dispose()
    # Set-DashboardGeom captures a moved/resized form (temp state.json; live file already hash-checked)
    $script:state.dashboardGeom = $null
    $sf = New-Dashboard
    $null = $sf.Handle
    $sf.Location = New-Object System.Drawing.Point(($vs.X + 120), ($vs.Y + 90))
    $sf.Size = New-Object System.Drawing.Size(800, 500)
    Set-DashboardGeom 'classic' $sf
    $rt = Get-DashboardGeom 'classic'
    Assert (($null -ne $rt) -and ($rt.x -eq ($vs.X + 120)) -and ($rt.y -eq ($vs.Y + 90)) -and ($rt.w -eq 800)) 'Set-DashboardGeom captures the form bounds'
    $sf.Dispose()
    $script:state.dashboardGeom = $null
} catch { Assert $false "geometry preservation: $($_.Exception.Message)" }

Write-Host "== 13. cleanup =="
try { $script:dashboard.Close(); $script:dashboard.Dispose() } catch { }
try { $script:tray.Visible = $false; $script:tray.Dispose() } catch { }

Write-Host ""
Write-Host ("PASSED: $($ok.Count)   FAILED: $($fail.Count)")
if ($fail.Count) { $fail | ForEach-Object { Write-Host "  - $_" }; exit 1 }
Write-Host "GREEN"
exit 0
