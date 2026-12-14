# verify-companion-gateway.ps1 - headless harness for the Wave A gateway/tailnet
# foundation (G1+G6, 2026-12-14). The M1 stub-fixture pattern (same as
# verify-companion-worker.ps1): stub trees + fixtures under %TEMP%\opencode, dot-source
# the REAL modules (logging + worker.ps1 - which pulls in gateway.ps1 - + status.ps1),
# then exercise:
#   A) Caddyfile parsing (the LIVE config is the single source of truth): the verbatim
#      live Caddyfile (http://IP:PORT site block + indented 'bind' line + the global-
#      options '{' + indented nested blocks), a domain-site+bind variant, a wildcard
#      ':PORT'+bind variant, a bind-with-port variant, a missing file, a no-site file.
#   B) token file: exists + length + fingerprint (first-4 + length), the user/SYSTEM
#      ACL check on a real fixture file, missing/empty degradation.
#   C) the composite verdict truth table via the REAL Get-GatewayStatus over the
#      fixtures (only the OS-facing helpers are stubbed): working / caddy down /
#      caddy-process-without-listener / tailscale down / token missing / token ACL /
#      ip drift / scope wildcard / probe 401-fail / probe 200-fail / probe 000 /
#      backend off / the reserved 'off' verdict / the contract shape.
#   D) the worker's transition events via the REAL Invoke-GatewayProbe: gateway.down
#      and gateway.up exactly once per episode (the burst edge pattern), the
#      tailnet.ip-changed baseline-then-event rule, and token redaction in EVERY
#      events.jsonl line (fingerprint only, never the raw value).
#   E) status.ps1's projection: Update-FromSnapshot tolerates a missing/null 'gateway'
#      key and projects the hashtable when present ($script:gatewayState).
# Run:  pwsh -NoProfile -STA -File <repo>\verify-companion-gateway.ps1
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

$TestRoot = Join-Path $env:TEMP ('opencode\basalt-gateway-verify-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + $PID)
foreach ($d in @('', 'gw', 'runlog', 'strata', 'cache', 'analytics')) { New-Item -ItemType Directory -Path (Join-Path $TestRoot $d) -Force | Out-Null }

# ---------- fixtures ----------
# A1: the LIVE Caddyfile recorded verbatim (2026-12-14) - the shape the real parser
# must handle: column-0 global-options '{', a column-0 site block with scheme, an
# INDENTED 'bind' line, indented nested blocks ('log {', 'route {').
@'
# Basalt remote gateway - tailscale-only listener, Bearer token required.
# LIVE config: started by gateway\autostart.vbs (HKCU Run "BasaltGateway").
# After edits: caddy validate --config this-file, then restart the gateway (see docs\runbook.md).
#
# The token is NOT in this file. autostart.vbs loads it from C:\Basalt\gateway\basalt-token.txt
# into BASALT_GATEWAY_TOKEN. If that env var is missing, Caddy matches the literal
# "{$BASALT_GATEWAY_TOKEN}" -> every request gets 401 (fails closed).
#
# If this machine's Tailscale IP changes: update BOTH the site address and the bind line.
#
# Admin endpoint is OFF: the default 127.0.0.1:2019 sits inside Hyper-V's
# per-boot reserved port ranges (2001-2100 as of 2026-12-13) and caddy exits
# with "bind: ... forbidden by its access permissions" before ever binding :8443.
# Consequence: `caddy reload` is unavailable - every change needs the restart
# below (kill caddy + gateway\autostart.vbs), which the runbook already prescribes.
{
	admin off
}

http://100.69.92.43:8443 {
	bind 100.69.92.43
	log {
		output file C:/Basalt/gateway/access.log {
			roll_size 10MiB
			roll_keep 5
		}
	}
	route {
		@authed header Authorization "Bearer {$BASALT_GATEWAY_TOKEN}"
		reverse_proxy @authed http://127.0.0.1:8081 {
			header_up Host 127.0.0.1:8081
		}
		respond "unauthorized" 401
	}
}
'@ | Set-Content -Path "$TestRoot\gw\Caddyfile" -Encoding UTF8
# A2: domain site + bind line (the ip comes ONLY from the bind line)
@'
# variant: domain site address, ip via the bind line
{
	admin off
}

