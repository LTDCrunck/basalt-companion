# mcp-server.ps1 - the Basalt companion MCP stdio server (quickwins W5, MCP-1+MCP-2,
# 2026-12-28). Plan: basalt-companion-quickwins-2026-12-28.md, Wave 5. This is the
# typed door agents lack today: the companion's ops as MCP TOOLS + its state as MCP
# RESOURCES over stdio JSON-RPC 2.0.
#
# Architecture (the plan's hard rules, honoured):
#   - NEW root script, standalone like doctor.ps1/handoff.ps1. It edits nothing and
#     owns nothing: every verb lives in modules\ops.ps1 (the shared ops layer).
#   - stdio JSON-RPC 2.0: NEWLINE-DELIMITED JSON (one compact object per line;
#     -Compress is load-bearing - pretty-printing would inject newlines into the
#     channel). Logs go to STDERR ONLY. Clean exit (0) on stdin EOF.
#   - Dot-sources ONLY the pure modules: gateway.ps1 + cost.ps1 + notify.ps1 +
#     ops.ps1. NO WinForms references anywhere (the spawn cost per client session
#     stays a bare pwsh startup).
#   - It NEVER assumes the UI/worker exist: ops.ps1 probes degrade to null/"unknown"
#     exactly like the dashboard's null-tolerance contract.
#
# Protocol surface:
#   initialize / notifications/initialized / ping
#   tools/list, tools/call      - 16 tools (9 read + 7 write, the plan's lists)
#   resources/list, resources/read - 4 resources (state, events tail, config
#                                  summary, analytics rollup)
#   Unknown tool/method -> a JSON-RPC ERROR object, never a crash, never stdout noise.
#
# P7 guardrails (audit, 2026-12-29): initialize NEGOTIATES the protocolVersion
# (a client proposal is honored ONLY from $script:McpSupportedProtocols;
# otherwise - or no proposal - the server answers with its preferred version;
# the pre-P7 behaviour echoed ANY string back verbatim), and the stdin line
# reader is CAPPED at ~8 MiB ($script:McpMaxLineChars) - an over-long line is
# rejected with a -32700 parse error and its remainder drained to the next LF
# (the framing stays aligned), so a client dumping megabytes without a newline
# cannot balloon the process.
#
# Registration (user-side step after landing - opencode.jsonc mcp section):
#   "basalt-companion": { "type": "local", "command": ["pwsh", "-NoProfile", "-File",
#       "C:\\Basalt\\companion\\mcp-server.ps1"] }
#
# Manual smoke:
#   '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' |
#     pwsh -NoProfile -File C:\Basalt\companion\mcp-server.ps1
#
# MCP-3 (streamable HTTP + tailnet exposure + the voice sidecar proxy for
# wishlist #21) is explicitly OUT of this wave.

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'

# ---------- UTF-8 stdio (the newline-delimited JSON channel; BOM-free) ----------
$script:McpUtf8 = New-Object System.Text.UTF8Encoding($false)
try {
    [Console]::InputEncoding = $script:McpUtf8
    [Console]::OutputEncoding = $script:McpUtf8
    $OutputEncoding = $script:McpUtf8
} catch { }

$script:McpDir = $PSScriptRoot

# P7 (audit, 2026-12-29): the protocolVersion negotiation set + the stdin line
# cap. $script:McpSupportedProtocols is the ONLY set an initialize proposal is
# honored from; anything else (or nothing) gets $script:McpPreferredProtocol
# back. The cap bounds a single newline-delimited frame (~8 MiB of ASCII JSON);
# an over-long line is rejected + drained, never buffered whole.
$script:McpSupportedProtocols = @('2024-11-05', '2025-03-26', '2025-06-18')
$script:McpPreferredProtocol  = '2025-06-18'
$script:McpMaxLineChars       = 8 * 1024 * 1024

function Write-McpLog([string]$m) {
    # STDERR ONLY - the stdout channel is the protocol itself.
    try { [Console]::Error.WriteLine("[mcp] $m") } catch { }
}

# ---------- modules (PURE ONLY; every byte of their output stream is captured -
# nothing may leak into the stdout protocol channel) ----------
foreach ($modName in @('gateway', 'cost', 'notify', 'ops')) {
    try {
        $null = . (Join-Path $script:McpDir "modules\$modName.ps1")
    } catch {
        Write-McpLog "dot-source failed: modules\$modName.ps1 - $($_.Exception.Message)"
    }
}

