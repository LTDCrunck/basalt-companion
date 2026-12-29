# doctor.ps1 - M9 self-diagnostic (2026-12-13 MoSCoW wave 6)
# One command bundling the checks an ad-hoc debug session does by hand:
#   engine/port 8081, companion + worker liveness, state.json schema sanity (M4),
#   config validation (the M12 validators on the real files), disk headroom (M7),
#   analytics CSV consistency, log/event sizes, the voice companion checks
#   (sidecar/overlay/models/TTS presence + optional sidecar liveness - all
#   PASS/WARN/INFO only: the voice companion is an optional domain like the
#   gateway, 2026-12-15), the gateway/tailnet checks
#   (Wave A G5: bind scope, 401/200 probes, token+ACL, tailscale state, startup log),
#   the client-alignment checks (quickwins W3 #29, 2026-12-28: the RUNBOOK
#   2026-12-09 manual checklist automated - opencode.jsonc + hermes
#   config.yaml/profiles vs the live alias set; PASS/WARN/INFO only, a client
#   mismatch is WARN and NEVER takes the exit code to DOWN)
#   and the WebView2 probe (absorbs test-webview2-probe.ps1 - that script stays for
#   standalone use).
# Exit code = health: 0 healthy / 1 degraded (>=1 warning) / 2 down (>=1 failure).
# The gateway verdict semantics (the plan): gateway-down ALONE is DEGRADED (1), never
# DOWN (2) - the backend can be green while remote is dead - so every gateway check
# emits PASS/WARN/INFO only; failures elsewhere stay the DOWN path. The client
# checks follow the same discipline (#29: a client mismatch degrades, never downs).
# Run:  pwsh -NoProfile -STA -File C:\Basalt\companion\doctor.ps1
#   (-STA: the WebView2 WinForms instantiation check needs an STA thread.)
# Read-only in spirit: dot-sourcing the real modules may re-commit state.json
# (Save-State is content-idempotent), keep a .bad copy if state.json is corrupt,
# and the M12 validators emit their config.reject events by contract. No other
# writes. The -Dir/-BasaltDir/-StrataLaunchDir/-MinDiskGiB/-GatewayRepoDir/
# -ClientConfigsDir parameters exist so the harness (verify-companion-doctor.ps1)
# can run it against stub trees.
param(
    [string]$Dir = $PSScriptRoot,
    [string]$BasaltDir,
    [string]$StrataLaunchDir,
    [double]$MinDiskGiB = -1,              # -1 = use the M7 guard threshold
    [string]$GatewayRepoDir,              # Wave A G5: the gateway repo (Caddyfile/
                                          # autostart/verify); default = production path
    [string]$ClientConfigsDir             # quickwins W3 #29: a virtual parent holding
                                          # opencode\opencode.jsonc + hermes\config.yaml
                                          # (+ hermes\profiles\*); default = the real
                                          # user config locations (the -GatewayRepoDir
                                          # precedent for harness stub trees)
)
$ErrorActionPreference = 'Continue'
# Audit P1 (2026-12-29): the machine paths resolve from the single config
# source (modules\paths.ps1 + companion.config.json). The CLI parameters keep
# winning over the config (the harness stub trees - verify-companion-doctor.ps1
# passes -Dir/-BasaltDir/-StrataLaunchDir/-GatewayRepoDir explicitly).
$dirParam = $Dir; $basaltParam = $BasaltDir; $strataParam = $StrataLaunchDir; $gwRepoParam = $GatewayRepoDir
$pp = Join-Path $PSScriptRoot 'modules\paths.ps1'
if (Test-Path -LiteralPath $pp) { try { . $pp; Initialize-CompanionPaths | Out-Null } catch { } }
if ($dirParam)    { $Dir = $dirParam }
if ($basaltParam) { $BasaltDir = $basaltParam }
if ($strataParam) { $StrataLaunchDir = $strataParam }
if ($gwRepoParam) { $GatewayRepoDir = $gwRepoParam }
if (-not $BasaltDir) { $BasaltDir = Split-Path -Parent $Dir }
if (-not $StrataLaunchDir) { $StrataLaunchDir = Join-Path $env:LOCALAPPDATA 'Strata\launch' }
$PwshExe = if ($script:PwshExe) { [string]$script:PwshExe } else { try { (Get-Process -Id $PID).Path } catch { 'pwsh.exe' } }

# ---------- check bookkeeping ----------
$script:docWarn = 0; $script:docFail = 0
function Doc([string]$status, [string]$name, [string]$detail) {
    if ($status -eq 'WARN') { $script:docWarn++ } elseif ($status -eq 'FAIL') { $script:docFail++ }
    Write-Output ("[{0}] {1}: {2}" -f $status, $name, $detail)
}

Write-Output "Basalt companion doctor - $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
Write-Output ('=' * 62)