example.com {
	bind 100.69.92.43
	reverse_proxy http://127.0.0.1:8081
}
'@ | Set-Content -Path "$TestRoot\gw\Caddyfile-domain" -Encoding UTF8
# A3: wildcard site + bind line (port from the site address, ip from bind)
@'
:8443 {
	bind 100.69.92.43
}
'@ | Set-Content -Path "$TestRoot\gw\Caddyfile-wildcard" -Encoding UTF8
# A5: domain site + bind WITH port (both sides from the bind line)
@'
example.com {
	bind 100.69.92.43:9000
}
'@ | Set-Content -Path "$TestRoot\gw\Caddyfile-bindport" -Encoding UTF8
# A6: no site block at all (only global options + comments)
@'
# nothing here but options
{
	admin off
}
'@ | Set-Content -Path "$TestRoot\gw\Caddyfile-nosite" -Encoding UTF8
# B: the token fixture - 43 chars, NO trailing newline (the live file's exact shape);
# the fingerprint must read 'IVXD... (43 chars)' and the raw value must never appear
# in a detail/event string.
$fixtureToken = 'IVXD' + ('T' * 39)
[System.IO.File]::WriteAllText("$TestRoot\gw\basalt-token.txt", $fixtureToken)
# B/C6: a second token file whose DACL is USER-only (SYSTEM is NOT in it) - the
# negative path of the real Test-GatewayTokenAcl (the check wants user AND SYSTEM).
# NB: the file must stay READABLE by the harness user (the owner has no implicit
# data-read on Windows), so the negative is "no SYSTEM", not "no user".
$tokBadAcl = "$TestRoot\gw\basalt-token-badacl.txt"
[System.IO.File]::WriteAllText($tokBadAcl, $fixtureToken)
$aclBad = Get-Acl -Path $tokBadAcl
$aclBad.SetAccessRuleProtection($true, $false)
foreach ($ace in @($aclBad.Access)) { $aclBad.RemoveAccessRule($ace) | Out-Null }
$aclBad.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule([System.Security.Principal.WindowsIdentity]::GetCurrent().Name, 'FullControl', 'Allow')))
Set-Acl -Path $tokBadAcl -AclObject $aclBad

# ---------- dot-source the REAL modules (logging, then worker - which pulls in
# gateway.ps1 - then status.ps1). The worker's $Cfg carries the Gateway* keys so the
# ContainsKey-guarded seam itself is exercised; cancel is pre-set (M1 pattern) so the
# main loop exits at its first check and the harness drives everything itself. ----------
$Dir            = $TestRoot
$ShowDashboard  = $false
$LogFile        = "$TestRoot\companion.log"
. "$ModDir\logging.ps1"

$Cfg = @{
    Dir               = $TestRoot
    BasaltDir         = $TestRoot
    LogFile           = "$TestRoot\companion.log"
    StatusUrl         = 'http://127.0.0.1:8081/v1/status'
    RunLogDir         = "$TestRoot\runlog"
    HoEngineLog       = "$TestRoot\strata\handoff.engine.log"
    EngineCacheRoot   = "$TestRoot\cache"
    ModulesDir        = $ModDir
    WorkerScript      = Join-Path $ModDir 'worker.ps1'
    Mode              = 'basalt'
    # Wave A: the gateway paths through the $Cfg seam -> the fixture tree
    GatewayRepoDir    = $TestRoot
    GatewayCaddyfile  = "$TestRoot\gw\Caddyfile"
    GatewayTokenFile  = "$TestRoot\gw\basalt-token.txt"
    GatewayAccessLog  = "$TestRoot\gw\access.log"
    GatewayStartupLog = "$TestRoot\gw\caddy-startup.log"
    GatewayAutostart  = "$TestRoot\gw\autostart.vbs"
    GatewayVerifyPs   = "$TestRoot\gw\verify.ps1"
    GatewayRotatePs   = "$TestRoot\gw\rotate-token.ps1"
}
$Ctl = New-Object 'System.Collections.Concurrent.ConcurrentDictionary[string,object]'
$null = $Ctl.TryAdd('cancel', $true)   # the main loop exits at its first check
$Queue = New-Object System.Collections.Concurrent.ConcurrentQueue[object]
. "$ModDir\worker.ps1" -Ctl $Ctl -Queue $Queue -Cfg $Cfg
. "$ModDir\status.ps1"
Write-Host "worker.ps1 + gateway.ps1 + status.ps1 dot-sourced (loop exited via cancel); harness root: $TestRoot"

