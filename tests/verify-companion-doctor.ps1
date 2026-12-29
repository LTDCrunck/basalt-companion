# verify-companion-doctor.ps1 - headless harness for the M9 doctor (2026-12-13 wave 6,
# extended for the Wave A gateway checks on 2026-12-14, the client-alignment checks
# for quickwins W3 #29 on 2026-12-28).
# Builds stub trees in %TEMP% and runs doctor.ps1 against them (child process, stubbed
# -Dir/-BasaltDir/-StrataLaunchDir/-MinDiskGiB/-GatewayRepoDir/-ClientConfigsDir):
#   A) a fully valid stub tree -> every file-level check PASSes; the engine verdict
#      reflects the REAL machine (exit 0 or 1 - never 2), and doctor's writes are
#      limited to the documented ones (state.json re-commit, daily snapshot) - the
#      config files and the analytics CSV stay byte-identical. The gateway checks run
#      against the stub repo/runtime paths (the Caddyfile bind line mirrors production,
#      so scope/probe see the real gateway) and must never emit FAIL. The stub client
#      tree (opencode.jsonc + hermes config.yaml + one profile, all aligned against
#      the stub basalt_config alias) PASSes the #29 client checks.
#   B) a duplicate-model basalt_config.json -> DOWN (exit 2) + the validator's
#      config.reject event lands in the stub's events.jsonl (its contract)
#   C) a corrupt state.json -> the M4 rescue fires (.bad copy + 'rescued' warning)
#   D) gateway-down (Wave A G5): token file gone + Caddyfile drift IP + startup-log
#      error -> the ONLY problems are gateway-side, so the exit code must be DEGRADED
#      (1), never DOWN (2) - the composite verdict semantics from the plan.
#   E) empty strataProfile -> the doctor fallback names balanced-256k (the 2026-12-21
#      IQ3_S retirement, 7592bd8; doctor.ps1 carried the stale stem until 2026-12-24).
#   F) client misalignment (quickwins W3 #29): a too-large opencode context WARNs, a
#      stale hermes model id WARNs, a profile on the wrong port WARNs, a profile
#      without config.yaml degrades to INFO - client problems NEVER FAIL and the
#      exit-code contract is unchanged (a WARN-only tree is DEGRADED/1).
# Exit 0 = green.
$ErrorActionPreference = 'Stop'
$Repo   = $PSScriptRoot
if (-not (Test-Path (Join-Path $Repo 'doctor.ps1'))) {
    # three-step root resolution: own directory -> parent (tests\) -> production path
    $parent = Split-Path $PSScriptRoot -Parent
    if ($parent -and (Test-Path (Join-Path $parent 'doctor.ps1'))) { $Repo = $parent }
    elseif (Test-Path 'C:\Basalt\companion\doctor.ps1') { $Repo = 'C:\Basalt\companion' }
}
$Doctor = Join-Path $Repo 'doctor.ps1'
$Pwsh   = 'C:\Program Files\PowerShell\7\pwsh.exe'
$script:pass = 0; $script:fail = 0
function Check($cond, [string]$name) {
    if ($cond) { $script:pass++; Write-Host "  PASS: $name" } else { $script:fail++; Write-Host "  FAIL: $name" }
}