# ---------- argument readers (the Get-SnapField tolerant pattern) ----------
function Get-McpArg($o, [string]$key) {
    if (-not $o) { return $null }
    try {
        if ($o -is [System.Collections.IDictionary]) { if ($o.Contains($key)) { return $o[$key] } return $null }
        $p = $o.PSObject.Properties[$key]
        if ($p) { return $p.Value }
        return $null
    } catch { return $null }
}
function Get-McpBool($o, [string]$key) {
    # STRICT bool (the Get-NotifyBool discipline): a string 'true'/'false' is a
    # client mistake -> $null (the caller errors), never a silent coercion.
    $v = Get-McpArg $o $key
    if ($null -eq $v) { return $null }
    if ($v -is [bool]) { return $v }
    return $null
}
function Get-McpInt($o, [string]$key) {
    $v = Get-McpArg $o $key
    if ($null -eq $v) { return $null }
    try { return [int]$v } catch { return $null }
}

# ============================================================================
# The tool registry (the plan's MCP-1 read set + MCP-2 write set). Every tool's
# result is serialized as COMPACT JSON in content[0].text - the harness pins the
# parseability. Handlers receive the tools/call arguments object (may be $null).
# ============================================================================
$script:McpTools = [ordered]@{}

$script:McpTools['companion_status'] = @{
    description = 'Basalt companion + engine status: persisted mode, port 8081 listener + /v1/status (model/loaded/service), companion/launcher/serve-tree process counts, state.json summary, the latest events.jsonl event. Every probe degrades to null - it never assumes the UI/worker processes exist.'
    schema      = [ordered]@{ type = 'object'; properties = [ordered]@{}; additionalProperties = $false }
    handler     = { param($arguments) return (Get-OpsCompanionStatus) }
}
$script:McpTools['companion_health'] = @{
    description = 'Health history from events.jsonl: the last health.transition (from/to/why), the last burst + alert, and per-gate episode state (derived from gate.hold/gate.release). The worker in-memory snapshot + the UI healthWhy are unreachable from this process - events.jsonl is the audit trail.'
    schema      = [ordered]@{ type = 'object'; properties = [ordered]@{}; additionalProperties = $false }
    handler     = { param($arguments) return (Get-OpsCompanionHealth) }
}
$script:McpTools['list_models'] = @{
    description = 'Model roster: basalt_config.json entries (path, alias, kv, max-context, exists) + which entry is models[0]/default, the lastActiveModel, the Qwen4 alias holder, and the model the engine currently reports as loaded. Use it before set_model_default.'
    schema      = [ordered]@{ type = 'object'; properties = [ordered]@{}; additionalProperties = $false }
    handler     = { param($arguments) return (Get-OpsModelRoster) }
}
$script:McpTools['get_events'] = @{
    description = 'Query events.jsonl (NEWEST FIRST; scans the newest 4000 lines). filter keys (all ANDed): source (exact - ui|worker|mcp), event (REGEX on the event name), corr (exact correlation GUID), text (case-insensitive substring over the raw line). limit caps the result (default 50, max 500).'
    schema      = [ordered]@{
        type = 'object'
        properties = [ordered]@{
            filter = [ordered]@{
                type = 'object'
                properties = [ordered]@{
                    source = [ordered]@{ type = 'string'; description = 'exact source: ui | worker | mcp' }
                    event  = [ordered]@{ type = 'string'; description = 'regex matched against the event name' }
                    corr   = [ordered]@{ type = 'string'; description = 'exact correlation GUID' }
                    text   = [ordered]@{ type = 'string'; description = 'case-insensitive substring over the raw line' }
                }
                additionalProperties = $false
            }
            limit = [ordered]@{ type = 'integer'; description = 'max events returned (default 50, max 500)' }
        }
        additionalProperties = $false
    }
    handler     = {
        param($arguments)
        $filter = Get-McpArg $arguments 'filter'
        $limit = Get-McpInt $arguments 'limit'
        if ($null -eq $limit) { $limit = 50 }
        return (Get-OpsEvents $filter $limit)
    }
}
$script:McpTools['get_gates'] = @{
    description = 'Current resource-gate episode state (ram/vram/disk) derived from gate.hold/gate.release events: active = the newest event for that gate is a hold, with the hold/release timestamps + the hold detail. The worker in-memory gate states are unreachable from this process.'
    schema      = [ordered]@{ type = 'object'; properties = [ordered]@{}; additionalProperties = $false }
    handler     = { param($arguments) return (Get-OpsGateState) }
}
$script:McpTools['get_gateway'] = @{
    description = 'The composite remote-access verdict (working/degraded/down/off) - the pure gateway.ps1 fold run with THIS process''s own probes (Caddyfile bind parse, listener + scope, tailscale + IP drift, token ACL, the 401/200 gauntlet, the backend on 8081). Note: a deliberate remote-off toggle (runtime-only in the companion UI) reports here as down, not off.'
    schema      = [ordered]@{ type = 'object'; properties = [ordered]@{}; additionalProperties = $false }
    handler     = { param($arguments) return (Get-OpsGatewayVerdict) }
}
$script:McpTools['read_handoff_result'] = @{
    description = 'The latest handoff-result.json (ok/mode/message/rolledBack/direction/at/milestones + age in minutes) and whether a handoff is running NOW (the handoff.log unclosed-episode probe + its phase). The runner exit code always lies (0) - this file carries the truth.'
    schema      = [ordered]@{ type = 'object'; properties = [ordered]@{}; additionalProperties = $false }
    handler     = { param($arguments) return (Get-OpsHandoffResult) }
}
$script:McpTools['get_cost'] = @{
    description = 'Cloud-vs-local cost comparison: the curated hosted-model table + the state.json cost settings (the cost.ps1 pure functions) + the GPU-energy integration of today''s analytics CSV (the worker Get-CostPowerAgg mirror). Null energy fields = no power measurement yet; the cloud side still computes.'
    schema      = [ordered]@{ type = 'object'; properties = [ordered]@{}; additionalProperties = $false }
    handler     = { param($arguments) return (Get-OpsCostComparison) }
}
$script:McpTools['doctor_summary'] = @{
    description = 'Runs doctor.ps1 READ-ONLY in a child process (bounded at 4 min) and summarizes: exit code (0 healthy / 1 degraded / 2 down), the per-check PASS/WARN/FAIL/INFO lines and counts. Slower than the other tools - prefer the read tools first.'
    schema      = [ordered]@{ type = 'object'; properties = [ordered]@{}; additionalProperties = $false }
    handler     = { param($arguments) return (Get-OpsDoctorSummary) }
}
$script:McpTools['start_server'] = @{
    description = 'Starts the Basalt server: reorders the default model to models[0], spawns the crash-guarded run-basalt.ps1 launcher (~1-4 min to load), clears the intentional-stop marker. IDEMPOTENT: already up -> no-op. In Strata mode this routes through handoff.ps1 ToStrata (needs confirm=true).'
    schema      = [ordered]@{
        type = 'object'
        properties = [ordered]@{ confirm = [ordered]@{ type = 'boolean'; description = 'required only when the machine is in Strata mode (the start routes through a handoff)' } }
        additionalProperties = $false
    }
    handler     = {
        param($arguments)
        $confirm = Get-McpBool $arguments 'confirm'
        if ($null -eq $confirm) { $confirm = $false }
        return (Start-OpsServer -trigger 'mcp' -confirm $confirm)
    }
}
$script:McpTools['stop_server'] = @{
    description = 'Stops the server: the LAUNCHER FIRST, then the serve tree (the handoff kill order - it stays stopped; the crash-guard loop would otherwise resurrect the tree). Sets the intentional-stop marker (stop-aware alerts). IDEMPOTENT. In Strata mode routes through handoff ToBasalt -LeaveDown (needs confirm=true).'
    schema      = [ordered]@{
        type = 'object'
        properties = [ordered]@{ confirm = [ordered]@{ type = 'boolean'; description = 'required only when the machine is in Strata mode (the stop routes through a handoff)' } }
        additionalProperties = $false
    }
    handler     = {
        param($arguments)
        $confirm = Get-McpBool $arguments 'confirm'
        if ($null -eq $confirm) { $confirm = $false }
        return (Stop-OpsServer -trigger 'mcp' -confirm $confirm)
    }
}
$script:McpTools['restart_server'] = @{
    description = 'Restarts the server: reorders the default model to models[0], kills launcher + serve tree, starts a FRESH launcher (~1-4 min to load). Works whether or not a launcher was alive (the tray path assumes one; this does not). In Strata mode routes through handoff RestartStrata (needs confirm=true).'
    schema      = [ordered]@{
        type = 'object'
        properties = [ordered]@{ confirm = [ordered]@{ type = 'boolean'; description = 'required only when the machine is in Strata mode (the restart routes through a handoff)' } }
        additionalProperties = $false
    }
    handler     = {
        param($arguments)
        $confirm = Get-McpBool $arguments 'confirm'
        if ($null -eq $confirm) { $confirm = $false }
        return (Restart-OpsServer -trigger 'mcp' -confirm $confirm)
    }
}
$script:McpTools['set_model_default'] = @{
    description = 'Sets the default model (the entry answering as the pinned chat ID at the next start): moves it to models[0] in basalt_config.json (M12-validated + snapshotted into config-history + atomic + mtime-retried), applies the Qwen4 alias rule, updates state.json (lastActiveModel + alias holder). IDEMPOTENT. restart=true also restarts the server.'
    schema      = [ordered]@{
        type = 'object'
        properties = [ordered]@{
            model   = [ordered]@{ type = 'string'; description = 'a models[] path, the leaf file name, or a unique stem (list_models shows the entries)' }
            restart = [ordered]@{ type = 'boolean'; description = 'also restart the server so the new default loads now (~1-4 min)' }
        }
        required     = @('model')
        additionalProperties = $false
    }
    handler     = {
        param($arguments)
        $model = [string](Get-McpArg $arguments 'model')
        $restart = Get-McpBool $arguments 'restart'
        if ($null -eq $restart) { $restart = $false }
        return (Set-OpsModelDefault $model $restart)
    }
}
$script:McpTools['set_quiet_hours'] = @{
    description = 'Sets the quiet-hours window in state.json (notifications.quietHours). Times are HH:MM, 24h; the midnight wrap is allowed (start 22:00 end 08:00). Unspecified times keep the current values. Local toasts + the gate-window auto-open wait for the window; ntfy keeps firing. LIMITATION: the running companion reads its in-memory copy - the change takes effect at its next restart.'
    schema      = [ordered]@{
        type = 'object'
        properties = [ordered]@{
            enabled = [ordered]@{ type = 'boolean'; description = 'quiet hours on/off' }
            start   = [ordered]@{ type = 'string'; description = 'window start HH:MM (default: keep current)' }
            end     = [ordered]@{ type = 'string'; description = 'window end HH:MM (default: keep current)' }
        }
        required             = @('enabled')
        additionalProperties = $false
    }
    handler     = {
        param($arguments)
        $enabled = Get-McpBool $arguments 'enabled'
        if ($null -eq $enabled) { return [ordered]@{ ok = $false; error = 'set_quiet_hours needs enabled (a JSON boolean)' } }
        $start = [string](Get-McpArg $arguments 'start')
        $end = [string](Get-McpArg $arguments 'end')
        return (Set-OpsQuietHours $enabled $start $end)
    }
}
$script:McpTools['schedule_start'] = @{
    description = 'Schedules a ONE-SHOT server start (notifications.scheduledStart {date,time}): the companion poll tick fires the Start path once when the clock passes (date-latched; a past time fires on the next tick). Same in-memory limitation as set_quiet_hours (takes effect at the next companion restart).'
    schema      = [ordered]@{
        type = 'object'
        properties = [ordered]@{
            date = [ordered]@{ type = 'string'; description = 'start date yyyy-MM-dd' }
            time = [ordered]@{ type = 'string'; description = 'start time HH:MM (24h)' }
        }
        required             = @('date', 'time')
        additionalProperties = $false
    }
    handler     = {
        param($arguments)
        $date = [string](Get-McpArg $arguments 'date')
        $time = [string](Get-McpArg $arguments 'time')
        return (Set-OpsScheduleStart $date $time)
    }
}
$script:McpTools['trigger_handoff'] = @{
    description = 'Triggers a handoff (hidden handoff.ps1 runner: drain -> stop the current backend -> wait RAM/VRAM/port -> start the other -> verify -> handoff-result.json). direction defaults to flipping the current mode (basalt->ToStrata, strata->ToBasalt). confirm=true is REQUIRED (the drain stops the running backend). leaveDown=true (ToBasalt) stops without starting Basalt back. Poll read_handoff_result for the outcome - a cold Strata load can take 15-20 min.'
    schema      = [ordered]@{
        type = 'object'
        properties = [ordered]@{
            direction   = [ordered]@{ type = 'string'; description = 'ToStrata | ToBasalt | RestartStrata | SwitchProfile (default: flip the current mode)' }
            confirm     = [ordered]@{ type = 'boolean'; description = 'MUST be true - the drain stops the running backend' }
            baseConfig  = [ordered]@{ type = 'string'; description = 'Strata base run config (default: the state strataProfile launch config)' }
            fromProfile = [ordered]@{ type = 'string'; description = 'SwitchProfile: the saved profile running now (default: <strataProfile>-handoff)' }
            leaveDown   = [ordered]@{ type = 'boolean'; description = 'ToBasalt: stop Strata without starting Basalt back' }
        }
        required             = @('confirm')
        additionalProperties = $false
    }
    handler     = {
        param($arguments)
        $direction = [string](Get-McpArg $arguments 'direction')
        $confirm = Get-McpBool $arguments 'confirm'
        if ($null -eq $confirm) { $confirm = $false }
        $baseConfig = [string](Get-McpArg $arguments 'baseConfig')
        $fromProfile = [string](Get-McpArg $arguments 'fromProfile')
        $leaveDown = Get-McpBool $arguments 'leaveDown'
        if ($null -eq $leaveDown) { $leaveDown = $false }
        return (Invoke-OpsTriggerHandoff $direction $confirm $baseConfig $fromProfile $leaveDown)
    }
}