# ---------- tiny test framework (same pattern as the sibling harnesses) ----------
$script:harnessPass = 0; $script:harnessFail = 0
function Check([bool]$cond, [string]$name) {
    if ($cond) { $script:harnessPass++; Write-Host "  PASS: $name" }
    else       { $script:harnessFail++; Write-Host "  FAIL: $name" }
}

# ---------- the stubbable OS-facing helpers (the M1 pattern: redefine over the real
# ones; Get-GatewayStatus / the Caddyfile parser / the token reader stay REAL) ----------
$script:stubListeners    = @('100.69.92.43')
$script:stubCaddyProc    = $true
$script:stubTailscaleIp  = '100.69.92.43'
$script:stubNoTok        = '401'
$script:stubTok          = '200'
function Get-GatewayListenerAddresses([int]$port) {
    if ($null -eq $script:stubListeners) { return @() }
    return @($script:stubListeners)
}
function Test-GatewayCaddyProcess { return [bool]$script:stubCaddyProc }
function Get-TailscaleIpv4 { return $script:stubTailscaleIp }
function Invoke-GatewayHttpCode([string]$url, [string]$token, [int]$timeoutSec = 10) {
    if ($token) { return [string]$script:stubTok }
    return [string]$script:stubNoTok
}
function Reset-GatewayStubs {
    $script:stubListeners   = @('100.69.92.43')
    $script:stubCaddyProc   = $true
    $script:stubTailscaleIp = '100.69.92.43'
    $script:stubNoTok       = '401'
    $script:stubTok         = '200'
    $script:GatewayCaddyfile = "$TestRoot\gw\Caddyfile"
    $script:GatewayTokenFile = "$TestRoot\gw\basalt-token.txt"
    $script:GatewayWanted    = $true
}
function Get-GwEvents([string]$name) {
    # events.jsonl lines of one event name (the worker's own Write-Event wrote them)
    $f = Join-Path $Dir 'events.jsonl'
    $out = @()
    if (-not (Test-Path $f)) { return $out }
    foreach ($ln in @(Get-Content $f)) {
        if (-not $ln) { continue }
        try { $o = $ln | ConvertFrom-Json } catch { continue }
        if ([string]$o.event -eq $name) { $out += $o }
    }
    return $out
}

# ============================================================================
Write-Host ''
Write-Host 'Section A: Caddyfile parsing - the LIVE config is the single source of truth'
# ---- A0: the $Cfg seam forwarded the gateway paths into the worker scope ----
Check ($script:GatewayCaddyfile -eq "$TestRoot\gw\Caddyfile") 'worker $Cfg seam: GatewayCaddyfile forwarded into the module scope'
Check ($script:GatewayTokenFile -eq "$TestRoot\gw\basalt-token.txt") 'worker $Cfg seam: GatewayTokenFile forwarded into the module scope'
# ---- A1: the verbatim live Caddyfile ----
$b = Get-GatewayCaddyBind "$TestRoot\gw\Caddyfile"
Check ($b.ip -eq '100.69.92.43') 'live Caddyfile: bind ip parsed from the site address'
Check ($b.port -eq 8443) 'live Caddyfile: port parsed from the site address'
Check ($b.siteAddress -eq 'http://100.69.92.43:8443') 'live Caddyfile: site address captured (scheme kept verbatim)'
Check ($b.source -like '*bind*') 'live Caddyfile: the indented bind line was also seen (source mentions bind)'
# ---- A2: domain site + bind line ----
$b = Get-GatewayCaddyBind "$TestRoot\gw\Caddyfile-domain"
Check ($b.ip -eq '100.69.92.43' -and $null -eq $b.port) 'domain site: ip from the bind line, port stays $null'
Check ($b.siteAddress -eq 'example.com') 'domain site: site address captured'
# ---- A3: wildcard site + bind ----
$b = Get-GatewayCaddyBind "$TestRoot\gw\Caddyfile-wildcard"
Check ($b.port -eq 8443 -and $b.ip -eq '100.69.92.43') 'wildcard site: port from the site address, ip from bind'
# ---- A4: missing file ----
$b = Get-GatewayCaddyBind "$TestRoot\gw\does-not-exist"
Check ($null -eq $b.ip -and $null -eq $b.port -and $null -eq $b.siteAddress) 'missing Caddyfile: every field $null (no throw)'
# ---- A5: bind WITH port ----
$b = Get-GatewayCaddyBind "$TestRoot\gw\Caddyfile-bindport"
Check ($b.ip -eq '100.69.92.43' -and $b.port -eq 9000) 'bind line with ip:port form: both parsed'
# ---- A6: no site block ----
$b = Get-GatewayCaddyBind "$TestRoot\gw\Caddyfile-nosite"
Check ($null -eq $b.siteAddress -and $null -eq $b.ip) 'global-options-only Caddyfile: no site block found'

