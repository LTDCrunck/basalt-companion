# run-companion-suite.ps1 - visible, change-aware runner for the canonical harnesses.
#
# Examples:
#   pwsh -STA -File tests\run-companion-suite.ps1
#   pwsh -STA -File tests\run-companion-suite.ps1 -Mode focused -Base HEAD~1
#   pwsh -STA -File tests\run-companion-suite.ps1 -Mode full
#   pwsh -STA -File tests\run-companion-suite.ps1 -Mode focused -Only verify-companion-fidelity,test-suspend
#
# The overlay is optional (CI uses -NoOverlay). Harnesses run as separate STA
# processes with redirected logs; this runner remains responsive and updates the
# top-of-screen overlay while they execute. No full-suite gate is removed: core
# and unknown changes escalate, and -Mode full remains the release command.

[CmdletBinding()]
param(
    [ValidateSet('auto', 'focused', 'full')]
    [string]$Mode = 'auto',
    [string]$Base = 'HEAD',
    [string[]]$Only = @(),
    [ValidateSet('Primary', 'Cursor')]
    [string]$Monitor = 'Primary',
    [switch]$Full,
    [switch]$Focused,
    [switch]$NoOverlay,
    [switch]$ContinueOnError
)

$ErrorActionPreference = 'Stop'
# Native-command callers often pass -Only 'a,b' as one string; support both that
# reliable form and true PowerShell arrays.
$Only = @($Only | ForEach-Object { ([string]$_ -split ',') | ForEach-Object { $_.Trim() } })
if ($Full.IsPresent -and $Focused.IsPresent) { throw 'Choose either -Full or -Focused, not both.' }
if ($Full.IsPresent) { $Mode = 'full' }
elseif ($Focused.IsPresent -and $Mode -eq 'auto') { $Mode = 'focused' }

$pwsh7 = 'C:\Program Files\PowerShell\7\pwsh.exe'
if (-not (Test-Path -LiteralPath $pwsh7)) { $pwsh7 = (Get-Command pwsh -ErrorAction SilentlyContinue).Source }
if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne [System.Threading.ApartmentState]::STA) {
    Start-Process -FilePath $pwsh7 -NoNewWindow -Wait -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-File', $PSCommandPath,
        '-Mode', $Mode, '-Base', $Base, '-Only', ($Only -join ','), '-Monitor', $Monitor,
        '-ContinueOnError:$' + $ContinueOnError.IsPresent, '-NoOverlay:$' + $NoOverlay.IsPresent
    )
    exit $LASTEXITCODE
}

$RepoRoot = Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot 'suite.ps1')
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

