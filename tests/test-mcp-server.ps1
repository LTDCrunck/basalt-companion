# test-mcp-server.ps1 - headless harness for the quickwins W5 companion MCP stdio
# ops layer (plan basalt-companion-quickwins-2026-12-28.md, Wave 5, 2026-12-28).
# Pins, per the plan's Wave 5 acceptance + the task brief:
#   A) the child-process protocol (mcp-server.ps1 spawned with stdin/stdout
#      pipes, driven JSON-RPC headless): the initialize handshake; the
#      notification silence (notifications/initialized never produces a line);
#      tools/list carries every documented tool name; tools/call
#      companion_status returns parseable JSON with the documented fields;
#      get_events with a filter returns ONLY matching lines; resources/list +
#      resources/read state.json return the LIVE file contents; an unknown
#      tool returns a JSON-RPC error object AND the process survives; an
#      unknown method / a garbage line likewise; a batch gets one answer per
#      request; stdin EOF exits the process cleanly (code 0); EVERY stdout
#      line of the whole session parses as JSON (the framing rule - no
#      pretty-printing, no stray output).
#   B) doctor_summary live (the child-in-child doctor run): exit code + health
#      + counts present.
#   C) the ops layer IN-PROCESS against a stub tree (the write verbs that
#      would disturb the live engine are pinned with the house's stub-the-
#      function pattern): the read verbs degrade + carry the documented field
#      contract; the event filter semantics (source/event-regex/corr/text/
#      limit, newest first); the gate-episode derivation; the handoff
#      running/phase probe; set_quiet_hours + schedule_start (valid/garbage/
#      partial); set_model_default (reorder + the Qwen4 alias rule + the
#      state update + ambiguity + no-match + already-first); the MANDATORY
#      mtime-retry loop (a UI write landing mid-flight survives AND the
#      mutation re-applies on the newer content); the M12-equivalent config
#      rejection (no write, no snapshot); trigger_handoff (the confirm gate,
#      the invalid direction, the already-running refusal, the spawn args +
#      the corr event + the stale-result removal); the start/stop/restart
#      verbs (kill order launcher-FIRST, the stop marker, idempotency, the
#      Strata routing through handoff); the Write-OpsEvent shape
#      (source='mcp' + the events.jsonl line shape); the analytics rollup +
#      the cost comparison fixtures.
# Run:  pwsh -NoProfile -ExecutionPolicy Bypass -File <repo>\test-mcp-server.ps1
# Exit: 0 = all green, 1 = at least one failure (test artifacts kept).
$ErrorActionPreference = 'Stop'

# CI-portable: prefer this script's own repo root; fall back to the fixed path.
$RepoDir = $PSScriptRoot
if (-not (Test-Path (Join-Path $RepoDir 'modules\ops.ps1'))) {
    # three-step root resolution: own directory -> parent (tests\) -> production path
    $parent = Split-Path $PSScriptRoot -Parent
    if ($parent -and (Test-Path (Join-Path $parent 'modules\ops.ps1'))) { $RepoDir = $parent }
    elseif (Test-Path 'C:\Basalt\companion\modules\ops.ps1') { $RepoDir = 'C:\Basalt\companion' }
}
$ModDir = Join-Path $RepoDir 'modules'
$McpServerPs1 = Join-Path $RepoDir 'mcp-server.ps1'
$pwsh7 = 'C:\Program Files\PowerShell\7\pwsh.exe'
if (-not (Test-Path $pwsh7)) { $pwsh7 = (Get-Command pwsh -ErrorAction SilentlyContinue).Source }

