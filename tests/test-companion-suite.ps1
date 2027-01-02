# test-companion-suite.ps1 - self-test for the visible/focused suite runner.
# This is a test-harness guard, not one of the 14 canonical runtime harnesses.
# Run: pwsh -NoProfile -ExecutionPolicy Bypass -File tests\test-companion-suite.ps1

$ErrorActionPreference = 'Stop'
$RepoRoot = Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot 'suite.ps1')
Add-Type -AssemblyName System.Management.Automation

$script:pass = 0
$script:fail = 0
function Check($Condition, [string]$Name) {
    if ($Condition) { $script:pass++; Write-Host "  PASS: $Name" }
    else { $script:fail++; Write-Host "  FAIL: $Name" }
}

Write-Host 'suite runner self-test'
Write-Host ('=' * 60)
$manifest = Get-SuiteManifest $RepoRoot
$names = @(Get-SuiteHarnessNames $manifest)
$canonical = @($manifest.harnesses | Where-Object { [bool]($_.canonical -ne $false) })
Check ($names.Count -eq 14) 'manifest has exactly 14 canonical harnesses'
Check ($names.Count -eq (@($names | Sort-Object -Unique).Count)) 'manifest harness names are unique'
Check (([int](($canonical | Measure-Object -Property expectedChecks -Sum).Sum)) -eq 1392) 'manifest preserves the verified 1392-check total'
Check (([int](($canonical | Measure-Object -Property estimatedSeconds -Sum).Sum)) -eq 286) 'manifest timing baseline totals 286 seconds'
Check (@($manifest.harnesses | Where-Object { $_.canonical -eq $false }).Count -eq 1) 'the runner self-test is explicitly non-canonical'

$metadataOk = $true
foreach ($harness in @($manifest.harnesses)) {
    if ([string]::IsNullOrWhiteSpace([string]$harness.description) -or
        [int]$harness.estimatedSeconds -le 0 -or [int]$harness.expectedChecks -le 0 -or
        -not (Test-Path -LiteralPath (Join-Path $RepoRoot "tests\$($harness.name).ps1"))) {
        $metadataOk = $false
        Write-Host "  metadata problem: $($harness.name)"
    }
}
Check $metadataOk 'every harness has a real script, description, ETA, and check estimate'

$full = Resolve-SuiteSelection -RepoRoot $RepoRoot -Mode full
Check ($full.Selected.Count -eq 14) 'full mode selects all 14 harnesses'
Check ($full.Escalated -eq $false) 'an explicit full request is not mislabeled as an escalation'

$about = Resolve-SuiteSelection -RepoRoot $RepoRoot -Mode auto -ChangedFiles @('modules/about.ps1')
Check ($about.Selected -join ',' -eq 'verify-companion-fidelity,test-suspend') 'About selects exactly fidelity + suspend'
Check ($about.Escalated -eq $false) 'About does not unnecessarily escalate to full'

$tray = Resolve-SuiteSelection -RepoRoot $RepoRoot -Mode auto -ChangedFiles @('modules/tray.ps1')
Check ($tray.Selected.Count -eq 3) 'tray selects menu, About, and voice contracts'
Check (($tray.Selected -contains 'test-suspend') -and ($tray.Selected -contains 'verify-companion-voice')) 'tray selection includes suspend and voice'

$docs = Resolve-SuiteSelection -RepoRoot $RepoRoot -Mode auto -ChangedFiles @('README.md', 'AGENTS.md', 'docs/guide.md')
Check ($docs.Selected.Count -eq 0) 'documentation-only changes require no runtime harness'
Check ($docs.DocumentationOnly.Count -eq 3) 'documentation-only selection reports every documentation path'

$unknown = Resolve-SuiteSelection -RepoRoot $RepoRoot -Mode auto -ChangedFiles @('mystery.bin')
Check ($unknown.Selected.Count -eq 14) 'unknown paths conservatively escalate to full'
Check ($unknown.UnknownFiles -join ',' -eq 'mystery.bin') 'unknown path is named in the selection report'

$core = Resolve-SuiteSelection -RepoRoot $RepoRoot -Mode auto -ChangedFiles @('modules/state.ps1')
Check ($core.Selected.Count -eq 14) 'shared state changes conservatively require full coverage'

$mixed = Resolve-SuiteSelection -RepoRoot $RepoRoot -Mode auto -ChangedFiles @('README.md', 'modules/about.ps1')
Check ($mixed.Selected.Count -eq 2) 'documentation does not mask a focused code change'

$explicit = Resolve-SuiteSelection -RepoRoot $RepoRoot -Mode full -Only @('verify-companion-cost')
Check ($explicit.Selected -join ',' -eq 'verify-companion-cost') 'explicit -Only overrides mode for focused agent runs'
Check ((Resolve-SuiteSelection -RepoRoot $RepoRoot -Mode full -Only @('verify-companion-cost')).Selected.Count -eq 1) 'explicit selection is not duplicated'