try { $selection = Resolve-SuiteSelection -RepoRoot $RepoRoot -Mode $Mode -Only $Only -Base $Base }
catch {
    Write-Host "SUITE_SELECTION_FAILED: $($_.Exception.Message)"
    exit 2
}
$manifest = Get-SuiteManifest $RepoRoot
$selected = @($manifest.harnesses | Where-Object { $selection.Selected -contains [string]$_.name })
$totalSteps = $selected.Count
$totalExpectedChecks = [int](($selected | Measure-Object -Property expectedChecks -Sum).Sum)
$totalEstimatedSeconds = [double](($selected | Measure-Object -Property estimatedSeconds -Sum).Sum)
$runId = (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + $PID
$runDir = Join-Path $env:TEMP ("basalt-suite-runs\$runId")
New-Item -ItemType Directory -Path $runDir -Force | Out-Null
$reportPath = Join-Path $runDir 'result.json'
$started = [datetime]::Now
$records = @()
$failedCount = 0
$stopped = $false

Write-Host "SUITE mode=$Mode steps=$totalSteps expectedChecks=$totalExpectedChecks"
Write-Host "REASON $($selection.Reason)"
if ($selection.ChangedFiles.Count -gt 0) { Write-Host "CHANGED $($selection.ChangedFiles -join ', ')" }

function Write-SuiteReport([string]$Status) {
    $elapsed = [datetime]::Now - $started
    $report = [ordered]@{
        suite = [string]$manifest.suiteName
        status = $Status
        mode = $Mode
        base = $Base
        reason = [string]$selection.Reason
        startedAt = $started.ToString('o')
        finishedAt = [datetime]::Now.ToString('o')
        elapsedSeconds = [math]::Round($elapsed.TotalSeconds, 2)
        changedFiles = @($selection.ChangedFiles)
        documentationOnlyFiles = @($selection.DocumentationOnly)
        unknownFiles = @($selection.UnknownFiles)
        escalated = [bool]$selection.Escalated
        selectedHarnesses = @($selected | ForEach-Object { $_.name })
        expectedChecks = $totalExpectedChecks
        completedChecks = [int](($records | Measure-Object -Property checks -Sum).Sum)
        failedHarnesses = @($records | Where-Object { $_.status -ne 'passed' } | ForEach-Object { $_.name })
        harnesses = @($records)
        logDirectory = $runDir
    }
    $json = $report | ConvertTo-Json -Depth 8
    Set-Content -LiteralPath $reportPath -Value $json -Encoding UTF8
}

if ($totalSteps -eq 0) {
    Write-Host 'NO_RUNTIME_HARNESS_REQUIRED'
    Write-SuiteReport 'no-harness-required'
    Write-Host "REPORT $reportPath"
    exit 0
}

# ---------- overlay ----------
$script:suiteOverlayForm = $null
$script:suiteOverlayClosed = $false
$suiteWindowState = @{
    Index = 0
    CurrentName = ''
    CurrentDescription = ''
    ElapsedSeconds = 0.0
    CompletedChecks = 0
    Failed = 0
    StepTotal = $totalSteps
    ExpectedChecks = $totalExpectedChecks
    EstimatedSeconds = $totalEstimatedSeconds
    Detail = 'Preparing harnesses...'
    Finished = $false
}
$script:suiteOverlayUpdateLogged = $false

function Get-SuiteRemainingEstimate([int]$CompletedSteps) {
    $sum = 0.0
    for ($i = $CompletedSteps; $i -lt $totalSteps; $i++) { $sum += [double]$selected[$i].estimatedSeconds }
    return $sum
}

function Update-SuiteOverlay {
    param([string]$Tail = '')
    if ($null -eq $script:suiteOverlayForm -or $script:suiteOverlayClosed) { return }
    try {
        $form = $script:suiteOverlayForm
        $index = [int]$suiteWindowState.Index
        $step = [math]::Min($index + 1, $totalSteps)
        $elapsed = [int][math]::Floor($suiteWindowState.ElapsedSeconds)
        $remaining = Get-SuiteRemainingEstimate $index
        $completedEstimate = 0.0
        for ($i = 0; $i -lt $index; $i++) { $completedEstimate += [double]$selected[$i].estimatedSeconds }
        $factor = 1.0
        if ($index -gt 0 -and $completedEstimate -gt 0) {
            $factor = [math]::Clamp($suiteWindowState.ElapsedSeconds / $completedEstimate, 0.65, 2.5)
        }
        $etaSeconds = if ($index -ge $totalSteps) { 0.0 } else { $remaining * $factor }
        $checksDone = [int]$suiteWindowState.CompletedChecks
        $eta = if ($index -ge $totalSteps) { 'complete' } else { Format-SuiteEta $etaSeconds }
        $title = if ($suiteWindowState.Finished) {
            if ($suiteWindowState.Failed -gt 0) { 'Basalt verification · FAILED' } else { 'Basalt verification · COMPLETE' }
        } else { 'Basalt verification · running' }
        $form.Controls['title'].Text = $title
        $form.Controls['mode'].Text = "$Mode · $Base · step $step/$totalSteps"
        $form.Controls['step'].Text = if ($index -lt $totalSteps) { "Testing $($selected[$index].name)" } else { 'Suite finished' }
        $form.Controls['description'].Text = if ($index -lt $totalSteps) { $selected[$index].description } else { 'All selected harnesses have finished.' }
        $form.Controls['progress'].Value = [math]::Min($index, $form.Controls['progress'].Maximum)
        $form.Controls['progress'].Style = [System.Windows.Forms.ProgressBarStyle]::Continuous
        $form.Controls['checks'].Text = "$checksDone/$totalExpectedChecks checks · $($suiteWindowState.Failed) failed"
        $form.Controls['eta'].Text = "Elapsed $([timespan]::FromSeconds($elapsed).ToString('mm\:ss')) · $eta"
        $form.Controls['detail'].Text = if ($Tail) { "Latest: $Tail" } else { $suiteWindowState.Detail }
        $form.Update()
    } catch {
        if (-not $script:suiteOverlayUpdateLogged) {
            Write-Host "OVERLAY_UPDATE_ERROR: $($_.Exception.Message)"
            $script:suiteOverlayUpdateLogged = $true
        }
    }
}

function New-SuiteOverlay {
    if ($NoOverlay.IsPresent -or $script:suiteOverlayClosed) { return }
    try {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace BasaltSuite {
    public static class Window {
        [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr position, int x, int y, int w, int h, uint flags);
        [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int command);
    }
}
'@
        $virtual = [System.Windows.Forms.SystemInformation]::VirtualScreen
        $primary = [System.Windows.Forms.Screen]::PrimaryScreen
        if ($Monitor -eq 'Cursor') {
            $cursorScreen = [System.Windows.Forms.Screen]::FromPoint([System.Windows.Forms.Cursor]::CurrentPosition)
            if ($null -ne $cursorScreen) { $primary = $cursorScreen }
        }
        if ($null -eq $primary) { $primary = [System.Windows.Forms.Screen]::FromBounds($virtual) }
        $primaryBounds = $primary.Bounds
        $width = [math]::Min(980, $primaryBounds.Width - 24)
        $height = 220
        $form = New-Object System.Windows.Forms.Form
        $form.Text = 'Basalt verification suite'
        $form.Size = New-Object System.Drawing.Size($width, $height)
        $form.Location = New-Object System.Drawing.Point(($primaryBounds.X + ($primaryBounds.Width - $width) / 2), ($primaryBounds.Y + 12))
        $form.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
        $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
        $form.ShowInTaskbar = $false
        $form.TopMost = $true
        $form.MinimizeBox = $false
        $form.MaximizeBox = $false
        $form.KeyPreview = $true
        $form.BackColor = [System.Drawing.Color]::FromArgb(18, 22, 31)
        $form.ForeColor = [System.Drawing.Color]::FromArgb(233, 236, 244)
        $form.Font = New-Object System.Drawing.Font('Segoe UI', 10)

        $title = New-Object System.Windows.Forms.Label
        $title.Name = 'title'; $title.Location = New-Object System.Drawing.Point(16, 9)
        $title.Size = New-Object System.Drawing.Size(520, 27)
        $title.AutoSize = $false; $title.Font = New-Object System.Drawing.Font('Segoe UI', 13, [System.Drawing.FontStyle]::Bold)
        $title.Text = 'Basalt verification · starting'; $form.Controls.Add($title)

        $modeLabel = New-Object System.Windows.Forms.Label
        $modeLabel.Name = 'mode'; $modeLabel.Location = New-Object System.Drawing.Point(540, 14)
        $modeLabel.Size = New-Object System.Drawing.Size(390, 22); $modeLabel.AutoSize = $false
        $modeLabel.ForeColor = [System.Drawing.Color]::FromArgb(152, 160, 180); $modeLabel.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
        $modeLabel.Text = "$Mode · step 1/$totalSteps"; $form.Controls.Add($modeLabel)

        $step = New-Object System.Windows.Forms.Label
        $step.Name = 'step'; $step.Location = New-Object System.Drawing.Point(16, 42)
        $step.Size = New-Object System.Drawing.Size(920, 24); $step.AutoSize = $false
        $step.Font = New-Object System.Drawing.Font('Segoe UI', 11, [System.Drawing.FontStyle]::Bold)
        $step.Text = 'Preparing first harness'; $form.Controls.Add($step)

        $description = New-Object System.Windows.Forms.Label
        $description.Name = 'description'; $description.Location = New-Object System.Drawing.Point(16, 68)
        $description.Size = New-Object System.Drawing.Size(920, 40); $description.AutoSize = $false
        $description.MaximumSize = New-Object System.Drawing.Size(920, 40)
        $description.ForeColor = [System.Drawing.Color]::FromArgb(233, 236, 244)
        $description.Text = 'Loading test descriptions'; $form.Controls.Add($description)

        $progress = New-Object System.Windows.Forms.ProgressBar
        $progress.Name = 'progress'; $progress.Location = New-Object System.Drawing.Point(16, 119)
        $progress.Size = New-Object System.Drawing.Size(590, 16); $progress.Minimum = 0; $progress.Maximum = $totalSteps
        $progress.Value = 0; $form.Controls.Add($progress)

        $checks = New-Object System.Windows.Forms.Label
        $checks.Name = 'checks'; $checks.Location = New-Object System.Drawing.Point(620, 117)
        $checks.Size = New-Object System.Drawing.Size(320, 22); $checks.AutoSize = $false
        $checks.ForeColor = [System.Drawing.Color]::FromArgb(152, 160, 180)
        $checks.Text = "0/$totalExpectedChecks checks"; $form.Controls.Add($checks)

        $eta = New-Object System.Windows.Forms.Label
        $eta.Name = 'eta'; $eta.Location = New-Object System.Drawing.Point(16, 143)
        $eta.Size = New-Object System.Drawing.Size(920, 22); $eta.AutoSize = $false
        $eta.Font = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
        $eta.ForeColor = [System.Drawing.Color]::FromArgb(77, 199, 142)
        $eta.Text = 'Elapsed 00:00'; $form.Controls.Add($eta)

        $detail = New-Object System.Windows.Forms.Label
        $detail.Name = 'detail'; $detail.Location = New-Object System.Drawing.Point(16, 168)
        $detail.Size = New-Object System.Drawing.Size(800, 36); $detail.AutoSize = $false
        $detail.MaximumSize = New-Object System.Drawing.Size(800, 36)
        $detail.ForeColor = [System.Drawing.Color]::FromArgb(152, 160, 180)
        $detail.Text = 'Each selected harness reports detailed checks in its console log.'
        $form.Controls.Add($detail)

        $close = New-Object System.Windows.Forms.Button
        $close.Name = 'close'; $close.Location = New-Object System.Drawing.Point(850, 180)
        $close.Size = New-Object System.Drawing.Size(106, 28); $close.Text = 'Close overlay'
        $close.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
        $close.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(70, 78, 94)
        $close.BackColor = [System.Drawing.Color]::FromArgb(35, 42, 56)
        $close.ForeColor = [System.Drawing.Color]::FromArgb(233, 236, 244)
        $close.Add_Click({
            param($sender, $e)
            $script:suiteOverlayClosed = $true
            if ($null -ne $script:suiteOverlayForm) { $script:suiteOverlayForm.Close(); $script:suiteOverlayForm = $null }
        })
        $form.Controls.Add($close)
        $form.add_KeyPress({
            param($sender, $e)
            if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Escape) {
                $script:suiteOverlayClosed = $true
                $sender.Close()
            }
        })
        $form.Add_Shown({
            param($sender, $e)
            if ($null -eq $sender -or $sender.Handle -eq [IntPtr]::Zero) { return }
            [BasaltSuite.Window]::ShowWindow($sender.Handle, 3)
            $flags = [uint32](0x0001 -bor 0x0002 -bor 0x0008 -bor 0x0040 -bor 0x0100)
            [BasaltSuite.Window]::SetWindowPos($sender.Handle, [IntPtr]::Zero, 0, 0, 0, 0, $flags)
        })
        $form.Show()
        $script:suiteOverlayForm = $form
        Update-SuiteOverlay
    } catch {
        Write-Host "OVERLAY_NOTE: overlay unavailable ($($_.Exception.Message)); console progress continues."
    }
}