$TestRoot = Join-Path $env:TEMP ('basalt-mcp-verify-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + $PID)
New-Item -ItemType Directory -Path $TestRoot -Force | Out-Null

$script:harnessPass = 0; $script:harnessFail = 0
function Check([bool]$cond, [string]$name) {
    if ($cond) { $script:harnessPass++; Write-Host "  PASS: $name" }
    else       { $script:harnessFail++; Write-Host "  FAIL: $name" }
}

# ============================================================================
Write-Host ''
Write-Host 'Section A: the child-process JSON-RPC protocol (mcp-server.ps1)'

if (-not (Test-Path $McpServerPs1)) {
    Check $false "mcp-server.ps1 exists ($McpServerPs1)"
    Write-Host 'RESULT: (aborted - the server script is missing)'
    exit 1
}

# ---------- spawn the server (stdin/stdout/stderr pipes; UTF-8 both ways) ----------
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = $pwsh7
$psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$McpServerPs1`""
$psi.UseShellExecute = $false
$psi.RedirectStandardInput = $true
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $true
$psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
# BOM-FREE input: a UTF-8 BOM preamble on the first line would corrupt the
# initialize request (the server's Console.InputEncoding is BOM-free UTF-8 too)
$psi.StandardInputEncoding = New-Object System.Text.UTF8Encoding($false)
$proc = [System.Diagnostics.Process]::Start($psi)
$seTask = $proc.StandardError.ReadToEndAsync()   # drained continuously - a full stderr pipe would block the child

# ---------- the request/response helpers (every stdout line is purity-checked) ----------
$script:StdoutLines = 0; $script:StdoutUnparsed = 0
function Send-McpLine([string]$json) {
    $proc.StandardInput.WriteLine($json)
    $proc.StandardInput.Flush()
}
function Read-McpResponse([int]$timeoutMs = 60000) {
    # ONE line from stdout, parsed. Returns the parsed object; $null on EOF/timeout.
    $task = $proc.StandardOutput.ReadLineAsync()
    if (-not $task.Wait($timeoutMs)) { return 'TIMEOUT' }
    $line = $task.Result
    if ($null -eq $line) { return $null }   # EOF - the child exited (or died)
    $script:StdoutLines++
    $o = $null
    try { $o = $line | ConvertFrom-Json -ErrorAction Stop } catch { $script:StdoutUnparsed++ }
    return $o
}
function Read-McpRawLines([int]$count, [int]$timeoutMs = 60000) {
    # Reads $count raw lines (for the batch check) - purity-checked too.
    $out = @()
    for ($i = 0; $i -lt $count; $i++) {
        $task = $proc.StandardOutput.ReadLineAsync()
        if (-not $task.Wait($timeoutMs)) { $out += 'TIMEOUT'; continue }
        $line = $task.Result
        if ($null -eq $line) { $out += $null; continue }
        $script:StdoutLines++
        $o = $null
        try { $o = $line | ConvertFrom-Json -ErrorAction Stop } catch { $script:StdoutUnparsed++; $out += $line; continue }
        $out += $o
    }
    return $out
}

try {
    Check (-not $proc.HasExited) 'the server child spawned and is alive'

    # A1: the initialize handshake - protocolVersion echo + capabilities + serverInfo
    Send-McpLine '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"test-mcp-server","version":"1.0"}}}'
    $r = Read-McpResponse
    Check (($r -isnot [string]) -and ($r.id -eq 1) -and ($null -ne $r.result)) 'initialize answers with a result for its id'
    Check ($r.result.protocolVersion -eq '2025-06-18') 'initialize echoes the client protocolVersion'
    Check ($null -ne $r.result.capabilities.tools -and $null -ne $r.result.capabilities.resources) 'initialize advertises the tools + resources capabilities'
    Check ($r.result.serverInfo.name -eq 'basalt-companion') 'serverInfo names basalt-companion'

    # A2: the notification silence - notifications/initialized must NOT produce a
    # line; the NEXT line read must be the tools/list answer.
    Send-McpLine '{"jsonrpc":"2.0","method":"notifications/initialized"}'
    Send-McpLine '{"jsonrpc":"2.0","id":2,"method":"tools/list"}'
    $r = Read-McpResponse
    Check (($r -isnot [string]) -and ($r.id -eq 2) -and ($null -ne $r.result.tools)) 'the notification produced NO response line (the next line is the tools/list answer)'

    # A3: tools/list carries every documented tool name (the plan's two sets)
    $toolNames = @($r.result.tools | ForEach-Object { [string]$_.name })
    $documented = @(
        'companion_status', 'companion_health', 'list_models', 'get_events', 'get_gates',
        'get_gateway', 'read_handoff_result', 'get_cost', 'doctor_summary',
        'start_server', 'stop_server', 'restart_server', 'set_model_default',
        'set_quiet_hours', 'schedule_start', 'trigger_handoff'
    )
    $missing = @($documented | Where-Object { $toolNames -notcontains $_ })
    Check ($missing.Count -eq 0) "tools/list carries all 16 documented tools$(if ($missing.Count) { " (missing: $($missing -join ', '))" })"
    Check ($toolNames.Count -eq $documented.Count) "tools/list carries exactly the documented set (got $($toolNames.Count))"
    $noDesc = @($r.result.tools | Where-Object { -not $_.description -or -not $_.inputSchema })
    Check ($noDesc.Count -eq 0) 'every tool carries a description + an inputSchema'

    # A4: tools/call companion_status -> parseable JSON with the documented fields
    Send-McpLine '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"companion_status","arguments":{}}}'
    $r = Read-McpResponse 120000
    Check (($r -isnot [string]) -and ($r.id -eq 3) -and ($r.result.isError -eq $false)) 'companion_status answers without isError'
    $statusJson = $null
    try { $statusJson = $r.result.content[0].text | ConvertFrom-Json -ErrorAction Stop } catch { }
    Check ($null -ne $statusJson) 'companion_status content[0].text is parseable JSON'
    if ($statusJson) {
        $missingFields = @()
        foreach ($f in @('ok', 'at', 'mode', 'modeSince')) { if ($null -eq $statusJson.PSObject.Properties[$f]) { $missingFields += $f } }
        foreach ($f in @('portListening', 'statusOk')) { if ($null -eq $statusJson.server.PSObject.Properties[$f]) { $missingFields += "server.$f" } }
        foreach ($f in @('companion', 'launcher', 'serveTree')) { if ($null -eq $statusJson.processes.PSObject.Properties[$f]) { $missingFields += "processes.$f" } }
        foreach ($f in @('up')) { if ($null -eq $statusJson.processes.companion.PSObject.Properties[$f]) { $missingFields += 'processes.companion.up' } }
        foreach ($f in @('count')) { if ($null -eq $statusJson.processes.launcher.PSObject.Properties[$f]) { $missingFields += "processes.launcher.$f" } }
        foreach ($f in @('present', 'schemaVersion')) { if ($null -eq $statusJson.state.PSObject.Properties[$f]) { $missingFields += "state.$f" } }
        foreach ($f in @('filePresent')) { if ($null -eq $statusJson.events.PSObject.Properties[$f]) { $missingFields += "events.$f" } }
        Check ($missingFields.Count -eq 0) "companion_status carries the documented field contract$(if ($missingFields.Count) { " (missing: $($missingFields -join ', '))" })"
        if (Test-Path (Join-Path $RepoDir 'state.json')) {
            Check ($statusJson.mode -eq 'basalt' -or $statusJson.mode -eq 'strata') "mode reads from state.json ($($statusJson.mode))"
        } else {
            # Clean CI checkouts have no runtime state; the documented contract is
            # null-tolerance, not an accidental empty parse.
            Check ($null -eq $statusJson.mode -and $statusJson.state.present -eq $false) 'a clean checkout with no state.json degrades to null mode / present=false'
        }
    }

    # A5: get_events with filters returns ONLY matching lines (+ the limit).
    # A clean checkout has no events.jsonl and must return an empty list.
    $eventsPresent = Test-Path (Join-Path $RepoDir 'events.jsonl')
    Send-McpLine '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"get_events","arguments":{"filter":{"source":"ui"},"limit":500}}}'
    $r = Read-McpResponse 120000
    $evJson = $null
    try { $evJson = $r.result.content[0].text | ConvertFrom-Json -ErrorAction Stop } catch { }
    if ($eventsPresent) {
        Check (($null -ne $evJson) -and ($evJson.events.Count -gt 0)) 'get_events(source=ui) returns events'
    } else {
        Check (($null -ne $evJson) -and ($evJson.events.Count -eq 0)) 'get_events returns an empty list when events.jsonl is absent'
    }
    if ($evJson -and $evJson.events.Count -gt 0) {
        $badSource = @($evJson.events | Where-Object { [string]$_.source -ne 'ui' })
        Check ($badSource.Count -eq 0) 'the source filter returns ONLY ui-source events'
        $tsOrdered = $true
        for ($i = 1; $i -lt $evJson.events.Count; $i++) {
            if ([string]$evJson.events[$i].ts -gt [string]$evJson.events[$i - 1].ts) { $tsOrdered = $false; break }
        }
        Check $tsOrdered 'events come back NEWEST FIRST'
    }
    Send-McpLine '{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"get_events","arguments":{"filter":{"event":"^voice\\."},"limit":50}}}'
    $r = Read-McpResponse 120000
    $evJson2 = $null
    try { $evJson2 = $r.result.content[0].text | ConvertFrom-Json -ErrorAction Stop } catch { }
    if ($evJson2 -and $evJson2.events.Count -gt 0) {
        $badEv = @($evJson2.events | Where-Object { [string]$_.event -notmatch '^voice\.' })
        Check ($badEv.Count -eq 0) 'the event REGEX filter returns only matching event names'
    } else { Check $true 'the event regex filter returned nothing (tolerated - no voice events in the scanned tail)' }
    Send-McpLine '{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"get_events","arguments":{"limit":3}}}'
    $r = Read-McpResponse 120000
    $evJson3 = $null
    try { $evJson3 = $r.result.content[0].text | ConvertFrom-Json -ErrorAction Stop } catch { }
    Check (($null -ne $evJson3) -and ($evJson3.events.Count -le 3)) 'the limit caps the result'

    # A6: resources/list + resources/read state.json returns the LIVE file
    Send-McpLine '{"jsonrpc":"2.0","id":7,"method":"resources/list"}'
    $r = Read-McpResponse
    $uris = @($r.result.resources | ForEach-Object { [string]$_.uri })
    Check (($uris -contains 'companion://state') -and ($uris -contains 'companion://events-tail') -and ($uris -contains 'companion://config-summary') -and ($uris -contains 'companion://analytics-rollup')) 'resources/list carries the four documented resources'
    if (Test-Path (Join-Path $RepoDir 'state.json')) {
        $liveState1 = [System.IO.File]::ReadAllText((Join-Path $RepoDir 'state.json'))
        Send-McpLine '{"jsonrpc":"2.0","id":8,"method":"resources/read","params":{"uri":"companion://state"}}'
        $r = Read-McpResponse 120000
        $resText = $null
        try { $resText = [string]$r.result.contents[0].text } catch { }
        $stateMatch = ($resText -eq $liveState1)
        if (-not $stateMatch) {
            # one retry: the live UI's Save-State may have landed between the two reads
            $liveState2 = [System.IO.File]::ReadAllText((Join-Path $RepoDir 'state.json'))
            Send-McpLine '{"jsonrpc":"2.0","id":9,"method":"resources/read","params":{"uri":"companion://state"}}'
            $r = Read-McpResponse 120000
            try { $resText = [string]$r.result.contents[0].text } catch { }
            $stateMatch = ($resText -eq $liveState2)
        }
        Check ($null -ne $resText) 'resources/read answers with contents[0].text'
        Check $stateMatch 'resources/read companion://state returns the LIVE state.json contents'
    } else {
        Send-McpLine '{"jsonrpc":"2.0","id":8,"method":"resources/read","params":{"uri":"companion://state"}}'
        $r = Read-McpResponse 120000
        $resText = $null
        try { $resText = [string]$r.result.contents[0].text } catch { }
        Check ($null -ne $resText) 'resources/read answers with contents[0].text when state.json is absent'
        Check ($resText -match 'state\.json missing') 'the state resource reports the clean-checkout missing-file error'
    }
    Send-McpLine '{"jsonrpc":"2.0","id":10,"method":"resources/read","params":{"uri":"companion://nope"}}'
    $r = Read-McpResponse
    Check (($r -isnot [string]) -and ($r.id -eq 10) -and ($r.error.code -eq -32602)) 'an unknown resource URI is a JSON-RPC error object'

    # A7: unknown tool -> error object AND the process survives
    Send-McpLine '{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"no_such_tool","arguments":{}}}'
    $r = Read-McpResponse
    Check (($r -isnot [string]) -and ($r.id -eq 11) -and ($r.error.code -eq -32602) -and ($r.error.message -match 'unknown tool')) 'an unknown tool returns a JSON-RPC error object (-32602)'
    Send-McpLine '{"jsonrpc":"2.0","id":12,"method":"ping"}'
    $r = Read-McpResponse
    Check (($r -isnot [string]) -and ($r.id -eq 12) -and ($null -ne $r.result)) 'the process SURVIVES an unknown tool (the next ping answers)'

    # A8: unknown method + a garbage line
    Send-McpLine '{"jsonrpc":"2.0","id":13,"method":"bogus/method"}'
    $r = Read-McpResponse
    Check (($r -isnot [string]) -and ($r.id -eq 13) -and ($r.error.code -eq -32601)) 'an unknown method returns -32601'
    Send-McpLine 'this is not json {{{'
    $r = Read-McpResponse
    Check (($r -isnot [string]) -and ($r.error.code -eq -32700)) 'a garbage line returns the -32700 parse error (id null)'
    Send-McpLine '{"jsonrpc":"2.0","id":14,"method":"ping"}'
    $r = Read-McpResponse
    Check (($r -isnot [string]) -and ($r.id -eq 14) -and ($null -ne $r.result)) 'the process survives garbage on the channel'

    # A9: a JSON-RPC batch gets one answer per request element
    Send-McpLine '[{"jsonrpc":"2.0","id":15,"method":"ping"},{"jsonrpc":"2.0","id":16,"method":"ping"}]'
    $batch = Read-McpRawLines 2
    Check (@($batch | Where-Object { $_ -isnot [string] -and $_.id -eq 15 }).Count -eq 1) 'the batch answers request 15'
    Check (@($batch | Where-Object { $_ -isnot [string] -and $_.id -eq 16 }).Count -eq 1) 'the batch answers request 16'

    # A9b: P7 protocolVersion negotiation (audit, 2026-12-29) - a supported
    # proposal is honored; an unsupported one (or none) is answered with the
    # server's preferred version, NOT echoed back verbatim.
    Send-McpLine '{"jsonrpc":"2.0","id":20,"method":"initialize","params":{"protocolVersion":"2024-11-05"}}'
    $r = Read-McpResponse
    Check (($r -isnot [string]) -and ($r.id -eq 20) -and ($r.result.protocolVersion -eq '2024-11-05')) 'a supported protocolVersion proposal is honored (2024-11-05)'
    Send-McpLine '{"jsonrpc":"2.0","id":21,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}'
    $r = Read-McpResponse
    Check (($r -isnot [string]) -and ($r.id -eq 21) -and ($r.result.protocolVersion -eq '2025-03-26')) 'the other supported version is honored too (2025-03-26)'
    Send-McpLine '{"jsonrpc":"2.0","id":22,"method":"initialize","params":{"protocolVersion":"1999-01-01"}}'
    $r = Read-McpResponse
    Check (($r -isnot [string]) -and ($r.id -eq 22) -and ($r.result.protocolVersion -eq '2025-06-18')) 'an unsupported proposal is answered with the preferred version, NOT echoed'
    Send-McpLine '{"jsonrpc":"2.0","id":23,"method":"initialize","params":{}}'
    $r = Read-McpResponse
    Check (($r -isnot [string]) -and ($r.id -eq 23) -and ($r.result.protocolVersion -eq '2025-06-18')) 'a client proposing no version gets the preferred version'
    Send-McpLine '{"jsonrpc":"2.0","id":24,"method":"ping"}'
    $r = Read-McpResponse
    Check (($r -isnot [string]) -and ($r.id -eq 24) -and ($null -ne $r.result)) 'the channel survives repeated initialize calls'

    # A9c: P7 stdin line cap (audit, 2026-12-29) - an over-long line is
    # rejected with the parse error and the framing stays aligned (drain).
    $pad = 'x' * (9 * 1024 * 1024)   # 9 MiB > the 8 MiB cap
    Send-McpLine ('{"jsonrpc":"2.0","id":25,"method":"ping","params":{"pad":"' + $pad + '"}}')
    $r = Read-McpResponse
    Check (($r -isnot [string]) -and ($null -eq $r.id) -and ($r.error.code -eq -32700) -and ($r.error.message -match 'cap')) 'a line over the cap gets the -32700 parse error mentioning the cap'
    Send-McpLine '{"jsonrpc":"2.0","id":26,"method":"ping"}'
    $r = Read-McpResponse
    Check (($r -isnot [string]) -and ($r.id -eq 26) -and ($null -ne $r.result)) 'the framing stays aligned after an over-long line (the next ping answers)'
    # a JUST-under-cap line still works (the cap is a ceiling, not a floor)
    $pad2 = 'x' * (7 * 1024 * 1024)
    Send-McpLine ('{"jsonrpc":"2.0","id":27,"method":"ping","params":{"pad":"' + $pad2 + '"}}')
    $r = Read-McpResponse
    Check (($r -isnot [string]) -and ($r.id -eq 27) -and ($null -ne $r.result)) 'a line just under the cap is processed normally'

    # A10: the stdout framing rule - EVERY line of the whole session parsed
    Check ($script:StdoutUnparsed -eq 0) "every one of the $($script:StdoutLines) stdout lines parses as JSON (no pretty-printing, no stray output)"

    # A11: doctor_summary - the child-in-child doctor run (bounded, slower)
    Send-McpLine '{"jsonrpc":"2.0","id":17,"method":"tools/call","params":{"name":"doctor_summary","arguments":{}}}'
    $r = Read-McpResponse 300000
    $docJson = $null
    try { $docJson = $r.result.content[0].text | ConvertFrom-Json -ErrorAction Stop } catch { }
    Check (($r -isnot [string]) -and ($r.id -eq 17) -and ($r.result.isError -eq $false)) 'doctor_summary answers without isError'
    Check ($null -ne $docJson) 'doctor_summary content is parseable JSON'
    if ($docJson) {
        Check (($null -ne $docJson.exitCode) -and ($docJson.health -in @('healthy', 'degraded', 'down'))) "doctor_summary summarizes the exit code + health (exit=$($docJson.exitCode) health=$($docJson.health))"
        Check ($docJson.counts.PSObject.Properties['pass'] -and $docJson.counts.PSObject.Properties['warn'] -and $docJson.counts.PSObject.Properties['fail']) 'doctor_summary carries the per-status counts'
        Check (@($docJson.checks).Count -gt 0) 'doctor_summary lists the doctor check lines'
    }

    # A12: stdin EOF -> clean exit (code 0)
    $proc.StandardInput.Close()
    $exited = $proc.WaitForExit(15000)
    Check $exited 'closing stdin exits the process (within 15 s)'
    Check ($proc.ExitCode -eq 0) "the exit code is 0 (got $($proc.ExitCode))"
} catch {
    Check $false "section A threw: $($_.Exception.Message)"
} finally {
    try { if (-not $proc.HasExited) { $proc.Kill(); $proc.WaitForExit(5000) | Out-Null } } catch { }
    try { $stderr = [string]$seTask.Result } catch { $stderr = '' }
    if ($stderr.Trim()) { Write-Host "  (server stderr: $($stderr.Trim() -replace "`r?`n", ' | '))" }
}

# ============================================================================
Write-Host ''
Write-Host 'Section B: the ops layer in-process against a stub tree (modules\ops.ps1)'

# ---------- the stub tree ----------
$StubRepo = Join-Path $TestRoot 'repo'
$StubBasalt = Join-Path $TestRoot 'basalt'
$StubLaunch = Join-Path $TestRoot 'stratalaunch'
$StubAnalytics = Join-Path $StubRepo 'analytics'
foreach ($d in @($StubRepo, $StubBasalt, $StubLaunch, $StubAnalytics)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
$inv = [System.Globalization.CultureInfo]::InvariantCulture

# state.json fixture (a realistic v5 shape)
$officialFile = 'models/Qwen4-35B-A3B-NVFP4.basalt'
$abilFile = 'models/Qwen4-35B-A3B-abliterated-NVFP4.basalt'
$fnFile = 'models/Qwen3.8-FN-UD-IQ3_XXS.basalt'
@{
    schemaVersion     = 5
    mode              = 'basalt'
    modeSince         = '2026-12-24 04:27:53'
    strataProfile     = 'balanced-256k'
    basaltAliasHolder = $officialFile
    lastActiveModel   = $officialFile
    alertNtfyTopic    = ''
    costCompare       = [PSCustomObject]@{ selectedModel = ''; kwhRateEur = 0.34; fxUsdEur = 0.85; dailyTokensM = 20.0 }
    notifications     = [PSCustomObject]@{
        quietHours      = [PSCustomObject]@{ enabled = $false; start = '22:00'; end = '08:00' }
        gateMinHoldSec  = 30
        gateCooldownMin = 10
        stopAwareAlerts = $true
        stoppedAtUser   = '2026-12-28 09:00:00'
        scheduledStart  = $null
    }
    voice             = [PSCustomObject]@{ hotkey = [PSCustomObject]@{ enabled = $true; vk = 112; modifiers = 'Ctrl' } }
} | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $StubRepo 'state.json') -Encoding utf8

# basalt_config.json fixture (official first, holding the pinned alias)
@{
    version = 2
    models  = @(
        [PSCustomObject]@{ model = $officialFile; gpu = '0'; 'max-context' = 524288; kv = 'nvfp4'; 'max-running' = 2; alias = 'Qwen4-35B-A3B' }
        [PSCustomObject]@{ model = $abilFile; gpu = '0'; 'max-context' = 524288; kv = 'nvfp4'; 'max-running' = 2; alias = 'Qwen4-35B-A3B abliterated' }
        [PSCustomObject]@{ model = $fnFile; gpu = '0'; 'max-context' = 262144; kv = 'int8' }
    )
} | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $StubBasalt 'basalt_config.json') -Encoding utf8

# events.jsonl fixture (the filter/derivation pin set; one deliberately malformed line)
$evLines = @(
    '{"ts":"2026-12-28 10:00:00","seq":1,"pid":100,"source":"ui","event":"voice.overlay","corr":"","detail":{"action":"minify"}}',
    '{"ts":"2026-12-28 10:01:00","seq":2,"pid":100,"source":"worker","event":"health.transition","corr":"","detail":{"from":"green","to":"yellow","why":"gap in last 10 min"}}',
    '{"ts":"2026-12-28 10:02:00","seq":3,"pid":100,"source":"worker","event":"gate.hold","corr":"","detail":{"resource":"vram","freeMiB":1000,"needMiB":6144}}',
    '{"ts":"2026-12-28 10:03:00","seq":4,"pid":100,"source":"worker","event":"gate.release","corr":"","detail":{"message":"all resource gates cleared"}}',
    '{"ts":"2026-12-28 10:04:00","seq":5,"pid":100,"source":"worker","event":"gate.hold","corr":"abc123","detail":{"resource":"ram","freeGiB":10,"needGiB":35}}',
    '{"ts":"2026-12-28 10:05:00","seq":6,"pid":100,"source":"ui","event":"health.burst","corr":"","detail":{"gaps10":5}}',
    '{this line is not json',
    '{"ts":"2026-12-28 10:06:00","seq":7,"pid":100,"source":"worker","event":"alert.fire","corr":"","detail":{"level":"red","why":"sustained"}}'
)
Set-Content (Join-Path $StubRepo 'events.jsonl') -Value $evLines -Encoding utf8

# handoff fixtures: an UNCLOSED episode (running) + a result file
@"
[2026-12-28 09:00:00] === handoff ToStrata (pid 200) ===
[2026-12-28 09:00:01] MILESTONE draining (+0s)
[2026-12-28 09:01:00] MILESTONE drained (+60s)
[2026-12-28 09:02:00] FINISH ok=true mode=strata :: Strata serving
[2026-12-28 11:00:00] === handoff ToBasalt (pid 300) ===
[2026-12-28 11:00:05] MILESTONE strata-stopped (+5s)
"@ | Set-Content (Join-Path $StubRepo 'handoff.log') -Encoding utf8
@{ ok = $true; mode = 'basalt'; message = 'stub'; rolledBack = $false; direction = 'ToStrata'; profile = 'p'; base = 'balanced-256k'; at = '2026-12-28 09:02:00'; milestones = @(@{ name = 'done'; elapsedS = 120 }) } |
    ConvertTo-Json -Depth 6 | Set-Content (Join-Path $StubRepo 'handoff-result.json') -Encoding utf8

# analytics CSV fixture (the rollup + cost pin): 3 rows, power cells on two
@"
ts,mode,model,decode_tps,prefill_tps,acc_pct,hit_pct,ram_used_gib,ram_total_gib,vram_used_gib,vram_total_gib,gpu_pct,gap_today,gpu_temp_c,gpu_power_w
2026-12-28 10:00:00,basalt,Qwen4,100.0,3000.0,90.0,50.0,30.0,64.0,10000.0,16384.0,40,0,60,150.0
2026-12-28 10:01:00,basalt,Qwen4,110.0,3100.0,91.0,51.0,30.0,64.0,10000.0,16384.0,41,0,61,150.0
2026-12-28 10:02:00,basalt,Qwen4,120.0,3200.0,92.0,52.0,30.0,64.0,10000.0,16384.0,42,3,62,
"@ | Set-Content (Join-Path $StubAnalytics ("basalt-samples-" + (Get-Date -Format 'yyyyMMdd') + ".csv")) -Encoding utf8

# the stub handoff runner + the strata launch config (the trigger-handoff pin)
'# stub handoff runner' | Set-Content (Join-Path $StubRepo 'handoff.ps1') -Encoding utf8
'{ "display_name": "Balanced 256k" }' | Set-Content (Join-Path $StubLaunch 'balanced-256k.json') -Encoding utf8

# ---------- point ops.ps1 at the stub tree (the guarded defaults lose) + dot-source ----------
$script:OpsRepoDir           = $StubRepo
$script:OpsBasaltDir         = $StubBasalt
$script:OpsStateFile         = Join-Path $StubRepo 'state.json'
$script:OpsLogFile           = Join-Path $StubRepo 'companion.log'
$script:OpsConfigFile        = Join-Path $StubBasalt 'basalt_config.json'
$script:OpsEventsFile        = Join-Path $StubRepo 'events.jsonl'
$script:OpsHandoffResultFile = Join-Path $StubRepo 'handoff-result.json'
$script:OpsHandoffLog        = Join-Path $StubRepo 'handoff.log'
$script:OpsHandoffPs1        = Join-Path $StubRepo 'handoff.ps1'
$script:OpsDoctorPs1         = Join-Path $RepoDir 'doctor.ps1'
$script:OpsLauncherPs1       = Join-Path $StubBasalt 'run-basalt.ps1'
$script:OpsAnalyticsDir      = $StubAnalytics
$script:OpsPwshExe           = $pwsh7
$script:OpsStatusUrl         = 'http://127.0.0.1:8081/v1/status'
$script:OpsStrataLaunchDir   = $StubLaunch
$script:OpsPinnedChatId      = 'Qwen4-35B-A3B'
$null = . (Join-Path $ModDir 'notify.ps1')
$null = . (Join-Path $ModDir 'cost.ps1')
$null = . (Join-Path $ModDir 'ops.ps1')
Check ($null -ne (Get-Command Get-OpsCompanionStatus -ErrorAction SilentlyContinue)) 'ops.ps1 dot-sources against the stub tree'

# ---------- the stubbed process seams (the house's stub-the-function pattern) ----------
$script:StubEngineUp = $false
$script:StubKillOrder = @()
$script:StubSpawnCalls = @()
$script:StubLauncherStarts = 0
function Get-OpsServeRoots   { if ($script:StubEngineUp) { return @([PSCustomObject]@{ ProcessId = 901; Name = 'basalt.exe' }) } return @() }
function Get-OpsLauncherRoots { if ($script:StubEngineUp) { return @([PSCustomObject]@{ ProcessId = 902; Name = 'pwsh.exe' }) } return @() }
function Get-OpsCompanionProcs { return @([PSCustomObject]@{ ProcessId = 903 }) }
function Stop-OpsServeTree  { $script:StubKillOrder += 'serve'; if ($script:StubEngineUp) { return 1 } return 0 }
function Stop-OpsLaunchers  { $script:StubKillOrder += 'launchers'; if ($script:StubEngineUp) { return 1 } return 0 }
function Start-OpsLauncher  { $script:StubLauncherStarts++; return $true }
function Test-OpsEngineUp {
    if ($script:StubEngineUp) {
        return @{ portListening = $true; statusOk = $true; status = [PSCustomObject]@{ model = 'Qwen4-35B-A3B'; loaded = $true; service = 'basalt' }; error = $null }
    }
    return @{ portListening = $false; statusOk = $false; status = $null; error = $null }
}
function Start-Process {
    param($FilePath, $ArgumentList, $WindowStyle)
    $script:StubSpawnCalls += , @{ file = [string]$FilePath; args = @($ArgumentList) }
    return $null
}

# ---------- B1: the read verbs degrade + carry the field contract ----------
$status = Get-OpsCompanionStatus
Check ($status.ok -eq $true -and $status.mode -eq 'basalt') 'Get-OpsCompanionStatus reads the stub state (mode basalt)'
Check ($status.server.portListening -eq $false -and $status.server.statusOk -eq $false) 'the engine probe degrades (port down, status down - no throw)'
Check ($status.processes.companion.up -eq $true -and $status.processes.launcher.count -eq 0) 'the process probes report through the stubs'
Check ($status.state.present -eq $true -and $status.events.filePresent -eq $true) 'state + events presence flags'
Check ($status.events.lastEvent -eq 'alert.fire' -and $status.events.lastAt -eq '2026-12-28 10:06:00') 'the latest event is derived from the events tail'

$health = Get-OpsCompanionHealth
Check ($health.ok -eq $true -and $health.lastTransition.detail.to -eq 'yellow') 'Get-OpsCompanionHealth finds the last health.transition'
Check ($health.lastBurst.event -eq 'health.burst' -and $health.lastAlert.event -eq 'alert.fire') 'the last burst + alert are found'
Check ($health.eventsScanned -eq 7) 'the malformed events line is skipped, the rest scanned'

$gates = Get-OpsGateState
Check ($gates.ok -eq $true) 'Get-OpsGateState answers'
$vram = @($gates.gates | Where-Object { $_.resource -eq 'vram' })
$ram = @($gates.gates | Where-Object { $_.resource -eq 'ram' })
Check (($vram.Count -eq 1) -and ($vram[0].active -eq $false) -and ($vram[0].lastReleaseAt -eq '2026-12-28 10:03:00')) 'a hold followed by a release derives INACTIVE (the vram fixture)'
Check (($ram.Count -eq 1) -and ($ram[0].active -eq $true) -and ($null -eq $ram[0].lastReleaseAt)) 'a hold with no release derives ACTIVE (the ram fixture)'

$roster = Get-OpsModelRoster
Check ($roster.ok -eq $true -and $roster.configPresent -eq $true -and ($roster.entries.Count -eq 3)) 'Get-OpsModelRoster reads the stub config'
Check ($roster.entries[0].isDefault -eq $true -and $roster.defaultModel -eq $officialFile) 'models[0] is flagged default'
Check ($roster.entries[0].isAliasHolder -eq $true -and $roster.entries[0].isLastActive -eq $true) 'the alias holder + last-active are flagged from state.json'
Check ($roster.pinnedChatId -eq 'Qwen4-35B-A3B') 'the pinned chat id rides the roster'

# the degradation contract: a MISSING state.json + config must degrade, never throw
$savedState = $script:OpsStateFile; $savedCfg = $script:OpsConfigFile
$script:OpsStateFile = Join-Path $StubRepo 'does-not-exist.json'
$script:OpsConfigFile = Join-Path $StubBasalt 'nope.json'
$degStatus = Get-OpsCompanionStatus
$degRoster = Get-OpsModelRoster
Check ($degStatus.ok -eq $true -and $null -eq $degStatus.mode -and $degStatus.state.present -eq $false) 'a missing state.json degrades (mode null, present false - no throw)'
Check ($degRoster.ok -eq $true -and $degRoster.configPresent -eq $false -and ($degRoster.entries.Count -eq 0)) 'a missing config degrades (configPresent false - no throw)'
$script:OpsStateFile = $savedState; $script:OpsConfigFile = $savedCfg

# ---------- B2: the event filter semantics ----------
$fe = Get-OpsEvents @{ source = 'ui' } 500
Check (@($fe.events | Where-Object { [string]$_.source -ne 'ui' }).Count -eq 0) 'the source filter (in-process) returns only ui events'
$fe2 = Get-OpsEvents @{ event = '^voice\.' } 50
Check (($fe2.events.Count -eq 1) -and ($fe2.events[0].event -eq 'voice.overlay')) 'the event regex filter matches exactly the voice event'
$fe3 = Get-OpsEvents @{ corr = 'abc123' } 50
Check (($fe3.events.Count -eq 1) -and ($fe3.events[0].event -eq 'gate.hold')) 'the corr filter matches exactly one episode event'
$fe4 = Get-OpsEvents @{ text = 'GATE' } 50   # case-insensitive over the raw line
Check (@($fe4.events | Where-Object { (($_ | ConvertTo-Json -Compress) -notmatch '(?i)gate') }).Count -eq 0) 'the text filter is case-insensitive and only matching lines come back'
$fe5 = Get-OpsEvents $null 2
Check ($fe5.events.Count -le 2) 'no filter + limit caps the result'
Check ($fe5.events.Count -eq 0 -or [string]$fe5.events[0].ts -ge [string]$fe5.events[1].ts) 'no-filter results are newest first'

# ---------- B3: the handoff running/phase probe + the result file ----------
$ho = Get-OpsHandoffResult
Check ($ho.ok -eq $true -and $ho.running -eq $true -and $ho.phase -eq 'strata-stopped') 'an unclosed handoff episode reads as RUNNING with its phase'
Check ($ho.present -eq $true -and $ho.result.ok -eq $true -and $ho.result.direction -eq 'ToStrata') 'the handoff-result.json fields are read'
# close the episode -> not running
Add-Content (Join-Path $StubRepo 'handoff.log') -Value '[2026-12-28 11:30:00] FINISH ok=true mode=basalt :: done' -Encoding utf8
$ho2 = Get-OpsHandoffResult
Check ($ho2.running -eq $false) 'a FINISH line closes the episode (not running)'

# ---------- B4: set_quiet_hours + schedule_start ----------
$q = Set-OpsQuietHours $true '23:30' '07:15'
Check ($q.ok -eq $true -and $q.quietHours.enabled -eq $true -and $q.quietHours.start -eq '23:30' -and $q.quietHours.end -eq '07:15') 'set_quiet_hours writes the block (valid times)'
$qBad = Set-OpsQuietHours $true '25:99' ''
Check (($qBad.ok -eq $false) -and ($qBad.error -match 'invalid start')) 'an invalid time is rejected with a clear error'
$qPartial = Set-OpsQuietHours $false $null $null
Check ($qPartial.ok -eq $true -and $qPartial.quietHours.enabled -eq $false -and $qPartial.quietHours.start -eq '23:30') 'an unset time keeps the current value (partial update)'
$stNow = Read-OpsState
Check ($stNow.notifications.quietHours.enabled -eq $false) 'the file carries the quiet-hours write'
$evTail = @(Get-Content (Join-Path $StubRepo 'events.jsonl') -Tail 5)
$quietEv = $null
foreach ($ln in $evTail) { try { $o = $ln | ConvertFrom-Json; if ($o.event -eq 'notify.quiet') { $quietEv = $o } } catch { } }
Check (($null -ne $quietEv) -and ($quietEv.source -eq 'mcp') -and ($quietEv.detail.trigger -eq 'mcp')) 'the notify.quiet event carries source=mcp + the mcp trigger'

$sc = Set-OpsScheduleStart '2026-12-30' '06:45'
Check ($sc.ok -eq $true -and $sc.scheduled.date -eq '2026-12-30' -and $sc.scheduled.time -eq '06:45') 'schedule_start writes the one-shot marker'
$scBad = Set-OpsScheduleStart '2026-13-45' '06:45'
Check (($scBad.ok -eq $false) -and ($scBad.error -match 'invalid date')) 'an invalid date is rejected'
$scBad2 = Set-OpsScheduleStart '2026-12-30' 'noon'
Check (($scBad2.ok -eq $false) -and ($scBad2.error -match 'invalid time')) 'an invalid time is rejected'

# ---------- B5: set_model_default (the reorder + the alias rule + the state) ----------
$script:StubSpawnCalls = @()
$sm = Set-OpsModelDefault $abilFile $false
Check ($sm.ok -eq $true -and $sm.model -eq $abilFile) 'set_model_default resolves the entry by exact path'
$jCfg = Get-Content (Join-Path $StubBasalt 'basalt_config.json') -Raw | ConvertFrom-Json
Check ([string]$jCfg.models[0].model -eq $abilFile) 'the target moved to models[0]'
$aliasMap = @{}
foreach ($m in @($jCfg.models)) { $aliasMap[[string]$m.model] = [string]$m.alias }
Check ($aliasMap[$abilFile] -eq 'Qwen4-35B-A3B') 'the abliterated pack now holds the pinned alias (the Qwen4 alias rule)'
Check ($aliasMap[$officialFile] -eq 'Qwen4-35B-A3B official') 'the official pack carries the suffixed alias'
$stAfter = Read-OpsState
Check ([string]$stAfter.lastActiveModel -eq $abilFile -and [string]$stAfter.basaltAliasHolder -eq $abilFile) 'state.json lastActiveModel + alias holder updated'
Check (@(Get-ChildItem (Join-Path $StubRepo 'config-history') -Filter 'basalt_config.*.json' -ErrorAction SilentlyContinue).Count -ge 1) 'the config write produced a config-history snapshot'

$sm2 = Set-OpsModelDefault 'Qwen4-35B-A3B-NVFP4.basalt' $false
$jCfg2 = Get-Content (Join-Path $StubBasalt 'basalt_config.json') -Raw | ConvertFrom-Json
Check ([string]$jCfg2.models[0].model -eq $officialFile) 'switching back moves the official pack to models[0]'
$aliasMap2 = @{}
foreach ($m in @($jCfg2.models)) { $aliasMap2[[string]$m.model] = [string]$m.alias }
Check ($aliasMap2[$officialFile] -eq 'Qwen4-35B-A3B' -and $aliasMap2[$abilFile] -eq 'Qwen4-35B-A3B abliterated') 'the alias swap reverses cleanly (holder empty = the official answers as the pinned id)'
Check ([string](Read-OpsState).basaltAliasHolder -eq '') 'the holder resets to empty (the official pack)'

$sm3 = Set-OpsModelDefault 'Qwen3.8-FN-UD-IQ3_XXS' $false   # leaf-name leniency, non-Qwen4
$jCfg3 = Get-Content (Join-Path $StubBasalt 'basalt_config.json') -Raw | ConvertFrom-Json
Check ([string]$jCfg3.models[0].model -eq $fnFile) 'a non-Qwen4 entry reorders without touching the aliases'
$holderNow = [string](Read-OpsState).basaltAliasHolder
Check ($holderNow -eq '') 'the holder is UNCHANGED for a non-Qwen4 target'

$sm4 = Set-OpsModelDefault 'Qwen4-35B-A3B' $false   # ambiguous between the two Qwen4 stems
Check (($sm4.ok -eq $false) -and ($sm4.error -match 'ambiguous')) 'an ambiguous stem is rejected with the candidates'
$sm5 = Set-OpsModelDefault 'NoSuchPack.basalt' $false
Check (($sm5.ok -eq $false) -and ($sm5.error -match 'no config entry')) 'an unknown model is rejected'
$sm6 = Set-OpsModelDefault $fnFile $false   # already models[0]
Check (($sm6.ok -eq $true) -and ($sm6.alreadyFirst -eq $true)) 'an already-first target is idempotent (alreadyFirst)'

# ---------- B6: the MANDATORY mtime-retry loop (the three-writer reality) ----------
$script:RetryTouched = $true
$wRetry = Write-OpsStateFile {
    param($s)
    Set-OpsStateProp $s 'lastActiveModel' 'models/RetryProbe.basalt'
    if ($script:RetryTouched) {
        $script:RetryTouched = $false
        Start-Sleep -Milliseconds 40   # let the mtime actually move
        # simulate the UI's Save-State landing MID-FLIGHT: rewrite the file behind our back
        $j2 = [System.IO.File]::ReadAllText($script:OpsStateFile) | ConvertFrom-Json
        $j2.modeSince = 'TOUCHED-BY-UI'
        [System.IO.File]::WriteAllText($script:OpsStateFile, ($j2 | ConvertTo-Json -Depth 20), (New-Object System.Text.UTF8Encoding($false)))
    }
}
Check ($wRetry.ok -eq $true -and $wRetry.attempts -ge 2) "the mtime-retry loop detected the mid-flight UI write and retried (attempts=$($wRetry.attempts))"
$stFinal = [System.IO.File]::ReadAllText($script:OpsStateFile) | ConvertFrom-Json
Check ([string]$stFinal.modeSince -eq 'TOUCHED-BY-UI') 'the UI write SURVIVED (the retry re-read, it did not clobber)'
Check ([string]$stFinal.lastActiveModel -eq 'models/RetryProbe.basalt') 'the mutation RE-APPLIED on the newer content'

# ---------- B7: the M12-equivalent config rejection (no write, no snapshot) ----------
$histBefore = @(Get-ChildItem (Join-Path $StubRepo 'config-history') -Filter 'basalt_config.*.json' -ErrorAction SilentlyContinue).Count
$cfgBefore = [System.IO.File]::ReadAllText((Join-Path $StubBasalt 'basalt_config.json'))
$wBad = Write-OpsConfigFile {
    param($cfg)
    @($cfg.models)[0].'max-context' = -5   # invalid shape -> the validator throws
} 'mcp-test-reject'
Check (($wBad.ok -eq $false) -and ($wBad.error -match 'validation failed')) 'a rejected config shape fails loudly'
Check ([System.IO.File]::ReadAllText((Join-Path $StubBasalt 'basalt_config.json')) -eq $cfgBefore) 'the rejected write left the file UNTOUCHED'
Check (@(Get-ChildItem (Join-Path $StubRepo 'config-history') -Filter 'basalt_config.*.json' -ErrorAction SilentlyContinue).Count -eq $histBefore) 'the rejected write produced NO snapshot'

# ---------- B8: trigger_handoff (the confirm gate + the spawn) ----------
$th0 = Invoke-OpsTriggerHandoff 'ToStrata' $false $null $null
Check (($th0.ok -eq $false) -and ($th0.needsConfirm -eq $true)) 'trigger_handoff without confirm returns needsConfirm (honoured)'
$th1 = Invoke-OpsTriggerHandoff 'Sideways' $true
Check (($th1.ok -eq $false) -and ($th1.error -match 'invalid direction')) 'an invalid direction is rejected'
# reopen an episode -> the already-running refusal
Add-Content (Join-Path $StubRepo 'handoff.log') -Value '[2026-12-28 12:00:00] === handoff ToStrata (pid 400) ===' -Encoding utf8
$th2 = Invoke-OpsTriggerHandoff 'ToStrata' $true
Check (($th2.ok -eq $false) -and ($th2.error -match 'already running')) 'a second handoff while one runs is refused'
# close it again -> the spawn path
Add-Content (Join-Path $StubRepo 'handoff.log') -Value '[2026-12-28 12:30:00] FINISH ok=true mode=strata :: done' -Encoding utf8
$script:StubSpawnCalls = @()
$th3 = Invoke-OpsTriggerHandoff 'ToStrata' $true $null $null
Check ($th3.ok -eq $true -and $th3.direction -eq 'ToStrata' -and $th3.corr) 'the confirmed handoff starts (a corr GUID rides the episode)'
Check ($script:StubSpawnCalls.Count -eq 1) 'exactly one hidden runner was spawned'
if ($script:StubSpawnCalls.Count -eq 1) {
    $spawnArgs = $script:StubSpawnCalls[0].args
    Check ($spawnArgs -contains '-Direction' -and ($spawnArgs -contains 'ToStrata')) 'the runner args carry -Direction ToStrata'
    Check ($spawnArgs -contains '-Corr' -and ($spawnArgs -contains $th3.corr)) 'the runner args carry the -Corr GUID'
    Check ($spawnArgs -contains '-BaseConfig') 'the strataProfile base config was resolved + passed'
}
Check (-not (Test-Path (Join-Path $StubRepo 'handoff-result.json'))) 'the stale handoff-result.json was removed before the spawn'
$evTail2 = @(Get-Content (Join-Path $StubRepo 'events.jsonl') -Tail 3)
$hoStart = $null
foreach ($ln in $evTail2) { try { $o = $ln | ConvertFrom-Json; if ($o.event -eq 'handoff.start' -and $o.source -eq 'mcp' -and $o.corr -eq $th3.corr) { $hoStart = $o } } catch { } }
Check ($null -ne $hoStart) 'the handoff.start event carries source=mcp + the corr GUID'

# the default direction flips the current mode
$stMode = Read-OpsState
Set-OpsStateProp $stMode 'mode' 'strata'
$stMode | ConvertTo-Json -Depth 20 | Set-Content (Join-Path $StubRepo 'state.json') -Encoding utf8
Add-Content (Join-Path $StubRepo 'handoff.log') -Value '[2026-12-28 13:00:00] === handoff ToBasalt (pid 500) ===' -Encoding utf8
Add-Content (Join-Path $StubRepo 'handoff.log') -Value '[2026-12-28 13:01:00] FINISH ok=true mode=strata :: done' -Encoding utf8
$script:StubSpawnCalls = @()
$th4 = Invoke-OpsTriggerHandoff $null $true
Check ($th4.ok -eq $true -and $th4.direction -eq 'ToBasalt') 'a null direction defaults to flipping the current mode (strata -> ToBasalt)'
Set-OpsStateProp $stMode 'mode' 'basalt'
$stMode | ConvertTo-Json -Depth 20 | Set-Content (Join-Path $StubRepo 'state.json') -Encoding utf8

# ---------- B9: start/stop/restart (the kill order + the marker + idempotency) ----------
# STOP with nothing running -> alreadyStopped
$script:StubEngineUp = $false; $script:StubKillOrder = @()
$st2 = Stop-OpsServer 'test' $false
Check (($st2.ok -eq $true) -and ($st2.alreadyStopped -eq $true)) 'stop_server with nothing running is an idempotent no-op'

# STOP with the server up -> the marker FIRST, then the launcher, THEN the serve tree
$script:StubEngineUp = $true; $script:StubKillOrder = @()
$st3 = Stop-OpsServer 'test' $false
Check ($st3.ok -eq $true -and ($st3.alreadyStopped -ne $true)) 'stop_server with the server up stops it'
Check (($script:StubKillOrder.Count -eq 2) -and ($script:StubKillOrder[0] -eq 'launchers') -and ($script:StubKillOrder[1] -eq 'serve')) 'the kill order is LAUNCHER FIRST, then the serve tree (Stop stays stopped)'
$stMarker = Read-OpsState
Check ($null -ne $stMarker.notifications.stoppedAtUser) 'the intentional-stop marker was persisted'

# START while up -> alreadyRunning (no spawn)
$script:StubLauncherStarts = 0
$sa1 = Start-OpsServer 'test' $false
Check (($sa1.ok -eq $true) -and ($sa1.alreadyRunning -eq $true) -and ($script:StubLauncherStarts -eq 0)) 'start_server while up is an idempotent no-op'

# START while down -> clears the marker, reorders, spawns the launcher
$script:StubEngineUp = $false; $script:StubLauncherStarts = 0
$stPre = Read-OpsState
Set-OpsStateProp $stPre 'lastActiveModel' $fnFile
Set-OpsStateProp $stPre 'notifications' ([PSCustomObject]@{
    quietHours      = [PSCustomObject]@{ enabled = $false; start = '23:30'; end = '07:15' }
    gateMinHoldSec  = 30; gateCooldownMin = 10; stopAwareAlerts = $true
    stoppedAtUser   = '2026-12-28 12:00:00'
    scheduledStart  = $null
})
$stPre | ConvertTo-Json -Depth 20 | Set-Content (Join-Path $StubRepo 'state.json') -Encoding utf8
# put the last-active entry back out of first place so the reorder is observable
$jRe = Get-Content (Join-Path $StubBasalt 'basalt_config.json') -Raw | ConvertFrom-Json
$ms = @($jRe.models)
$jRe.models = @($ms[1], $ms[2], $ms[0])
$jRe | ConvertTo-Json -Depth 20 | Set-Content (Join-Path $StubBasalt 'basalt_config.json') -Encoding utf8
$sa2 = Start-OpsServer 'test' $false
Check (($sa2.ok -eq $true) -and ($sa2.alreadyRunning -eq $false) -and ($script:StubLauncherStarts -eq 1)) 'start_server spawns the crash-guarded launcher'
Check ($null -eq (Read-OpsState).notifications.stoppedAtUser) 'the intentional-stop marker was cleared by the start'
$jAfterStart = Get-Content (Join-Path $StubBasalt 'basalt_config.json') -Raw | ConvertFrom-Json
Check ([string]$jAfterStart.models[0].model -eq $fnFile) 'the default model was reordered to models[0] before the start'

# RESTART -> reorder + kill both + fresh launcher + the event
$script:StubEngineUp = $true; $script:StubKillOrder = @(); $script:StubLauncherStarts = 0
$ra = Restart-OpsServer 'test' $false
Check (($ra.ok -eq $true) -and ($script:StubLauncherStarts -eq 1)) 'restart_server starts a FRESH launcher'
Check (($script:StubKillOrder[0] -eq 'launchers') -and ($script:StubKillOrder[1] -eq 'serve')) 'the restart kill order is launcher first too'

# STRATA mode routes the verbs through the handoff (confirm-honoured)
$stStr = Read-OpsState
Set-OpsStateProp $stStr 'mode' 'strata'
$stStr | ConvertTo-Json -Depth 20 | Set-Content (Join-Path $StubRepo 'state.json') -Encoding utf8
Add-Content (Join-Path $StubRepo 'handoff.log') -Value '[2026-12-28 14:00:00] === handoff ToStrata (pid 600) ===' -Encoding utf8
Add-Content (Join-Path $StubRepo 'handoff.log') -Value '[2026-12-28 14:01:00] FINISH ok=true mode=strata :: done' -Encoding utf8
$script:StubSpawnCalls = @()
$sb1 = Start-OpsServer 'test' $false
Check (($sb1.ok -eq $false) -and ($sb1.needsConfirm -eq $true)) 'strata-mode start without confirm asks for it'
$sb2 = Start-OpsServer 'test' $true
Check (($sb2.ok -eq $true) -and ($script:StubSpawnCalls.Count -eq 1) -and (($script:StubSpawnCalls[0].args -contains 'ToStrata'))) 'strata-mode start routes through handoff ToStrata (confirmed)'
$stBas = Read-OpsState
Set-OpsStateProp $stBas 'mode' 'basalt'
$stBas | ConvertTo-Json -Depth 20 | Set-Content (Join-Path $StubRepo 'state.json') -Encoding utf8

# ---------- B10: the Write-OpsEvent line shape (the events.jsonl contract) ----------
$lastLine = (Get-Content (Join-Path $StubRepo 'events.jsonl') -Tail 1)
$evObj = $lastLine | ConvertFrom-Json
Check (($evObj.PSObject.Properties['ts'] -and $evObj.PSObject.Properties['seq'] -and $evObj.PSObject.Properties['pid'] -and
        $evObj.PSObject.Properties['source'] -and $evObj.PSObject.Properties['event'] -and $evObj.PSObject.Properties['corr'] -and
        $evObj.PSObject.Properties['detail']) -and ($evObj.source -eq 'mcp')) 'every ops event line carries the events.jsonl shape with source=mcp'
$logTxt = [System.IO.File]::ReadAllText((Join-Path $StubRepo 'companion.log'))
Check ($logTxt -match '\[mcp\]') 'the ops layer leaves a human trail in companion.log ([mcp] lines)'

# ---------- B11: the analytics rollup + the cost comparison fixtures ----------
$roll = Get-OpsAnalyticsRollup
Check (($roll.ok -eq $true) -and ($roll.present -eq $true) -and ($roll.rows -eq 3)) 'the analytics rollup counts the fixture CSV rows'
Check ($roll.firstAt -eq '2026-12-28 10:00:00' -and $roll.lastAt -eq '2026-12-28 10:02:00') 'the rollup span is derived'
Check ($roll.gaps -eq 3 -and [math]::Abs($roll.decodeAvg - 110.0) -lt 0.01) 'the rollup gaps + avg decode are derived'
Check (($null -ne $roll.energyWh) -and ($roll.energyWh -gt 0)) 'the rollup integrates the GPU energy (the power cells present)'
Check (($null -eq $roll.avgGpuW -or $roll.avgGpuW -gt 0)) 'the rollup avg watts is honest'

$cost = Get-OpsCostComparison
Check ($cost.ok -eq $true) 'the cost comparison answers'
Check ($null -ne $cost.comparison.cloudDailyEur -and ($cost.comparison.cloudDailyEur -gt 0)) 'the cloud side computes (the default model @ the assumed volume)'
Check ($null -ne $cost.comparison.energyTodayWh -and ($cost.comparison.energyTodayWh -gt 0)) 'the local side integrates the fixture CSV'
Check ($null -ne $cost.comparison.savedDailyEur) 'the saved/day composes'

# ============================================================================
Write-Host ''
Write-Host ('RESULT: {0} passed, {1} failed' -f $script:harnessPass, $script:harnessFail)
if ($script:harnessFail -eq 0) { Write-Host 'GREEN'; exit 0 }
else {
    Write-Host "test artifacts kept at: $TestRoot"
    exit 1
}