$selfTestSelection = Resolve-SuiteSelection -RepoRoot $RepoRoot -Mode auto -ChangedFiles @('tests/test-companion-suite.ps1')
Check ($selfTestSelection.Selected -join ',' -eq 'test-companion-suite') 'editing the runner self-test selects only that auxiliary harness'
$fullWithAuxiliary = Resolve-SuiteSelection -RepoRoot $RepoRoot -Mode full -ChangedFiles @('tests/test-companion-suite.ps1')
Check ($fullWithAuxiliary.Selected.Count -eq 14) 'full mode never expands the canonical suite with auxiliary tests'

$badOnly = $false
try { Resolve-SuiteSelection -RepoRoot $RepoRoot -Mode focused -Only @('not-a-harness') | Out-Null }
catch { $badOnly = $_.Exception.Message -match 'Unknown harness' }
Check $badOnly 'unknown explicit harness names fail loudly'

$fixture = Join-Path $env:TEMP ('basalt-suite-git-fixture-' + $PID)
New-Item -ItemType Directory -Path $fixture -Force | Out-Null
git init -b main $fixture | Out-Null
git -C $fixture config user.email 'suite@example.invalid'
git -C $fixture config user.name 'Suite Self-test'
Set-Content -LiteralPath (Join-Path $fixture 'tracked.txt') -Value 'before'
git -C $fixture add tracked.txt
git -C $fixture commit -m 'fixture' | Out-Null
Set-Content -LiteralPath (Join-Path $fixture 'tracked.txt') -Value 'after'
Set-Content -LiteralPath (Join-Path $fixture 'untracked.txt') -Value 'new'
$fixtureChanges = @(Get-SuiteChanges $fixture 'HEAD')
Check ($fixtureChanges -contains 'tracked.txt') 'Git selection includes tracked workspace modifications'
Check ($fixtureChanges -contains 'untracked.txt') 'Git selection includes untracked workspace files'
Remove-Item -LiteralPath $fixture -Recurse -Force

Check ((Format-SuiteEta 286) -eq 'ETA ~04:46') 'full-suite ETA formatter uses minutes:seconds'
Check ((Format-SuiteEta 9) -eq 'ETA ~9s') 'short ETA formatter uses seconds'
Check ((Format-SuiteEta 4000) -eq 'ETA ~01:06:40') 'long ETA formatter includes hours'

# Parse both PowerShell files independently of executing the UI.
foreach ($file in @('tests\suite.ps1', 'tests\run-companion-suite.ps1', 'tests\test-companion-suite.ps1')) {
    $tokens = $null; $errors = $null
    [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $RepoRoot $file), [ref]$tokens, [ref]$errors) | Out-Null
    Check (@($errors).Count -eq 0) "parse zero-error: $file"
}

# End-to-end focused run: the JSON report must aggregate the child, not just print.
$runDir = Join-Path $env:TEMP ('basalt-suite-selftest-' + $PID)
New-Item -ItemType Directory -Path $runDir -Force | Out-Null
$outLog = Join-Path $runDir 'runner.out'
$errLog = Join-Path $runDir 'runner.err'
$runner = Start-Process -FilePath (Get-Command pwsh).Source -WorkingDirectory $RepoRoot `
    -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-File', (Join-Path $RepoRoot 'tests\run-companion-suite.ps1'), '-Mode', 'focused', '-Only', 'verify-companion-binder', '-NoOverlay') `
    -RedirectStandardOutput $outLog -RedirectStandardError $errLog -NoNewWindow -PassThru
Wait-Process -Id $runner.Id
$runnerExit = $runner.ExitCode
Check ($runnerExit -eq 0) 'focused runner exits zero for a passing harness'
$resultPath = @(Select-String -Path $outLog -Pattern '^REPORT (.+result\.json)$' | Select-Object -Last 1 | ForEach-Object { $_.Matches[0].Groups[1].Value })[0]
Check (Test-Path -LiteralPath $resultPath) 'runner writes a JSON result report'
$result = Get-Content -LiteralPath $resultPath -Raw | ConvertFrom-Json
Check ($result.status -eq 'passed') 'JSON report records the passing status'
Check ($result.selectedHarnesses.Count -eq 1) 'JSON report records one selected harness'
Check ($result.harnesses.Count -eq 1) 'JSON report aggregates one child record'
Check ($result.harnesses[0].name -eq 'verify-companion-binder') 'JSON report identifies the executed harness'
Check ($result.completedChecks -eq 7) 'JSON report contains the child check count'
Check ($result.expectedChecks -eq 7) 'JSON report contains the expected check total'
Check ($result.failedHarnesses.Count -eq 0) 'JSON report has no failed harnesses'
Check (Test-Path -LiteralPath $result.harnesses[0].log) 'JSON report points to the retained child log'

Write-Host ''
Write-Host ("RESULT: {0} passed, {1} failed" -f $script:pass, $script:fail)
if ($script:fail -eq 0) { Write-Host 'GREEN'; exit 0 }
exit 1
