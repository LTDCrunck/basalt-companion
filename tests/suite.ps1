# suite.ps1 - data and pure selection helpers for run-companion-suite.ps1.
# Dot-sourced by the runner and by test-companion-suite.ps1. No UI or process I/O
# happens here beyond reading Git change lists.

$script:SuiteManifestCache = @{}

function Get-SuiteManifest([string]$RepoRoot) {
    $root = (Resolve-Path $RepoRoot).Path
    $key = $root.ToLowerInvariant()
    if (-not $script:SuiteManifestCache.ContainsKey($key)) {
        $path = Join-Path $root 'tests\suite.manifest.json'
        $script:SuiteManifestCache[$key] = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    }
    return $script:SuiteManifestCache[$key]
}

function Get-SuiteHarnessNames($Manifest) {
    return @($Manifest.harnesses | Where-Object { [bool]($_.canonical -ne $false) } | ForEach-Object { [string]$_.name })
}

function Get-SuiteSelectableHarnessNames($Manifest) {
    return @($Manifest.harnesses | ForEach-Object { [string]$_.name })
}

function Test-SuitePathPattern([string]$Path, [string]$Pattern) {
    $relative = $Path.Replace('\', '/')
    $pattern = $Pattern.Replace('\\', '/')
    if ($pattern.EndsWith('/')) {
        return $relative.StartsWith($pattern, [System.StringComparison]::OrdinalIgnoreCase)
    }
    if ($pattern.Contains('*') -or $pattern.Contains('?')) {
        return $relative -like $pattern
    }
    return $relative -eq $pattern
}

function Get-SuiteChanges([string]$RepoRoot, [string]$Base = 'HEAD') {
    $root = (Resolve-Path $RepoRoot).Path
    $committed = @(git -C $root diff --name-only "$Base...HEAD" -- 2>$null)
    if ($LASTEXITCODE -ne 0) {
        throw "Cannot compare against Git base '$Base'. Use -Mode full or a valid -Base."
    }
    $untracked = @(git -C $root ls-files --others --exclude-standard -- 2>$null)
    if ($LASTEXITCODE -ne 0) { throw 'Cannot enumerate untracked workspace files.' }
    return @($committed + $untracked | Sort-Object -Unique)
}

function Resolve-SuiteSelection {
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [ValidateSet('auto', 'focused', 'full')][string]$Mode = 'auto',
        [string[]]$Only = @(),
        [string]$Base = 'HEAD',
        [string[]]$ChangedFiles = @()
    )

    $root = (Resolve-Path $RepoRoot).Path
    $manifest = Get-SuiteManifest $root
    $names = @(Get-SuiteHarnessNames $manifest)
    $selectableNames = @(Get-SuiteSelectableHarnessNames $manifest)
    $changed = @()
    $unknown = @()
    $docs = @()
    $matched = @()
    $reasons = @()
    $escalated = $false
    $selected = @()

    foreach ($name in $Only) {
        if ($selectableNames -notcontains $name) {
            throw "Unknown harness '$name'. Valid names: $($selectableNames -join ', ')"
        }
        if ($selected -notcontains $name) { $selected += $name }
    }

    if ($Only.Count -gt 0) {
        $reasons += "Explicit -Only target(s): $($Only -join ', ')"
    }
    elseif ($Mode -eq 'full') {
        $selected = @($names)
        $reasons += 'Full suite requested; all 14 canonical harnesses are selected.'
    }
    else {
        $changed = if ($ChangedFiles.Count -gt 0) { @($ChangedFiles) } else { @(Get-SuiteChanges $root $Base) }
        foreach ($path in $changed) {
            $maps = @()
            $isKnown = $false
            $isDocumentation = $false
            foreach ($mapping in @($manifest.mappings)) {
                $isMatch = $false
                foreach ($pattern in @($mapping.paths)) {
                    if (Test-SuitePathPattern $path ([string]$pattern)) { $isMatch = $true; break }
                }
                if (-not $isMatch) { continue }
                $isKnown = $true
                $targets = @($mapping.harnesses)
                $fromPath = [bool]($mapping.PSObject.Properties['harnessesFromPath'] -and $mapping.harnessesFromPath)
                if ($targets.Count -eq 0 -and -not $fromPath) {
                    if ($docs -notcontains $path) { $docs += $path }
                    $isDocumentation = $true
                }
                else {
                    $maps += $mapping
                }
                if ($reasons -notcontains [string]$mapping.reason) { $reasons += [string]$mapping.reason }
            }
            if (-not $isKnown -and $unknown -notcontains $path) { $unknown += $path }
            if ($matched -notcontains $path) { $matched += $path }

            foreach ($mapping in $maps) {
                $targets = @($mapping.harnesses)
                if ($mapping.PSObject.Properties['harnessesFromPath'] -and $mapping.harnessesFromPath) {
                    $leaf = Split-Path $path -Leaf
                    $targets = @($selectableNames | Where-Object { $leaf -eq "$_.ps1" })
                }
                if ($targets -contains '*') {
                    $escalated = $true
                    foreach ($name in $names) { if ($selected -notcontains $name) { $selected += $name } }
                }
                else {
                    foreach ($name in $targets) {
                        if ($selectableNames -notcontains $name) { throw "Manifest references unknown harness '$name'." }
                        if ($selected -notcontains $name) { $selected += $name }
                    }
                }
            }
        }

        if ($unknown.Count -gt 0) {
            $selected = @($names)
            $escalated = $true
            $reasons += "Unmapped path(s) require conservative full coverage: $($unknown -join ', ')"
        }
        elseif ($matched.Count -eq 0) {
            $selected = @()
            $reasons += if ($changed.Count -eq 0) {
                'No workspace changes; nothing requires a runtime harness.'
            } else {
                'Documentation-only change; no runtime harness is required.'
            }
        }
    }

    return [pscustomobject]@{
        Mode              = $Mode
        Base              = $Base
        Selected          = @($selected)
        ChangedFiles      = @($changed)
        MatchedFiles      = @($matched)
        DocumentationOnly = @($docs)
        UnknownFiles      = @($unknown)
        Escalated         = [bool]$escalated
        Reason            = ($reasons -join ' | ')
    }
}

function Format-SuiteEta([double]$Seconds) {
    if ([double]::IsInfinity($Seconds) -or $Seconds -lt 0) { return 'ETA --' }
    $whole = [int][math]::Round($Seconds)
    if ($whole -lt 60) { return "ETA ~${whole}s" }
    return 'ETA ~' + [timespan]::FromSeconds($whole).ToString($whole -ge 3600 ? 'hh\:mm\:ss' : 'mm\:ss')
}