# ---------- shared logic: the REAL validators + schema, not copies ----------
$StateFile       = "$Dir\state.json"
$LogFile         = "$Dir\companion.log"
$FnSeedFile      = "$Dir\fn-local-sha.txt"
$StatusUrl       = 'http://127.0.0.1:8081/v1/status'
$AnalyticsDir    = "$Dir\analytics"
$EvFile          = "$Dir\events.jsonl"
# mirror of the entry script's KV tables (the kv.ps1 validators key on them)
# 2026-12-24 (0.11 alignment 1.1): + nvfp4 (q4_0's old Basalt spelling) + k8v5 = 8160
# PROVISIONAL (mirrors k8v4; experimental, no published per-token cost) - see the entry
# script's table note; the Strata paths validate against kv.ps1 $script:StrataKvModes.
$KvBytesPerToken = @{ fp16 = 20480; int8 = 10560; fp8 = 10560; k8v4 = 8160; q4_0 = 5760; nvfp4 = 5760; k8v5 = 8160 }
$KvIndexerBytes  = 1280
$ModDir = Join-Path $PSScriptRoot 'modules'
try {
    . "$ModDir\logging.ps1"     # CLog/Log-Throttled (its startup line lands in $LogFile)
    . "$ModDir\events.ps1"      # Write-Event (the validators emit config.reject by contract)
    . "$ModDir\disk.ps1"        # Get-FreeDiskGiB + $script:DiskGuardMinGiB
    . "$ModDir\state.ps1"       # Load-State/Save-State + Migrate/Test-StateSchema
    . "$ModDir\kv.ps1"          # Assert-BasaltConfigShape / Assert-StrataConfigShape
} catch {
    Doc 'FAIL' 'modules' "dot-source failed: $($_.Exception.Message)"
    Write-Output ('=' * 62)
    Write-Output "RESULT: DOWN (module load failure)"
    exit 2
}

# ---------- engine / port 8081 ----------
$listener = @(Get-NetTCPConnection -State Listen -LocalPort 8081 -ErrorAction SilentlyContinue).Count -gt 0
$engineStatus = $null
if ($listener) { try { $engineStatus = Invoke-RestMethod $StatusUrl -TimeoutSec 3 } catch { } }
if ($engineStatus) {
    $svc = if ($engineStatus.PSObject.Properties['service']) { [string]$engineStatus.service } else { '?' }
    Doc 'PASS' 'engine' "answering on 8081 (service=$svc model=$($engineStatus.model) loaded=$($engineStatus.loaded))"
} elseif ($listener) {
    Doc 'FAIL' 'engine' 'something LISTENS on 8081 but /v1/status does not answer (zombie process?)'
} else {
    Doc 'WARN' 'engine' "nothing on 8081 (state says mode=$($script:state.mode)) - start it from the tray if unexpected"
}

# ---------- companion + watchdog liveness ----------
$comp = @(Get-CimInstance Win32_Process -Filter "Name='pwsh.exe'" -ErrorAction SilentlyContinue |
          Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match 'basalt-companion\.ps1' })
if ($comp.Count -gt 0) {
    Doc 'PASS' 'companion' "running (pid $(($comp | ForEach-Object { $_.ProcessId }) -join ', '))"
} else {
    Doc 'FAIL' 'companion' 'not running (the tray companion process is absent)'
}
$wt = $null
try { $wt = Get-ScheduledTask -TaskName 'Basalt Companion Watchdog' -ErrorAction Stop } catch { }
if ($wt) { Doc 'INFO' 'watchdog' "scheduled task registered (state: $($wt.State))" }
else { Doc 'INFO' 'watchdog' 'scheduled task not registered (non-fatal - the persistent self-spawn covers it)' }

# ---------- worker liveness (events.jsonl proxy - the worker is a runspace, not a process) ----------
$lastWorkerStart = $null
if (Test-Path $EvFile) {
    try {
        foreach ($ln in @(Get-Content $EvFile -Tail 200)) {
            if ($ln -match '"event":"worker\.start"') { try { $lastWorkerStart = [string](($ln | ConvertFrom-Json).ts) } catch { } }
        }
    } catch { }
}
if ($lastWorkerStart) { Doc 'PASS' 'worker' "last worker.start event at $lastWorkerStart (events.jsonl)" }
elseif (Test-Path $EvFile) { Doc 'WARN' 'worker' 'no worker.start event in the last 200 events.jsonl lines' }
else { Doc 'WARN' 'worker' 'events.jsonl absent - no worker has run yet' }

# ---------- state.json schema sanity (M4) ----------
if (-not (Test-Path $StateFile)) {
    Doc 'FAIL' 'state' 'state.json missing'
} else {
    $stRaw = $null; $stOk = $false
    try { $stRaw = Get-Content $StateFile -Raw | ConvertFrom-Json; $stOk = ($null -ne $stRaw -and $stRaw -is [System.Management.Automation.PSCustomObject]) } catch { }
    if (-not $stOk) {
        Doc 'FAIL' 'state' 'state.json does not parse as a JSON object (a .bad copy + reseed may have just happened)'
    } else {
        $issues = @(Test-StateSchema $stRaw)
        if ($issues.Count -eq 0) {
            $sv = if ($stRaw.PSObject.Properties['schemaVersion']) { $stRaw.schemaVersion } else { '(none)' }
            Doc 'PASS' 'state' "schema-valid (schemaVersion=$sv)"
        } else {
            Doc 'FAIL' 'state' "schema problems: $($issues -join '; ')"
        }
        # the M4 rescue path: a .bad copy within 24 h means the live file was corrupt at some point
        $badRecent = @(Get-ChildItem "$StateFile.bad-*" -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -gt (Get-Date).AddHours(-24) })
        if ($badRecent.Count -gt 0) {
            Doc 'WARN' 'state' "state.json was rescued in the last 24 h - corrupt copies kept as $(($badRecent | ForEach-Object { $_.Name }) -join ', ')"
        }
    }
}