$root = Join-Path $env:TEMP ('basalt-doctor-verify-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + $PID)
New-Item -ItemType Directory -Path $root -Force | Out-Null
$today = Get-Date -Format 'yyyyMMdd'
$csvHdr = 'ts,mode,model,decode_tps,prefill_tps,acc_pct,hit_pct,ram_used_gib,ram_total_gib,vram_used_gib,vram_total_gib,gpu_pct,gap_today,gpu_temp_c,gpu_power_w'
$csvRow = '2026-12-13 04:00:00,basalt,M-one,400,450,66,71,40,64,10,16,20,3,55,150'

function New-StubTree([string]$name) {
    $cdir = Join-Path $root "$name\companion"
    $bdir = Join-Path $root "$name\basalt"
    $ldir = Join-Path $root "$name\launch"
    foreach ($d in @($cdir, $bdir, $ldir, "$cdir\analytics")) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    $st = [ordered]@{
        schemaVersion = 2; mode = 'basalt'; modeSince = $null
        engine = [pscustomobject]@{ installed = '0.7.3'; latest = $null; notified = $null; url = $null }
        packs  = [pscustomobject]@{ 'Qwen4-35B-A3B-NVFP4.basalt' = [pscustomobject]@{ repo = 'x'; local = 'y'; published = $null; notified = $null } }
        strataProfile = 'doctorstub'; basaltAliasHolder = ''; lastActiveModel = ''; alertNtfyTopic = ''
    }
    ($st | ConvertTo-Json -Depth 6) | Set-Content "$cdir\state.json" -Encoding UTF8
    Set-Content "$cdir\fn-local-sha.txt" 'deadbeef' -Encoding UTF8
    Set-Content "$cdir\companion.log" '[2026-12-13 04:00:00] stub line' -Encoding UTF8
    '{"ts":"2026-12-13 04:00:00","seq":1,"pid":1,"source":"worker","event":"worker.start","corr":"","detail":{}}' |
        Set-Content "$cdir\events.jsonl" -Encoding UTF8
    Set-Content "$cdir\analytics\basalt-samples-$today.csv" "$csvHdr`n$csvRow" -Encoding UTF8
    $cfg = [pscustomobject]@{ models = @(
        [pscustomobject]@{ model = 'M-one'; kv = 'int8'; 'max-context' = 1048576; alias = 'M-one-live' },
        [pscustomobject]@{ model = 'M-two' } ) }
    ($cfg | ConvertTo-Json -Depth 5) | Set-Content "$bdir\basalt_config.json" -Encoding UTF8
    $scfg = [pscustomobject]@{ args = @('--kv', 'int8', '--max-context', '1048576') }
    ($scfg | ConvertTo-Json -Depth 5) | Set-Content "$ldir\doctorstub.json" -Encoding UTF8
    ($scfg | ConvertTo-Json -Depth 5) | Set-Content "$ldir\doctorstub-handoff.json" -Encoding UTF8
    # Wave A (G5): the gateway stub tree - the repo side (Caddyfile/autostart/verify)
    # and the runtime side (token, startup log). The Caddyfile mirrors production
    # (2026-12-29: the env-placeholder shape - the bind IP is {$BASALT_TAILNET_IP},
    # injected by autostart.vbs at every start), so the scope/tailscale/probe checks
    # fold the REAL machine's tailscale IP in; the token copies the live one when
    # present (the with-token probe then hits the live gateway), else a stub value
    # (the probe leg degrades to a warning).
    $grepo = Join-Path $root "$name\gatewayrepo"
    foreach ($gd in @("$grepo\gateway", "$grepo\scripts")) { New-Item -ItemType Directory -Path $gd -Force | Out-Null }
    $gwCfg = @'
# stub Caddyfile (doctor harness) - the production env-placeholder shape
{
	admin off
}

http://{$BASALT_TAILNET_IP:127.0.0.1}:8443 {
	reverse_proxy http://127.0.0.1:8081
}
'@
    Set-Content "$grepo\gateway\Caddyfile" $gwCfg -Encoding UTF8
    Set-Content "$grepo\gateway\autostart.vbs" "' stub autostart (file-existence only)" -Encoding UTF8
    Set-Content "$grepo\scripts\verify.ps1" 'exit 0' -Encoding UTF8
    $gdir = Join-Path $bdir 'gateway'
    New-Item -ItemType Directory -Path $gdir -Force | Out-Null
    $liveTok = 'C:\Basalt\gateway\basalt-token.txt'
    if (Test-Path $liveTok) { Copy-Item $liveTok "$gdir\basalt-token.txt" }
    else { ('stubtoken-' + ('x' * 32)) | Set-Content "$gdir\basalt-token.txt" -Encoding UTF8 }
    Set-Content "$gdir\caddy-startup.log" '[stub] starting caddy run --config D:\_code\basalt-tailnet-gateway\gateway\Caddyfile' -Encoding UTF8
    # quickwins W3 #29: the client stub tree - the virtual parent layout
    # (-ClientConfigsDir points at it): opencode\opencode.jsonc + hermes\
    # config.yaml + one aligned profile. The aligned surface: model id
    # 'M-one-live' (the stub config's alias, max-context 1048576), context
    # 524288 (within the cap), base_url on 8081.
    $cliroot = Join-Path $root "$name\clientroot"
    New-Item -ItemType Directory -Path "$cliroot\opencode" -Force | Out-Null
    New-Item -ItemType Directory -Path "$cliroot\hermes\profiles\coder" -Force | Out-Null
    $ocStub = [pscustomobject]@{
        providers = [pscustomobject]@{
            basalt = [pscustomobject]@{
                name = 'Basalt'
                settings = [pscustomobject]@{ baseURL = 'http://127.0.0.1:8081/v1' }
                models = [pscustomobject]@{
                    'M-one-live' = [pscustomobject]@{
                        modelID = 'M-one-live'; name = 'M-one live (stub)'
                        limit = [pscustomobject]@{ context = 524288 }
                    }
                }
            }
        }
    }
    ($ocStub | ConvertTo-Json -Depth 8) | Set-Content "$cliroot\opencode\opencode.jsonc" -Encoding UTF8
    $hmStub = @"
model:
  base_url: http://127.0.0.1:8081/v1
  default: M-one-live
  provider: custom
  api_mode: chat_completions
  context_length: 524288
fallback_providers: []
"@
    Set-Content "$cliroot\hermes\config.yaml" $hmStub -Encoding UTF8
    Set-Content "$cliroot\hermes\profiles\coder\config.yaml" $hmStub -Encoding UTF8
    return @{ cdir = $cdir; bdir = $bdir; ldir = $ldir; grepo = $grepo; gdir = $gdir; cliroot = $cliroot }
}