# ============================================================================
Write-Host ''
Write-Host 'Section B: token file - exists + ACL + fingerprint (never the value)'
# ---- B1: the fixture (43 chars, no trailing newline) ----
$t = Get-GatewayTokenInfo "$TestRoot\gw\basalt-token.txt"
Check ($t.exists -and $t.length -eq 43) 'token fixture: exists, length 43 (trimmed)'
Check ($t.fingerprint -eq 'IVXD... (43 chars)') 'token fingerprint = first-4 + length'
Check ($t.token -eq $fixtureToken) 'the raw token is available to the caller (.token) for probing'
# ---- B2: the REAL ACL check on a fixture file (user+SYSTEM inherited in %TEMP%) ----
Check ($t.aclOk) 'token ACL: user + SYSTEM on a normal fixture file (real Get-Acl path)'
# ---- B3: missing file ----
$t = Get-GatewayTokenInfo "$TestRoot\gw\nope.txt"
Check (-not $t.exists -and $null -eq $t.fingerprint -and $null -eq $t.token) 'missing token file: exists=$false, no fingerprint, no token'
# ---- B4: empty/whitespace-only ----
[System.IO.File]::WriteAllText("$TestRoot\gw\basalt-token-empty.txt", "   `r`n")
$t = Get-GatewayTokenInfo "$TestRoot\gw\basalt-token-empty.txt"
Check (-not $t.exists) 'whitespace-only token file: exists=$false (trimmed empty)'