# ---------- config validation (M12 validators on the real files) ----------
$cfgPath = Join-Path $BasaltDir 'basalt_config.json'
if (-not (Test-Path $cfgPath)) {
    Doc 'FAIL' 'config:basalt' 'basalt_config.json missing'
} else {
    try {
        $cj = Get-Content $cfgPath -Raw | ConvertFrom-Json
        Assert-BasaltConfigShape $cj
        Doc 'PASS' 'config:basalt' "$cfgPath validates ($(@($cj.models).Count) model entries)"
    } catch { Doc 'FAIL' 'config:basalt' $_.Exception.Message }
}
$profStem = [string]$script:state.strataProfile
# 2026-12-24 (0.11 alignment 1.3): the 2026-12-21 IQ3_S retirement (7592bd8) moved the
# strataProfile default + the handoff base-config fallback to balanced-256k everywhere
# EXCEPT here - the stale stem made doctor probe a config the machine no longer carries.
if (-not $profStem) { $profStem = 'balanced-256k' }
$stems = @($profStem); $hoStem = "$profStem-handoff"; if ($hoStem -ne $profStem) { $stems += $hoStem }
foreach ($stem in $stems) {
    $p = Join-Path $StrataLaunchDir "$stem.json"
    if (-not (Test-Path $p)) { Doc 'INFO' "config:strata:$stem" 'not present (Strata unused?)'; continue }
    try {
        $sj = Get-Content $p -Raw | ConvertFrom-Json
        Assert-StrataConfigShape $sj
        Doc 'PASS' "config:strata:$stem" "$p validates"
    } catch { Doc 'FAIL' "config:strata:$stem" $_.Exception.Message }
}

# ---------- gateway / tailnet (Wave A G5 - remote access is its own failure domain) ----------
# The composite verdict semantics (the plan): remote access = caddy AND tailscale AND
# token AND backend - never conflate "caddy up" with "remote works". Every check below
# emits PASS/WARN/INFO ONLY (gateway-down alone must yield DEGRADED/exit 1, never
# DOWN/exit 2 - the engine check above owns the backend). Read-only: probes are curl
# GETs; the token VALUE never crosses an output boundary (sha256 fingerprint only).
$GwRepoDir    = if ($GatewayRepoDir) { $GatewayRepoDir } else { if ($script:CompanionPathDefaults) { [string]$script:CompanionPathDefaults.GatewayRepoDir } else { $null } }
$GwDir        = Join-Path $BasaltDir 'gateway'
$GwCaddyfile  = Join-Path $GwRepoDir 'gateway\Caddyfile'
$GwAutostart  = Join-Path $GwRepoDir 'gateway\autostart.vbs'
$GwVerifyPs   = Join-Path $GwRepoDir 'scripts\verify.ps1'
$GwTokenFile  = Join-Path $GwDir 'basalt-token.txt'
$GwAccessLog  = Join-Path $GwDir 'access.log'
$GwStartupLog = Join-Path $GwDir 'caddy-startup.log'
$gwDown = $false; $gwIssues = 0

# (1) the repo side: Caddyfile + autostart.vbs + verify.ps1 present
$gwMissing = @()
foreach ($pair in @(@('Caddyfile', $GwCaddyfile), @('autostart.vbs', $GwAutostart), @('verify.ps1', $GwVerifyPs))) {
    if (-not (Test-Path $pair[1])) { $gwMissing += $pair[0] }
}
if ($gwMissing.Count -eq 0) { Doc 'PASS' 'gateway:repo' "repo files present ($GwRepoDir)" }
else { $gwIssues++; Doc 'WARN' 'gateway:repo' "missing: $($gwMissing -join ', ') (repo: $GwRepoDir)" }

# (2) the Caddyfile's bind ip:port (parsed live - the repo owns the config) + caddy process
#     Two accepted shapes: a literal site address (http://IP:PORT) and the production
#     env-placeholder shape (http://{$BASALT_TAILNET_IP:127.0.0.1}:PORT - autostart.vbs
#     injects the machine's tailscale IP at every start, so the EXPECTED ip is whatever
#     tailscale assigned this machine now).
$gwIp = $null; $gwIpEnv = $null; $gwPort = 8443
if (Test-Path $GwCaddyfile) {
    try {
        $rawCfg = Get-Content $GwCaddyfile -Raw
        if ($rawCfg -match '(?m)^\s*(?:https?)://([\d\.]+):(\d+)') { $gwIp = $Matches[1]; $gwPort = [int]$Matches[2] }
        elseif ($rawCfg -match '(?m)^\s*(?:https?)://\{\$([A-Za-z_]\w*)(?::[^}]*)?\}:(\d+)') { $gwIpEnv = $Matches[1]; $gwPort = [int]$Matches[2] }
    } catch { }
}
$caddyProcs = @(Get-Process -Name caddy -ErrorAction SilentlyContinue)
if ($caddyProcs.Count -gt 0) { Doc 'PASS' 'gateway:caddy' "running (pid $(($caddyProcs | ForEach-Object { $_.Id }) -join ', '))" }
else { $gwDown = $true; $gwIssues++; Doc 'WARN' 'gateway:caddy' 'no caddy process - gateway down (the only supported start path: gateway\autostart.vbs)' }

