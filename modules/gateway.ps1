# basalt-companion module: tailnet/gateway awareness (Wave A G1+G6 + Wave B S2,
# 2026-12-14)
# The companion was blind to the remote-access path: Caddy gateway + Tailscale + the
# bearer token. This module makes it see it - WITHOUT re-implementing the gateway's
# config (design decision 1: orchestrate, never re-implement). The repo
# D:\_code\basalt-tailnet-gateway stays the source of truth: the Caddyfile is parsed
# LIVE for the bind port (no duplicated constants) and the probes mirror the repo's
# own scripts\verify.ps1 (curl.exe gauntlet, same expectations). Since 2026-12-29 the
# production Caddyfile binds the IP through {$BASALT_TAILNET_IP} (injected by the
# repo's autostart.vbs at every start): the parser records the env name (ipEnv) and
# Get-GatewayStatus folds the machine's LIVE tailscale IP in for scope + probes -
# the config stays the source of truth for the PORT.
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
# Audit P1 (2026-12-29): these mirrors resolve from the single path-config
# source (sibling modules\paths.ps1 + companion.config.json) instead of
# re-declared literals. Pre-set $script: variables still win - the harness
# stub seam is unchanged. Without the config source the variables stay unset
# and every probe degrades to "missing" (the graceful path), never throws.
if (-not $script:CompanionPathDefaults) {
    try { $pathsMod = Join-Path $PSScriptRoot 'paths.ps1'; if (Test-Path -LiteralPath $pathsMod) { . $pathsMod } } catch { }
}
$script:GatewayPathDefaults = $null
if (Get-Command Get-CompanionResolvedPaths -ErrorAction SilentlyContinue) {
    try { $script:GatewayPathDefaults = Get-CompanionResolvedPaths } catch { }
}
if (-not $script:GatewayRepoDir -and $script:GatewayPathDefaults)    { $script:GatewayRepoDir    = $script:GatewayPathDefaults.GatewayRepoDir }
if (-not $script:GatewayCaddyfile -and $script:GatewayPathDefaults)  { $script:GatewayCaddyfile  = $script:GatewayPathDefaults.GatewayCaddyfile }
if (-not $script:GatewayTokenFile -and $script:GatewayPathDefaults)  { $script:GatewayTokenFile  = $script:GatewayPathDefaults.GatewayTokenFile }
if (-not $script:GatewayAccessLog -and $script:GatewayPathDefaults)  { $script:GatewayAccessLog  = $script:GatewayPathDefaults.GatewayAccessLog }
if (-not $script:GatewayStartupLog -and $script:GatewayPathDefaults) { $script:GatewayStartupLog = $script:GatewayPathDefaults.GatewayStartupLog }
if (-not $script:GatewayAutostart -and $script:GatewayPathDefaults)  { $script:GatewayAutostart  = $script:GatewayPathDefaults.GatewayAutostart }
if (-not $script:GatewayVerifyPs -and $script:GatewayPathDefaults)   { $script:GatewayVerifyPs   = $script:GatewayPathDefaults.GatewayVerifyPs }
if (-not $script:GatewayRotatePs -and $script:GatewayPathDefaults)   { $script:GatewayRotatePs   = $script:GatewayPathDefaults.GatewayRotatePs }
if (-not $script:TailscaleExe -and $script:GatewayPathDefaults)      { $script:TailscaleExe      = $script:GatewayPathDefaults.TailscaleExe }
# Wave B S2 (2026-12-14): the tailscale localapi fallback for Get-TailscalePeers.
# CONFIRMED REFUSED on this box (no listener on 41112/9002, 2026-12-14) - the
# `tailscale status --json` exe path is the live one; the fallback stays for
# robustness and degrades to $null like any failed probe. Script var so the
# harness can point it at a dead port for a deterministic failure pin.
$script:TailscaleLocalApi = 'http://100.100.100.100:41112/api/v1/status'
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
    # domain/wildcard site address. Returns @{ ip; port; siteAddress; source; ipEnv } -
    # any field $null when not found. ipEnv records the env-var NAME when the bind IP
    # is a Caddy placeholder ({$BASALT_TAILNET_IP}, the production shape since
    # 2026-12-29) instead of a literal - the config then pins the PORT only.
    # Pure file parse - stubbable per-file.
    $result = @{ ip = $null; port = $null; siteAddress = $null; source = $null; ipEnv = $null }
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
            } elseif ($a -match '^\{\$([A-Za-z_]\w*)(?::[^}]*)?\}:(\d+)$') {
                # env-placeholder IP + literal port (the production shape): ip stays
                # $null, ipEnv records the var name, the port parses normally.
                $result.ipEnv = $Matches[1]; $result.port = [int]$Matches[2]; $result.source = 'site'
            } elseif ($a -match '^:(\d+)$') {
                $result.port = [int]$Matches[1]; $result.source = 'site'
            }
            continue
        }
    }
    # The 'bind' directive WINS for the IP (caddy semantics: bind overrides the
    # interface part of the site address); the site address wins for the port. A
    # recognised bind line always marks the source ('+bind'), so a parse that saw
    # both is distinguishable from one that saw only the site line. An env
    # placeholder on the bind line carries no IP - it only confirms ipEnv.
    if ($bindIp) {
        if ($bindIp -match '^\{\$([A-Za-z_]\w*)(?::[^}]*)?\}$') {
            if (-not $result.ipEnv) { $result.ipEnv = $Matches[1] }
            if (-not $result.source) { $result.source = 'bind-env' }
        } else {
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
function Test-GatewayTokenAclViaIcacls([string]$path) {
    # icacls (native) renders the ACL as text - adapter-independent, identical in
    # every context. The FALLBACK for when the .NET FileSystemAccessRule adapter is
    # broken: the worker's [powershell]::Create() runspace (worker-host line 40)
    # returns NULL IdentityReference / blank AccessControlType (verified 2026-12-14).
    $r = @{ system = $false; user = $false; ok = $false }
    try {
        $out = [string](icacls $path 2>$null | Out-String)
        if (-not $out) { return $r }
        if ($out.Contains('NT AUTHORITY\SYSTEM') -or $out.Contains('S-1-5-18')) { $r.system = $true }
        $me = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        $meName = [string]$me.Name
        if ($meName -and $out.Contains($meName)) { $r.user = $true }
        elseif ($env:USERNAME -and $out.Contains("$($env:USERNAME):")) { $r.user = $true }
        $r.ok = [bool]($r.system -and $r.user)
    } catch { }
    return $r
}
function Test-GatewayTokenAcl([string]$path) {
    # The token file must allow BOTH the current user AND SYSTEM (the live ACL is
    # user+SYSTEM only - ADR-4: secrets stay out of the repo and off other accounts).
    # Returns @{ system; user; ok }. Stubbable (the harness pins the negative path).
    # PRIMARY = .NET Get-Acl (works in a full pwsh process - the harness context).
    # FALLBACK = icacls: the worker's [powershell]::Create() runspace breaks the
    # FileSystemAccessRule adapter (NULL IdentityReference), which made this report
    # a FALSE "token ACL incomplete" + degrade the verdict (found 2026-12-14 via the
    # dashboard). Detect the broken adapter and fall back.
    try {
        $acl = Get-Acl -Path $path -ErrorAction Stop
        $aces = @($acl.Access)
        if ($aces.Count -eq 0) { return (Test-GatewayTokenAclViaIcacls $path) }
        foreach ($ace in $aces) { if ($null -eq $ace.IdentityReference) { return (Test-GatewayTokenAclViaIcacls $path) } }
        $ident = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        $meSid = $ident.User.Value
        $meName = $ident.Name
        $sys = $false; $usr = $false
        foreach ($ace in $aces) {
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
    } catch { return (Test-GatewayTokenAclViaIcacls $path) }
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
        # 2026-12-19: --noproxy '*' (mirrors basalt doctor's #3379 loopback-proxy fix):
        # a system HTTP_PROXY must never intercept the 127.0.0.1/tailnet probes.
        $cargs = @('-s', '--noproxy', '*', '-m', [string]$timeoutSec, '-o', 'NUL', '-w', '%{http_code}')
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

    # 1. Caddyfile = the single source of truth for the bind IP/port (decision 3).
    #    Since 2026-12-29 the production Caddyfile pins the PORT literally but binds
    #    the IP through {$BASALT_TAILNET_IP} (injected by autostart.vbs at every
    #    start): ip comes back $null with ipEnv set, and the EFFECTIVE expected IP
    #    folds in the machine's live tailscale IP (steps 3/4/6).
    $bind = Get-GatewayCaddyBind $script:GatewayCaddyfile
    $cfgIp = $bind.ip; $cfgPort = $bind.port
    if (-not $cfgPort) { $problems.Add("caddyfile unreadable or no site block ($script:GatewayCaddyfile)") }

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

    # 3. scope: the tailscale IP only, no wildcard (verify.ps1 step 1).
    #    Env-placeholder Caddyfile ({$BASALT_TAILNET_IP}, production since 2026-12-29):
    #    the config pins the PORT but no IP - the effective expected IP is the
    #    machine's LIVE tailscale IP (autostart.vbs injects exactly that at every
    #    start). A post-start IP change then surfaces HERE as a scope mismatch (the
    #    old IP keeps listening) instead of as a config-vs-runtime drift.
    $scopeOk = $false
    $liveIp = $null; $liveIpProbed = $false
    if ($caddyUp) {
        $wild = @($listeners | Where-Object { $_ -in @('0.0.0.0', '::', '*') })
        $wantIp = $cfgIp
        if (-not $wantIp) {
            $liveIp = Get-TailscaleIpv4; $liveIpProbed = $true
            if ($liveIp) { $wantIp = $liveIp }
            else { $problems.Add('bind ip unknown (env placeholder) and tailscale down - scope not fully verifiable') }
        }
        if ($wantIp) {
            $scopeOk = (($listeners -contains $wantIp) -and ($wild.Count -eq 0))
        } else {
            $scopeOk = ($wild.Count -eq 0)
        }
        if (-not $scopeOk -and $wantIp) { $problems.Add("listener scope wrong (want $wantIp only): $($listeners -join ', ')") }
    }

    # 4. tailscale state + IP-drift (decision 3: compare BOTH sides at runtime).
    #    The live-IP probe is shared with step 3 (placeholder Caddyfiles); it runs
    #    exactly once per status call either way.
    if (-not $liveIpProbed) { $liveIp = Get-TailscaleIpv4 }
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
    #    probeOk = BOTH halves: 401 without the token AND 200 with it. The probe
    #    target is the EFFECTIVE ip: the config literal when there is one, else the
    #    live tailscale IP (placeholder Caddyfiles) - both legs hit the same host.
    $noTokCode = $null; $tokCode = $null; $probeOk = $null
    $probeIp = if ($cfgIp) { $cfgIp } else { $liveIp }
    if ($caddyUp -and $probeIp -and $cfgPort) {
        $url = "http://${probeIp}:${cfgPort}/v1/models"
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

# ---------- Wave B S2: tailnet peer visibility (2026-12-14) ----------
# The plan's S2 feature (client-box online state), worker-side: the worker calls
# Get-TailscalePeers on the ~60 s slow cadence and rides the result on every
# snapshot as 'gatewayPeers' (status.ps1 projects $script:gatewayPeers).
#
# THE WAVE A "EMPTY PEER LIST" FINDING - RESOLVED, CONFIRMED ON THIS BOX
# (2026-12-14): `tailscale status --json` exposes .Peer as a PSCustomObject
# KEYED BY PUBLIC KEY ("nodekey:..."), NOT an array. Both trap enumerations
# yield the CONTAINER as a single item whose only property is the public key:
#   foreach ($p in $j.Peer)  -> $p is the container; $p.DNSName is $null
#   @($j.Peer)               -> one element (the container); no DNSName either
# That is where an "empty peer list" comes from. The reliable enumeration is
# the container's OWN properties - each one is a peer:
#   $j.Peer.PSObject.Properties | ForEach-Object { $_.Value }
# (verified live: the tailnet's one peer, peer-01, parses with its DNSName,
# Online state and handshake timestamps).
#
# lastSeen: tailscale's LastSeen is frequently the zero value (0001-01-01);
# the probe falls back to LastHandshake, then 'never'. The contract publishes
# it as a human 'Xm ago' string (same voice as Format-Ago in status.ps1).
function Format-AgoStamp([datetime]$dt) {
    # Human 'Xm ago' for a past timestamp; 'never' for the zero value.
    if ($dt.Year -le 1) { return 'never' }
    $d = (Get-Date) - $dt
    if ($d.TotalSeconds -lt 0)  { return 'now' }
    if ($d.TotalSeconds -lt 90) { return "$([math]::Round($d.TotalSeconds))s ago" }
    if ($d.TotalMinutes -lt 90) { return "$([math]::Round($d.TotalMinutes))m ago" }
    if ($d.TotalHours -lt 36)   { return "$([math]::Round($d.TotalHours,1))h ago" }
    return "$([math]::Round($d.TotalDays))d ago"
}
function ConvertFrom-TailscaleStatusPeers($statusJson) {
    # PURE parse (the M1 testable half): a `tailscale status --json` object ->
    # an ARRAY of @(@{ dnsName; online; lastSeen }) per the Wave B contract.
    # $null only when the input itself is unusable; a healthy tailnet with zero
    # peers yields @() - the contract distinguishes that from a FAILED probe.
    # NB the comma before the return: the function output stream ENUMERATES the
    # array, so a bare `return $out.ToArray()` delivers the BARE element for one
    # peer and $null for zero - the same class of trap as the .Peer shape itself.
    if ($null -eq $statusJson) { return $null }
    $out = New-Object System.Collections.Generic.List[object]
    $peerProp = $statusJson.PSObject.Properties['Peer']
    if ($peerProp -and ($null -ne $peerProp.Value)) {
        foreach ($prop in $peerProp.Value.PSObject.Properties) {
            $p = $prop.Value
            if ($null -eq $p) { continue }
            $dns = $null
            if ($p.PSObject.Properties['DNSName'] -and $p.DNSName) { $dns = ([string]$p.DNSName).TrimEnd('.') }
            if (-not $dns -and $p.PSObject.Properties['HostName']) { $dns = [string]$p.HostName }
            # lastSeen: the most recent NON-ZERO of LastSeen / LastHandshake
            $seen = [datetime]::MinValue
            foreach ($f in @('LastSeen', 'LastHandshake')) {
                if ($p.PSObject.Properties[$f] -and $p.$f) {
                    try {
                        $dt = [datetime]$p.$f
                        if ($dt.Year -gt 1) { $seen = $dt; break }
                    } catch { }
                }
            }
            $out.Add(@{
                dnsName  = $dns
                online   = [bool]($p.PSObject.Properties['Online'] -and $p.Online)
                lastSeen = (Format-AgoStamp $seen)
            })
        }
    }
    return ,$out.ToArray()
}
function Get-TailscalePeers {
    # The Wave B S2 entry point: an ARRAY of @(@{ dnsName; online; lastSeen }) or
    # $null when the probe fails (the contract). Primary path: `tailscale
    # status --json` (confirmed live on this box). Fallback: the tailscale
    # localapi (http://100.100.100.100:41112 - REFUSED on this box, kept for
    # robustness; $script:TailscaleLocalApi lets the harness force the failure
    # path). The comma before the return blocks the pipeline enumeration (see
    # ConvertFrom-TailscaleStatusPeers) - zero peers must arrive as @(), not $null.
    $json = $null
    $exe = $script:TailscaleExe
    if ($exe -and (Test-Path $exe)) {
        try {
            $out = ((& $exe status --json 2>$null) | Out-String)
            if ($out.Trim()) { $json = $out | ConvertFrom-Json -ErrorAction Stop }
        } catch { $json = $null }
    }
    if ($null -eq $json -or -not $json.PSObject.Properties['Self']) {
        try { $json = Invoke-RestMethod $script:TailscaleLocalApi -TimeoutSec 3 -ErrorAction Stop }
        catch { return $null }
    }
    if ($null -eq $json) { return $null }
    try { return ,(ConvertFrom-TailscaleStatusPeers $json) } catch { return $null }
}