# ============================================================================
Write-Host ''
Write-Host 'Section C: composite verdict truth table - the REAL Get-GatewayStatus'
# ---- C1: everything up -> working + the contract shape ----
Reset-GatewayStubs
$st = Get-GatewayStatus $true
Check ($st.verdict -eq 'working') 'all up + backend ok -> working'
Check ($st.detail -eq 'remote path ok (caddy + tailscale + token + backend)') 'working detail pinned verbatim'
Check ($st.caddyUp -and $st.scopeOk -and $st.tokenOk -and $st.tailscaleUp -and $st.backendOk) 'all component flags true on working'
Check ($st.ipDrift -eq $false) 'no drift -> ipDrift $false (not $null)'
Check ($st.ip -eq '100.69.92.43' -and $st.port -eq 8443) 'ip/port come from the LIVE Caddyfile parse (end to end)'
Check ($st.liveIp -eq '100.69.92.43' -and $st.tokenFingerprint -eq 'IVXD... (43 chars)') 'extensions: liveIp + tokenFingerprint present'
$contractKeys = @('verdict','caddyUp','scopeOk','tokenOk','tailscaleUp','ipDrift','backendOk','detail','ip','port','liveIp','tokenFingerprint')
$missing = @(); foreach ($k in $contractKeys) { if (-not $st.ContainsKey($k)) { $missing += $k } }
Check ($missing.Count -eq 0) ('contract shape: every key present' + $(if ($missing.Count) { " (missing: $($missing -join ', '))" } else { '' }))
Check (-not ($st.detail -like "*$fixtureToken*")) 'the raw token never appears in the detail string'
# ---- C2: caddy down (no listener, no process) ----
$script:stubListeners = @(); $script:stubCaddyProc = $false
$st = Get-GatewayStatus $true
Check ($st.verdict -eq 'down' -and -not $st.caddyUp) 'no listener + no process -> down'
Check ($st.detail -like '*no listener on port 8443*') 'down detail names the port'
# ---- C3: the silent-start-crash case (process up, listener gone) ----
$script:stubCaddyProc = $true
$st = Get-GatewayStatus $true
Check ($st.verdict -eq 'down' -and $st.detail -like '*caddy process up but no listener*check caddy-startup.log*') 'process up but no listener -> down + the caddy-startup.log hint'
# ---- C4: tailscale down ----
Reset-GatewayStubs
$script:stubTailscaleIp = $null
$st = Get-GatewayStatus $true
Check ($st.verdict -eq 'down' -and -not $st.tailscaleUp) 'tailscale down -> down (the path is broken at the root)'
Check ($null -eq $st.ipDrift) 'tailscale down -> ipDrift $null (unknown, NOT false)'
Check ($st.detail -like '*tailscale down*') 'down detail names tailscale'
# ---- C5: token missing -> degraded (path up) ----
Reset-GatewayStubs
$script:GatewayTokenFile = "$TestRoot\gw\nope.txt"
$st = Get-GatewayStatus $true
Check ($st.verdict -eq 'degraded' -and -not $st.tokenOk -and $st.caddyUp -and $st.tailscaleUp) 'token missing -> degraded (path up but token off)'
Check ($st.detail -like '*token file missing or empty*') 'degraded detail names the token file'
# ---- C6: token ACL incomplete (SYSTEM-only DACL, the REAL check) ----
Reset-GatewayStubs
$script:GatewayTokenFile = $tokBadAcl
$st = Get-GatewayStatus $true
Check ($st.verdict -eq 'degraded' -and -not $st.tokenOk) 'token ACL missing SYSTEM -> degraded'
Check ($st.detail -like '*ACL incomplete*' -and $st.detail -like '*IVXD... (43 chars)*') 'ACL detail carries the fingerprint'
Check (-not ($st.detail -like "*$fixtureToken*")) 'ACL detail redacts the raw token'
# ---- C7: ip drift ----
Reset-GatewayStubs
$script:stubTailscaleIp = '100.77.77.77'
$st = Get-GatewayStatus $true
Check ($st.verdict -eq 'degraded' -and $st.ipDrift -eq $true) 'caddyfile 100.69.92.43 vs tailscale 100.77.77.77 -> degraded + ipDrift $true'
Check ($st.detail -like '*ip drift*100.69.92.43*100.77.77.77*') 'drift detail names BOTH addresses'
# ---- C8: scope wildcard ----
Reset-GatewayStubs
$script:stubListeners = @('0.0.0.0', '100.69.92.43')
$st = Get-GatewayStatus $true
Check ($st.verdict -eq 'degraded' -and -not $st.scopeOk -and $st.caddyUp) 'wildcard listener -> degraded (scope wrong, caddy up)'
Check ($st.detail -like '*listener scope wrong*') 'scope detail pinned'
# ---- C9/C10/C13: the 401/200 gauntlet ----
Reset-GatewayStubs
$script:stubNoTok = '200'
$st = Get-GatewayStatus $true
Check ($st.verdict -eq 'degraded' -and $st.detail -like '*unauth probe: got 200 (want 401)*') 'no-token probe 200 (want 401) -> degraded + exact detail'
Reset-GatewayStubs
$script:stubTok = '401'
$st = Get-GatewayStatus $true
Check ($st.verdict -eq 'degraded' -and $st.detail -like '*auth probe: got 401 (want 200)*') 'token probe 401 (want 200) -> degraded + exact detail'
Reset-GatewayStubs
$script:stubNoTok = '000'; $script:stubTok = '000'
$st = Get-GatewayStatus $true
Check ($st.verdict -eq 'degraded' -and $st.detail -like '*unauth probe: got 000*' -and $st.detail -like '*auth probe: got 000*') 'both probes 000 -> degraded, both named'
# ---- C11: backend off ----
Reset-GatewayStubs
$st = Get-GatewayStatus $false
Check ($st.verdict -eq 'degraded' -and -not $st.backendOk) 'backend down -> degraded (never "working" while 8081 is dark)'
Check ($st.detail -like '*backend down on 8081*') 'backend detail pinned'
# ---- C12: the reserved 'off' verdict (Wave B S4) ----
Reset-GatewayStubs
$script:GatewayWanted = $false
$script:stubListeners = @(); $script:stubCaddyProc = $false
$st = Get-GatewayStatus $true
Check ($st.verdict -eq 'off' -and $st.detail -eq 'remote access deliberately off (caddy stopped on purpose)') 'deliberate stop (wanted=$false, caddy down, tailnet up) -> off'
$script:stubListeners = @('100.69.92.43')
$st = Get-GatewayStatus $true
Check ($st.verdict -eq 'working') 'wanted=$false but caddy RUNNING -> normal verdict (off never masks a live gateway)'
Reset-GatewayStubs