# ============================================================================
# The resource registry (the plan's four: state.json, events tail, config
# summary, analytics rollup). Each read returns the resource text verbatim.
# ============================================================================
$script:McpResources = [ordered]@{}
$script:McpResources['companion://state'] = @{
    name        = 'state.json'
    description = 'The companion committed state (the source of truth between restarts): mode, engine/packs tracking, model selector, notification policy, cost settings, dashboard geometry.'
    mimeType    = 'application/json'
    reader      = {
        try {
            if (-not (Test-Path $script:OpsStateFile)) { return '{"error":"state.json missing"}' }
            return [System.IO.File]::ReadAllText($script:OpsStateFile)
        } catch { return "{`"error`":`"$($_.Exception.Message)`"}" }
    }
}
$script:McpResources['companion://events-tail'] = @{
    name        = 'events.jsonl (tail)'
    description = 'The newest 200 lines of events.jsonl (the structured event log; one JSON object per line, sources ui/worker/mcp).'
    mimeType    = 'text/plain'
    reader      = {
        try {
            if (-not (Test-Path $script:OpsEventsFile)) { return '(events.jsonl absent)' }
            $lines = @(Get-Content $script:OpsEventsFile -Tail 200 -ErrorAction Stop)
            return ($lines -join "`n")
        } catch { return "(events.jsonl unreadable: $($_.Exception.Message))" }
    }
}
$script:McpResources['companion://config-summary'] = @{
    name        = 'basalt_config.json summary'
    description = 'A summary of the engine config: every models[] entry + which one is models[0]/default, the lastActiveModel and the alias holder.'
    mimeType    = 'application/json'
    reader      = {
        try { return (Get-OpsModelRoster | ConvertTo-Json -Depth 12 -Compress) }
        catch { return "{`"error`":`"$($_.Exception.Message)`"}" }
    }
}
$script:McpResources['companion://analytics-rollup'] = @{
    name        = 'analytics rollup (today)'
    description = 'Today analytics CSV summary line: rows, time span, gaps, average decode tps, GPU energy Wh.'
    mimeType    = 'text/plain'
    reader      = {
        try {
            $r = Get-OpsAnalyticsRollup
            if (-not $r.present) { return "no analytics CSV for $($r.date) yet ($($r.file))" }
            return ("{0}: {1} rows, {2} .. {3}, gaps {4}, avg decode {5} tps, GPU energy {6} Wh" -f
                $r.date, $r.rows, $r.firstAt, $r.lastAt,
                $(if ($null -ne $r.gaps) { $r.gaps } else { '-' }),
                $(if ($null -ne $r.decodeAvg) { $r.decodeAvg } else { '-' }),
                $(if ($null -ne $r.energyWh) { $r.energyWh } else { '-' }))
        } catch { return "(rollup failed: $($_.Exception.Message))" }
    }
}