function Invoke-Doctor([hashtable]$stub) {
    $out = & $Pwsh -NoProfile -STA -File $Doctor -Dir $stub.cdir -BasaltDir $stub.bdir -StrataLaunchDir $stub.ldir -MinDiskGiB 1 -GatewayRepoDir $stub.grepo -ClientConfigsDir $stub.cliroot 2>&1 | Out-String
    return @{ exit = $LASTEXITCODE; out = $out }
}

# a stub "companion" process whose command line matches the liveness filter.
# CI-robust shape: a script FILE (not a -Command string) + a poll until doctor's
# own CIM query sees it - a cold runner's WMI can lag the spawn, and the
# scenarios must not race it.
$stubDir = Join-Path $root 'stub-companion'
New-Item -ItemType Directory -Path $stubDir -Force | Out-Null
$stubScript = Join-Path $stubDir 'basalt-companion.ps1'
Set-Content -Path $stubScript -Value "# stub companion for the doctor harness (matches the liveness filter)`r`nStart-Sleep 300" -Encoding UTF8
$stubSeen = $false
for ($stubAttempt = 1; $stubAttempt -le 2; $stubAttempt++) {
    $stubProc = Start-Process -FilePath $Pwsh -ArgumentList '-NoProfile', '-File', $stubScript -WindowStyle Hidden -PassThru
    for ($i = 0; $i -lt 24; $i++) {
        Start-Sleep -Milliseconds 500
        if ($stubProc.HasExited) { break }
        $stubSeen = @(Get-CimInstance Win32_Process -Filter "Name='pwsh.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -match 'basalt-companion\.ps1' }).Count -ge 1
        if ($stubSeen) { break }
    }
    if ($stubSeen) { break }
    Write-Host "  (stub companion not CIM-visible - attempt $stubAttempt/2)"
}

try {
    # ---------------------------------------------------------------- scenario A
    Write-Host 'Scenario A: valid stub tree'
    $a = New-StubTree 'a'
    $hashBefore = @{
        cfg  = (Get-FileHash "$($a.bdir)\basalt_config.json").Hash
        str  = (Get-FileHash "$($a.ldir)\doctorstub.json").Hash
        csv  = (Get-FileHash "$($a.cdir)\analytics\basalt-samples-$today.csv").Hash
        gwc  = (Get-FileHash "$($a.grepo)\gateway\Caddyfile").Hash
        gwt  = (Get-FileHash "$($a.gdir)\basalt-token.txt").Hash
    }
    $ra = Invoke-Doctor $a
    Write-Host $ra.out
    Check (($ra.exit -eq 0) -or ($ra.exit -eq 1)) "A: exit code reflects file health, not the stub (got $($ra.exit))"
    Check ($ra.out -notmatch '\[FAIL\]') 'A: zero failures on a valid tree'
    Check ($ra.out -match '\[PASS\] config:basalt') 'A: basalt config validates'
    Check ($ra.out -match '\[PASS\] config:strata:doctorstub') 'A: strata base config validates'
    Check ($ra.out -match '\[PASS\] config:strata:doctorstub-handoff') 'A: strata handoff config validates'
    Check ($ra.out -match '\[PASS\] state') 'A: state schema-valid'
    Check ($ra.out -match '\[PASS\] worker') 'A: worker liveness via events.jsonl'
    Check ($ra.out -match '\[PASS\] companion') 'A: companion liveness (stub process)'
    Check ($ra.out -match '\[PASS\] analytics') 'A: analytics CSV consistency'
    Check ((Get-FileHash "$($a.bdir)\basalt_config.json").Hash -eq $hashBefore.cfg) 'A/D: basalt_config.json byte-identical after the run'
    Check ((Get-FileHash "$($a.ldir)\doctorstub.json").Hash -eq $hashBefore.str) 'A/D: strata config byte-identical after the run'
    Check ((Get-FileHash "$($a.cdir)\analytics\basalt-samples-$today.csv").Hash -eq $hashBefore.csv) 'A/D: analytics CSV byte-identical after the run'
    # Wave A (G5): the gateway checks ran against the stub paths, never FAIL (the
    # composite verdict semantics: gateway problems degrade, they never take DOWN),
    # and the gateway files stayed read-only.
    Check ($ra.out -match '\[(PASS|WARN|INFO)\] gateway:') 'A: the gateway checks ran'
    Check (-not ($ra.out -match '\[FAIL\] gateway')) 'A: gateway checks never FAIL (gateway-down alone is DEGRADED, never DOWN)'
    Check ($ra.out -match '\[INFO\] gateway:verdict') 'A: the composite gateway verdict line is present'
    Check ((Get-FileHash "$($a.grepo)\gateway\Caddyfile").Hash -eq $hashBefore.gwc) 'A/D: gateway Caddyfile byte-identical after the run'
    Check ((Get-FileHash "$($a.gdir)\basalt-token.txt").Hash -eq $hashBefore.gwt) 'A/D: gateway token file byte-identical after the run'
    # quickwins W3 #29: the client-alignment checks ran against the stub
    # client tree - the aligned clients PASS, nothing WARNs or FAILs, and the
    # DeepSeek Harness keeps its documented stub INFO line.
    Check ($ra.out -match '\[PASS\] client:opencode') 'A: the opencode client aligns (PASS)'
    Check ($ra.out -match '\[PASS\] client:hermes: aligned') 'A: the hermes client aligns (PASS)'
    Check ($ra.out -match '\[PASS\] client:hermes:profile:coder') 'A: the hermes profile aligns (PASS)'
    Check ($ra.out -match '\[INFO\] client:deepseek') 'A: the DeepSeek Harness stub INFO line is present'
    Check (-not ($ra.out -match '\[(WARN|FAIL)\] client:')) 'A: no client warnings/failures on the aligned tree'

    # ---------------------------------------------------------------- scenario B
    Write-Host ''
    Write-Host 'Scenario B: duplicate-model basalt_config.json'
    $b = New-StubTree 'b'
    $cfgDup = [pscustomobject]@{ models = @(
        [pscustomobject]@{ model = 'M-one'; kv = 'int8' },
        [pscustomobject]@{ model = 'M-one' } ) }
    ($cfgDup | ConvertTo-Json -Depth 5) | Set-Content "$($b.bdir)\basalt_config.json" -Encoding UTF8
    $evBefore = @(Get-Content "$($b.cdir)\events.jsonl").Count
    $rb = Invoke-Doctor $b
    Write-Host ($rb.out -split "`n" | Where-Object { $_ -match 'config|RESULT' } | Out-String)
    Check ($rb.exit -eq 2) 'B: DOWN - exit code 2 on a config failure'
    Check ($rb.out -match 'duplicate entry') 'B: the duplicate is named in the failure'
    $evAfter = @(Get-Content "$($b.cdir)\events.jsonl")
    Check ($evAfter.Count -gt $evBefore) 'B: the validator emitted its config.reject event (contract)'
    Check (@($evAfter | Where-Object { $_ -match 'config\.reject' }).Count -ge 1) 'B: the event is a config.reject'

    # ---------------------------------------------------------------- scenario C
    Write-Host ''
    Write-Host 'Scenario C: corrupt state.json'
    $c = New-StubTree 'c'
    'NOT JSON {{{' | Set-Content "$($c.cdir)\state.json" -Encoding UTF8
    $rc = Invoke-Doctor $c
    Write-Host ($rc.out -split "`n" | Where-Object { $_ -match 'state|RESULT' } | Out-String)
    $badCopies = @(Get-ChildItem "$($c.cdir)\state.json.bad-*" -ErrorAction SilentlyContinue)
    Check ($badCopies.Count -ge 1) 'C: the M4 rescue kept a .bad copy of the corrupt file'
    Check ($rc.out -match 'rescued') 'C: doctor reports the rescue as a warning'
    Check (($rc.exit -ge 1) -and ($rc.exit -le 2)) 'C: non-healthy exit code on the rescue path'

    # ---------------------------------------------------------------- scenario D
    Write-Host ''
    Write-Host 'Scenario D: gateway-down (Wave A G5 - DEGRADED, never DOWN)'
    $d = New-StubTree 'd'
    # the ONLY problems are gateway-side: token file gone, the Caddyfile drifted to an
    # IP this machine does not hold, and the startup log carries an error line.
    Remove-Item "$($d.gdir)\basalt-token.txt" -Force
    $gwCfgDrift = @"
# stub Caddyfile (doctor harness) - drifted bind IP (not assigned to this machine)
{
	admin off
}

http://100.99.99.99:8443 {
	reverse_proxy http://127.0.0.1:8081
}
"@
    Set-Content "$($d.grepo)\gateway\Caddyfile" $gwCfgDrift -Encoding UTF8
    Add-Content "$($d.gdir)\caddy-startup.log" '[stub] bind: tcp 100.99.99.99:8443: forbidden by its access permissions' -Encoding UTF8
    $rd = Invoke-Doctor $d
    Write-Host ($rd.out -split "`n" | Where-Object { $_ -match 'gateway|RESULT' } | Out-String)
    Check ($rd.exit -eq 1) "D: gateway-down alone is DEGRADED - exit code 1 (got $($rd.exit))"
    Check (-not ($rd.out -match '\[FAIL\]')) 'D: zero failures - gateway problems never reach the DOWN path'
    Check ($rd.out -match 'gateway:token.*missing') 'D: the missing token file is named'
    Check ($rd.out -match 'gateway:tailscale.*(drift|not assigned)') 'D: the drifted/absent IP is named'
    Check ($rd.out -match 'gateway:startup-log.*error') 'D: the startup-log error is surfaced'
    Check ($rd.out -match 'remote access: (down|degraded)') 'D: the composite verdict reads down/degraded'

    # ---------------------------------------------------------------- scenario E
    Write-Host ''
    Write-Host 'Scenario E: empty strataProfile -> the doctor fallback names balanced-256k'
    # 2026-12-24 (0.11 alignment 1.3): the 2026-12-21 IQ3_S retirement (7592bd8) moved
    # the strataProfile default + the handoff base-config fallback to balanced-256k;
    # doctor.ps1 carried the stale iq3_s-256k stem until this fix. An empty
    # strataProfile exercises the fallback path (the stub tree is otherwise valid).
    $e = New-StubTree 'e'
    $stE = Get-Content "$($e.cdir)\state.json" -Raw | ConvertFrom-Json
    $stE.strataProfile = ''
    ($stE | ConvertTo-Json -Depth 6) | Set-Content "$($e.cdir)\state.json" -Encoding UTF8
    $re = Invoke-Doctor $e
    Write-Host ($re.out -split "`n" | Where-Object { $_ -match 'config:strata|state|RESULT' } | Out-String)
    Check ($re.out -match '\[INFO\] config:strata:balanced-256k') 'E: the empty strataProfile falls back to balanced-256k (not the retired iq3_s-256k)'
    Check ($re.out -match '\[INFO\] config:strata:balanced-256k-handoff') 'E: the handoff stem mirrors the fallback'
    Check ($re.out -notmatch 'iq3_s-256k') 'E: the stale iq3_s-256k stem is gone from the doctor output'

    # ---------------------------------------------------------------- scenario F
    Write-Host ''
    Write-Host 'Scenario F: client misalignment (quickwins W3 #29 - WARN, never DOWN)'
    $f = New-StubTree 'f'
    # opencode: the live alias with a TOO-LARGE context limit (2M > the entry's
    # 1048576 max-context)
    $ocF = [pscustomobject]@{
        providers = [pscustomobject]@{
            basalt = [pscustomobject]@{
                settings = [pscustomobject]@{ baseURL = 'http://127.0.0.1:8081/v1' }
                models = [pscustomobject]@{
                    'M-one-live' = [pscustomobject]@{
                        modelID = 'M-one-live'
                        limit = [pscustomobject]@{ context = 2097152 }
                    }
                }
            }
        }
    }
    ($ocF | ConvertTo-Json -Depth 8) | Set-Content "$($f.cliroot)\opencode\opencode.jsonc" -Encoding UTF8
    # hermes: a STALE model id (not a live alias anymore)
    $hmF = @"
model:
  base_url: http://127.0.0.1:8081/v1
  default: M-retired
  provider: custom
  context_length: 524288
"@
    Set-Content "$($f.cliroot)\hermes\config.yaml" $hmF -Encoding UTF8
    # the coder profile: the WRONG base_url (the Strata-native 8080 - the exact
    # drift the RUNBOOK 2026-12-09 section fixed by hand) + a second profile
    # with no config.yaml at all (the missing-file INFO path)
    $hmFP = @"
model:
  base_url: http://127.0.0.1:8080/v1
  default: M-one-live
  context_length: 524288
"@
    Set-Content "$($f.cliroot)\hermes\profiles\coder\config.yaml" $hmFP -Encoding UTF8
    New-Item -ItemType Directory -Path "$($f.cliroot)\hermes\profiles\ghost" -Force | Out-Null
    $rf = Invoke-Doctor $f
    Write-Host ($rf.out -split "`n" | Where-Object { $_ -match 'client:|RESULT' } | Out-String)
    Check ($rf.out -match '\[WARN\] client:opencode.*context limit 2097152') 'F: the too-large opencode context WARNs (names the limit + the cap)'
    Check ($rf.out -match '\[WARN\] client:hermes:.*M-retired.*not a live alias') 'F: the stale hermes model id WARNs'
    Check ($rf.out -match '\[WARN\] client:hermes:profile:coder.*8080') 'F: the profile on the wrong port WARNs'
    Check ($rf.out -match '\[INFO\] client:hermes:profile:ghost') 'F: the profile without config.yaml degrades to INFO'
    Check ($rf.out -match '\[INFO\] client:deepseek') 'F: the DeepSeek stub INFO is present'
    Check (-not ($rf.out -match '\[FAIL\] client:')) 'F: client problems never FAIL'
    Check ($rf.exit -eq 1) "F: a WARN-only client tree is DEGRADED - exit code 1 (got $($rf.exit))"
} finally {
    if ($stubProc -and -not $stubProc.HasExited) { Stop-Process -Id $stubProc.Id -Force -ErrorAction SilentlyContinue }
    Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host "RESULT: $($script:pass) passed, $($script:fail) failed"
if ($script:fail -gt 0) { exit 1 } else { exit 0 }