# (3) bind scope: the listener must sit on the tailscale IP ONLY (no 0.0.0.0/::/*)
$gwTsIp = $null
if ($gwIpEnv) {
    $gwTsIp = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        ForEach-Object { $_.IPAddress } | Where-Object { $_ -match '^100\.' } | Select-Object -First 1)
}
$wantIp = if ($gwIp) { $gwIp } else { $gwTsIp }
$gwListeners = @()
if ($wantIp) {
    $gwListeners = @(Get-NetTCPConnection -State Listen -LocalPort $gwPort -ErrorAction SilentlyContinue |
        Select-Object -ExpandProperty LocalAddress -Unique)
    if ($gwListeners.Count -eq 0) {
        $gwDown = $true; $gwIssues++; Doc 'WARN' 'gateway:scope' "nothing listens on :$gwPort (gateway down)"
    } elseif ((($gwListeners -contains $wantIp)) -and -not (@($gwListeners | Where-Object { $_ -in '0.0.0.0', '::', '*' }).Count)) {
        Doc 'PASS' 'gateway:scope' "tailscale IP only ($($gwListeners -join ', '))"
    } else {
        $wantNote = if ($gwIp) { "Caddyfile binds $gwIp" } else { "expected $wantIp ({`$$gwIpEnv} injected at start)" }
        $gwIssues++; Doc 'WARN' 'gateway:scope' "$wantNote but :$gwPort listeners are: $($gwListeners -join ', ')"
    }
} elseif ($gwIpEnv) {
    $gwIssues++; Doc 'WARN' 'gateway:scope' "bind IP is {`$$gwIpEnv} (injected at start) but this machine has no 100.x address - tailscale down?"
} else { $gwIssues++; Doc 'WARN' 'gateway:scope' 'no bind ip:port parsed from the Caddyfile' }

# (4) tailscale state / IP drift: the Caddyfile's IP must be assigned to THIS machine
if (-not $gwIp -and -not $gwIpEnv) { Doc 'INFO' 'gateway:tailscale' 'skipped (no bind IP parsed)' }
elseif ($gwIpEnv) {
    if ($gwTsIp) {
        Doc 'PASS' 'gateway:tailscale' "bind IP is {`$$gwIpEnv} (injected by autostart.vbs at start); this machine's tailscale IP: $gwTsIp"
    } else {
        $gwDown = $true; $gwIssues++; Doc 'WARN' 'gateway:tailscale' "bind IP is {`$$gwIpEnv} but no 100.x address on this machine - tailscale down?"
    }
}
else {
    $localIPs = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | ForEach-Object { $_.IPAddress })
    if ($localIPs -contains $gwIp) {
        Doc 'PASS' 'gateway:tailscale' "bind IP $gwIp is assigned to this machine"
    } else {
        $tsNow = @($localIPs | Where-Object { $_ -match '^100\.' })
        if ($tsNow.Count -gt 0) {
            $gwIssues++; Doc 'WARN' 'gateway:tailscale' "IP drift: Caddyfile says $gwIp, the machine now has $($tsNow -join ', ') - update the Caddyfile (site address AND bind line) + restart the gateway"
        } else {
            $gwDown = $true; $gwIssues++; Doc 'WARN' 'gateway:tailscale' "bind IP $gwIp not assigned and no 100.x address on this machine - tailscale down?"
        }
    }
}

# (5) the token file: present, sized, user+SYSTEM ACL - fingerprint only, never the value
$gwTok = ''
if (Test-Path $GwTokenFile) {
    try { $gwTok = ([string](Get-Content $GwTokenFile -Raw)).Trim() } catch { }
    if ($gwTok.Length -ge 20) {
        $sha = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($gwTok))
        $fp = (([System.BitConverter]::ToString($sha)) -replace '-', '').Substring(0, 8).ToLower()
        $aclNote = ''
        try {
            $acl = Get-Acl $GwTokenFile
            # NB: rule.SecurityIdentifier.Value came back EMPTY on this box (the
            # FileSystemAccessRule property adapter - verified 2026-12-14); the
            # reliable route is translating each IdentityReference to a SID, with
            # the account name as the fallback.
            $sids = @()
            foreach ($rule in $acl.Access) {
                $sidStr = $null
                try { $sidStr = $rule.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value } catch { }
                if (-not $sidStr) { $sidStr = [string]$rule.IdentityReference }
                if ($sidStr) { $sids += $sidStr }
            }
            $me = [System.Security.Principal.WindowsIdentity]::GetCurrent()
            $hasUser   = (($sids -contains $me.User.Value) -or ($sids -contains $me.Name))
            $hasSystem = (($sids -contains 'S-1-5-18') -or ($sids -contains 'NT AUTHORITY\SYSTEM'))
            if (-not $hasUser)   { $aclNote += ' - current user has no ACL rule' }
            if (-not $hasSystem) { $aclNote += ' - SYSTEM has no ACL rule' }
        } catch { $aclNote = " - ACL unreadable: $($_.Exception.Message)" }
        if ($aclNote) { $gwIssues++; Doc 'WARN' 'gateway:token' "$($gwTok.Length) bytes, sha256:$fp...$aclNote" }
        else { Doc 'PASS' 'gateway:token' "$($gwTok.Length) bytes, sha256:$fp..., user+SYSTEM acl" }
    } else {
        $gwIssues++; Doc 'WARN' 'gateway:token' "$GwTokenFile present but only $($gwTok.Length) chars (expected >= 20)"
    }
} else {
    $gwIssues++; Doc 'WARN' 'gateway:token' "missing: $GwTokenFile (fail-closed: the gateway 401s every request without it)"
}