# ============================================================================
# The JSON-RPC 2.0 machinery
# ============================================================================
function Send-McpResponse($obj) {
    # ONE compact JSON object per line on stdout - the framing rule. -Compress is
    # load-bearing (pretty-printing would inject newlines into the channel).
    try {
        $json = $obj | ConvertTo-Json -Depth 64 -Compress
        [Console]::Out.WriteLine($json)
        [Console]::Out.Flush()
    } catch { Write-McpLog "response serialization failed: $($_.Exception.Message)" }
}
function New-McpResult($id, $result) {
    return [ordered]@{ jsonrpc = '2.0'; id = $id; result = $result }
}
function New-McpError($id, [int]$code, [string]$message) {
    return [ordered]@{ jsonrpc = '2.0'; id = $id; error = [ordered]@{ code = $code; message = $message } }
}

function Invoke-McpToolCall($id, $params) {
    # tools/call: unknown tool -> a JSON-RPC ERROR object (the task's pin); a
    # known tool that fails -> an isError RESULT envelope (the MCP convention -
    # the tool ran and reported failure). Both keep the process alive.
    $name = [string](Get-McpArg $params 'name')
    $toolArgs = Get-McpArg $params 'arguments'
    if (-not $name) { return (New-McpError $id -32602 'invalid params: tools/call needs a tool name') }
    if (-not $script:McpTools.Contains($name)) { return (New-McpError $id -32602 "unknown tool: $name") }
    $tool = $script:McpTools[$name]
    $resultObj = $null
    $handlerError = $null
    try {
        $resultObj = & $tool.handler $toolArgs
    } catch {
        $handlerError = [string]$_.Exception.Message
    }
    if ($null -ne $handlerError) {
        $errText = @{ ok = $false; error = $handlerError } | ConvertTo-Json -Depth 8 -Compress
        return (New-McpResult $id ([ordered]@{
            content = @([ordered]@{ type = 'text'; text = $errText })
            isError = $true
        }))
    }
    if ($null -eq $resultObj) { $resultObj = @{ ok = $false; error = 'the tool returned no result' } }
    $text = $resultObj | ConvertTo-Json -Depth 64 -Compress
    return (New-McpResult $id ([ordered]@{
        content = @([ordered]@{ type = 'text'; text = $text })
        isError = $false
    }))
}