function Get-SuiteTail([string]$Path) {
    try {
        if (-not (Test-Path -LiteralPath $Path)) { return '' }
        $lines = @(Get-Content -LiteralPath $Path -Tail 3 -ErrorAction SilentlyContinue | Where-Object { $_.Trim() })
        if ($lines.Count -eq 0) { return '' }
        $line = [string]$lines[$lines.Count - 1]
        if ($line.Length -gt 115) { $line = $line.Substring(0, 112) + '...' }
        return $line
    } catch { return '' }
}

function Get-SuiteCheckCount([string[]]$Lines) {
    foreach ($line in $Lines) {
        if ($line -match 'RESULT:\s*(\d+)\s+pass(?:ed)?\b') { return [int]$Matches[1] }
        if ($line -match 'PASSED:\s*(\d+)') { return [int]$Matches[1] }
    }
    return 0
}

function Invoke-SuiteHarness($Harness, [int]$Index) {
    $suiteWindowState.Index = $Index
    $suiteWindowState.CurrentName = [string]$Harness.name
    $suiteWindowState.CurrentDescription = [string]$Harness.description
    $suiteWindowState.Detail = 'Running; detailed checks are written to the harness log.'
    $suiteWindowState.ElapsedSeconds = 0.0
    Update-SuiteOverlay
    Write-Host "RUNNING [$($Index + 1)/$totalSteps] $($Harness.name): $($Harness.description)"

    $stdout = Join-Path $runDir "$($Harness.name).out.log"
    $stderr = Join-Path $runDir "$($Harness.name).err.log"
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $process = Start-Process -FilePath $pwsh7 -WorkingDirectory $RepoRoot `
        -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-File', $Harness.Script) `
        -RedirectStandardOutput $stdout -RedirectStandardError $stderr -NoNewWindow -PassThru
    while (-not $process.HasExited) {
        $suiteWindowState.ElapsedSeconds = $watch.Elapsed.TotalSeconds
        $tail = Get-SuiteTail $stdout
        if (-not $tail) { $tail = Get-SuiteTail $stderr }
        Update-SuiteOverlay $tail
        Start-Sleep -Milliseconds 200
        [System.Windows.Forms.Application]::DoEvents()
    }
    $process.WaitForExit()
    $watch.Stop()
    $exitCode = [int]$process.ExitCode
    $duration = [math]::Round($watch.Elapsed.TotalSeconds, 2)
    $lines = @()
    if (Test-Path $stdout) { $lines += @(Get-Content -LiteralPath $stdout -ErrorAction SilentlyContinue) }
    if (Test-Path $stderr) { $lines += @(Get-Content -LiteralPath $stderr -ErrorAction SilentlyContinue) }
    $checks = Get-SuiteCheckCount $lines
    $status = if ($exitCode -eq 0) { 'passed' } else { 'failed' }
    if ($status -ne 'passed') {
        # Redirected child logs otherwise leave CI with only a harness-level failure.
        # Surface the actual failed checks (or the tail for a crash before RESULT:).
        Write-Host "FAILED_LOG $stdout"
        $failureLines = @($lines | Where-Object { $_ -match '\bFAIL:' })
        if ($failureLines.Count -eq 0) { $failureLines = @($lines | Select-Object -Last 30) }
        foreach ($line in $failureLines) { Write-Host $line }
    }
    $record = [pscustomobject]@{
        name = [string]$Harness.name
        description = [string]$Harness.description
        status = $status
        exitCode = $exitCode
        checks = $checks
        expectedChecks = [int]$Harness.expectedChecks
        durationSeconds = $duration
        log = $stdout
        errorLog = $stderr
    }
    $script:records += $record
    if ($status -ne 'passed') { $script:failedCount++; $suiteWindowState.Failed++ }
    $suiteWindowState.CompletedChecks = [int](($records | Measure-Object -Property checks -Sum).Sum)
    $suiteWindowState.Index = $Index + 1
    $suiteWindowState.CurrentName = if ($Index + 1 -lt $totalSteps) { [string]$selected[$Index + 1].name } else { '' }
    $suiteWindowState.CurrentDescription = if ($Index + 1 -lt $totalSteps) { [string]$selected[$Index + 1].description } else { '' }
    $suiteWindowState.Detail = "Finished $status; exit=$exitCode, checks=$checks, duration=${duration}s."
    Update-SuiteOverlay
    Write-SuiteReport $(if ($failedCount -gt 0) { 'failed' } else { 'running' })
    Write-Host "DONE [$($Index + 1)/$totalSteps] $status $($Harness.name): $checks checks in ${duration}s; report=$reportPath"
}

