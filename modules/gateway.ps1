# basalt-companion module: tailnet/gateway awareness (Wave A G1+G6, 2026-12-14)
# The companion was blind to the remote-access path: Caddy gateway + Tailscale + the
# bearer token. This module makes it see it - WITHOUT re-implementing the gateway's
# config (design decision 1: orchestrate, never re-implement). The repo
# D:\_code\basalt-tailnet-gateway stays the source of truth: the Caddyfile is parsed
# LIVE for the bind IP/port (no duplicated constants) and the probes mirror the repo's
# own scripts\verify.ps1 (curl.exe gauntlet, same expectations).
#
# Get-GatewayStatus([bool]$backendOk) is the single entry point: it probes caddy
# (listener + scope), tailscale (IPv4), the token file (exists + user/SYSTEM ACL) and
# the 401/200 gauntlet, then folds them into ONE composite verdict (design decision 2:
# remote access = caddy AND tailscale AND token AND backend - never conflate "caddy
# up" with "remote works"):
#   working  = all up
#   down     = caddy or tailscale down (the path is broken at the root)
#   degraded = path up but token / ip-drift / scope / probe / backend off
#   off      = deliberate stop (RESERVED - Wave B S4 flips $script:GatewayWanted)
# The worker (modules\worker.ps1) calls it on a ~60 s slow cadence and publishes the
# hashtable as the snapshot 'gateway' field; status.ps1 projects it to
# $script:gatewayState. The raw token NEVER crosses a log/event boundary - only a
# fingerprint (first 4 chars + length) ever appears in a detail string.
#
# Zero load-time side effects beyond the guarded path defaults below (the disk.ps1 /
# events.ps1 pattern): the entry script sets the same constants BEFORE dot-sourcing
# and the worker forwards them via $Cfg - both win over these defaults. Every probe
# helper is its own function so the verify-companion-gateway.ps1 harness can stub it
# (the M1 pattern). Dot-sourced by the entry script (after events.ps1) AND by
# worker.ps1 (after events.ps1).

# ---------- path defaults (guarded: entry-script constants and worker $Cfg win) ----------
if (-not $script:GatewayRepoDir)    { $script:GatewayRepoDir    = 'D:\_code\basalt-tailnet-gateway' }
if (-not $script:GatewayCaddyfile)  { $script:GatewayCaddyfile  = "$script:GatewayRepoDir\gateway\Caddyfile" }
if (-not $script:GatewayTokenFile)  { $script:GatewayTokenFile  = 'C:\Basalt\gateway\basalt-token.txt' }
if (-not $script:GatewayAccessLog)  { $script:GatewayAccessLog  = 'C:\Basalt\gateway\access.log' }
if (-not $script:GatewayStartupLog) { $script:GatewayStartupLog = 'C:\Basalt\gateway\caddy-startup.log' }
if (-not $script:GatewayAutostart)  { $script:GatewayAutostart  = "$script:GatewayRepoDir\gateway\autostart.vbs" }
if (-not $script:GatewayVerifyPs)   { $script:GatewayVerifyPs   = "$script:GatewayRepoDir\scripts\verify.ps1" }
if (-not $script:GatewayRotatePs)   { $script:GatewayRotatePs   = "$script:GatewayRepoDir\scripts\rotate-token.ps1" }
$script:TailscaleExe = 'C:\Program Files\Tailscale\tailscale.exe'
# Wave B S4 reserve (2026-12-14): $false = remote access deliberately off (caddy
# stopped on purpose); Get-GatewayStatus then reports 'off' instead of 'down'.
# Nothing flips it in Wave A - the value + the verdict branch are RESERVED so Wave B
# only has to add the enable/disable action.
$script:GatewayWanted = $true

