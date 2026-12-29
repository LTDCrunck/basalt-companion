# basalt-companion module: the shared ops layer (quickwins W5, MCP-2, 2026-12-28)
# Plan: basalt-companion-quickwins-2026-12-28.md, Wave 5. Dot-sourced by
# mcp-server.ps1 ONLY (the stdio MCP server) - and by test-mcp-server.ps1 against
# stub trees. The MCP process must NEVER assume the UI/worker exist: every probe
# here degrades to null/"unknown" exactly like the dashboard's null-tolerance
# contract, and every write is atomic + mtime-retried (the three-writer reality:
# the UI's Save-State + this module + the daily snapshots).
#
# CONFORMANCE NOTES (the plan's hard rules, honoured):
#   - ZERO WinForms references, ZERO load-time side effects beyond the guarded
#     path defaults below (the disk.ps1/gateway.ps1 pattern - pre-set
#     $script:Ops* vars win, so harnesses stub the whole tree).
#   - It does NOT dot-source logging/events/state/kv/process-tree (the plan
#     limits mcp-server.ps1 to notify/cost/gateway + ops): the CLog mirror
#     (OpsLog), the events.jsonl writer (Write-OpsEvent, source='mcp'), the
#     state reader/writer, the M12-equivalent config validator and the
#     process-tree filters are MIRRORED here, self-contained.
#   - Every event this module writes carries source='mcp' (the plan's rule).
#   - House traps respected: array returns go out with the COMMA operator
#     (the 1-element unroll trap); @() wraps cmdlet output, never List<T>;
#     "$($x.Key)" interpolation; New-Object generic type names quoted.
#
# KNOWN LIMITATIONS (documented for the lead - integration notes):
#   - state.json is written by the UI from its IN-MEMORY copy: an MCP write
#     (quiet hours, scheduled start, stop marker) takes effect in a RUNNING
#     companion only at its next restart. The mtime-retry loop below protects
#     MCP from clobbering the UI mid-flight; the reverse (a later UI Save-State
#     reverting an MCP write) is inherent to the current no-reload design.
#   - The S4 remote-enable toggle is runtime-only in the UI process (no
#     persisted marker), so get_gateway reports 'down' where the UI would
#     report 'off' after a deliberate remote-off toggle.
#   - The M7 disk-confirm gate is modal-UI-only; MCP start/restart bypass it
#     (no modal channel) - doctor_summary/get_gates still report headroom.

# ---------- path defaults (guarded: pre-set $script:Ops* vars win - the harness seam) ----------
if (-not $script:OpsRepoDir)           { $script:OpsRepoDir           = Split-Path -Parent $PSScriptRoot }          # ...\companion
if (-not $script:OpsBasaltDir)         { $script:OpsBasaltDir         = Split-Path -Parent $script:OpsRepoDir }     # C:\Basalt
if (-not $script:OpsStateFile)         { $script:OpsStateFile         = Join-Path $script:OpsRepoDir 'state.json' }
if (-not $script:OpsLogFile)           { $script:OpsLogFile           = Join-Path $script:OpsRepoDir 'companion.log' }
if (-not $script:OpsConfigFile)        { $script:OpsConfigFile        = Join-Path $script:OpsBasaltDir 'basalt_config.json' }
if (-not $script:OpsEventsFile)        { $script:OpsEventsFile        = Join-Path $script:OpsRepoDir 'events.jsonl' }
if (-not $script:OpsHandoffResultFile) { $script:OpsHandoffResultFile = Join-Path $script:OpsRepoDir 'handoff-result.json' }
if (-not $script:OpsHandoffLog)        { $script:OpsHandoffLog        = Join-Path $script:OpsRepoDir 'handoff.log' }
if (-not $script:OpsHandoffPs1)        { $script:OpsHandoffPs1        = Join-Path $script:OpsRepoDir 'handoff.ps1' }
if (-not $script:OpsDoctorPs1)         { $script:OpsDoctorPs1         = Join-Path $script:OpsRepoDir 'doctor.ps1' }
if (-not $script:OpsLauncherPs1)       { $script:OpsLauncherPs1       = Join-Path $script:OpsBasaltDir 'run-basalt.ps1' }
if (-not $script:OpsAnalyticsDir)      { $script:OpsAnalyticsDir      = Join-Path $script:OpsRepoDir 'analytics' }
if (-not $script:OpsPwshExe) {
    # Audit P1 (2026-12-29): resolve from the single path-config source (sibling
    # modules\paths.ps1 + companion.config.json). A pre-set $script:OpsPwshExe
    # still wins - the harness stub seam is unchanged. Without the config
    # source the bare PATH name is the last resort (never a hard failure).
    if (-not $script:CompanionPathDefaults) {
        try { $pathsMod = Join-Path $PSScriptRoot 'paths.ps1'; if (Test-Path -LiteralPath $pathsMod) { . $pathsMod } } catch { }
    }
    if (Get-Command Get-CompanionResolvedPaths -ErrorAction SilentlyContinue) {
        try { $script:OpsPwshExe = [string](Get-CompanionResolvedPaths).PwshExe } catch { $script:OpsPwshExe = 'pwsh.exe' }
    } else { $script:OpsPwshExe = 'pwsh.exe' }
}
if (-not $script:OpsStatusUrl)         { $script:OpsStatusUrl         = 'http://127.0.0.1:8081/v1/status' }
if (-not $script:OpsStrataLaunchDir)   { $script:OpsStrataLaunchDir   = Join-Path $env:LOCALAPPDATA 'Strata\launch' }
if (-not $script:OpsPinnedChatId)      { $script:OpsPinnedChatId      = 'Qwen4-35B-A3B' }   # the model ID opencode.jsonc pins (the entry script's $PinnedChatId)
$script:OpsEventSeq        = 0
$script:OpsEventWriteCount = 0
$script:OpsLastLogErr      = [datetime]::MinValue

# ---------- tolerant field readers (the Get-SnapField pattern - never throw) ----------
function Get-OpsField($o, [string]$name) {
    if (-not $o) { return $null }
    try {
        if ($o -is [System.Collections.IDictionary]) { if ($o.Contains($name)) { return $o[$name] } return $null }
        $p = $o.PSObject.Properties[$name]
        if ($p) { return $p.Value }
        return $null
    } catch { return $null }
}
function Set-OpsStateProp($st, [string]$name, $value) {
    # the Set-StateField mirror (assign-or-add; named distinctly to stay clear of
    # the robustness harness's own Set-StateProp helper)
    if ($st.PSObject.Properties[$name]) { $st.$name = $value }
    else { $st | Add-Member -NotePropertyName $name -NotePropertyValue $value -Force }
}

# ---------- human trail (the CLog mirror - the mcp process has no logging.ps1) ----------
function OpsLog([string]$m) {
    try {
        $f = $script:OpsLogFile
        if ((Test-Path $f) -and ((Get-Item $f).Length -gt 5MB)) {
            $l3 = "$f.3"; $l2 = "$f.2"; $l1 = "$f.1"
            if (Test-Path $l3) { Remove-Item $l3 -Force -ErrorAction SilentlyContinue }
            if (Test-Path $l2) { Move-Item $l2 $l3 -Force }
            if (Test-Path $l1) { Move-Item $l1 $l2 -Force }
            Move-Item $f $l1 -Force
        }
        ("[{0}] [mcp] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m) | Add-Content -Path $f -Encoding UTF8
    } catch { }
}
function OpsLog-Throttled([string]$tag, [string]$msg) {
    # the Log-Throttled mirror (60 s per tag family - one counter, the house's own simplification)
    $now = Get-Date
    if (($now - $script:OpsLastLogErr).TotalSeconds -gt 60) { $script:OpsLastLogErr = $now; OpsLog "$tag : $msg" }
}

# ---------- events.jsonl writer (the events.ps1 shape exactly; source='mcp' ALWAYS) ----------
function Write-OpsEvent([string]$event, $detail, [string]$corr) {
    try {
        $file = $script:OpsEventsFile
        if (($script:OpsEventWriteCount = ($script:OpsEventWriteCount + 1)) % 20 -eq 0) {
            try {
                if ((Test-Path $file) -and ((Get-Item $file).Length -gt 5MB)) {
                    $e3 = "$file.3"; $e2 = "$file.2"; $e1 = "$file.1"
                    if (Test-Path $e3) { Remove-Item $e3 -Force -ErrorAction SilentlyContinue }
                    if (Test-Path $e2) { Move-Item $e2 $e3 -Force }
                    if (Test-Path $e1) { Move-Item $e1 $e2 -Force }
                    Move-Item $file $e1 -Force
                }
            } catch { }
        }
        $script:OpsEventSeq++
        $obj = [ordered]@{
            ts     = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
            seq    = $script:OpsEventSeq
            pid    = $PID
            source = 'mcp'
            event  = $event
            corr   = [string]$corr
            detail = $detail
        }
        [System.IO.File]::AppendAllText($file, ($obj | ConvertTo-Json -Depth 6 -Compress) + "`n", (New-Object System.Text.UTF8Encoding($false)))
    } catch { try { OpsLog-Throttled 'events' $_.Exception.Message } catch { } }
}

# ---------- state.json read (never throws - the null-tolerance contract) ----------
function Read-OpsState {
    try {
        if (-not (Test-Path $script:OpsStateFile)) { return $null }
        $raw = [System.IO.File]::ReadAllText($script:OpsStateFile)
        $st = $raw | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $st -or $st -isnot [System.Management.Automation.PSCustomObject]) { return $null }
        return $st
    } catch { return $null }
}
function Read-OpsConfig {
    try {
        if (-not (Test-Path $script:OpsConfigFile)) { return $null }
        $j = [System.IO.File]::ReadAllText($script:OpsConfigFile) | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $j -or $j -isnot [System.Management.Automation.PSCustomObject]) { return $null }
        return $j
    } catch { return $null }
}

