# verify-companion-doctor.ps1 - headless harness for the M9 doctor (2026-12-13 wave 6).
# Builds stub trees in %TEMP% and runs doctor.ps1 against them (child process, stubbed
# -Dir/-BasaltDir/-StrataLaunchDir/-MinDiskGiB):
#   A) a fully valid stub tree -> every file-level check PASSes; the engine verdict
#      reflects the REAL machine (exit 0 or 1 - never 2), and doctor's writes are
#      limited to the documented ones (state.json re-commit, daily snapshot) - the
#      config files and the analytics CSV stay byte-identical
#   B) a duplicate-model basalt_config.json -> DOWN (exit 2) + the validator's
#      config.reject event lands in the stub's events.jsonl (its contract)
#   C) a corrupt state.json -> the M4 rescue fires (.bad copy + 'rescued' warning)
# Exit 0 = green.
$ErrorActionPreference = 'Stop'
$Repo   = $PSScriptRoot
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
        [pscustomobject]@{ model = 'M-one'; kv = 'int8'; 'max-context' = 1048576 },
        [pscustomobject]@{ model = 'M-two' } ) }
    ($cfg | ConvertTo-Json -Depth 5) | Set-Content "$bdir\basalt_config.json" -Encoding UTF8
    $scfg = [pscustomobject]@{ args = @('--kv', 'int8', '--max-context', '1048576') }
    ($scfg | ConvertTo-Json -Depth 5) | Set-Content "$ldir\doctorstub.json" -Encoding UTF8
    ($scfg | ConvertTo-Json -Depth 5) | Set-Content "$ldir\doctorstub-handoff.json" -Encoding UTF8
    return @{ cdir = $cdir; bdir = $bdir; ldir = $ldir }
}

function Invoke-Doctor([hashtable]$stub) {
    $out = & $Pwsh -NoProfile -STA -File $Doctor -Dir $stub.cdir -BasaltDir $stub.bdir -StrataLaunchDir $stub.ldir -MinDiskGiB 1 2>&1 | Out-String
    return @{ exit = $LASTEXITCODE; out = $out }
}

# a stub "companion" process whose command line matches the liveness filter
$stubProc = Start-Process -FilePath $Pwsh -ArgumentList '-NoProfile', '-Command', '# basalt-companion.ps1 stub; Start-Sleep 180' -WindowStyle Hidden -PassThru

try {
    # ---------------------------------------------------------------- scenario A
    Write-Host 'Scenario A: valid stub tree'
    $a = New-StubTree 'a'
    $hashBefore = @{
        cfg  = (Get-FileHash "$($a.bdir)\basalt_config.json").Hash
        str  = (Get-FileHash "$($a.ldir)\doctorstub.json").Hash
        csv  = (Get-FileHash "$($a.cdir)\analytics\basalt-samples-$today.csv").Hash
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
} finally {
    if ($stubProc -and -not $stubProc.HasExited) { Stop-Process -Id $stubProc.Id -Force -ErrorAction SilentlyContinue }
    Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host "RESULT: $($script:pass) passed, $($script:fail) failed"
if ($script:fail -gt 0) { exit 1 } else { exit 0 }