# (6) the 401/200 probes (the repo's verify.ps1 gauntlet, abbreviated): only meaningful
#     with a listener on the bind IP; a 502/503 names the BACKEND, not the gateway.
#     The probe target is the EFFECTIVE ip: the config literal when there is one, else
#     the machine's live tailscale IP (placeholder Caddyfiles - check (3)).
if (-not $wantIp) {
    Doc 'INFO' 'gateway:probe' 'skipped - no bind IP known (Caddyfile placeholder + no tailscale IP?)'
} elseif ($gwListeners -notcontains $wantIp) {
    Doc 'INFO' 'gateway:probe' "skipped - no listener on ${wantIp}:$gwPort"
} else {
    $gwUrl = "http://${wantIp}:${gwPort}/v1/models"
    $rc = "$(curl.exe -s -m 10 -o NUL -w '%{http_code}' $gwUrl 2>$null)"
    if ($rc -eq '401') { Doc 'PASS' 'gateway:probe' '401 without token (auth enforced)' }
    else { $gwIssues++; Doc 'WARN' 'gateway:probe' "expected 401 without token, got HTTP $rc" }
    if ($gwTok) {
        $rc2 = "$(curl.exe -s -m 20 -o NUL -w '%{http_code}' -H "Authorization: Bearer $gwTok" $gwUrl 2>$null)"
        switch ($rc2) {
            '200' { Doc 'PASS' 'gateway:probe' '200 with the token (proxies to the backend)' }
            '401' { $gwIssues++; Doc 'WARN' 'gateway:probe' '401 WITH the token file value - the token was rejected (rotated without a gateway restart?)' }
            { $_ -in '502', '503', '504' } { $gwIssues++; Doc 'WARN' 'gateway:probe' "HTTP $rc2 from the gateway - the BACKEND (127.0.0.1:8081) is down/unavailable; the gateway itself answers" }
            default { $gwIssues++; Doc 'WARN' 'gateway:probe' "with token: HTTP $rc2 (expected 200)" }
        }
    } else { Doc 'INFO' 'gateway:probe' 'with-token leg skipped (no token value)' }
}

# (7) caddy-startup.log: where a silent start crash traces (autostart appends caddy's
#     stdout+stderr there) - surface its error lines.
if (Test-Path $GwStartupLog) {
    try {
        $slTail = @(Get-Content $GwStartupLog -Tail 60 -ErrorAction Stop)
        $slErrs = @($slTail | Where-Object { $_ -match '(?i)error|panic|fatal|forbidden|denied|refused' })
        if ($slErrs.Count -gt 0) {
            $gwIssues++; Doc 'WARN' 'gateway:startup-log' "$($slErrs.Count) error line(s) in the last 60 - last: $(($slErrs | Select-Object -Last 1))"
        } else { Doc 'PASS' 'gateway:startup-log' "clean (no error lines in the last $($slTail.Count))" }
    } catch { Doc 'WARN' 'gateway:startup-log' "unreadable: $($_.Exception.Message)" }
} else { Doc 'INFO' 'gateway:startup-log' 'absent (no start recorded on this tree)' }

# the composite verdict, in the plan's semantics (the exit code already carries it)
$gwVerdict = if ($gwDown) { 'down' } elseif ($gwIssues -gt 0) { 'degraded' } else { 'working' }
Doc 'INFO' 'gateway:verdict' "remote access: $gwVerdict - the backend (port 8081) is independent; gateway problems degrade the exit code, they never take it to DOWN"