$pwsh7 = (Get-Command pwsh).Source
foreach ($harness in $selected) {
    $harness | Add-Member -NotePropertyName Script -NotePropertyValue (Join-Path $RepoRoot "tests\$($harness.name).ps1") -Force
}
New-SuiteOverlay
Update-SuiteOverlay

for ($i = 0; $i -lt $totalSteps; $i++) {
    if ($failedCount -gt 0 -and -not $ContinueOnError.IsPresent) { $stopped = $true; break }
    Invoke-SuiteHarness $selected[$i] $i
}

if ($failedCount -gt 0 -and -not $ContinueOnError.IsPresent) {
    $status = 'failed'
} elseif ($stopped) {
    $status = 'failed'
} elseif ($failedCount -gt 0) {
    $status = 'failed'
} else {
    $status = 'passed'
}
$suiteWindowState.Finished = $true
$suiteWindowState.Index = $totalSteps
$suiteWindowState.CurrentDescription = "Suite $status; $failedCount harness(es) failed."
$suiteWindowState.Detail = "Logs and JSON report: $reportPath"
Update-SuiteOverlay
Write-SuiteReport $status
Write-Host "SUMMARY status=$status harnesses=$($records.Count)/$totalSteps checks=$($suiteWindowState.CompletedChecks)/$totalExpectedChecks failedHarnesses=$failedCount elapsed=$([math]::Round(([datetime]::Now - $started).TotalSeconds, 1))s"
Write-Host "REPORT $reportPath"
Write-Host "LOGS $runDir"

if ($null -ne $script:suiteOverlayForm -and -not $script:suiteOverlayClosed) {
    $hold = if ($status -eq 'passed') { 4 } else { 10 }
    for ($n = 0; $n -lt $hold; $n++) {
        $suiteWindowState.ElapsedSeconds = ([datetime]::Now - $started).TotalSeconds
        Update-SuiteOverlay
        Start-Sleep -Milliseconds 250
        [System.Windows.Forms.Application]::DoEvents()
    }
    $script:suiteOverlayClosed = $true
    $script:suiteOverlayForm.Close()
}
if ($null -ne $script:suiteOverlayForm -and -not $script:suiteOverlayForm.IsDisposed) {
    $script:suiteOverlayForm.Dispose()
}
exit $(if ($status -eq 'passed') { 0 } else { 1 })
