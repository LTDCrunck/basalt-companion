# verify-companion-gateway.ps1 - headless harness for the Wave A gateway/tailnet
# foundation (G1+G6, 2026-12-14) EXTENDED for the Wave B data layer (S1+S2+S5+S6,
# 2026-12-14). The M1 stub-fixture pattern (same as verify-companion-worker.ps1):
# stub trees + fixtures under %TEMP%\opencode, dot-source the REAL modules
# (logging + worker.ps1 - which pulls in gateway.ps1 - + status.ps1), then exercise:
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
#      key and projects the hashtable when present ($script:gatewayState); PLUS the
#      Wave B fields (gatewayAccess/gatewayPeers/gatewayAlert): missing keys project
#      $null, present values project verbatim, and status.ps1 toasts NOTHING for the
#      S5 alert (the toast is timers.ps1's - GD reconciliation 2026-12-14).
#   F) Wave B S1 access-log analytics: Parse-GatewayAccessLine on fixture Caddy JSON
#      lines (epoch float/int ts, remote_ip, status; junk degradation), the counter
#      funnel's remote/own/loopback/401/old classification, the Read-GatewayAccessLog
#      end-to-end tail (incremental offsets, day-boundary reset), the localToday
#      engine-delta formula (engine restart + engine-down degradation) and the
#      gatewayAccess contract shape (the pre-first-cycle $null window).
#   G) Wave B S2 peer parsing: ConvertFrom-TailscaleStatusPeers on the CONFIRMED live
#      .Peer shape (a PSCustomObject keyed by public key - the Wave A empty-peer-list
#      trap), the LastSeen-zero -> LastHandshake fallback, the zero-peer @() vs
#      failed-probe $null distinction, and the Get-TailscalePeers failure path.
#   H) Wave B S5 the gateway-alert episode latch: the 5-min sustain gate, one message
#      per episode (persistent), the 30-min re-alert window (message grows), NO
#      op-suppression (design decision 5), recovery ('working'/'off') clears,
#      'degraded' latches too, the alert.fire event (domain=gateway) + the ntfy call.
#      PLUS the S4 Ctl seam (Sync-GatewayWanted: the tray toggle rides the Ctl
#      dictionary across the runspace boundary) and the end-to-end 'off' verdict.
#   I) Wave B S6 the remote-in-flight heuristic: in_flight 0 -> 0, engine down ->
#      $null, remote-recent + no-local-recent -> attributed, local-recent or stale
#      remote -> $null (attribution unknown - the engine has no source field).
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
$repoRoot = $PSScriptRoot
if (-not (Test-Path (Join-Path $repoRoot 'modules\worker.ps1'))) {
    # three-step root resolution: own directory -> parent (tests\) -> production path
    $parent = Split-Path $PSScriptRoot -Parent
    if ($parent -and (Test-Path (Join-Path $parent 'modules\worker.ps1'))) { $repoRoot = $parent }
    elseif (Test-Path 'C:\Basalt\companion\modules\worker.ps1') { $repoRoot = 'C:\Basalt\companion' }
}
$ModDir = Join-Path $repoRoot 'modules'

$TestRoot = Join-Path $env:TEMP ('opencode\basalt-gateway-verify-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + $PID)
foreach ($d in @('', 'gw', 'runlog', 'strata', 'cache', 'analytics')) { New-Item -ItemType Directory -Path (Join-Path $TestRoot $d) -Force | Out-Null }

# ---------- fixtures ----------
# A1: the LIVE Caddyfile recorded verbatim (2026-12-14) - the LITERAL-IP shape the
# real parser must still handle: column-0 global-options '{', a column-0 site block
# with scheme, an INDENTED 'bind' line, indented nested blocks ('log {', 'route {').
# (Production switched to the env-placeholder shape on 2026-12-29 - A7 below.)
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
# A7: the PRODUCTION env-placeholder shape (2026-12-29): the bind IP is
# {$BASALT_TAILNET_IP:127.0.0.1} - autostart.vbs injects the real tailscale IP at
# every start, so the config pins the PORT but not the IP: ip stays $null, ipEnv
# records the env name; Get-GatewayStatus folds the live tailscale IP in (C13/C14).
@'
# variant: the production env-placeholder shape (2026-12-29)
{
	admin off
}

http://{$BASALT_TAILNET_IP:127.0.0.1}:8443 {
	bind {$BASALT_TAILNET_IP:127.0.0.1}
	reverse_proxy http://127.0.0.1:8081
}
'@ | Set-Content -Path "$TestRoot\gw\Caddyfile-env" -Encoding UTF8
# A8: env-placeholder site address + LITERAL bind (the bind WINS for the IP - the
# placeholder only means 'this line carries no literal IP')
@'
# variant: placeholder site + literal bind line
{
	admin off
}