# ---------- client alignment (quickwins W3 #29, 2026-12-28) ----------
# The RUNBOOK 2026-12-09 manual checklist ("Other local-LLM clients aligned to
# the Basalt stack"), automated. Every local-LLM client that talks to the
# Basalt stack must stay aligned on three points:
#   (1) its model id resolves to a LIVE alias - a basalt_config.json 'alias'
#       value or the Strata handoff alias set (the port-8081 invariant: the
#       pinned model ids keep resolving through a handoff);
#   (2) its context limit <= the entry's max-context (the server-side cap);
#   (3) its base_url points at 8081.
# PASS/WARN/INFO ONLY (the Wave A G5 discipline): a client mismatch is WARN -
# it degrades the exit code, it NEVER takes it to DOWN (the backend owns DOWN).
# Zero-dependency parsing: ConvertFrom-Json for opencode.jsonc (pure JSON in
# practice; a comment-bearing .jsonc degrades to a WARN, never a throw) + a
# line-scan of the hermes YAML-ish 'model:' block (default/context_length/
# base_url). The DeepSeek Harness keeps its settings in a leveldb store (no
# safe file reader) -> a documented stub INFO line. -ClientConfigsDir stubs
# the whole tree for the harness (the -GatewayRepoDir precedent).
function Get-ClientProblems([string]$modelId, $ctxLimit, [string]$baseUrl, [hashtable]$aliasCtx, [hashtable]$handoffCtx) {
    # Pure: returns @(problem strings) for one (model id, context, base_url)
    # triple - empty when aligned. The context check needs a max-context to
    # compare against: the alias's basalt_config entry wins, a handoff-only
    # alias falls back to the handoff --max-ctx; neither -> the check is
    # skipped (the resolution problem is already reported).
    $probs = @()
    $maxCtx = $null
    if ($modelId) {
        if ($aliasCtx.ContainsKey($modelId)) { $maxCtx = $aliasCtx[$modelId] }
        elseif ($handoffCtx -and $handoffCtx.ContainsKey($modelId)) { $maxCtx = $handoffCtx[$modelId] }
        else { $probs += ("'$modelId' is not a live alias (basalt_config.json aliases + the Strata handoff alias set)") }
    }
    if ($null -ne $ctxLimit -and $null -ne $maxCtx -and [double]$ctxLimit -gt [double]$maxCtx) {
        $probs += ("context limit {0} exceeds the entry max-context {1}" -f $ctxLimit, $maxCtx)
    }
    if ($baseUrl -and $baseUrl -notmatch ':8081(/|$)') {
        $probs += "base_url '$baseUrl' does not point at port 8081"
    }
    return $probs
}
function Get-HermesModelBlock([string]$path) {
    # Zero-dependency YAML-ish parse of the top-level 'model:' block (the keys
    # the RUNBOOK checklist names). Returns @{ default; contextLength; baseUrl }
    # ($null per absent key); $null when the file is unreadable or carries no
    # model block. Line-scan only - no YAML library.
    try { $lines = @(Get-Content $path -ErrorAction Stop) } catch { return $null }
    $inBlock = $false
    $def = $null; $ctx = $null; $url = $null
    foreach ($ln in $lines) {
        if (-not $inBlock) {
            if ($ln -match '^model:\s*(#.*)?$') { $inBlock = $true }
            continue
        }
        if ($ln -match '^\S') { break }              # a dedent ends the block
        if (-not $ln.Trim()) { continue }
        if ($ln -match '^\s+default:\s*(.+?)\s*$') {
            $v = $Matches[1].Trim().Trim([char]39).Trim([char]34)
            if ($v) { $def = $v }
        } elseif ($ln -match '^\s+context_length:\s*(.+?)\s*$') {
            $n = 0.0
            if ([double]::TryParse($Matches[1].Trim(), [ref]$n)) { $ctx = $n }
        } elseif ($ln -match '^\s+base_url:\s*(.+?)\s*$') {
            $v = $Matches[1].Trim().Trim([char]39).Trim([char]34)
            if ($v) { $url = $v }
        }
    }
    if (-not $inBlock) { return $null }
    return @{ default = $def; contextLength = $ctx; baseUrl = $url }
}
# (a) the live alias set + the per-alias max-context map
$aliasCtx = @{}
if ($cj -and $cj.PSObject.Properties['models']) {
    foreach ($m in @($cj.models)) {
        if ($m -and $m.PSObject.Properties['alias'] -and $m.alias) {
            $mc = $null
            if ($m.PSObject.Properties['max-context'] -and $null -ne $m.'max-context') { try { $mc = [double]$m.'max-context' } catch { } }
            $aliasCtx[[string]$m.alias] = $mc
        }
    }
}
$handoffCtx = @{}
$hoCfgPath = Join-Path $StrataLaunchDir "$profStem-handoff.json"
if (Test-Path $hoCfgPath) {
    try {
        $hoj = Get-Content $hoCfgPath -Raw | ConvertFrom-Json
        if ($hoj -and $hoj.PSObject.Properties['aliases']) {
            foreach ($a in @($hoj.aliases)) { if ($a) { $handoffCtx[[string]$a] = $null } }
        }
        # the --max-ctx value from the args array (the context source for
        # handoff-only aliases; zero-dependency array scan)
        $hctx = $null
        if ($hoj -and $hoj.PSObject.Properties['args']) {
            $hoArgs = @($hoj.args)
            for ($i = 0; $i -lt $hoArgs.Count - 1; $i++) {
                if ([string]$hoArgs[$i] -eq '--max-ctx') { try { $hctx = [double]$hoArgs[$i + 1] } catch { }; break }
            }
        }
        foreach ($k in @($handoffCtx.Keys)) { $handoffCtx[$k] = $hctx }
    } catch { }
}
# (b) opencode.jsonc - the basalt provider only (the strata provider is the
#     backup route, not the aligned surface)
$ocPath = if ($ClientConfigsDir) { Join-Path $ClientConfigsDir 'opencode\opencode.jsonc' } else { Join-Path $env:USERPROFILE '.config\opencode\opencode.jsonc' }
if (-not (Test-Path $ocPath)) {
    Doc 'INFO' 'client:opencode' "not present ($ocPath) - skipped"
} else {
    $ocj = $null
    try { $ocj = Get-Content $ocPath -Raw | ConvertFrom-Json } catch { }
    if (-not $ocj -or -not $ocj.PSObject.Properties['providers'] -or -not $ocj.providers.PSObject.Properties['basalt']) {
        Doc 'WARN' 'client:opencode' 'providers.basalt missing or the file does not parse as JSON (a comment-bearing .jsonc? check manually)'
    } else {
        $ocProbs = @()
        $ocBase = $null
        $bp = $ocj.providers.basalt
        if ($bp.PSObject.Properties['settings'] -and $bp.settings.PSObject.Properties['baseURL']) { $ocBase = [string]$bp.settings.baseURL }
        $ocModelN = 0
        if ($bp.PSObject.Properties['models']) {
            foreach ($mk in $bp.models.PSObject.Properties) {
                $mv = $mk.Value
                if (-not $mv) { continue }
                $mid = $null; $mctx = $null
                if ($mv.PSObject.Properties['modelID'] -and $mv.modelID) { $mid = [string]$mv.modelID }
                if ($mv.PSObject.Properties['limit'] -and $mv.limit.PSObject.Properties['context'] -and $null -ne $mv.limit.context) {
                    try { $mctx = [double]$mv.limit.context } catch { }
                }
                $ocModelN++
                foreach ($p in (Get-ClientProblems $mid $mctx $ocBase $aliasCtx $handoffCtx)) { $ocProbs += "'$($mk.Name)': $p" }
            }
        }
        if ($ocProbs.Count -eq 0) {
            Doc 'PASS' 'client:opencode' "basalt provider aligned ($ocModelN model ids resolve, contexts within max-context, base_url on 8081)"
        } else {
            Doc 'WARN' 'client:opencode' "$($ocProbs -join '; ')"
        }
    }
}
# (c) hermes - the default config.yaml + every profile (RUNBOOK: the main
#     config + profiles coder/ops/researcher/reviewer/writer)
$hermesDir = if ($ClientConfigsDir) { Join-Path $ClientConfigsDir 'hermes' } else { Join-Path $env:LOCALAPPDATA 'hermes' }
function Report-HermesClient([string]$label, [string]$path) {
    if (-not (Test-Path $path)) { Doc 'INFO' "client:hermes$label" "not present ($path) - skipped"; return }
    $blk = Get-HermesModelBlock $path
    if (-not $blk) { Doc 'INFO' "client:hermes$label" 'no model: block - skipped'; return }
    $probs = @(Get-ClientProblems ([string]$blk.default) $blk.contextLength ([string]$blk.baseUrl) $aliasCtx $handoffCtx)
    if ($probs.Count -eq 0) {
        Doc 'PASS' "client:hermes$label" "aligned (default '$($blk.default)', context $($blk.contextLength), base_url on 8081)"
    } else {
        Doc 'WARN' "client:hermes$label" "$($probs -join '; ')"
    }
}
Report-HermesClient '' (Join-Path $hermesDir 'config.yaml')
$hermesProfDir = Join-Path $hermesDir 'profiles'
$profPaths = @()
if (Test-Path $hermesProfDir) {
    foreach ($pd in @(Get-ChildItem $hermesProfDir -Directory -ErrorAction SilentlyContinue)) {
        $pf = Join-Path $pd.FullName 'config.yaml'
        if (Test-Path $pf) { $profPaths += ,@($pd.Name, $pf) }
        else { $profPaths += ,@($pd.Name, $null) }
    }
    # a flat profiles\*.yaml layout also counts (the task names it; the live
    # tree uses profiles\<name>\config.yaml - both scan costs nothing)
    foreach ($yf in @(Get-ChildItem $hermesProfDir -Filter '*.yaml' -File -ErrorAction SilentlyContinue)) {
        $profPaths += ,@($yf.BaseName, $yf.FullName)
    }
}
if ($profPaths.Count -eq 0) { Doc 'INFO' 'client:hermes:profiles' 'no profiles found - skipped' }
foreach ($pp in $profPaths) {
    if ($pp[1]) { Report-HermesClient ":profile:$($pp[0])" $pp[1] }
    else { Doc 'INFO' "client:hermes:profile:$($pp[0])" 'no config.yaml - skipped' }
}
# (d) DeepSeek Harness - the documented stub (leveldb store, no safe reader)
$dsData = Join-Path $env:APPDATA '@deepseek-ai\dsh-desktop'
if (Test-Path $dsData) {
    Doc 'INFO' 'client:deepseek' "leveldb store ($dsData) - check manually: custom provider http://127.0.0.1:8081/v1 (OpenAI-compatible), model id Qwen4-35B-A3B, contextWindow 524288 (no reader yet - documented stub)"
} else {
    Doc 'INFO' 'client:deepseek' 'not installed on this tree - check manually when present (leveldb store: custom provider http://127.0.0.1:8081/v1, model id Qwen4-35B-A3B, contextWindow 524288)'
}