# ---------- Caddyfile parsing (the LIVE config is the single source of truth) ----------
function Get-GatewayCaddyBind([string]$path) {
    # Extracts the bind IP + port from the Caddyfile. Recognises the site-block header
    # at column 0 (nested blocks are indented - 'log {' must not win) with an
    # optional scheme:  http://IP:PORT {   IP:PORT {   :PORT {   DOMAIN {
    # The 'bind IP[:PORT]' line inside the site block is the fallback for a
    # domain/wildcard site address. Returns @{ ip; port; siteAddress; source } -
    # any field $null when not found. Pure file parse - stubbable per-file.
    $result = @{ ip = $null; port = $null; siteAddress = $null; source = $null }
    if (-not $path -or -not (Test-Path $path)) { return $result }
    try { $lines = @(Get-Content -Path $path -ErrorAction Stop) } catch { return $result }
    $bindIp = $null
    foreach ($raw in $lines) {
        $line = ([string]$raw).Trim()
        if (-not $line -or $line.StartsWith('#')) { continue }
        if ($line -match '^bind\s+(\S+)') { if (-not $bindIp) { $bindIp = $Matches[1] }; continue }
        # site-block header: column 0 (^\S fails on indented nested blocks), address + '{'
        if (([string]$raw) -match '^(\S+)\s*\{\s*$') {
            if ($null -ne $result.siteAddress) { continue }   # the FIRST site block wins
            $addr = $Matches[1]
            if ($addr -eq '{') { continue }                    # the global-options block
            $result.siteAddress = $addr
            $a = $addr -replace '^https?://', ''
            if ($a -match '^([\d\.]+|\[[0-9a-fA-F:]+\]):(\d+)$') {
                $result.ip = $Matches[1]; $result.port = [int]$Matches[2]; $result.source = 'site'
            } elseif ($a -match '^:(\d+)$') {
                $result.port = [int]$Matches[1]; $result.source = 'site'
            }
            continue
        }
    }
    # The 'bind' directive WINS for the IP (caddy semantics: bind overrides the
    # interface part of the site address); the site address wins for the port. A
    # recognised bind line always marks the source ('+bind'), so a parse that saw
    # both is distinguishable from one that saw only the site line.
    if ($bindIp) {
        $bIp = $null; $bPort = $null
        if ($bindIp -match '^([\d\.]+|\[[0-9a-fA-F:]+\])$') {
            $bIp = $Matches[1]
        } elseif ($bindIp -match '^([\d\.]+|\[[0-9a-fA-F:]+\]):(\d+)$') {
            $bIp = $Matches[1]; $bPort = [int]$Matches[2]
        }
        if ($bIp) {
            $result.ip = $bIp
            if ($result.source) { $result.source = "$($result.source)+bind" } else { $result.source = 'bind' }
        }
        if ($bPort -and -not $result.port) { $result.port = $bPort }
    }
    return $result
}

# ---------- tailscale state ----------
function Get-TailscaleIpv4 {
    # The machine's own Tailscale IPv4 ('tailscale ip -4'); $null when tailscale is
    # down, logged out or uninstalled. Stubbable: the harness redefines this function.
    $exe = $script:TailscaleExe
    if (-not $exe -or -not (Test-Path $exe)) { return $null }
    try {
        $out = ([string]((& $exe ip -4 2>$null) | Out-String)).Trim()
        if ($out -match '^(\d{1,3}(?:\.\d{1,3}){3})$') { return $Matches[1] }
        return $null
    } catch { return $null }
}

# ---------- token file: exists + ACL + fingerprint (NEVER the value in a detail) ----------
function Test-GatewayTokenAcl([string]$path) {
    # The token file must allow BOTH the current user AND SYSTEM (the live ACL is
    # user+SYSTEM only - ADR-4: secrets stay out of the repo and off other accounts).
    # Returns @{ system; user; ok }. Stubbable (the harness pins the negative path).
    try {
        $acl = Get-Acl -Path $path -ErrorAction Stop
        $ident = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        $meSid = $ident.User.Value
        $meName = $ident.Name
        $sys = $false; $usr = $false
        foreach ($ace in $acl.Access) {
            if ($ace.AccessControlType -ne 'Allow') { continue }
            $id = [string]$ace.IdentityReference.Value
            if ($id -eq 'S-1-5-18' -or $id -eq 'NT AUTHORITY\SYSTEM' -or $id -eq 'SYSTEM') { $sys = $true }
            if ($id -eq $meSid -or $id -eq $meName -or $id -eq "$env:USERDOMAIN\$env:USERNAME") { $usr = $true }
            # localized-name fallback: translate the reference to its SID
            if (-not $sys -or -not $usr) {
                try {
                    $sid = $ace.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value
                    if ($sid -eq 'S-1-5-18') { $sys = $true }
                    if ($sid -eq $meSid) { $usr = $true }
                } catch { }
            }
        }
        return @{ system = $sys; user = $usr; ok = ($sys -and $usr) }
    } catch { return @{ system = $false; user = $false; ok = $false } }
}
function Get-GatewayTokenInfo([string]$path) {
    # exists + non-empty + fingerprint (first 4 chars + length - the ONLY token
    # representation allowed past this boundary) + the user/SYSTEM ACL. The raw
    # value rides .token for the caller's probe ONLY - never put it in a detail.
    $info = @{ exists = $false; length = 0; fingerprint = $null; aclOk = $false; token = $null }
    if (-not $path -or -not (Test-Path $path)) { return $info }
    try {
        $tok = ([string](Get-Content -Path $path -Raw -ErrorAction Stop)).Trim()
        if (-not $tok) { return $info }
        $info.exists = $true
        $info.length = $tok.Length
        $info.fingerprint = ('{0}... ({1} chars)' -f $tok.Substring(0, [math]::Min(4, $tok.Length)), $tok.Length)
        $info.token = $tok
        $info.aclOk = [bool](Test-GatewayTokenAcl $path).ok
    } catch { }
    return $info
}