http://{$BASALT_TAILNET_IP:127.0.0.1}:8443 {
	bind 100.69.92.43
	reverse_proxy http://127.0.0.1:8081
}
'@ | Set-Content -Path "$TestRoot\gw\Caddyfile-envbind" -Encoding UTF8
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
$script:stubProbeUrls = @()
function Invoke-GatewayHttpCode([string]$url, [string]$token, [int]$timeoutSec = 10) {
    $script:stubProbeUrls += $url   # C13: the placeholder fold must probe the LIVE ip
    if ($token) { return [string]$script:stubTok }
    return [string]$script:stubNoTok
}
function Reset-GatewayStubs {
    $script:stubListeners   = @('100.69.92.43')
    $script:stubCaddyProc   = $true
    $script:stubTailscaleIp = '100.69.92.43'
    $script:stubNoTok       = '401'
    $script:stubTok         = '200'
    $script:stubProbeUrls   = @()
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
# ---- A7: the production env-placeholder shape (2026-12-29) ----
$b = Get-GatewayCaddyBind "$TestRoot\gw\Caddyfile-env"
Check ($b.port -eq 8443) 'env placeholder: the literal port parses from the site address'
Check ($null -eq $b.ip) 'env placeholder: no literal IP in the config (ip stays $null)'
Check ($b.ipEnv -eq 'BASALT_TAILNET_IP') 'env placeholder: ipEnv records the env name'
Check ($b.siteAddress -eq 'http://{$BASALT_TAILNET_IP:127.0.0.1}:8443') 'env placeholder: site address captured verbatim'
Check ($b.source -eq 'site') 'env placeholder: source stays site (a placeholder bind adds no IP)'
# ---- A8: placeholder site + literal bind (the bind wins) ----
$b = Get-GatewayCaddyBind "$TestRoot\gw\Caddyfile-envbind"
Check ($b.ip -eq '100.69.92.43' -and $b.port -eq 8443) 'placeholder site + literal bind: the bind IP wins, the site port stands'
Check ($b.source -like '*bind*') 'placeholder site + literal bind: source marks the bind win'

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
# ---- C13: the env-placeholder Caddyfile (production shape, 2026-12-29): the LIVE
#      tailscale IP folds in - working verdict, BOTH probe legs hit the live ip,
#      ipDrift stays $null (the config pins no IP -> nothing to drift against).
Reset-GatewayStubs
$script:GatewayCaddyfile = "$TestRoot\gw\Caddyfile-env"
$st = Get-GatewayStatus $true
Check ($st.verdict -eq 'working') 'env-placeholder Caddyfile: all up -> working (the live tailscale IP folds in)'
Check ($st.detail -eq 'remote path ok (caddy + tailscale + token + backend)') 'env-placeholder: the working detail pins verbatim (no extra problems)'
Check ($null -eq $st.ip -and $st.port -eq 8443) 'env-placeholder: the status ip field is $null (config truth), the port comes from the config'
Check ($st.ipDrift -eq $null) 'env-placeholder: ipDrift stays $null (unknown, NOT false - there is no config IP)'
Check ($st.scopeOk) 'env-placeholder: scope verified against the live tailscale IP'
Check ($script:stubProbeUrls.Count -ge 2 -and @($script:stubProbeUrls | Where-Object { $_ -notmatch '^http://100\.69\.92\.43:8443/' }).Count -eq 0) 'env-placeholder: BOTH probe legs hit the LIVE tailscale IP'
# ---- C14: env-placeholder + a post-start IP change: the old IP keeps listening,
#      the live IP differs -> scope mismatch -> degraded (drift detection survives).
Reset-GatewayStubs
$script:GatewayCaddyfile = "$TestRoot\gw\Caddyfile-env"
$script:stubTailscaleIp = '100.77.88.99'   # the IP changed after the last gateway start
$st = Get-GatewayStatus $true
Check ($st.verdict -eq 'degraded' -and -not $st.scopeOk) 'env-placeholder + IP change: scope mismatch -> degraded (not working)'
Check ($st.detail -like '*listener scope wrong*100.77.88.99*') 'env-placeholder + IP change: the scope mismatch names the live IP'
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
# ---- E4-E6: the Wave B projections (gatewayAccess/gatewayPeers/gatewayAlert) ----
# A Toast stub: the S5 toast belongs to timers.ps1 (GD reconciliation 2026-12-14) -
# the stub PINS that status.ps1 toasts NOTHING (the real Toast lives in tray.ps1,
# which this harness never dot-sources; status.ps1's call is try/caught anyway).
$script:toastLog = @()
function Toast([string]$t, [string]$m, [string]$i) { $script:toastLog += "$t|$m|$i" }
function Get-GwToastCount { @($script:toastLog | Where-Object { $_ -like 'Gateway alert|*' }).Count }
# ---- E4: a legacy-shape snapshot (NO Wave B keys) projects $null, clears stale ----
$script:gatewayAccess = 'sentinel'; $script:gatewayPeers = 'sentinel'; $script:gatewayAlert = 'sentinel'
Update-FromSnapshot (New-FakeSnap $false $null)
Check ($null -eq $script:gatewayAccess -and $null -eq $script:gatewayPeers -and $null -eq $script:gatewayAlert) 'missing Wave B keys -> all three project $null (no crash, stale values cleared)'
# ---- E5: the Wave B fields project verbatim + the first toast ----
$wb = New-FakeSnap $false $null
$wb['gatewayAccess'] = @{ remoteToday = 3; localToday = 2; unauth401 = 1; lastRemoteAgo = '5m ago'; remoteInFlight = $null }
$wb['gatewayPeers']  = @(@{ dnsName = 'peer-01.example.ts.net'; online = $true; lastSeen = '2m ago' })
$wb['gatewayAlert']  = 'Gateway down sustained 5 min - no listener on port 8443'
Update-FromSnapshot $wb
Check ($script:gatewayAccess -and $script:gatewayAccess.remoteToday -eq 3 -and $script:gatewayAccess.lastRemoteAgo -eq '5m ago' -and $script:gatewayAccess.ContainsKey('remoteInFlight')) 'gatewayAccess projects verbatim (the S1 contract shape)'
Check ($script:gatewayPeers -and @($script:gatewayPeers).Count -eq 1 -and $script:gatewayPeers[0].dnsName -eq 'peer-01.example.ts.net' -and $script:gatewayPeers[0].online) 'gatewayPeers projects verbatim (the S2 contract shape)'
Check ($script:gatewayAlert -eq $wb['gatewayAlert']) 'gatewayAlert projects verbatim (the S5 message)'
Check ((Get-GwToastCount) -eq 0) 'S5: status.ps1 toasts NOTHING - the toast belongs to timers.ps1 (GD reconciliation 2026-12-14; a toast here double-fired every episode)'
# ---- E6: the projection tracks the persistent message; status.ps1 still never toasts ----
Update-FromSnapshot $wb   # the same persistent message again
Check ((Get-GwToastCount) -eq 0 -and $script:gatewayAlert -eq $wb['gatewayAlert']) 'S5: the persistent message stays projected (no re-toast from status.ps1)'
$wb['gatewayAlert'] = 'Gateway down sustained 35 min - no listener on port 8443'   # a re-alert edge
Update-FromSnapshot $wb
Check ((Get-GwToastCount) -eq 0 -and $script:gatewayAlert -like '*sustained 35 min*') 'S5: a re-alert message updates the projection (the re-toast edge is timers.ps1'"'"'s)'
$wb['gatewayAlert'] = $null   # recovered
Update-FromSnapshot $wb
Check ($null -eq $script:gatewayAlert -and (Get-GwToastCount) -eq 0) 'S5: recovery ($null) clears the projection'

# ============================================================================
Write-Host ''
Write-Host 'Section F: Wave B S1 access-log analytics - the REAL parse + counter funnel'
function Reset-GatewayAccessFixtures {
    $script:gwAccessDate   = Get-Date -Format 'yyyyMMdd'
    $script:gwAccessStats  = @{ remoteToday = 0; gatewayToday = 0; proxiedToday = 0; unauth401 = 0; lastRemoteAt = $null }
    $script:gwAccessTailed = $false
    $script:gwEngBaseline  = $null
    $script:gwEngPrev      = $null
    $script:gwProxiedPrev  = $null
    $script:gwLocalRecent  = $null
    $script:gatewayState   = $null
    $script:statusOk       = $false
    $script:status         = $null
    Remove-Item "$TestRoot\gw\access.log" -Force -ErrorAction SilentlyContinue
    $script:logOffsets.Remove("$TestRoot\gw\access.log") | Out-Null
}
# a Caddy JSON access line factory (the live shape: epoch float ts, request.remote_ip, status)
function New-GwAccessLine([double]$epoch, [string]$ip, [int]$status) {
    # TrimEnd('.'): the custom format leaves a trailing point for integral epochs,
    # which strict JSON (System.Text.Json) rejects.
    $tsStr = $epoch.ToString('0.#########', [System.Globalization.CultureInfo]::InvariantCulture).TrimEnd('.')
    return ('{{"level":"info","ts":{0},"logger":"http.log.access.log0","msg":"handled request","request":{{"remote_ip":"{1}","remote_port":"6393","client_ip":"{1}","proto":"HTTP/1.1","method":"GET","host":"100.69.92.43:8443","uri":"/v1/models"}},"bytes_read":0,"duration":0.001,"size":2416,"status":{2}}}' -f $tsStr, $ip, $status)
}
$now = Get-Date
$epochNow = [DateTimeOffset]::new($now).ToUnixTimeSeconds()
# Midnight-safe "recent" epochs: within the first minutes of a local day,
# ($epochNow - N) lands on YESTERDAY and the day filter would tag every
# recent fixture line 'old' - a UTC runner hits this window (the first
# CI run landed at 00:00:33Z), a UTC+1/2 dev box rarely does. Clamp recent
# fixture lines into TODAY at local midnight (never future relative to $now).
$epochToday = [DateTimeOffset]::new($now.Date).ToUnixTimeSeconds()
function Get-RecentEpoch([double]$secondsAgo) {
    $e = $epochNow - $secondsAgo
    if ($e -lt $epochToday) { return $epochToday }
    return $e
}
# ---- F0: Parse-GatewayAccessLine on fixture shapes ----
$p = Parse-GatewayAccessLine (New-GwAccessLine ($epochNow - 300.6754274) '100.66.247.86' 200)
Check ($null -ne $p -and [math]::Abs($p.epoch - ($epochNow - 300.6754274)) -lt 0.001 -and $p.remoteIp -eq '100.66.247.86' -and $p.status -eq 200) 'parse: remote 200 line (epoch FLOAT ts + remote_ip + status)'
$p = Parse-GatewayAccessLine ('{"level":"info","ts":' + (Get-RecentEpoch 60) + ',"request":{"remote_ip":"100.69.92.43"},"status":401}')
Check ($null -ne $p -and $p.remoteIp -eq '100.69.92.43' -and $p.status -eq 401) 'parse: own-IP 401 line (INTEGER epoch)'
Check ($null -eq (Parse-GatewayAccessLine 'not json at all')) 'parse: junk line -> $null (no throw)'
Check ($null -eq (Parse-GatewayAccessLine '{"msg":"handled request","status":200}')) 'parse: line without ts/remote_ip -> $null'
Check ($null -eq (Parse-GatewayAccessLine '')) 'parse: empty line -> $null'
$pNoStatus = Parse-GatewayAccessLine '{"ts":1.5,"request":{"remote_ip":"1.2.3.4"}}'
Check ($null -ne $pNoStatus -and $null -eq $pNoStatus.status -and $pNoStatus.remoteIp -eq '1.2.3.4') 'parse: line without status -> valid parse with $null status'
# ---- F1: the counter funnel - remote/own/loopback/401/old classification ----
Reset-GatewayAccessFixtures
$own = '100.69.92.43'
$tag = Add-GatewayAccessLine (New-GwAccessLine (Get-RecentEpoch 300) '100.66.247.86' 200) $now $own
Check ($tag -eq 'remote' -and $script:gwAccessStats.remoteToday -eq 1 -and $script:gwAccessStats.gatewayToday -eq 1 -and $script:gwAccessStats.proxiedToday -eq 1) 'funnel: a remote 200 counts remote+gateway+proxied once'
Check ($null -ne $script:gwAccessStats.lastRemoteAt -and [math]::Abs((($now - $script:gwAccessStats.lastRemoteAt).TotalMinutes)) -lt 6) 'funnel: lastRemoteAt tracks the newest remote request'
$tag = Add-GatewayAccessLine (New-GwAccessLine (Get-RecentEpoch 200) $own 200) $now $own
Check ($tag -eq 'own' -and $script:gwAccessStats.remoteToday -eq 1 -and $script:gwAccessStats.gatewayToday -eq 2 -and $script:gwAccessStats.proxiedToday -eq 2) 'funnel: the OWN-IP probe 200 is gateway traffic but NOT remote (the tailscale-only-bind refinement)'
$tag = Add-GatewayAccessLine (New-GwAccessLine (Get-RecentEpoch 100) '100.66.247.86' 401) $now $own
Check ($tag -eq 'remote' -and $script:gwAccessStats.remoteToday -eq 2 -and $script:gwAccessStats.unauth401 -eq 1 -and $script:gwAccessStats.proxiedToday -eq 2) 'funnel: a remote 401 counts remote AND unauth401, NOT proxied (Caddy-level reject)'
$tag = Add-GatewayAccessLine (New-GwAccessLine (Get-RecentEpoch 50) $own 401) $now $own
Check ($tag -eq 'own' -and $script:gwAccessStats.unauth401 -eq 2) 'funnel: the own-IP 401 probe counts unauth401 (the probe signal)'
$tag = Add-GatewayAccessLine (New-GwAccessLine (Get-RecentEpoch 40) '127.0.0.1' 200) $now $own
Check ($tag -eq 'loopback' -and $script:gwAccessStats.remoteToday -eq 2 -and $script:gwAccessStats.gatewayToday -eq 5 -and $script:gwAccessStats.proxiedToday -eq 3) 'funnel: loopback is gateway traffic, never remote'
$tag = Add-GatewayAccessLine (New-GwAccessLine ($epochNow - 90000) '100.66.247.86' 200) $now $own
Check ($tag -eq 'old' -and $script:gwAccessStats.remoteToday -eq 2 -and $script:gwAccessStats.gatewayToday -eq 5) 'funnel: a YESTERDAY line is skipped entirely (the day filter)'
$tag = Add-GatewayAccessLine 'junk' $now $own
Check ($null -eq $tag -and $script:gwAccessStats.gatewayToday -eq 5) 'funnel: a junk line changes nothing'
$tag = Add-GatewayAccessLine (New-GwAccessLine (Get-RecentEpoch 10) '100.66.247.86' 200) $now ''
Check ($tag -eq 'remote' -and $script:gwAccessStats.remoteToday -eq 3) 'funnel: ownIp $null (pre-first-probe) does not crash - the own-IP line would count remote (best effort)'
# ---- F2: Read-GatewayAccessLog end to end (the real tail + offsets + day reset) ----
Reset-GatewayAccessFixtures
$script:gatewayState = @{ liveIp = $own }   # the own-IP classification source (the freshest probe)
$script:statusOk = $true
$script:status = [PSCustomObject]@{ activity = [PSCustomObject]@{ requests = 1000; in_flight = 0 } }
Set-Content -Path "$TestRoot\gw\access.log" -Encoding UTF8 -Value @(
    (New-GwAccessLine (Get-RecentEpoch 300) '100.66.247.86' 200),
    (New-GwAccessLine (Get-RecentEpoch 290) $own 401),
    (New-GwAccessLine ($epochNow - 90000) '100.66.247.86' 200)
)
Read-GatewayAccessLog
Check ($script:gwAccessTailed) 'tail: the first cycle marks the access window open (the contract $null window closes)'
Check ($script:gwAccessStats.remoteToday -eq 1 -and $script:gwAccessStats.gatewayToday -eq 2 -and $script:gwAccessStats.unauth401 -eq 1 -and $script:gwAccessStats.proxiedToday -eq 1) 'tail: the whole-file first read classifies correctly (old line skipped, own 401 counted)'
$ga = Get-GatewayAccessSnapshot
Check ($ga.lastRemoteAgo -match '^\d+(\.\d+)?[smh] ago$') 'tail: lastRemoteAgo is a human relative-time string ("Xs/Xm/Xh ago")'
Read-GatewayAccessLog   # no new lines - the offset must not re-count anything
Check ($script:gwAccessStats.remoteToday -eq 1 -and $script:gwAccessStats.gatewayToday -eq 2) 'tail: a no-change cycle re-counts nothing (the Read-NewLines offset discipline)'
Add-Content -Path "$TestRoot\gw\access.log" -Encoding UTF8 -Value (New-GwAccessLine (Get-RecentEpoch 10) '100.66.247.86' 200)
Read-GatewayAccessLog
Check ($script:gwAccessStats.remoteToday -eq 2) 'tail: an appended line is picked up incrementally'
# the day-boundary reset
$script:gwAccessDate = (Get-Date).AddDays(-1).ToString('yyyyMMdd')
Read-GatewayAccessLog
Check ($script:gwAccessStats.remoteToday -eq 0 -and $script:gwAccessStats.gatewayToday -eq 0 -and $script:gwAccessStats.unauth401 -eq 0 -and $null -eq $script:gwAccessStats.lastRemoteAt) 'tail: the midnight rollover resets every counter (the already-consumed lines are not re-read)'
# ---- F3: localToday - the engine-delta formula (best effort) ----
Reset-GatewayAccessFixtures
$script:gatewayState = @{ liveIp = $own }
$script:statusOk = $true
$script:status = [PSCustomObject]@{ activity = [PSCustomObject]@{ requests = 1000; in_flight = 0 } }
Set-Content -Path "$TestRoot\gw\access.log" -Encoding UTF8 -Value @(
    (New-GwAccessLine (Get-RecentEpoch 300) '100.66.247.86' 200),
    (New-GwAccessLine (Get-RecentEpoch 200) $own 200)
)
Read-GatewayAccessLog
$ga = Get-GatewayAccessSnapshot
Check ($ga.localToday -eq 0) 'localToday: baseline consumed on first observation -> 0 (best effort: pre-start requests are unknown)'
$script:status.activity.requests = 1020   # the engine served 20 more requests
Add-Content -Path "$TestRoot\gw\access.log" -Encoding UTF8 -Value @(
    (New-GwAccessLine (Get-RecentEpoch 60) '100.66.247.86' 200),
    (New-GwAccessLine (Get-RecentEpoch 50) $own 200),
    (New-GwAccessLine (Get-RecentEpoch 40) $own 401)
)
Read-GatewayAccessLog
$ga = Get-GatewayAccessSnapshot
# engineToday = 20; proxiedToday = 4 (2 initial + 2 appended 200s; the 401 never
# reached the engine); local = 20-4
Check ($ga.localToday -eq 16) 'localToday: engine-today minus gateway-PROXIED (the 401 is excluded - it never reached the engine)'
$script:status.activity.requests = 7   # the engine RESTARTED (the counter reset)
Read-GatewayAccessLog
$ga = Get-GatewayAccessSnapshot
Check ($ga.localToday -eq 0) 'localToday: an engine restart re-baselines the counter (best-effort floor 0, never negative)'
$script:statusOk = $false
$ga = Get-GatewayAccessSnapshot
Check ($null -eq $ga.localToday -and $ga.ContainsKey('localToday')) 'localToday: engine unreachable -> $null (the key stays present; GD must tolerate it)'
$script:statusOk = $true
$script:status = [PSCustomObject]@{ activity = [PSCustomObject]@{ requests = 50; in_flight = 0 } }
Read-GatewayAccessLog
# ---- F4: the contract shape + the pre-first-cycle $null window ----
Reset-GatewayAccessFixtures
Check ($null -eq (Get-GatewayAccessSnapshot)) 'contract: gatewayAccess is $null before the first access-log cycle'
$script:statusOk = $true
$script:status = [PSCustomObject]@{ activity = [PSCustomObject]@{ requests = 5; in_flight = 0 } }
Read-GatewayAccessLog   # no file at all -> zero stats, window open
$ga = Get-GatewayAccessSnapshot
$missing = @(); foreach ($k in @('remoteToday','localToday','unauth401','lastRemoteAgo','remoteInFlight')) { if (-not $ga.ContainsKey($k)) { $missing += $k } }
Check ($missing.Count -eq 0) ('contract: every gatewayAccess key present' + $(if ($missing.Count) { " (missing: $($missing -join ', '))" } else { '' }))
Check ($ga.remoteToday -eq 0 -and $ga.unauth401 -eq 0 -and $null -eq $ga.lastRemoteAgo -and $ga.localToday -eq 0 -and $ga.remoteInFlight -eq 0) 'contract: zero-state values (missing access.log degrades to zeros, not a crash)'

# ============================================================================
Write-Host ''
Write-Host 'Section G: Wave B S2 peer parsing - the CONFIRMED .Peer shape (the Wave A finding)'
# The live shape (confirmed on this box 2026-12-14): .Peer is a PSCustomObject
# keyed by PUBLIC KEY - foreach ($p in $j.Peer) and @($j.Peer) both yield the
# CONTAINER (the empty-peer-list trap). The parser must enumerate the
# container's own properties.
$peerHandshake = (Get-Date).AddMinutes(-5).ToString('o')
$peerFixture = @"
{
  "Version": "1.104.7-tfb3b9b296-g0651cc45e",
  "BackendState": "Running",
  "Self": { "HostName": "SELF-EXAMPLE", "DNSName": "self.example.ts.net.", "Online": true },
  "Peer": {
    "nodekey:b5ea881b9a76a5814feda51ff43f27568ba3800e18267bb696fa9119d602f756": {
      "HostName": "PEER-01",
      "DNSName": "peer-01.example.ts.net.",
      "TailscaleIPs": ["100.66.247.86"],
      "Online": true,
      "LastSeen": "0001-01-01T00:00:00Z",
      "LastHandshake": "$peerHandshake"
    }
  }
}
"@
$peerJson = $peerFixture | ConvertFrom-Json
# ---- G1: the real shape parses (and the trap is real: @($j.Peer) has no DNSName) ----
$peers = ConvertFrom-TailscaleStatusPeers $peerJson
Check (@($peers).Count -eq 1) 'peers: the keyed .Peer container yields exactly one peer'
Check ($peers[0].dnsName -eq 'peer-01.example.ts.net') 'peers: dnsName parsed, trailing dot stripped'
Check ($peers[0].online -eq $true) 'peers: online state parsed'
Check ($peers[0].lastSeen -match '^5m ago$') 'peers: the zero LastSeen falls back to LastHandshake, published as "Xm ago"'
Check (@($peerJson.Peer).Count -eq 1 -and $null -eq @($peerJson.Peer)[0].DNSName) 'peers: THE WAVE A TRAP pinned - @($j.Peer) wraps the CONTAINER (no DNSName); the parser does not fall into it'
# ---- G2: a non-zero LastSeen wins over the older handshake ----
$peerFixture2 = @"
{
  "Self": { "HostName": "SELF-EXAMPLE" },
  "Peer": {
    "nodekey:aaa": {
      "HostName": "PEER-01",
      "DNSName": "peer-01.example.ts.net.",
      "Online": false,
      "LastSeen": "$( (Get-Date).AddMinutes(-2).ToString('o') )",
      "LastHandshake": "$( (Get-Date).AddMinutes(-30).ToString('o') )"
    }
  }
}
"@
$peers2 = ConvertFrom-TailscaleStatusPeers ($peerFixture2 | ConvertFrom-Json)
Check ($peers2[0].lastSeen -match '^2m ago$' -and $peers2[0].online -eq $false) 'peers: a non-zero LastSeen wins; online=$false parsed'
# ---- G3: zero peers is @() - NOT $null (only a FAILED probe is $null) ----
$peers3 = ConvertFrom-TailscaleStatusPeers ('{"Self":{"HostName":"X"},"BackendState":"Running"}' | ConvertFrom-Json)
Check (@($peers3).Count -eq 0) 'peers: tailscale up with zero peers -> @() (an empty ARRAY, not $null - @($null) would count 1; the contract distinguishes this from a failed probe)'
Check ($null -eq (ConvertFrom-TailscaleStatusPeers $null)) 'peers: $null input -> $null'
# ---- G4: the I/O wrapper's failure path (exe missing + localapi refused) ----
$realExe = $script:TailscaleExe; $realApi = $script:TailscaleLocalApi
$script:TailscaleExe = "$TestRoot\gw\nope.exe"
$script:TailscaleLocalApi = 'http://127.0.0.1:1/api/v1/status'   # instant refusal, deterministic
Check ($null -eq (Get-TailscalePeers)) 'peers: exe missing AND localapi refused -> $null (the contract)'
# ---- G5: the live probe (this box: tailscale up) - shape-tolerant ----
$script:TailscaleExe = $realExe; $script:TailscaleLocalApi = $realApi
$livePeers = Get-TailscalePeers
if ($null -ne $livePeers) {
    $shapeOk = $true
    foreach ($p in @($livePeers)) {
        if (-not $p.ContainsKey('dnsName') -or -not $p.ContainsKey('online') -or -not $p.ContainsKey('lastSeen')) { $shapeOk = $false }
        if ([string]$p.dnsName -like '*.') { $shapeOk = $false }
    }
    Check $shapeOk 'peers: the LIVE probe returns the contract shape (skipped shape check when tailscale is absent, e.g. CI)'
} else {
    Check $true 'peers: the LIVE probe degraded to $null (tailscale absent on this host - CI shape)'
}

# ============================================================================
Write-Host ''
Write-Host 'Section H: Wave B S5 the gateway-alert episode latch (independent of M3)'
function Reset-GatewayAlertFixtures {
    $script:gwAlertEpisode  = $false
    $script:gwAlertSince    = $null
    $script:gwAlertLastFire = $null
    $script:gwAlertFired    = $false
    $script:gatewayAlert    = $null
    $script:ntfyCalls       = @()
}
# stub the M3 ntfy POST (the plumbing S5 reuses) and count the calls
function Send-AlertNtfy([string]$title, [string]$body) { $script:ntfyCalls += @{ title = $title; body = $body } }
function Get-GwAlertEvents { @(Get-GwEvents 'alert.fire' | Where-Object { $_.detail.domain -eq 'gateway' }) }
Reset-GatewayAlertFixtures
$det = 'no listener on port 8443'   # the pinned detail (the message format appends it verbatim)
# ---- H1: the sustain gate - nothing before 5 min ----
$r = Invoke-GatewayAlertCheck 'down' $det
Check ($null -eq $r -and $null -eq $script:gatewayAlert -and $script:gwAlertEpisode) 'latch: entering "down" opens the episode but fires nothing before the sustain gate'
Check ((Get-GwAlertEvents).Count -eq 0) 'latch: no alert.fire before the sustain gate'
# ---- H2: sustained past 5 min -> ONE message, persistent, event + ntfy ----
$script:gwAlertSince = (Get-Date).AddMinutes(-6)
$r = Invoke-GatewayAlertCheck 'down' $det
Check ($r -like 'Gateway down sustained 6 min - no listener on port 8443') 'latch: sustain 6 min -> the episode message (the detail carried verbatim)'
Check ($script:gatewayAlert -eq $r) 'latch: the message is published PERSISTENTLY (the contract: cleared only on recovery)'
$evs = Get-GwAlertEvents
Check ($evs.Count -eq 1) 'latch: exactly one alert.fire event'
Check ($evs.Count -eq 1 -and $evs[0].detail.verdict -eq 'down' -and $evs[0].detail.sustainedMin -eq 6 -and $evs[0].detail.channel -eq '') 'latch: the event carries domain/verdict/sustainedMin/channel (empty topic = local-only)'
Check ($evs.Count -eq 1 -and $evs[0].source -eq 'worker') 'latch: the event source = worker'
Check (@($script:ntfyCalls).Count -eq 1 -and $script:ntfyCalls[0].title -eq 'Basalt gateway') 'latch: the ntfy POST fired once with the gateway title (M3 plumbing reuse)'
# ---- H3: within the 30-min re-alert window - the message persists, no second fire ----
$r2 = Invoke-GatewayAlertCheck 'down' $det
Check ($r2 -eq $r -and (Get-GwAlertEvents).Count -eq 1 -and @($script:ntfyCalls).Count -eq 1) 'latch: inside the re-alert window the message persists WITHOUT re-firing'
# ---- H4: 30 min later -> the re-alert edge (the message GROWS) ----
# simulate the passage of time INSIDE the episode: it has now lasted 37 min and
# the last fire was 31 min ago (the re-alert window is open again)
$script:gwAlertSince    = (Get-Date).AddMinutes(-37)
$script:gwAlertLastFire = (Get-Date).AddMinutes(-31)
$r3 = Invoke-GatewayAlertCheck 'down' $det
Check ($r3 -ne $r -and $r3 -match 'sustained 3\d min') 'latch: past the 30-min window the re-alert fires and the message grows (the UI change-detection edge)'
Check ((Get-GwAlertEvents).Count -eq 2 -and @($script:ntfyCalls).Count -eq 2) 'latch: the re-alert wrote a second event + ntfy call'
# ---- H5: NOT op-suppressed (design decision 5 - a handoff never touches caddy) ----
$null = $Ctl.TryAdd('op', $true)
Invoke-GatewayAlertCheck 'working' 'x' | Out-Null      # recover + clear
Invoke-GatewayAlertCheck 'down' $det | Out-Null         # a fresh episode
$script:gwAlertSince = (Get-Date).AddMinutes(-6)
$r5 = Invoke-GatewayAlertCheck 'down' $det
Check ($null -ne $r5) 'latch: op=true does NOT suppress the gateway alert (the deliberate difference from M3)'
# ---- H6: recovery clears the episode ('working' and 'off' alike) ----
Invoke-GatewayAlertCheck 'working' 'remote path ok' | Out-Null
Check ($null -eq $script:gatewayAlert -and -not $script:gwAlertEpisode -and $null -eq $script:gwAlertSince) 'latch: "working" recovers -> the message clears and the episode resets'
Invoke-GatewayAlertCheck 'down' $det | Out-Null
$script:gwAlertSince = (Get-Date).AddMinutes(-6)
Invoke-GatewayAlertCheck 'down' $det | Out-Null         # fired again
Invoke-GatewayAlertCheck 'off' 'remote access deliberately off (caddy stopped on purpose)' | Out-Null
Check ($null -eq $script:gatewayAlert -and -not $script:gwAlertEpisode) 'latch: "off" (the S4 deliberate stop) clears an active alert too'
# ---- H7: "off" never ALERTS (a fresh off episode stays silent) ----
Reset-GatewayAlertFixtures
$evBefore = (Get-GwAlertEvents).Count
$r7 = Invoke-GatewayAlertCheck 'off' 'remote access deliberately off'
$script:gwAlertSince = (Get-Date).AddMinutes(-60)       # way past any sustain gate
$r7b = Invoke-GatewayAlertCheck 'off' 'remote access deliberately off'
Check ($null -eq $r7 -and $null -eq $r7b -and (Get-GwAlertEvents).Count -eq $evBefore) 'latch: "off" never alerts, however long it lasts'
# ---- H8: "degraded" latches too ----
Reset-GatewayAlertFixtures
Invoke-GatewayAlertCheck 'degraded' 'token ACL incomplete' | Out-Null
$script:gwAlertSince = (Get-Date).AddMinutes(-6)
$r8 = Invoke-GatewayAlertCheck 'degraded' 'token ACL incomplete'
Check ($r8 -like 'Gateway degraded sustained 6 min - token ACL incomplete*') 'latch: "degraded" sustained fires with its own verdict text'
Check ((Get-GwAlertEvents) | Where-Object { $_.detail.verdict -eq 'degraded' }).Count -ge 1 'latch: the degraded episode event carries verdict=degraded'
Reset-GatewayAlertFixtures
# ---- H9: the S4 Ctl seam (GD reconciliation 2026-12-14) - the tray toggle rides
# the Ctl dictionary (the UI and the worker are separate runspaces); Sync-
# GatewayWanted applies it to $script:GatewayWanted before every probe ----
$null = $Ctl.TryAdd('gatewayWanted', $false)
$script:GatewayWanted = $true          # a stale default - the Ctl key must win
Sync-GatewayWanted
Check ($script:GatewayWanted -eq $false) 'S4 seam: Ctl gatewayWanted=$false -> Sync-GatewayWanted applies it to the worker flag'
# the end-to-end 'off' verdict: wanted=$false + caddy stopped + tailnet up -> 'off'
$script:stubListeners = @(); $script:stubCaddyProc = $false
$st = Get-GatewayStatus $true
Check ($st.verdict -eq 'off') 'S4 end-to-end: GatewayWanted=$false + caddy stopped -> verdict "off" (NOT "down") - the worker flag tracks the control key'
# the toggle back on propagates through the seam too
$Ctl['gatewayWanted'] = $true
Sync-GatewayWanted
Check ($script:GatewayWanted -eq $true) 'S4 seam: toggling back on propagates too'
$script:stubListeners = @('100.69.92.43'); $script:stubCaddyProc = $true
$st = Get-GatewayStatus $true
Check ($st.verdict -eq 'working') 'S4: caddy running again -> normal verdict (off never masks a live gateway)'
# an ABSENT key is a no-op (the pre-toggle window keeps the flag)
$rmv = $null
$Ctl.TryRemove('gatewayWanted', [ref]$rmv) | Out-Null
$script:GatewayWanted = $true
Sync-GatewayWanted
Check ($script:GatewayWanted -eq $true) 'S4 seam: an absent Ctl key is a no-op (the flag keeps its value)'

# ============================================================================
Write-Host ''
Write-Host 'Section I: Wave B S6 the remote-in-flight heuristic (the engine has NO source field)'
Reset-GatewayAccessFixtures
$script:gatewayState = @{ liveIp = $own }
$script:statusOk = $true
$script:status = [PSCustomObject]@{ activity = [PSCustomObject]@{ requests = 100; in_flight = 0 } }
Set-Content -Path "$TestRoot\gw\access.log" -Encoding UTF8 -Value @(
    (New-GwAccessLine (Get-RecentEpoch 60) '100.66.247.86' 200),   # a recent remote completion
    (New-GwAccessLine (Get-RecentEpoch 30) $own 200)                # an own-IP proxied request
)
Read-GatewayAccessLog   # cycle 1: baseline=100, counters set, no delta yet (gwLocalRecent $null)
# ---- I1: nothing in flight -> 0 ----
$ga = Get-GatewayAccessSnapshot
Check ($ga.remoteInFlight -eq 0) 'S6: in_flight 0 -> remoteInFlight 0'
# ---- I2: engine down -> $null (and localToday $null) ----
$script:statusOk = $false
$ga = Get-GatewayAccessSnapshot
Check ($null -eq $ga.remoteInFlight -and $null -eq $ga.localToday -and $ga.ContainsKey('remoteInFlight')) 'S6: engine unreachable -> remoteInFlight $null (key present; GD shows total in_flight + remoteToday instead)'
$script:statusOk = $true
$script:status = [PSCustomObject]@{ activity = [PSCustomObject]@{ requests = 100; in_flight = 2 } }
Read-GatewayAccessLog   # cycle 2: no deltas yet resolved... (dEng=0, dPrx=0 -> gwLocalRecent $false)
# ---- I3: in flight + remote recent + no local recent -> attributed remote ----
$ga = Get-GatewayAccessSnapshot
Check ($ga.remoteInFlight -eq 2) 'S6: in_flight 2 + a remote completion within 10 min + no non-gateway engine requests -> attributed remote (2)'
# ---- I4: non-gateway engine requests arrived -> attribution unknown ----
$script:status = [PSCustomObject]@{ activity = [PSCustomObject]@{ requests = 103; in_flight = 2 } }
Read-GatewayAccessLog   # cycle 3: dEng=3, dPrx=0 -> gwLocalRecent $true
$ga = Get-GatewayAccessSnapshot
Check ($null -eq $ga.remoteInFlight) 'S6: local (non-gateway) engine activity in the interval -> $null (ambiguous, honest)'
# ---- I5: the remote activity went stale -> $null ----
$script:gwAccessStats.lastRemoteAt = (Get-Date).AddMinutes(-15)
Read-GatewayAccessLog   # cycle 4: no deltas -> gwLocalRecent $false, but remote is stale
$ga = Get-GatewayAccessSnapshot
Check ($null -eq $ga.remoteInFlight) 'S6: a remote completion older than 10 min -> $null (stale signal)'
# ---- I6/I7: the localToday engine-delta corners ----
$script:status = [PSCustomObject]@{ activity = [PSCustomObject]@{ requests = 120; in_flight = 0 } }
Read-GatewayAccessLog
$ga = Get-GatewayAccessSnapshot
Check ($ga.localToday -eq 18) 'S6/S1: localToday = engine-today (20) - proxied-today (2: the remote AND the own-IP 200 both reached the engine) = 18'
$script:status = [PSCustomObject]@{ activity = [PSCustomObject]@{ requests = 5; in_flight = 0 } }
Read-GatewayAccessLog
$ga = Get-GatewayAccessSnapshot
Check ($ga.localToday -eq 0) 'S6/S1: an engine restart floors localToday at 0 (never negative)'
Reset-GatewayAccessFixtures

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