# ---------- state.json write: the mtime-retry loop (MANDATORY - the three-writer reality) ----------
function Write-OpsStateFile([scriptblock]$mutate) {
    # Optimistic concurrency: read -> capture mtime+length -> mutate the PARSED copy
    # -> daily snapshot -> serialize to tmp -> re-check mtime+length -> atomic move.
    # If the file changed under the write (the UI's Save-State landed mid-flight),
    # re-read and RE-APPLY (the mutators are relative/idempotent), up to 5 attempts.
    # Never blind-Save-State's a stale in-memory copy over a newer file.
    $attempts = 5
    for ($i = 1; $i -le $attempts; $i++) {
        try {
            if (-not (Test-Path $script:OpsStateFile)) {
                return @{ ok = $false; error = "state.json missing ($($script:OpsStateFile)) - start/restart the companion first (it reseeds)" }
            }
            $fi = Get-Item $script:OpsStateFile
            $mtimeBefore = $fi.LastWriteTimeUtc; $lenBefore = $fi.Length
            $st = [System.IO.File]::ReadAllText($script:OpsStateFile) | ConvertFrom-Json
            if ($null -eq $st -or $st -isnot [System.Management.Automation.PSCustomObject]) {
                return @{ ok = $false; error = 'state.json does not parse - the companion (Load-State) keeps a .bad copy and reseeds; fix or restart first' }
            }
            & $mutate $st
            # daily snapshot BEFORE the overwrite (the Save-State mirror: one per
            # calendar day, 7 newest kept)
            try {
                $daily = "$($script:OpsStateFile).daily-$(Get-Date -Format 'yyyyMMdd')"
                if (-not (Test-Path $daily)) {
                    Copy-Item -Path $script:OpsStateFile -Destination $daily -Force
                    Get-ChildItem "$($script:OpsStateFile).daily-*" -ErrorAction SilentlyContinue |
                        Sort-Object Name -Descending | Select-Object -Skip 7 |
                        ForEach-Object { Remove-Item $_.FullName -Force }
                }
            } catch { }
            $json = $st | ConvertTo-Json -Depth 20
            $tmp = "$($script:OpsStateFile).tmp"
            [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
            $fi2 = Get-Item $script:OpsStateFile -ErrorAction SilentlyContinue
            $unchanged = ($null -eq $fi2) -or ($fi2.LastWriteTimeUtc -eq $mtimeBefore -and $fi2.Length -eq $lenBefore)
            if ($unchanged) {
                Move-Item -Force $tmp $script:OpsStateFile
                return @{ ok = $true; attempts = $i }
            }
            Remove-Item $tmp -Force -ErrorAction SilentlyContinue
            Start-Sleep -Milliseconds 150
        } catch {
            $msg = [string]$_.Exception.Message
            try { Remove-Item "$($script:OpsStateFile).tmp" -Force -ErrorAction SilentlyContinue } catch { }
            if ($i -ge $attempts) { return @{ ok = $false; error = "state write failed: $msg" } }
            Start-Sleep -Milliseconds 150
        }
    }
    return @{ ok = $false; error = "state.json changed under the write $attempts times - retry the operation" }
}

# ---------- basalt_config.json: the M12-equivalent validator + snapshot + mtime-retry write ----------
function Assert-OpsConfigShape($j) {
    # The kv.ps1 Assert-BasaltConfigShape mirror (kv.ps1 is not dot-sourced here):
    # models[] present + non-empty, unique model paths, kv string, max-context a
    # positive integer. Throws on rejection - the caller catches -> an error
    # result, and NO write + NO snapshot happens (the M12 ordering rule).
    $problems = New-Object System.Collections.Generic.List[string]
    if ($null -eq $j) { throw 'basalt_config validation: empty object' }
    if (-not $j.PSObject.Properties['models']) { $problems.Add('models[] missing') } else {
        $models = @($j.models)
        if ($models.Count -eq 0) { $problems.Add('models[] is empty') }
        $seen = @{}
        foreach ($m in $models) {
            if (-not $m.PSObject.Properties['model'] -or [string]::IsNullOrWhiteSpace([string]$m.model)) { $problems.Add('an entry has no model name'); continue }
            $key = [string]$m.model
            if ($seen.ContainsKey($key)) { $problems.Add("duplicate entry: $key") } else { $seen[$key] = $true }
            if ($m.PSObject.Properties['kv'] -and $m.kv -isnot [string]) { $problems.Add("$key : kv is not a string") }
            if ($m.PSObject.Properties['max-context']) {
                $ctxOk = $false; try { $ctxOk = ([int]$m.'max-context' -gt 0) } catch { }
                if (-not $ctxOk) { $problems.Add("$key : max-context is not a positive integer") }
            }
        }
    }
    if ($problems.Count) {
        try { Write-OpsEvent 'config.reject' @{ validator = 'Assert-OpsConfigShape'; problems = @($problems) } '' } catch { }
        throw "basalt_config validation failed: $($problems -join '; ')"
    }
}
function Copy-OpsConfigSnapshot([string]$triggerNote) {
    # The config-history.ps1 mirror (that module needs $Dir/$BasaltDir/Write-Event
    # context it does not get here): snapshot the CURRENT config BEFORE a write,
    # .trigger sidecar, keep 20, prune. SAME directory + naming as W2's module,
    # so the tray's "Config history..." window lists MCP writes too. Never throws.
    $note = [string]$triggerNote
    if ([string]::IsNullOrWhiteSpace($note)) { $note = 'unnoted' }
    try {
        $src = $script:OpsConfigFile
        if (-not (Test-Path $src)) { return $null }
        $dir = Join-Path $script:OpsRepoDir 'config-history'
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $stem = "basalt_config.$stamp"
        $dest = Join-Path $dir "$stem.json"
        $n = 1
        while (Test-Path $dest) { $n++; $dest = Join-Path $dir "$stem-$n.json" }
        [System.IO.File]::Copy($src, $dest, $true)   # byte copy - the round-trip guarantee
        try { [System.IO.File]::WriteAllText("$dest.trigger", $note, (New-Object System.Text.UTF8Encoding($false))) } catch { }
        try {
            $all = @(Get-ChildItem $dir -Filter 'basalt_config.*.json' -ErrorAction Stop |
                Sort-Object @{ Expression = 'LastWriteTime'; Descending = $true }, @{ Expression = 'Name'; Descending = $true })
            if ($all.Count -gt 20) {
                foreach ($old in @($all | Select-Object -Skip 20)) {
                    try { Remove-Item $old.FullName -Force -ErrorAction SilentlyContinue } catch { }
                    try { Remove-Item "$($old.FullName).trigger" -Force -ErrorAction SilentlyContinue } catch { }
                }
            }
        } catch { }
        try { Write-OpsEvent 'config.backup' @{ path = $dest; trigger = $note; bytes = (Get-Item $dest).Length } '' } catch { }
        return $dest
    } catch { return $null }
}
function Write-OpsConfigFile([scriptblock]$mutate, [string]$triggerNote) {
    # Same optimistic-concurrency pattern as Write-OpsStateFile for
    # basalt_config.json: read -> mutate -> Assert-OpsConfigShape -> snapshot
    # (ONCE - the exactly-one-snapshot-per-accepted-write contract) -> tmp ->
    # mtime check -> atomic move. A validation/parse rejection is TERMINAL (the
    # mutation is deterministic - re-running cannot fix a bad shape); IO
    # contention retries.
    $attempts = 5
    $snapshotted = $false
    for ($i = 1; $i -le $attempts; $i++) {
        try {
            if (-not (Test-Path $script:OpsConfigFile)) {
                return @{ ok = $false; error = "basalt_config.json missing ($($script:OpsConfigFile))" }
            }
            $fi = Get-Item $script:OpsConfigFile
            $mtimeBefore = $fi.LastWriteTimeUtc; $lenBefore = $fi.Length
            $j = [System.IO.File]::ReadAllText($script:OpsConfigFile) | ConvertFrom-Json
            if ($null -eq $j -or $j -isnot [System.Management.Automation.PSCustomObject]) {
                return @{ ok = $false; error = 'basalt_config.json does not parse' }
            }
            & $mutate $j
            Assert-OpsConfigShape $j
            if (-not $snapshotted) { $null = Copy-OpsConfigSnapshot $triggerNote; $snapshotted = $true }
            $json = $j | ConvertTo-Json -Depth 20
            $tmp = "$($script:OpsConfigFile).tmp"
            [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
            $fi2 = Get-Item $script:OpsConfigFile -ErrorAction SilentlyContinue
            $unchanged = ($null -eq $fi2) -or ($fi2.LastWriteTimeUtc -eq $mtimeBefore -and $fi2.Length -eq $lenBefore)
            if ($unchanged) {
                Move-Item -Force $tmp $script:OpsConfigFile
                return @{ ok = $true; attempts = $i }
            }
            Remove-Item $tmp -Force -ErrorAction SilentlyContinue
            Start-Sleep -Milliseconds 150
        } catch {
            $msg = [string]$_.Exception.Message
            try { Remove-Item "$($script:OpsConfigFile).tmp" -Force -ErrorAction SilentlyContinue } catch { }
            if ($msg -match 'validation failed|does not parse') { return @{ ok = $false; error = $msg } }
            if ($i -ge $attempts) { return @{ ok = $false; error = $msg } }
            Start-Sleep -Milliseconds 150
        }
    }
    return @{ ok = $false; error = "basalt_config.json changed under the write $attempts times - retry the operation" }
}

# ---------- model resolution (the models.ps1 leniency family, self-contained) ----------
function Get-OpsNormKey([string]$s) { return (($s -replace '[^A-Za-z0-9]', '').ToLower()) }
function Find-OpsModelEntry($j, [string]$spec) {
    # Resolves a model spec to a config entry: exact model path, leaf-name match
    # (extension-insensitive), or a UNIQUE normalized-stem containment (the
    # Test-BasaltEntryLoaded leniency family). $null when none; @{ ambiguous = ... }
    # when the containment matches more than one entry.
    if (-not $j -or -not $j.PSObject.Properties['models'] -or -not $spec) { return $null }
    $models = @($j.models)
    foreach ($m in $models) { if ([string]$m.model -eq $spec) { return $m } }
    $specLeaf = [System.IO.Path]::GetFileNameWithoutExtension($spec)
    foreach ($m in $models) {
        $leaf = [System.IO.Path]::GetFileNameWithoutExtension([System.IO.Path]::GetFileName([string]$m.model))
        if ($leaf -eq $specLeaf) { return $m }
    }
    $specNorm = Get-OpsNormKey $specLeaf
    if ($specNorm) {
        $cands = @()
        foreach ($m in $models) {
            $leaf = [System.IO.Path]::GetFileNameWithoutExtension([System.IO.Path]::GetFileName([string]$m.model))
            if ((Get-OpsNormKey $leaf).Contains($specNorm)) { $cands += $m }
        }
        if ($cands.Count -eq 1) { return $cands[0] }
        if ($cands.Count -gt 1) {
            return @{ ambiguous = $true; candidates = @($cands | ForEach-Object { [string]$_.model }) }
        }
    }
    return $null
}
function Get-OpsDefaultEntry($j) {
    # The Get-BasaltDefaultEntry mirror: state.lastActiveModel match, else the
    # alias holder, else the official Qwen4 pack, else $null.
    $models = @($j.models)
    if (-not $models.Count) { return $null }
    $st = Read-OpsState
    $la = [string](Get-OpsField $st 'lastActiveModel')
    $holder = [string](Get-OpsField $st 'basaltAliasHolder')
    if ($la) { foreach ($m in $models) { if ([string]$m.model -eq $la) { return $m } } }
    if ($holder) { foreach ($m in $models) { if ([string]$m.model -eq $holder) { return $m } } }
    foreach ($m in $models) { if ([string]$m.model -match 'Qwen4-35B-A3B-NVFP4\.basalt$') { return $m } }
    return $null
}
function Set-OpsDefaultOrder([string]$note) {
    # The Set-BasaltDefaultOrder mirror: move the default entry (last-active,
    # else alias holder, else the official Qwen4) to models[0] - the next start
    # preloads the model the user wants (issues #2/#5). Config-only (validated +
    # snapshotted + mtime-retried); no state write, no event. Never throws.
    try {
        $j = Read-OpsConfig
        if (-not $j) { return @{ ok = $false; error = 'basalt_config.json missing or unparseable' } }
        $models = @($j.models)
        if ($models.Count -lt 2) { return @{ ok = $true; skipped = $true } }
        $def = Get-OpsDefaultEntry $j
        if (-not $def) { return @{ ok = $true; skipped = $true } }
        $defFile = [string]$def.model
        $idx = -1
        for ($i = 0; $i -lt $models.Count; $i++) { if ([string]$models[$i].model -eq $defFile) { $idx = $i; break } }
        if ($idx -le 0) { return @{ ok = $true; alreadyFirst = $true } }
        $w = Write-OpsConfigFile {
            param($cfg)
            $ms = @($cfg.models)
            $new = New-Object 'System.Collections.Generic.List[object]'
            $new.Add($ms[$idx]) | Out-Null
            for ($i = 0; $i -lt $ms.Count; $i++) { if ($i -ne $idx) { $new.Add($ms[$i]) | Out-Null } }
            $cfg.models = $new.ToArray()
        } $note
        return $w
    } catch { return @{ ok = $false; error = [string]$_.Exception.Message } }
}

# ---------- process primitives (the process-tree.ps1 filter, self-contained) ----------
function Get-OpsServeRoots {
    # The process-tree.ps1 filter verbatim (engine-aware: Strata's owned server
    # also runs "python -m serve.server", but with "--engine strata"). Roots =
    # chain members whose PARENT is outside the chain - taskkill /T takes the
    # whole tree down (the leaves-only bug: 2026-12-08).
    try {
        $procs = Get-CimInstance Win32_Process -Filter "Name='basalt.exe' OR Name='python.exe' OR Name='pythonw.exe'" -ErrorAction SilentlyContinue
        $chain = @($procs | Where-Object {
            ($_.Name -eq 'basalt.exe' -and ($_.CommandLine -match '\sserve(\s|$)' -or $_.CommandLine -match '--serve')) -or
            ($_.Name -match '^pythonw?\.exe$' -and $_.CommandLine -match 'serve\.server' -and $_.CommandLine -notmatch '--engine\s+strata')
        })
        $ids = @($chain | ForEach-Object { $_.ProcessId })
        return @($chain | Where-Object { $ids -notcontains $_.ParentProcessId })
    } catch { return @() }
}
function Get-OpsLauncherRoots {
    # run-basalt.ps1 is a crash-guard loop: kill the serve tree alone and the
    # launcher resurrects it (3 s backoff), so "Stop" never stays stopped
    # (issue #1). Same filter process-tree.ps1 + handoff.ps1 use.
    try {
        return @(Get-CimInstance Win32_Process -Filter "Name='pwsh.exe' OR Name='powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match 'run-basalt\.ps1' })
    } catch { return @() }
}
function Get-OpsCompanionProcs {
    try {
        return @(Get-CimInstance Win32_Process -Filter "Name='pwsh.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match 'basalt-companion\.ps1' })
    } catch { return @() }
}
function Stop-OpsServeTree {
    $roots = @(Get-OpsServeRoots)
    foreach ($r in $roots) { & taskkill.exe /T /F /PID $r.ProcessId 2>$null | Out-Null }
    return $roots.Count
}
function Stop-OpsLaunchers {
    # Kill order matters (handoff.ps1's rule): the launcher loop FIRST, then the
    # serve tree - otherwise the loop resurrects Basalt mid-kill.
    $l = @(Get-OpsLauncherRoots)
    foreach ($p in $l) { & taskkill.exe /T /F /PID $p.ProcessId 2>$null | Out-Null }
    return $l.Count
}
function Start-OpsLauncher {
    # Start-Launcher minus its Set-BasaltDefaultOrder call (the ops paths reorder
    # explicitly - one snapshot per write, the W2 contract).
    if (-not (Test-Path $script:OpsLauncherPs1)) { return $false }
    try {
        Start-Process -FilePath $script:OpsPwshExe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script:OpsLauncherPs1) -WindowStyle Hidden | Out-Null
        return $true
    } catch { OpsLog-Throttled 'launcher-spawn' $_.Exception.Message; return $false }
}
function Test-OpsEngineUp {
    # port 8081 listener + a real /v1/status answer (the doctor's two-step, the
    # worker's plain Invoke-RestMethod with its 2 s timeout)
    $r = @{ portListening = $false; statusOk = $false; status = $null; error = $null }
    try {
        $r.portListening = [bool](@(Get-NetTCPConnection -State Listen -LocalPort 8081 -ErrorAction SilentlyContinue).Count -gt 0)
    } catch { }
    if ($r.portListening) {
        try { $r.status = Invoke-RestMethod $script:OpsStatusUrl -TimeoutSec 2 -ErrorAction Stop; $r.statusOk = $true }
        catch { $r.error = [string]$_.Exception.Message }
    }
    return $r
}

# ---------- events tail (interleaved writers + rotation tolerated) ----------
function Get-OpsEventsTail([int]$maxLines = 4000) {
    # The newest $maxLines parsed events.jsonl lines in FILE ORDER (oldest
    # first); malformed lines are skipped. Returns the ARRAY shape via the comma
    # operator (the 1-element unroll trap).
    $out = New-Object System.Collections.Generic.List[object]
    try {
        if (-not (Test-Path $script:OpsEventsFile)) { return , $out.ToArray() }
        $lines = @(Get-Content $script:OpsEventsFile -Tail $maxLines -ErrorAction Stop)
        foreach ($ln in $lines) {
            if (-not $ln -or -not $ln.Trim()) { continue }
            try { $o = $ln | ConvertFrom-Json -ErrorAction Stop; if ($o) { $out.Add($o) } } catch { }
        }
    } catch { }
    return , $out.ToArray()
}
function Get-OpsGateEpisodes($events) {
    # Derives the current per-gate episode state from gate.hold/gate.release
    # events (the worker's in-memory 'gates' snapshot field is unreachable from
    # this process - events.jsonl is the audit trail). File order = chronological;
    # active = the newest event for that resource is a hold.
    # EVENT-SHAPE FACT (worker.ps1, pinned by the harness): the HOLDS are
    # per-resource (detail.resource = ram|vram|disk) but the RELEASE is GLOBAL
    # ('all resource gates cleared', NO resource field) - a release without a
    # resource therefore closes EVERY gate held at that point in the file.
    $lastHold = @{}; $lastRel = @{}; $holdIdx = @{}; $relIdx = @{}
    $i = 0
    foreach ($ev in @($events)) {
        $i++
        if (-not $ev) { continue }
        $name = [string](Get-OpsField $ev 'event')
        if ($name -ne 'gate.hold' -and $name -ne 'gate.release') { continue }
        if ($name -eq 'gate.hold') {
            $res = [string](Get-OpsField (Get-OpsField $ev 'detail') 'resource')
            if (-not $res) { continue }
            $lastHold[$res] = $ev; $holdIdx[$res] = $i
        } else {
            $res = [string](Get-OpsField (Get-OpsField $ev 'detail') 'resource')
            if ($res) {
                $lastRel[$res] = $ev; $relIdx[$res] = $i
            } else {
                # the global release: it closes every gate held so far
                foreach ($k in @($holdIdx.Keys)) { $lastRel[$k] = $ev; $relIdx[$k] = $i }
            }
        }
    }
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($k in @($lastHold.Keys)) {
        $relIdxVal = -1
        if ($relIdx.ContainsKey($k)) { $relIdxVal = $relIdx[$k] }
        $out.Add([PSCustomObject]@{
            resource       = $k
            active         = [bool]($holdIdx[$k] -gt $relIdxVal)
            lastHoldAt     = [string](Get-OpsField $lastHold[$k] 'ts')
            lastReleaseAt  = $(if ($lastRel.ContainsKey($k)) { [string](Get-OpsField $lastRel[$k] 'ts') } else { $null })
            lastHoldDetail = (Get-OpsField $lastHold[$k] 'detail')
        })
    }
    return , $out.ToArray()
}

# ============================================================================
# READ verbs (the MCP-1 set) - every one degrades, never throws
# ============================================================================
function Get-OpsCompanionStatus {
    # state.json + events tail + process/port probes. The documented field set
    # (the harness pins it): ok, at, mode, modeSince, server{portListening,
    # statusOk, model, loaded, service, error}, processes{companion, launcher,
    # serveTree}, state{present, schemaVersion, lastActiveModel,
    # basaltAliasHolder, strataProfile, alertNtfy}, events{filePresent,
    # lastEvent, lastAt}, probes.
    $st = Read-OpsState
    $eng = Test-OpsEngineUp
    $comp = @(Get-OpsCompanionProcs)
    $launchers = @(Get-OpsLauncherRoots)
    $serve = @(Get-OpsServeRoots)
    $ev = Get-OpsEventsTail 50   # comma-returning: the BARE assignment already IS the array (the @(F) wrapper would make it a 1-element array-of-array)
    $statusModel = $null; $statusLoaded = $null; $statusService = $null
    if ($eng.statusOk -and $eng.status) {
        $statusModel = [string](Get-OpsField $eng.status 'model')
        $loadedRaw = Get-OpsField $eng.status 'loaded'
        if ($null -ne $loadedRaw) { $statusLoaded = [bool]$loadedRaw }
        $statusService = [string](Get-OpsField $eng.status 'service')
    }
    $alertTopic = ''
    if ($st) { $alertTopic = [string](Get-OpsField $st 'alertNtfyTopic') }
    return [ordered]@{
        ok        = $true
        at        = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        mode      = $(if ($st) { [string](Get-OpsField $st 'mode') } else { $null })
        modeSince = $(if ($st) { [string](Get-OpsField $st 'modeSince') } else { $null })
        server    = [ordered]@{
            portListening = [bool]$eng.portListening
            statusOk      = [bool]$eng.statusOk
            model         = $statusModel
            loaded        = $statusLoaded
            service       = $statusService
            error         = $eng.error
        }
        processes = [ordered]@{
            companion = [ordered]@{ up = ($comp.Count -gt 0); pids = @($comp | ForEach-Object { $_.ProcessId }) }
            launcher  = [ordered]@{ count = $launchers.Count; pids = @($launchers | ForEach-Object { $_.ProcessId }) }
            serveTree = [ordered]@{ count = $serve.Count; pids = @($serve | ForEach-Object { $_.ProcessId }) }
        }
        state     = [ordered]@{
            present           = ($null -ne $st)
            schemaVersion     = $(if ($st) { Get-OpsField $st 'schemaVersion' } else { $null })
            lastActiveModel   = $(if ($st) { [string](Get-OpsField $st 'lastActiveModel') } else { $null })
            basaltAliasHolder = $(if ($st) { [string](Get-OpsField $st 'basaltAliasHolder') } else { $null })
            strataProfile     = $(if ($st) { [string](Get-OpsField $st 'strataProfile') } else { $null })
            alertNtfy         = [bool]$alertTopic
        }
        events    = [ordered]@{
            filePresent = (Test-Path $script:OpsEventsFile)
            lastEvent   = $(if ($ev.Count -gt 0) { [string](Get-OpsField $ev[-1] 'event') } else { $null })
            lastAt      = $(if ($ev.Count -gt 0) { [string](Get-OpsField $ev[-1] 'ts') } else { $null })
        }
        probes    = 'state.json + events.jsonl tail + port 8081 + /v1/status (2 s) + process scan; every probe degrades to null'
    }
}
function Get-OpsCompanionHealth {
    # The last health.transition + burst + alert events and the per-gate episode
    # state, all derived from the events.jsonl tail (the worker's in-memory
    # health is unreachable from this process).
    $ev = Get-OpsEventsTail 2000   # comma-returning: bare assignment = the array
    $lastTransition = $null; $lastBurst = $null; $lastAlert = $null
    foreach ($e in $ev) {
        switch ([string](Get-OpsField $e 'event')) {
            'health.transition' { $lastTransition = $e }
            'health.burst'      { $lastBurst = $e }
            'alert.fire'        { $lastAlert = $e }
        }
    }
    $gates = Get-OpsGateEpisodes $ev   # comma-returning: bare assignment = the array
    return [ordered]@{
        ok             = $true
        at             = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        eventsScanned  = $ev.Count
        lastTransition = $lastTransition    # {ts, seq, detail:{from, to, why}} or $null
        lastBurst      = $lastBurst
        lastAlert      = $lastAlert
        gates          = $gates
        derivedFrom    = 'events.jsonl (the worker in-memory snapshot + the UI healthWhy are unreachable from this process)'
    }
}
function Get-OpsGateState {
    # The dedicated get_gates verb: the same per-gate derivation, focused.
    $ev = Get-OpsEventsTail 4000   # comma-returning: bare assignment = the array
    $gates = Get-OpsGateEpisodes $ev
    return [ordered]@{
        ok          = $true
        at          = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        gates       = $gates
        derivedFrom = 'gate.hold/gate.release events in events.jsonl (active = the newest event for that resource is a hold)'
    }
}
function Get-OpsModelRoster {
    # basalt_config.json entries + state.json's default/holder/last-active + the
    # engine's currently-loaded model.
    $st = Read-OpsState
    $eng = Test-OpsEngineUp
    $j = Read-OpsConfig
    $entries = @()
    $la = [string](Get-OpsField $st 'lastActiveModel')
    $holder = [string](Get-OpsField $st 'basaltAliasHolder')
    if ($j -and $j.PSObject.Properties['models']) {
        $models = @($j.models)
        for ($i = 0; $i -lt $models.Count; $i++) {
            $m = $models[$i]
            $file = [string]$m.model
            $entries += [PSCustomObject]@{
                index          = $i
                file           = $file
                name           = [System.IO.Path]::GetFileName($file)
                alias          = [string](Get-OpsField $m 'alias')
                exists         = (Test-Path (Join-Path $script:OpsBasaltDir $file))
                kv             = [string](Get-OpsField $m 'kv')
                maxContext     = (Get-OpsField $m 'max-context')
                isDefault      = ($i -eq 0)
                isAliasHolder  = [bool]($holder -and ($file -eq $holder))
                isLastActive   = [bool]($la -and ($file -eq $la))
            }
        }
    }
    $loadedModel = $null
    if ($eng.statusOk -and $eng.status) { $loadedModel = [string](Get-OpsField $eng.status 'model') }
    return [ordered]@{
        ok              = $true
        at              = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        configPresent   = ($null -ne $j)
        entries         = $entries
        defaultModel    = $(if ($entries.Count -gt 0) { $entries[0].file } else { $null })
        lastActiveModel = $(if ($la) { $la } else { $null })
        aliasHolder     = $(if ($holder) { $holder } else { $null })
        loadedModel     = $loadedModel
        serverUp        = [bool]$eng.statusOk
        pinnedChatId    = [string]$script:OpsPinnedChatId
    }
}
function Get-OpsEvents($filter, [int]$limit) {
    # get_events: filter keys (all ANDed) - source (exact), event (REGEX on the
    # event name), corr (exact), text (case-insensitive substring over the raw
    # line). Newest first (the viewer's order). limit default 50, max 500.
    if ($limit -le 0) { $limit = 50 }
    if ($limit -gt 500) { $limit = 500 }
    $scanned = Get-OpsEventsTail 4000   # comma-returning: bare assignment = the array
    $fSrc = $null; $fEv = $null; $fCorr = $null; $fText = $null
    if ($filter) {
        $fSrc = Get-OpsField $filter 'source'
        $fEv = Get-OpsField $filter 'event'
        $fCorr = Get-OpsField $filter 'corr'
        $fText = Get-OpsField $filter 'text'
    }
    $matched = New-Object System.Collections.Generic.List[object]
    foreach ($ev in $scanned) {
        if (-not $ev) { continue }
        if ($fSrc -and ([string](Get-OpsField $ev 'source')) -cne [string]$fSrc) { continue }
        if ($fEv -and (([string](Get-OpsField $ev 'event')) -notmatch [string]$fEv)) { continue }
        if ($fCorr -and ([string](Get-OpsField $ev 'corr')) -cne [string]$fCorr) { continue }
        if ($fText) {
            $raw = $null
            try { $raw = ($ev | ConvertTo-Json -Depth 6 -Compress) } catch { }
            if (-not $raw -or ($raw.IndexOf([string]$fText, [StringComparison]::OrdinalIgnoreCase) -lt 0)) { continue }
        }
        $matched.Add($ev)
    }
    $rev = New-Object System.Collections.Generic.List[object]
    for ($i = $matched.Count - 1; $i -ge 0; $i--) { $rev.Add($matched[$i]) }
    if ($rev.Count -gt $limit) {
        $trimmed = New-Object System.Collections.Generic.List[object]
        for ($i = 0; $i -lt $limit; $i++) { $trimmed.Add($rev[$i]) }
        return [ordered]@{ ok = $true; at = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'); scanned = $scanned.Count; matched = $trimmed.Count; limit = $limit; events = $trimmed.ToArray() }
    }
    return [ordered]@{ ok = $true; at = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'); scanned = $scanned.Count; matched = $rev.Count; limit = $limit; events = $rev.ToArray() }
}
function Get-OpsGatewayVerdict {
    # Runs the PURE gateway.ps1 fold (Get-GatewayStatus) with THIS process's own
    # probes - the worker's snapshot is in-memory in the UI process and
    # unreachable. backendOk is probed here (port + /v1/status).
    if (-not (Get-Command Get-GatewayStatus -ErrorAction SilentlyContinue)) {
        return [ordered]@{ ok = $false; error = 'gateway.ps1 is not dot-sourced (mcp-server.ps1 should have)' }
    }
    $eng = Test-OpsEngineUp
    $gs = Get-GatewayStatus $eng.statusOk
    $out = [ordered]@{ ok = $true; at = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'); backendOk = [bool]$eng.statusOk }
    foreach ($k in @($gs.Keys)) { $out[$k] = $gs[$k] }
    $out['note'] = 'a deliberate remote-off toggle (S4, runtime-only in the UI process) reports down here, not off'
    return $out
}
function Get-OpsCostComparison {
    # cost.ps1 pure functions (Get-CostSettings/Get-CostComparison) + today's
    # analytics-CSV power integration (the worker's Get-CostPowerAgg mirror -
    # the CSV column contract: ts=0, gpu_power_w=14, M10 columns after gap_today).
    if (-not (Get-Command Get-CostComparison -ErrorAction SilentlyContinue)) {
        return [ordered]@{ ok = $false; error = 'cost.ps1 is not dot-sourced (mcp-server.ps1 should have)' }
    }
    $st = Read-OpsState
    $set = Get-CostSettings $st
    $agg = @{ rows = 0; powerN = 0; wh = $null; coveredHours = $null; avgW = $null }
    $csvPath = $null
    try {
        $now = Get-Date
        $csvPath = Join-Path $script:OpsAnalyticsDir ("basalt-samples-" + $now.ToString('yyyyMMdd') + ".csv")
        if (Test-Path $csvPath) {
            $samples = New-Object System.Collections.Generic.List[object]
            $inv = [System.Globalization.CultureInfo]::InvariantCulture
            foreach ($ln in [System.IO.File]::ReadAllLines($csvPath)) {
                if ($ln -like 'ts,*' -or -not $ln) { continue }   # header row / blank - not data
                $c = $ln.Split(',')
                if ($c.Length -lt 15) { continue }
                $ts = $null
                try { $ts = [datetime]::ParseExact($c[0], 'yyyy-MM-dd HH:mm:ss', $inv) } catch { continue }
                $w = $null
                if ($c[14]) { try { $w = [double]$c[14] } catch { $w = $null } }
                $samples.Add([PSCustomObject]@{ tsE = [DateTimeOffset]::new($ts).ToUnixTimeSeconds(); gpuPowerW = $w })
            }
            $agg = Get-GpuEnergyFromSamples $samples.ToArray()
        }
    } catch { OpsLog-Throttled 'cost' $_.Exception.Message }
    $cmp = Get-CostComparison $set $agg
    return [ordered]@{ ok = $true; at = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'); powerSource = $csvPath; comparison = $cmp }
}
function Get-OpsHandoffResult {
    # handoff-result.json (the truth - the exit code always lies) + whether a
    # handoff is running NOW (the unclosed-episode probe of handoff.log).
    $r = [ordered]@{
        ok = $true; at = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        present = $false; result = $null; ageMinutes = $null
        running = $false; phase = ''
        note = 'the runner exit code is always 0 - this file carries the truth'
    }
    try {
        if (Test-Path $script:OpsHandoffResultFile) {
            $r.present = $true
            $j = [System.IO.File]::ReadAllText($script:OpsHandoffResultFile) | ConvertFrom-Json
            if ($j -is [System.Management.Automation.PSCustomObject]) {
                $r.result = [ordered]@{
                    ok = (Get-OpsField $j 'ok'); mode = [string](Get-OpsField $j 'mode')
                    message = [string](Get-OpsField $j 'message'); rolledBack = (Get-OpsField $j 'rolledBack')
                    direction = [string](Get-OpsField $j 'direction'); profile = [string](Get-OpsField $j 'profile')
                    base = [string](Get-OpsField $j 'base'); at = [string](Get-OpsField $j 'at')
                    milestones = @(Get-OpsField $j 'milestones')
                }
                $fi = Get-Item $script:OpsHandoffResultFile
                $r.ageMinutes = [math]::Round(((Get-Date) - $fi.LastWriteTime).TotalMinutes, 1)
            }
        }
        $run = Test-OpsHandoffRunning
        $r.running = [bool]$run.running
        $r.phase = [string]$run.phase
    } catch { $r.ok = $false; $r.error = [string]$_.Exception.Message }
    return $r
}
function Test-OpsHandoffRunning {
    # An unclosed episode in handoff.log: the newest '=== handoff' header
    # without a following FINISH line = running. Also extracts the newest
    # MILESTONE/PROGRESS phase (the Get-HoPhase mirror; the '=== handoff'
    # header is the episode boundary).
    $r = @{ running = $false; phase = '' }
    try {
        if (-not (Test-Path $script:OpsHandoffLog)) { return $r }
        $lines = @(Get-Content $script:OpsHandoffLog -Tail 120 -ErrorAction Stop)
        $inEpisode = $false; $phase = ''
        foreach ($ln in $lines) {
            if ($ln -match '=== handoff') { $inEpisode = $true; $phase = ''; continue }
            if ($ln -match 'FINISH') { $inEpisode = $false; continue }
            if ($inEpisode) {
                if ($ln -match 'MILESTONE (\S+)') { $phase = $Matches[1] }
                elseif ($ln -match 'PROGRESS\s+(.+?)\s+elapsed=') { $phase = $Matches[1] }
            }
        }
        $r.running = $inEpisode
        $r.phase = $phase
    } catch { }
    return $r
}
function Get-OpsAnalyticsRollup {
    # The companion://analytics-rollup resource: today's CSV summary (rows,
    # span, gaps, avg decode tps, GPU energy Wh via the pure integration).
    $now = Get-Date
    $file = Join-Path $script:OpsAnalyticsDir ("basalt-samples-" + $now.ToString('yyyyMMdd') + ".csv")
    $r = [ordered]@{
        ok = $true; at = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        date = $now.ToString('yyyy-MM-dd'); file = $file; present = (Test-Path $file)
        rows = 0; firstAt = $null; lastAt = $null; gaps = $null; decodeAvg = $null
        energyWh = $null; avgGpuW = $null
    }
    try {
        if (-not (Test-Path $file)) { return $r }
        $inv = [System.Globalization.CultureInfo]::InvariantCulture
        $samples = New-Object System.Collections.Generic.List[object]
        $decode = New-Object System.Collections.Generic.List[double]
        $firstTs = $null; $lastTs = $null; $gaps = $null
        foreach ($ln in [System.IO.File]::ReadAllLines($file)) {
            if ($ln -like 'ts,*' -or -not $ln) { continue }
            $c = $ln.Split(',')
            if ($c.Length -lt 15) { continue }
            $ts = $null
            try { $ts = [datetime]::ParseExact($c[0], 'yyyy-MM-dd HH:mm:ss', $inv) } catch { continue }
            $r.rows++
            if (-not $firstTs) { $firstTs = $ts }
            $lastTs = $ts
            if ($c[12]) { try { $gaps = [int][double]$c[12] } catch { } }   # gap_today = the day's cumulative counter: the last value wins
            if ($c[3]) { try { $decode.Add([double]$c[3]) } catch { } }
            $w = $null
            if ($c[14]) { try { $w = [double]$c[14] } catch { $w = $null } }
            $samples.Add([PSCustomObject]@{ tsE = [DateTimeOffset]::new($ts).ToUnixTimeSeconds(); gpuPowerW = $w })
        }
        if ($firstTs) { $r.firstAt = $firstTs.ToString('yyyy-MM-dd HH:mm:ss') }
        if ($lastTs) { $r.lastAt = $lastTs.ToString('yyyy-MM-dd HH:mm:ss') }
        $r.gaps = $gaps
        if ($decode.Count -gt 0) { $r.decodeAvg = [math]::Round(($decode | Measure-Object -Average).Average, 1) }
        if ($samples.Count -gt 0 -and (Get-Command Get-GpuEnergyFromSamples -ErrorAction SilentlyContinue)) {
            $agg = Get-GpuEnergyFromSamples $samples.ToArray()
            $r.energyWh = Get-OpsField $agg 'wh'
            $r.avgGpuW = Get-OpsField $agg 'avgW'
        }
    } catch { $r.ok = $false; $r.error = [string]$_.Exception.Message }
    return $r
}
function Get-OpsDoctorSummary {
    # Runs doctor.ps1 READ-ONLY in a child process (its exit code = health:
    # 0 healthy / 1 degraded / 2 down) and summarizes the PASS/WARN/FAIL/INFO
    # lines. The child gets -STA (doctor's WebView2 probe needs an STA
    # thread). Bounded at 4 min; a timeout kills the child and says so.
    $t0 = Get-Date
    $r = [ordered]@{
        ok = $true; at = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        exitCode = $null; health = 'unknown'; timedOut = $false
        counts = [ordered]@{ pass = 0; warn = 0; fail = 0; info = 0 }
        checks = @(); durationSeconds = $null
    }
    try {
        if (-not (Test-Path $script:OpsDoctorPs1)) { $r.ok = $false; $r.error = "doctor.ps1 missing ($($script:OpsDoctorPs1))"; return $r }
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $script:OpsPwshExe
        $psi.Arguments = "-NoProfile -STA -ExecutionPolicy Bypass -File `"$($script:OpsDoctorPs1)`""
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
        $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
        $p = [System.Diagnostics.Process]::Start($psi)
        $soTask = $p.StandardOutput.ReadToEndAsync()
        $seTask = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit(240000)) {
            $r.timedOut = $true
            try { $p.Kill() } catch { }
            try { $p.WaitForExit(5000) | Out-Null } catch { }
        }
        $stdout = [string]$soTask.Result
        $r.exitCode = $p.ExitCode
        $r.health = switch ($r.exitCode) { 0 { 'healthy' } 1 { 'degraded' } 2 { 'down' } default { 'unknown' } }
        $checks = New-Object System.Collections.Generic.List[object]
        foreach ($ln in ($stdout -split "`r?`n")) {
            if ($ln -match '^\[(PASS|WARN|FAIL|INFO)\]\s+([^:]+):\s*(.*)$') {
                $stName = $Matches[1]; $cName = $Matches[2].Trim(); $cDet = $Matches[3].Trim()
                $checks.Add([PSCustomObject]@{ status = $stName; name = $cName; detail = $cDet })
                switch ($stName) {
                    'PASS' { $r.counts.pass++ }
                    'WARN' { $r.counts.warn++ }
                    'FAIL' { $r.counts.fail++ }
                    'INFO' { $r.counts.info++ }
                }
            }
        }
        $r.checks = $checks.ToArray()
        $r.durationSeconds = [math]::Round(((Get-Date) - $t0).TotalSeconds, 1)
    } catch { $r.ok = $false; $r.error = [string]$_.Exception.Message }
    return $r
}

# ============================================================================
# WRITE verbs (the MCP-2 set) - low-frequency, idempotent, every event source='mcp'
# ============================================================================
function Get-OpsMode {
    $st = Read-OpsState
    $mode = [string](Get-OpsField $st 'mode')
    if (-not $mode) { $mode = 'basalt' }
    return $mode
}
function Invoke-OpsTriggerHandoff([string]$direction, [bool]$confirm, [string]$baseConfig, [string]$fromProfile, [switch]$leaveDown) {
    # Spawns handoff.ps1 hidden (the Start-Handoff mirror, minus the UI op
    # tracking): drain-aware BY DESIGN (the runner drains in-flight requests
    # before stopping the backend). confirm is HONOURED - without it the call
    # returns needsConfirm and touches nothing. One corr GUID per episode;
    # the stale result file is removed first (the Start-Handoff mirror) so
    # read_handoff_result never shows a stale outcome as fresh.
    $valid = @('ToStrata', 'ToBasalt', 'RestartStrata', 'SwitchProfile')
    if (-not $direction) {
        $direction = $(if ((Get-OpsMode) -eq 'strata') { 'ToBasalt' } else { 'ToStrata' })
    }
    if ($direction -notin $valid) {
        return [ordered]@{ ok = $false; error = "invalid direction '$direction' (ToStrata|ToBasalt|RestartStrata|SwitchProfile)" }
    }
    if (-not $confirm) {
        return [ordered]@{ ok = $false; needsConfirm = $true
            error = "trigger_handoff needs confirm=true (direction $direction - the drain stops the running backend; a cold Strata load can take 15-20 min)" }
    }
    if (-not (Test-Path $script:OpsHandoffPs1)) {
        return [ordered]@{ ok = $false; error = "handoff runner missing: $($script:OpsHandoffPs1)" }
    }
    $run = Test-OpsHandoffRunning
    if ($run.running) {
        return [ordered]@{ ok = $false; error = "a handoff is already running (phase: $($run.phase)) - wait for it (read_handoff_result)" }
    }
    # base config default: state.strataProfile -> %LOCALAPPDATA%\Strata\launch\<stem>.json
    if (-not $baseConfig -and ($direction -eq 'ToStrata' -or $direction -eq 'SwitchProfile')) {
        $st = Read-OpsState
        $stem = [string](Get-OpsField $st 'strataProfile')
        if (-not $stem) { $stem = 'balanced-256k' }
        $p = Join-Path $script:OpsStrataLaunchDir "$stem.json"
        if (Test-Path $p) { $baseConfig = $p }
    }
    if (-not $fromProfile -and $direction -eq 'SwitchProfile') {
        $st = Read-OpsState
        $stem = [string](Get-OpsField $st 'strataProfile')
        if (-not $stem) { $stem = 'balanced-256k' }
        $fromProfile = "$stem-handoff"
    }
    $corr = (New-Guid).ToString('N')
    Write-OpsEvent 'handoff.start' @{ direction = $direction; baseConfig = [string]$baseConfig; fromProfile = [string]$fromProfile; leaveDown = [bool]$leaveDown } $corr
    if (Test-Path $script:OpsHandoffResultFile) { Remove-Item $script:OpsHandoffResultFile -Force -ErrorAction SilentlyContinue }
    $hoArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script:OpsHandoffPs1, '-Direction', $direction)
    if ($leaveDown) { $hoArgs += '-LeaveDown' }
    if ($baseConfig) { $hoArgs += @('-BaseConfig', $baseConfig) }
    if ($fromProfile) { $hoArgs += @('-FromProfile', $fromProfile) }
    $hoArgs += @('-Corr', $corr)
    try {
        Start-Process -FilePath $script:OpsPwshExe -ArgumentList $hoArgs -WindowStyle Hidden | Out-Null
    } catch {
        return [ordered]@{ ok = $false; error = "handoff spawn failed: $($_.Exception.Message)" }
    }
    OpsLog "handoff $direction started (hidden; corr $corr$(if ($leaveDown) { '; LeaveDown' } else { '' }))"
    return [ordered]@{ ok = $true; direction = $direction; corr = $corr
        message = "handoff $direction started (hidden runner); poll read_handoff_result for the outcome - the drain can take 15-20 min cold (Strata)" }
}
function Start-OpsServer([string]$trigger, [bool]$confirm) {
    # Mode-aware like the tray's Start path. Basalt: idempotent (already up ->
    # no-op), clears the intentional-stop marker, reorders the default model to
    # models[0] (the Start-Launcher semantics), spawns the crash-guarded
    # launcher. Strata: routes through handoff ToStrata (confirm-honoured).
    try {
        $mode = Get-OpsMode
        if ($mode -eq 'strata') {
            if (-not $confirm) {
                return [ordered]@{ ok = $false; needsConfirm = $true; error = 'start_server in Strata mode routes through handoff.ps1 - retry with confirm=true' }
            }
            return (Invoke-OpsTriggerHandoff -direction 'ToStrata' -confirm $true)
        }
        $eng = Test-OpsEngineUp
        $serve = @(Get-OpsServeRoots)
        if (($serve.Count -gt 0) -or $eng.portListening) {
            return [ordered]@{ ok = $true; alreadyRunning = $true; message = 'the serve tree is already up (or starting) - nothing to do' }
        }
        # clear the intentional-stop marker (the tray's Start path does the same;
        # the UI's in-memory copy + the worker's Ctl pick it up at the next
        # companion restart - the documented limitation)
        $st = Read-OpsState
        $marker = Get-OpsField (Get-OpsField $st 'notifications') 'stoppedAtUser'
        if ($marker) {
            $null = Write-OpsStateFile {
                param($s)
                $nn = $s.PSObject.Properties['notifications']
                if ($nn -and $nn.Value) { Set-OpsStateProp $nn.Value 'stoppedAtUser' $null }
            }
        }
        $null = Set-OpsDefaultOrder 'mcp-start'   # models[0] preloads: the default model, not whatever sat first (issues #2/#5)
        if (-not (Start-OpsLauncher)) {
            return [ordered]@{ ok = $false; error = "launcher missing or spawn failed ($($script:OpsLauncherPs1))" }
        }
        Write-OpsEvent 'server.start' @{ trigger = [string]$trigger } ''
        OpsLog "server start (trigger $trigger): fresh crash-guarded launcher started"
        return [ordered]@{ ok = $true; alreadyRunning = $false
            message = 'launcher started; the default model (models[0]) preloads; engine load takes ~1-4 min' }
    } catch { return [ordered]@{ ok = $false; error = [string]$_.Exception.Message } }
}
function Stop-OpsServer([string]$trigger, [bool]$confirm) {
    # Mode-aware like the tray's Stop path. The stop-aware marker FIRST (the
    # tray's order - quickwins W1 #7), then the LAUNCHER FIRST, then the serve
    # tree (the handoff kill order - "Stop stays stopped": the crash-guard loop
    # would otherwise resurrect the tree). Strata: handoff ToBasalt -LeaveDown.
    try {
        $mode = Get-OpsMode
        if ($mode -eq 'strata') {
            if (-not $confirm) {
                return [ordered]@{ ok = $false; needsConfirm = $true; error = 'stop_server in Strata mode routes through handoff ToBasalt -LeaveDown - retry with confirm=true' }
            }
            return (Invoke-OpsTriggerHandoff -direction 'ToBasalt' -confirm $true -leaveDown)
        }
        $eng = Test-OpsEngineUp
        $launchers = @(Get-OpsLauncherRoots)
        $serve = @(Get-OpsServeRoots)
        if (($launchers.Count -eq 0) -and ($serve.Count -eq 0) -and (-not $eng.portListening)) {
            return [ordered]@{ ok = $true; alreadyStopped = $true; message = 'nothing to stop (no launcher, no serve tree, port 8081 free)' }
        }
        # the stop-aware marker (persists; the worker's Ctl mirror picks it up at
        # the next companion restart - the documented limitation)
        $stamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
        $null = Write-OpsStateFile {
            param($s)
            if (-not $s.PSObject.Properties['notifications']) {
                Set-OpsStateProp $s 'notifications' ([PSCustomObject]@{
                    quietHours      = [PSCustomObject]@{ enabled = $false; start = '22:00'; end = '08:00' }
                    gateMinHoldSec  = 30
                    gateCooldownMin = 10
                    stopAwareAlerts = $true
                    stoppedAtUser   = $null
                    scheduledStart  = $null
                })
            }
            $nn = $s.PSObject.Properties['notifications']
            if ($nn -and $nn.Value) { Set-OpsStateProp $nn.Value 'stoppedAtUser' $stamp }
        }
        $killedL = Stop-OpsLaunchers
        $killedS = Stop-OpsServeTree
        Write-OpsEvent 'server.stop' @{ trigger = [string]$trigger; killedLaunchers = $killedL; killedServeRoots = $killedS } ''
        OpsLog "server stop (trigger $trigger): killed $killedL launcher(s) + $killedS serve root(s) - it stays stopped"
        return [ordered]@{ ok = $true; alreadyStopped = $false
            message = "stopped (launcher first, then serve tree - it stays stopped); killed $killedL launcher(s) + $killedS serve root(s)" }
    } catch { return [ordered]@{ ok = $false; error = [string]$_.Exception.Message } }
}
function Restart-OpsServer([string]$trigger, [bool]$confirm) {
    # Mode-aware like the tray's Restart path. DELIBERATE DEVIATION from the
    # tray (documented): the tray restart kills ONLY the serve tree and lets
    # the live launcher's crash guard resurrect it - that assumes the launcher
    # is alive. MCP cannot assume (the plan's null-tolerance rule), so:
    # reorder default -> kill launcher FIRST, then serve tree -> start a FRESH
    # launcher. Equivalent to the tray when the launcher is alive; strictly
    # more robust when it is not. Strata: handoff RestartStrata.
    try {
        $mode = Get-OpsMode
        if ($mode -eq 'strata') {
            if (-not $confirm) {
                return [ordered]@{ ok = $false; needsConfirm = $true; error = 'restart_server in Strata mode routes through handoff RestartStrata - retry with confirm=true' }
            }
            return (Invoke-OpsTriggerHandoff -direction 'RestartStrata' -confirm $true)
        }
        # a restart means the user wants it UP: clear the stop marker if set
        $st = Read-OpsState
        $marker = Get-OpsField (Get-OpsField $st 'notifications') 'stoppedAtUser'
        if ($marker) {
            $null = Write-OpsStateFile {
                param($s)
                $nn = $s.PSObject.Properties['notifications']
                if ($nn -and $nn.Value) { Set-OpsStateProp $nn.Value 'stoppedAtUser' $null }
            }
        }
        $null = Set-OpsDefaultOrder 'mcp-restart'
        $killedL = Stop-OpsLaunchers
        $killedS = Stop-OpsServeTree
        Start-Sleep -Milliseconds 800   # courtesy: let taskkill land + the port release before the fresh launcher
        if (-not (Start-OpsLauncher)) {
            return [ordered]@{ ok = $false; error = "launcher missing or spawn failed ($($script:OpsLauncherPs1))" }
        }
        Write-OpsEvent 'server.restart' @{ trigger = [string]$trigger; killedLaunchers = $killedL; killedServeRoots = $killedS } ''
        OpsLog "server restart (trigger $trigger): killed $killedL launcher(s) + $killedS serve root(s), fresh launcher started"
        return [ordered]@{ ok = $true
            message = "restarted: fresh launcher started (killed $killedL launcher(s) + $killedS serve root(s)); engine load takes ~1-4 min" }
    } catch { return [ordered]@{ ok = $false; error = [string]$_.Exception.Message } }
}
function Set-OpsModelDefault([string]$model, [bool]$restart) {
    # Sets the default model (the entry that answers as the pinned chat ID at
    # the next start): moves it to models[0] in basalt_config.json (validated +
    # snapshotted + atomic + mtime-retried), applies the Qwen4 alias rule (the
    # Set-BasaltQwen4Alias mirror - both Qwen4 entries ALWAYS carry explicit
    # aliases; the holder answers as $PinnedChatId) and updates state.json
    # (lastActiveModel + the holder). restart=$true also restarts the server.
    # Idempotent (already-first is reported, still recorded as last-active).
    try {
        if ([string]::IsNullOrWhiteSpace([string]$model)) { return [ordered]@{ ok = $false; error = 'set_model_default needs a model (a models[] path, leaf name or unique stem)' } }
        $j = Read-OpsConfig
        if (-not $j) { return [ordered]@{ ok = $false; error = 'basalt_config.json missing or unparseable' } }
        $entry = Find-OpsModelEntry $j $model
        if ($null -eq $entry) { return [ordered]@{ ok = $false; error = "no config entry matches '$model' (list_models shows the entries)" } }
        if ($entry.ambiguous) {
            return [ordered]@{ ok = $false; error = "the spec '$model' is ambiguous ($($entry.candidates.Count) matches): $($entry.candidates -join ', ')" }
        }
        $file = [string]$entry.model
        $isQ4Official = [bool]($file -match 'Qwen4-35B-A3B-NVFP4\.basalt$')
        $isQ4Abil = [bool]($file -match 'abliterated.*\.basalt$')
        $isQ4 = ($isQ4Official -or $isQ4Abil)
        $st = Read-OpsState
        $holderFrom = [string](Get-OpsField $st 'basaltAliasHolder')
        $holderTo = $holderFrom
        if ($isQ4Abil) { $holderTo = $file }
        elseif ($isQ4Official) { $holderTo = '' }
        $models0 = @($j.models)
        $alreadyFirst = ($models0.Count -gt 0 -and [string]$models0[0].model -eq $file)
        # 1) the config write (reorder + the Qwen4 alias rule)
        $w = Write-OpsConfigFile {
            param($cfg)
            $ms = @($cfg.models)
            $idx = -1
            for ($i = 0; $i -lt $ms.Count; $i++) { if ([string]$ms[$i].model -eq $file) { $idx = $i; break } }
            if ($idx -gt 0) {
                $new = New-Object 'System.Collections.Generic.List[object]'
                $new.Add($ms[$idx]) | Out-Null
                for ($i = 0; $i -lt $ms.Count; $i++) { if ($i -ne $idx) { $new.Add($ms[$i]) | Out-Null } }
                $cfg.models = $new.ToArray()
            }
            if ($isQ4) {
                # the Set-BasaltQwen4Alias mirror: both Qwen4 entries ALWAYS carry
                # explicit aliases (the server refuses two entries answering as one
                # name); the holder answers as $PinnedChatId, the other suffixed.
                foreach ($m in @($cfg.models)) {
                    $m.PSObject.Properties.Remove('alias')
                    $mOff = ($m.model -match 'Qwen4-35B-A3B-NVFP4\.basalt$')
                    $mAbil = ($m.model -match 'abliterated.*\.basalt$')
                    if (-not ($mOff -or $mAbil)) { continue }
                    if ($holderTo) {
                        # the Set-BasaltQwen4Alias mirror: the abliterated holder answers AS the
                        # pinned id (NOT with its path - the live config proves the shape)
                        if ($mAbil) { $m | Add-Member -NotePropertyName alias -NotePropertyValue $script:OpsPinnedChatId }
                        else { $m | Add-Member -NotePropertyName alias -NotePropertyValue "$($script:OpsPinnedChatId) official" }
                    } else {
                        if ($mOff) { $m | Add-Member -NotePropertyName alias -NotePropertyValue $script:OpsPinnedChatId }
                        else { $m | Add-Member -NotePropertyName alias -NotePropertyValue "$($script:OpsPinnedChatId) abliterated" }
                    }
                }
            }
        } 'mcp-model-default'
        if (-not $w.ok) { return $w }
        # 2) the state write (last-active + the holder when the Qwen4 rule applied)
        $ws = Write-OpsStateFile {
            param($s)
            Set-OpsStateProp $s 'lastActiveModel' $file
            if ($isQ4) { Set-OpsStateProp $s 'basaltAliasHolder' $holderTo }
        }
        if (-not $ws.ok) {
            return [ordered]@{ ok = $false; error = "the config was written but state.json was not: $($ws.error) - retry set_model_default" }
        }
        Write-OpsEvent 'model.switch' @{ via = 'mcp'; to = $file; holderFrom = $holderFrom; holderTo = $holderTo; alreadyFirst = [bool]$alreadyFirst; restart = [bool]$restart } ''
        OpsLog "model default -> $file (alias holder: $(if ($isQ4) { $(if ($holderTo) { $holderTo } else { '(official)' }) } else { '(unchanged)' }))"
        $result = [ordered]@{ ok = $true; model = $file; alreadyFirst = [bool]$alreadyFirst
            aliasHolder = $(if ($isQ4) { $holderTo } else { $holderFrom })
            configWritten = $true; stateWritten = $true }
        if ($restart) {
            $result.restart = (Restart-OpsServer -trigger 'mcp-model-default' -confirm $true)
        }
        return $result
    } catch { return [ordered]@{ ok = $false; error = [string]$_.Exception.Message } }
}
function Set-OpsQuietHours([bool]$enabled, [string]$start, [string]$end) {
    # Sets notifications.quietHours in state.json (the tray's settings form
    # writes the same block). Times are HH:MM (Parse-NotifyTime validates; the
    # midnight wrap is allowed - Test-QuietNow owns the window semantics).
    # Unspecified times keep the current values. LIMITATION (documented): the
    # running companion reads its in-memory copy - this takes effect at its
    # next restart.
    try {
        $newStart = $null; $newEnd = $null
        if ($start) {
            $ts = Parse-NotifyTime $start
            if (-not $ts) { return [ordered]@{ ok = $false; error = "invalid start '$start' (want HH:MM, 24h)" } }
            $newStart = $ts.ToString('hh\:mm', [System.Globalization.CultureInfo]::InvariantCulture)
        }
        if ($end) {
            $ts = Parse-NotifyTime $end
            if (-not $ts) { return [ordered]@{ ok = $false; error = "invalid end '$end' (want HH:MM, 24h)" } }
            $newEnd = $ts.ToString('hh\:mm', [System.Globalization.CultureInfo]::InvariantCulture)
        }
        $w = Write-OpsStateFile {
            param($s)
            if (-not $s.PSObject.Properties['notifications']) {
                Set-OpsStateProp $s 'notifications' ([PSCustomObject]@{
                    quietHours      = [PSCustomObject]@{ enabled = $false; start = '22:00'; end = '08:00' }
                    gateMinHoldSec  = 30
                    gateCooldownMin = 10
                    stopAwareAlerts = $true
                    stoppedAtUser   = $null
                    scheduledStart  = $null
                })
            }
            $nn = $s.PSObject.Properties['notifications']
            if ($nn -and $nn.Value) {
                $n = $nn.Value
                if (-not $n.PSObject.Properties['quietHours']) {
                    Set-OpsStateProp $n 'quietHours' ([PSCustomObject]@{ enabled = $false; start = '22:00'; end = '08:00' })
                }
                $qh = $n.quietHours
                $curS = '22:00'; $curE = '08:00'
                if ($qh -and $qh -isnot [string]) {
                    $ps = $qh.PSObject.Properties['start']; if ($ps -and $ps.Value) { $curS = [string]$ps.Value }
                    $pe = $qh.PSObject.Properties['end']; if ($pe -and $pe.Value) { $curE = [string]$pe.Value }
                }
                $finS = $(if ($newStart) { $newStart } else { $curS })
                $finE = $(if ($newEnd) { $newEnd } else { $curE })
                Set-OpsStateProp $n 'quietHours' ([PSCustomObject]@{ enabled = $enabled; start = $finS; end = $finE })
            }
        }
        if (-not $w.ok) { return $w }
        $pol = Get-NotifyPolicy (Read-OpsState)
        Write-OpsEvent 'notify.quiet' @{ enabled = $enabled; start = $pol.quietStart; end = $pol.quietEnd; trigger = 'mcp' } ''
        OpsLog "quiet hours -> $(if ($enabled) { "on ($($pol.quietStart)-$($pol.quietEnd))" } else { 'off' })"
        return [ordered]@{ ok = $true; quietHours = [ordered]@{ enabled = $enabled; start = $pol.quietStart; end = $pol.quietEnd }
            note = 'the running companion picks this up at its next restart (its in-memory copy is the live source until then)' }
    } catch { return [ordered]@{ ok = $false; error = [string]$_.Exception.Message } }
}
function Set-OpsScheduleStart([string]$date, [string]$time) {
    # Sets notifications.scheduledStart {date,time} (the tray's schedule
    # dialog writes the same block): a ONE-SHOT start the companion poll tick
    # fires when the clock passes (date-latched). A past time fires on the
    # next tick. Same in-memory limitation as set_quiet_hours.
    try {
        if (-not $date -or -not $time) { return [ordered]@{ ok = $false; error = 'schedule_start needs date (yyyy-MM-dd) and time (HH:MM)' } }
        $inv = [System.Globalization.CultureInfo]::InvariantCulture
        $dOk = [datetime]::MinValue
        if (-not [datetime]::TryParseExact($date, 'yyyy-MM-dd', $inv, [System.Globalization.DateTimeStyles]::None, [ref]$dOk)) {
            return [ordered]@{ ok = $false; error = "invalid date '$date' (want yyyy-MM-dd)" }
        }
        $ts = Parse-NotifyTime $time
        if (-not $ts) { return [ordered]@{ ok = $false; error = "invalid time '$time' (want HH:MM, 24h)" } }
        $timeNorm = $ts.ToString('hh\:mm', $inv)
        $w = Write-OpsStateFile {
            param($s)
            if (-not $s.PSObject.Properties['notifications']) {
                Set-OpsStateProp $s 'notifications' ([PSCustomObject]@{
                    quietHours      = [PSCustomObject]@{ enabled = $false; start = '22:00'; end = '08:00' }
                    gateMinHoldSec  = 30
                    gateCooldownMin = 10
                    stopAwareAlerts = $true
                    stoppedAtUser   = $null
                    scheduledStart  = $null
                })
            }
            $nn = $s.PSObject.Properties['notifications']
            if ($nn -and $nn.Value) {
                Set-OpsStateProp $nn.Value 'scheduledStart' ([PSCustomObject]@{ date = $date; time = $timeNorm })
            }
        }
        if (-not $w.ok) { return $w }
        Write-OpsEvent 'server.scheduled' @{ date = $date; time = $timeNorm; trigger = 'mcp' } ''
        OpsLog "scheduled start -> $date $timeNorm (one-shot)"
        return [ordered]@{ ok = $true; scheduled = [ordered]@{ date = $date; time = $timeNorm }
            note = 'one-shot: the companion poll tick fires it when the clock passes (same in-memory limitation as set_quiet_hours)' }
    } catch { return [ordered]@{ ok = $false; error = [string]$_.Exception.Message } }
}