function Handle-McpRequest($req) {
    # Returns a response object - or $null for a notification (no response).
    $hasId = $false
    try { $hasId = ($null -ne $req.PSObject.Properties['id']) } catch { $hasId = $false }
    $id = $null
    if ($hasId) { $id = $req.id }
    $method = ''
    $mp = $null
    try { $mp = $req.PSObject.Properties['method'] } catch { }
    if ($mp -and $mp.Value) { $method = [string]$mp.Value }

    if (-not $hasId) {
        # a NOTIFICATION (no id member): process silently, NEVER respond.
        # 'notifications/initialized' needs no server action; unknown
        # notifications are ignored (the JSON-RPC rule).
        return $null
    }
    if (-not $method) { return (New-McpError $id -32600 'invalid Request object (no method)') }

    switch ($method) {
        'initialize' {
            # P7 (audit, 2026-12-29): real protocolVersion negotiation. The
            # client's proposal is honored ONLY when this server speaks it;
            # otherwise - or when the client proposes nothing - the server
            # answers with its preferred version. (The pre-P7 behaviour echoed
            # ANY string back verbatim, telling a client the server spoke a
            # version it might not.) The harness pins: 2025-06-18 in -> 2025-06-18
            # out; unsupported/absent -> the preferred version.
            $pp = ''
            try { $pp = [string](Get-McpArg $req.params 'protocolVersion') } catch { $pp = '' }
            if ($pp -and ($script:McpSupportedProtocols -contains $pp)) { $echo = $pp }
            else { $echo = $script:McpPreferredProtocol }
            $result = [ordered]@{
                protocolVersion = $echo
                capabilities    = [ordered]@{
                    tools     = [ordered]@{ listChanged = $false }
                    resources = [ordered]@{ subscribe = $false; listChanged = $false }
                }
                serverInfo      = [ordered]@{ name = 'basalt-companion'; title = 'Basalt Companion'; version = '1.0.0' }
            }
            return (New-McpResult $id $result)
        }
        'ping' {
            return (New-McpResult $id @{})
        }
        'tools/list' {
            $tools = New-Object System.Collections.Generic.List[object]
            foreach ($k in @($script:McpTools.Keys)) {
                $t = $script:McpTools[$k]
                $tools.Add([ordered]@{ name = $k; description = $t.description; inputSchema = $t.schema })
            }
            return (New-McpResult $id ([ordered]@{ tools = $tools.ToArray() }))
        }
        'tools/call' {
            return (Invoke-McpToolCall $id $req.params)
        }
        'resources/list' {
            $res = New-Object System.Collections.Generic.List[object]
            foreach ($k in @($script:McpResources.Keys)) {
                $r = $script:McpResources[$k]
                $res.Add([ordered]@{ uri = $k; name = $r.name; description = $r.description; mimeType = $r.mimeType })
            }
            return (New-McpResult $id ([ordered]@{ resources = $res.ToArray() }))
        }
        'resources/read' {
            $uri = [string](Get-McpArg $req.params 'uri')
            if (-not $uri -or -not $script:McpResources.Contains($uri)) {
                return (New-McpError $id -32602 "unknown resource: $uri")
            }
            $text = & $script:McpResources[$uri].reader
            if ($null -eq $text) { $text = '' }
            return (New-McpResult $id ([ordered]@{
                contents = @([ordered]@{ uri = $uri; mimeType = $script:McpResources[$uri].mimeType; text = [string]$text })
            }))
        }
        default {
            return (New-McpError $id -32601 "method not found: $method")
        }
    }
}