# ---------- voice companion (sidecar + overlay + models, 2026-12-15) ----------
# The voice companion is its own failure domain (like the gateway): every check
# below emits PASS/WARN/INFO only - the sidecar is OPTIONAL until the first
# overlay open, so absence degrades to INFO/WARN, never DOWN. Read-only.
$voicePy    = "$Dir\voice\server.py"
$voiceHtml  = "$Dir\web\voice\index.html"
$voiceNemo  = "$Dir\models\stt\sherpa-onnx-nemotron-3.5-asr-streaming-0.6b-1120ms-int8-2026-06-11\tokens.txt"
$voicePara  = "$Dir\models\stt\sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8\tokens.txt"
# Audit P2 (2026-12-29): the sidecar resolves the TTS exe from candidates -
# the config override / session build ($TtsSetupExe, projected by
# Initialize-CompanionPaths) and the COMMITTED in-repo fallback. Doctor
# mirrors that: either candidate present = PASS; the message names both.
$voiceTts      = $TtsSetupExe
$voiceTtsRepo  = Join-Path $Dir 'voice\setup.exe'
$voiceTtsHit   = @($voiceTts, $voiceTtsRepo) | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
if ($voiceTtsHit) { Doc 'PASS' 'voice:tts' "kokoro-sapi setup.exe present ($voiceTtsHit)" }
else { Doc 'WARN' 'voice:tts' 'kokoro-sapi setup.exe missing in BOTH the session build and voice\setup.exe - the sidecar will report the failure on every TTS call (restore one: see voice\README.md; assets stay shared under %LOCALAPPDATA%\KokoroSapi)' }
if (Test-Path $voicePy) { Doc 'PASS' 'voice:server' 'voice\server.py present' }
else { Doc 'WARN' 'voice:server' 'voice\server.py missing (the overlay cannot run without it)' }
if (Test-Path $voiceHtml) { Doc 'PASS' 'voice:overlay' 'web\voice\index.html present' }
else { Doc 'WARN' 'voice:overlay' 'web\voice\index.html missing' }
if ((Test-Path $voiceNemo) -and (Test-Path $voicePara)) {
    Doc 'PASS' 'voice:models' 'Nemotron streaming + Parakeet STT models present (hardlinked into models\stt)'
} else { Doc 'WARN' 'voice:models' 'STT models missing under models\stt (restore them - see voice\README.md "STT models")' }
$voiceListeners = @(Get-NetTCPConnection -State Listen -LocalPort 8378 -ErrorAction SilentlyContinue)
if ($voiceListeners.Count -gt 0) {
    try {
        $vh = Invoke-RestMethod 'http://127.0.0.1:8378/health' -TimeoutSec 3
        Doc 'PASS' 'voice:service' "sidecar answering (engine ok=$($vh.engine.ok) model=$($vh.llmModel) stt-stream-loaded=$($vh.stt.streamLoaded))"
    } catch { Doc 'WARN' 'voice:service' 'something LISTENS on 8378 but /health does not answer (zombie sidecar?)' }
} else {
    Doc 'INFO' 'voice:service' 'not running (lazy by design - starts on the first overlay open: tray "Voice companion")'
}