# ============================================================================
Write-Host ''
Write-Host 'Section D: worker transition events - Invoke-GatewayProbe (burst edge pattern)'
Reset-GatewayStubs
$script:gatewayLastVerdict = $null
$script:gatewayLastLiveIp  = $null
$script:statusOk = $true
$evFile = Join-Path $Dir 'events.jsonl'
if (Test-Path $evFile) { Remove-Item $evFile -Force }
# ---- D1: first probe on a healthy path -> NO transition events (baseline) ----
Invoke-GatewayProbe
Check ($script:gatewayState.verdict -eq 'working') 'probe 1: gatewayState published (working)'
Check (@(Get-GwEvents 'gateway.down').Count -eq 0 -and @(Get-GwEvents 'gateway.up').Count -eq 0) 'probe 1: no down/up events on the first observation'
Check ($script:gatewayLastVerdict -eq 'working' -and $script:gatewayLastLiveIp -eq '100.69.92.43') 'probe 1: episode latch + live-ip baseline recorded silently'
# ---- D2: entering 'down' -> exactly one gateway.down ----
$script:stubListeners = @(); $script:stubCaddyProc = $false
Invoke-GatewayProbe
$gd = @(Get-GwEvents 'gateway.down')
Check ($script:gatewayState.verdict -eq 'down') 'probe 2: verdict down'
Check ($gd.Count -eq 1) 'probe 2: exactly one gateway.down event'
Check ($gd.Count -eq 1 -and $gd[0].detail.reason -like '*no listener on port 8443*') 'gateway.down detail carries the probe reason'
Check ($gd.Count -eq 1 -and $gd[0].source -eq 'worker') 'gateway.down source = worker'
# ---- D3: leaving 'down' -> exactly one gateway.up ----
$script:stubListeners = @('100.69.92.43'); $script:stubCaddyProc = $true
Invoke-GatewayProbe
$gu = @(Get-GwEvents 'gateway.up')
Check ($gu.Count -eq 1 -and $gu[0].detail.verdict -eq 'working') 'probe 3: leaving down -> one gateway.up carrying the new verdict'
Check ($script:gatewayLastVerdict -eq 'working') 'probe 3: latch updated'
# ---- D4: a NEW episode fires again (one per episode, not per change) ----
$script:stubListeners = @()
Invoke-GatewayProbe
Check (@(Get-GwEvents 'gateway.down').Count -eq 2) 'probe 4: a second down episode records a second gateway.down'
# ---- D5: drift while down-ending -> gateway.up (degraded) + tailnet.ip-changed ----
$script:stubListeners = @('100.69.92.43')
$script:stubTailscaleIp = '100.77.77.77'
Invoke-GatewayProbe
$gu2 = @(Get-GwEvents 'gateway.up')
Check ($gu2.Count -eq 2 -and $gu2[1].detail.verdict -eq 'degraded') 'probe 5: down -> degraded also ends the episode (gateway.up, verdict degraded)'
$ipc = @(Get-GwEvents 'tailnet.ip-changed')
Check ($ipc.Count -eq 1 -and $ipc[0].detail.from -eq '100.69.92.43' -and $ipc[0].detail.to -eq '100.77.77.77') 'tailnet.ip-changed: from/to pinned (the drift event)'
Check ($ipc.Count -eq 1 -and $ipc[0].detail.ipDrift -eq $true) 'tailnet.ip-changed carries ipDrift=true'
# ---- D6: baseline-then-event for plain IP changes (no drift) ----
$script:stubTailscaleIp = '100.69.92.43'
Invoke-GatewayProbe
Check (@(Get-GwEvents 'tailnet.ip-changed').Count -eq 2) 'probe 6: returning to the caddyfile IP is an ip-changed event too (renumber, not drift)'
$script:gatewayLastLiveIp = $null
$script:stubTailscaleIp = '100.88.88.88'
Invoke-GatewayProbe
Check (@(Get-GwEvents 'tailnet.ip-changed').Count -eq 2 -and $script:gatewayLastLiveIp -eq '100.88.88.88') 'probe 7: a NULL baseline records silently (no event), latch updated'
$script:stubTailscaleIp = '100.69.92.43'
Invoke-GatewayProbe
Check (@(Get-GwEvents 'tailnet.ip-changed').Count -eq 3) 'probe 8: the next change after the baseline fires'
# ---- D7: token redaction across EVERY events.jsonl line ----
Reset-GatewayStubs
$script:gatewayLastVerdict = $null; $script:gatewayLastLiveIp = $null
$script:GatewayTokenFile = $tokBadAcl
$script:stubListeners = @()
Invoke-GatewayProbe    # down (ACL-bad token does not matter here)
$script:stubListeners = @('100.69.92.43')
Invoke-GatewayProbe    # degraded (ACL) -> leaves down -> gateway.up detail carries the fingerprint
$leaked = 0; $evOk = $true; $evCount = 0
foreach ($ln in @(Get-Content $evFile)) {
    if (-not $ln) { continue }
    $evCount++
    if ($ln -like "*$fixtureToken*") { $leaked++ }
    try { $null = $ln | ConvertFrom-Json } catch { $evOk = $false }
}
Check ($evOk) 'every events.jsonl line parses as JSON (M5 contract)'
Check ($leaked -eq 0) "the raw token never crosses an event boundary ($evCount lines scanned)"
$guLast = @(Get-GwEvents 'gateway.up') | Select-Object -Last 1
Check ($null -ne $guLast -and $guLast.detail.reason -like '*ACL incomplete*' -and $guLast.detail.reason -like '*IVXD... (43 chars)*') 'the ACL-fault episode event carries fingerprint-only reason'
Reset-GatewayStubs