# ---------- the 401/200 gauntlet (mirrors the repo's scripts\verify.ps1) ----------
function Invoke-GatewayHttpCode([string]$url, [string]$token, [int]$timeoutSec = 10) {
    # curl.exe -s -m N -o NUL -w %{http_code}; '000' = no connection (curl's own
    # convention, same as verify.ps1 step 5). Stubbable: the harness redefines this.
    try {
        $cargs = @('-s', '-m', [string]$timeoutSec, '-o', 'NUL', '-w', '%{http_code}')
        if ($token) { $cargs += @('-H', "Authorization: Bearer $token") }
        $rc = & curl.exe @cargs $url 2>$null
        $s = ([string]$rc).Trim()
        if ($s -match '^\d{3}$') { return $s }
        return '000'
    } catch { return '000' }
}
function Test-GatewayCaddyProcess {
    # A caddy process exists (signal only - the LISTENER check is the real caddyUp;
    # a running process without a listener is the silent-start-crash case, which the
    # detail string calls out via caddy-startup.log). Stubbable.
    try { return [bool](@(Get-Process -Name caddy -ErrorAction SilentlyContinue).Count -gt 0) } catch { return $false }
}
function Get-GatewayListenerAddresses([int]$port) {
    # Unique LocalAddresses LISTENing on $port (verify.ps1 step 1's own check).
    # Returns a string[] - never $null (the @($null) trap would read as one listener).
    $out = New-Object System.Collections.Generic.List[string]
    $seen = @{}
    try {
        foreach ($c in (Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue)) {
            if ($null -ne $c) {
                $a = [string]$c.LocalAddress
                if (-not $seen.ContainsKey($a)) { $seen[$a] = $true; $out.Add($a) }
            }
        }
    } catch { }
    return $out.ToArray()
}