# ---------- disk headroom (M7 threshold) ----------
$free = Get-FreeDiskGiB $Dir
$min = if ($MinDiskGiB -ge 0) { $MinDiskGiB } else { [double]$script:DiskGuardMinGiB }
if ($null -eq $free) {
    Doc 'WARN' 'disk' 'free-space measurement unreadable (production degrades this to a pass)'
} elseif ($free -lt $min) {
    Doc 'WARN' 'disk' "$([math]::Round($free,1)) GiB free - below the $([math]::Round($min)) GiB guard threshold"
} else {
    Doc 'PASS' 'disk' "$([math]::Round($free,1)) GiB free (guard: $([math]::Round($min)) GiB)"
}

# ---------- analytics CSV consistency (M10 column contract) ----------
$csvPath = Join-Path $AnalyticsDir "basalt-samples-$(Get-Date -Format 'yyyyMMdd').csv"
if (-not (Test-Path $csvPath)) {
    Doc 'WARN' 'analytics' "no CSV for today yet ($csvPath)"
} else {
    try {
        $lines = @(Get-Content $csvPath | Where-Object { $_ })
        $hdrCells = ($lines[0] -split ',').Count
        $lastCells = ($lines[$lines.Count - 1] -split ',').Count
        if ($hdrCells -ne 15) { Doc 'WARN' 'analytics' "header has $hdrCells columns (the M10 contract expects 15)" }
        elseif ($lastCells -ne $hdrCells) { Doc 'WARN' 'analytics' "last row has $lastCells cells vs $hdrCells header columns" }
        else { Doc 'PASS' 'analytics' "today's CSV consistent ($($lines.Count - 1) rows x $hdrCells columns)" }
    } catch { Doc 'WARN' 'analytics' "unreadable: $($_.Exception.Message)" }
}

# ---------- log / event sizes ----------
foreach ($pair in @(@('companion.log', $LogFile), @('events.jsonl', $EvFile))) {
    $p = $pair[1]; $n = $pair[0]
    if (-not (Test-Path $p)) { Doc 'INFO' "log:$n" 'absent' }
    elseif ((Get-Item $p).Length -gt 5MB) {
        Doc 'WARN' "log:$n" "$([math]::Round((Get-Item $p).Length / 1MB, 1)) MB - rotation pending (happens on the next write)"
    } else { Doc 'PASS' "log:$n" "$([math]::Round((Get-Item $p).Length / 1KB)) KB" }
}

# ---------- WebView2 (absorbs test-webview2-probe.ps1) ----------
$libDir = Join-Path $PSScriptRoot 'lib\webview2'
if ($libDir -ne $env:PATH.Split(';')[0]) { $env:PATH = "$libDir;$env:PATH" }
$wvDllFails = 0
foreach ($dll in @('Microsoft.Web.WebView2.Core.dll', 'Microsoft.Web.WebView2.WinForms.dll')) {
    $dp = Join-Path $libDir $dll
    if (-not (Test-Path $dp)) { Doc 'WARN' "webview2:$dll" 'vendored DLL missing'; $wvDllFails++; continue }
    try { Add-Type -Path $dp; Doc 'PASS' "webview2:$dll" 'loads' }
    catch { Doc 'WARN' "webview2:$dll" $_.Exception.Message; $wvDllFails++ }
}
if ($wvDllFails -eq 0) {
    try {
        $wv = New-Object Microsoft.Web.WebView2.WinForms.WebView2
        if ($null -ne $wv) { $wv.Dispose(); Doc 'PASS' 'webview2:control' 'WinForms control created + disposed' }
    } catch { Doc 'WARN' 'webview2:control' $_.Exception.Message }
    try {
        $hLoad = [IntPtr]::Zero
        if ([System.Runtime.InteropServices.NativeLibrary]::TryLoad('WebView2Loader.dll', [ref] $hLoad) -and $hLoad -ne [IntPtr]::Zero) {
            [void][System.Runtime.InteropServices.NativeLibrary]::Free($hLoad)
            Doc 'PASS' 'webview2:loader' 'WebView2Loader.dll loads natively'
        } else { Doc 'WARN' 'webview2:loader' 'NativeLibrary.TryLoad failed' }
    } catch { Doc 'WARN' 'webview2:loader' $_.Exception.Message }
}
$pv = $null
foreach ($reg in @(
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}',
    'HKCU:\Software\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}')) {
    if (Test-Path $reg) {
        $cand = (Get-ItemProperty -Path $reg -ErrorAction SilentlyContinue).PV
        if ($cand -and $cand -ne '0.0.0.0') { $pv = $cand; break }
    }
}
if ($pv) { Doc 'PASS' 'webview2:runtime' "Edge WebView2 runtime installed (PV=$pv)" }
else { Doc 'WARN' 'webview2:runtime' 'Edge WebView2 runtime not installed - the web dashboard falls back to classic' }

# ---------- verdict ----------
Write-Output ('=' * 62)
if ($script:docFail -gt 0) {
    Write-Output "RESULT: DOWN ($($script:docFail) failures, $($script:docWarn) warnings)"
    exit 2
} elseif ($script:docWarn -gt 0) {
    Write-Output "RESULT: DEGRADED ($($script:docWarn) warnings)"
    exit 1
} else {
    Write-Output 'RESULT: HEALTHY'
    exit 0
}