# ============================================================================
Write-Host ''
Write-Host 'Section E: status.ps1 projection - Update-FromSnapshot tolerates $null'
function New-FakeSnap($gatewayPresent, $gatewayValue) {
    $s = @{
        type = 'snap'; seq = 1; ts = '2026-12-14 00:00:00'
        statusOk = $true; statusRaw = $null; modeDetected = 'basalt'
        samples = @(); gapToday = 0; ramToday = 0
        gapEvents = @(); ramEvents = @()
        health = 'green'; healthWhy = ''
        burst = $null; alert = $null
        serveTreeCount = 0; launcherCount = 0
        liveRate = $null; lastDone = $null; expertHit = $null
        machineFb = $null; thermal = $null; engineLog = $null; daily = @()
    }
    if ($gatewayPresent) { $s['gateway'] = $gatewayValue }
    return $s
}
# ---- E1: a snapshot WITHOUT the gateway key (pre-Wave-A shape / pre-first-probe) ----
$script:gatewayState = 'sentinel'
Update-FromSnapshot (New-FakeSnap $false $null)
Check ($null -eq $script:gatewayState) 'missing gateway key -> $script:gatewayState $null (no crash, stale value cleared)'
# ---- E2: the hashtable projects ----
Reset-GatewayStubs
$gwReal = Get-GatewayStatus $true
Update-FromSnapshot (New-FakeSnap $true $gwReal)
Check ($null -ne $script:gatewayState -and $script:gatewayState.verdict -eq 'working') 'gateway hashtable projects onto $script:gatewayState verbatim'
Check ($script:gatewayState.ip -eq '100.69.92.43' -and $script:gatewayState.tokenFingerprint -eq 'IVXD... (43 chars)') 'the projection keeps the extension fields (GB codes against them)'
# ---- E3: an explicit $null (worker state before its first probe) ----
Update-FromSnapshot (New-FakeSnap $true $null)
Check ($null -eq $script:gatewayState) 'explicit gateway=$null -> $script:gatewayState $null (the pre-first-probe window)'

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