# ============================================================================
# Main loop - newline-delimited JSON over stdin; clean exit on EOF.
# ============================================================================
function Read-McpLine {
    # P7 (audit, 2026-12-29): a CAPPED replacement for [Console]::In.ReadLine().
    # Returns the line without its terminator; $null at EOF. CR is skipped (the
    # clients write CRLF); LF ends the line. Over $script:McpMaxLineChars the
    # line is REJECTED ($script:McpLastLineOverflow = $true, return '') and its
    # remainder is DRAINED to the next LF so the framing stays aligned - a client
    # dumping megabytes without a newline cannot balloon the process.
    $script:McpLastLineOverflow = $false
    $sb = New-Object System.Text.StringBuilder
    $count = 0
    while ($true) {
        $c = [Console]::In.Read()
        if ($c -lt 0) {
            # EOF: a final line without a terminator is still a line
            if ($sb.Length -eq 0) { return $null }
            return $sb.ToString()
        }
        if ($c -eq 10) { return $sb.ToString() }
        if ($c -eq 13) { continue }
        $count++
        if ($count -gt $script:McpMaxLineChars) {
            $script:McpLastLineOverflow = $true
            while ($true) {
                $d = [Console]::In.Read()
                if ($d -lt 0 -or $d -eq 10) { break }
            }
            return ''
        }
        [void]$sb.Append([char]$c)
    }
}
Write-McpLog "basalt-companion mcp server starting (pid $PID; dir $script:McpDir)"
try {
    while ($true) {
        $line = Read-McpLine
        if ($null -eq $line) { break }                       # stdin EOF - clean exit
        if ($script:McpLastLineOverflow) {
            # over-long line: rejected with the parse error, remainder drained
            Send-McpResponse (New-McpError $null -32700 "parse error - the line exceeds the $($script:McpMaxLineChars)-character cap")
            continue
        }
        if (-not $line.Trim()) { continue }
        $parsed = $null
        try { $parsed = $line | ConvertFrom-Json -ErrorAction Stop } catch { $parsed = $null }
        if ($null -eq $parsed) {
            # unparseable line: the JSON-RPC parse error (id null - the id is unknown)
            Send-McpResponse (New-McpError $null -32700 'parse error - the line is not valid JSON')
            continue
        }
        if ($parsed -is [Array]) {
            # JSON-RPC batch: answer every request element, skip the notifications
            foreach ($item in $parsed) {
                $resp = $null
                try { $resp = Handle-McpRequest $item }
                catch { $resp = (New-McpError (Get-McpArg $item 'id') -32603 "internal error: $($_.Exception.Message)") }
                if ($null -ne $resp) { Send-McpResponse $resp }
            }
            continue
        }
        $resp = $null
        try { $resp = Handle-McpRequest $parsed }
        catch { $resp = (New-McpError (Get-McpArg $parsed 'id') -32603 "internal error: $($_.Exception.Message)") }
        if ($null -ne $resp) { Send-McpResponse $resp }
    }
} catch {
    Write-McpLog "fatal: $($_.Exception.Message)"
} finally {
    try { [Console]::Out.Flush() } catch { }
}
Write-McpLog 'stdin closed - exiting cleanly'
exit 0