# ---------- the composite verdict (design decision 2) ----------
function Get-GatewayStatus([bool]$backendOk) {
    # Probes caddy + tailscale + token + the 401/200 gauntlet and folds them into ONE
    # verdict. Returns the contract hashtable (plan 2026-12-14, Wave A interface):
    #   verdict='working'|'degraded'|'down'|'off'; caddyUp; scopeOk; tokenOk;
    #   tailscaleUp; ipDrift($true/$false/$null=unknown); backendOk; detail; ip; port
    # plus two extensions beyond the contract (documented for the surfaces team):
    #   liveIp           = the tailscale IPv4 ($null = tailscale down)
    #   tokenFingerprint = first-4 + length (never the raw token)
    $problems = New-Object System.Collections.Generic.List[string]

    # 1. Caddyfile = the single source of truth for the bind IP/port (decision 3)
    $bind = Get-GatewayCaddyBind $script:GatewayCaddyfile
    $cfgIp = $bind.ip; $cfgPort = $bind.port
    if (-not $cfgIp -or -not $cfgPort) { $problems.Add("caddyfile unreadable or no site block ($script:GatewayCaddyfile)") }

    # 2. caddyUp = a LISTENER on the configured port (verify.ps1's own definition)
    $listeners = Get-GatewayListenerAddresses $cfgPort
    $caddyUp = ($listeners.Count -gt 0)
    if (-not $caddyUp -and $cfgPort) {
        if (Test-GatewayCaddyProcess) {
            $problems.Add("caddy process up but no listener on port $cfgPort (check caddy-startup.log)")
        } else {
            $problems.Add("gateway down - no listener on port $cfgPort")
        }
    }

    # 3. scope: the tailscale IP only, no wildcard (verify.ps1 step 1)
    $scopeOk = $false
    if ($caddyUp) {
        $wild = @($listeners | Where-Object { $_ -in @('0.0.0.0', '::', '*') })
        if ($cfgIp) {
            $scopeOk = (($listeners -contains $cfgIp) -and ($wild.Count -eq 0))
        } else {
            $scopeOk = ($wild.Count -eq 0); $problems.Add('bind ip unknown - scope not fully verifiable')
        }
        if (-not $scopeOk) { $problems.Add("listener scope wrong (want $cfgIp only): $($listeners -join ', ')") }
    }

    # 4. tailscale state + IP-drift (decision 3: compare BOTH sides at runtime)
    $liveIp = Get-TailscaleIpv4
    $tailscaleUp = [bool]$liveIp
    if (-not $tailscaleUp) { $problems.Add('tailscale down (no IPv4 from tailscale ip -4)') }
    $ipDrift = $null
    if ($cfgIp -and $liveIp) {
        if ($cfgIp -ne $liveIp) {
            $ipDrift = $true
            $problems.Add("ip drift - caddyfile binds $cfgIp, tailscale is now $liveIp")
        } else { $ipDrift = $false }
    }

    # 5. token: exists + non-empty + user/SYSTEM ACL; fingerprint only in the detail
    $tok = Get-GatewayTokenInfo $script:GatewayTokenFile
    $tokenOk = ($tok.exists -and $tok.aclOk)
    if (-not $tokenOk) {
        if ($tok.exists) {
            $problems.Add("token ACL incomplete (want user+SYSTEM; token $($tok.fingerprint))")
        } else {
            $problems.Add("token file missing or empty ($script:GatewayTokenFile)")
        }
    }

    # 6. the 401/200 gauntlet (verify.ps1 steps 3-4) - only when something listens.
    #    probeOk = BOTH halves: 401 without the token AND 200 with it.
    $noTokCode = $null; $tokCode = $null; $probeOk = $null
    if ($caddyUp -and $cfgIp -and $cfgPort) {
        $url = "http://${cfgIp}:${cfgPort}/v1/models"
        $noTokCode = Invoke-GatewayHttpCode $url $null
        $noTokOk = ($noTokCode -eq '401')
        if (-not $noTokOk) { $problems.Add("unauth probe: got $noTokCode (want 401)") }
        $probeOk = $noTokOk
        if ($tok.exists) {
            $tokCode = Invoke-GatewayHttpCode $url $tok.token
            $tokOk = ($tokCode -eq '200')
            if (-not $tokOk) { $problems.Add("auth probe: got $tokCode (want 200)") }
            $probeOk = ($probeOk -and $tokOk)
        }
        # $probeOk stays as the 401 half when the token is missing (the path is not
        # fully verified - tokenOk already degrades the verdict)
    } elseif ($caddyUp) {
        $problems.Add('bind ip/port unknown - probes skipped')
    }

    # 7. the backend behind the proxy
    if (-not $backendOk) { $problems.Add('backend down on 8081') }

    # ---- composite verdict ----
    $verdict = 'degraded'
    if (-not $caddyUp -or -not $tailscaleUp) {
        if ((-not $script:GatewayWanted) -and (-not $caddyUp) -and $tailscaleUp) { $verdict = 'off' }
        else { $verdict = 'down' }
    }
    elseif ($caddyUp -and $scopeOk -and $tokenOk -and $tailscaleUp -and (-not $ipDrift) -and $probeOk -and $backendOk) {
        $verdict = 'working'
    }
    $detail = if ($problems.Count -gt 0) { ($problems -join ' - ') } else { 'remote path ok (caddy + tailscale + token + backend)' }
    if ($verdict -eq 'off') { $detail = 'remote access deliberately off (caddy stopped on purpose)' }

    return @{
        verdict          = $verdict
        caddyUp          = [bool]$caddyUp
        scopeOk          = [bool]$scopeOk
        tokenOk          = [bool]$tokenOk
        tailscaleUp      = [bool]$tailscaleUp
        ipDrift          = $ipDrift
        backendOk        = [bool]$backendOk
        detail           = $detail
        ip               = $cfgIp
        port             = $cfgPort
        liveIp           = $liveIp                    # extension: tailscale IPv4 ($null = down)
        tokenFingerprint = $tok.fingerprint           # extension: first-4 + length, never the value
    }
}