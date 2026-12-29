# verify-companion-cost.ps1 - headless harness for the cloud-vs-local cost comparison
# feature (2026-12-16). Stubs the entry script's path variables into a temp dir,
# dot-sources the REAL modules (logging/state/cost - modules are NEVER edited here),
# then exercises:
#   (i)   the curated model table (sanity: unique ids, positive prices, citations,
#         provider coverage OpenAI/Anthropic/Google/xAI, the default id resolves)
#   (ii)  Get-CostSettings normalization (defaults, overrides, garbage, out of range)
#   (iii) Get-CloudDailyCost goldens (the 85/15 in/out mix + the USD->EUR conversion)
#   (iv)  Get-GpuEnergyFromSamples goldens (previous-rectangle integration, the 300 s
#         gap cap, null-power rows, empty input, the hashtable form)
#   (v)   Get-CostComparison composition (the full block goldens + the null-power
#         degradation: local fields null, cloud side still computes)
#   (vi)  state.json schema v3: the v2->v3 migration adds costCompare, the schema
#         validator pins the block's types, the reseed carries it
#   (vii) the worker's Get-CostPowerAgg against a fixture CSV (the ts=0 / gpu_power_w=14
#         column contract + the 60 s cache) - dot-sources the REAL worker.ps1 with
#         'cancel' pre-set (the sibling worker harness's pattern)
#   (viii) page + contract pins (index.html carries the panel + the two cmds;
#         CONTRACT.md documents them)
# Run:  pwsh -NoProfile -STA -File <repo>\verify-companion-cost.ps1
# Exit: 0 = all green, 1 = at least one failure (test artifacts kept for inspection).
$ErrorActionPreference = 'Stop'

# WinForms wants an STA thread; if launched without -STA, relaunch ourselves correctly
# (same trick as the sibling harnesses).
$pwsh7 = 'C:\Program Files\PowerShell\7\pwsh.exe'
if (-not (Test-Path $pwsh7)) { $pwsh7 = (Get-Command pwsh -ErrorAction SilentlyContinue).Source }
if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne [System.Threading.ApartmentState]::STA) {
    Start-Process -FilePath $pwsh7 -NoNewWindow -Wait -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-STA','-File',$PSCommandPath)
    exit $LASTEXITCODE
}

Add-Type -AssemblyName System.Drawing

# CI-portable: prefer this script's own repo root; fall back to the fixed local path.
$repoRoot = $PSScriptRoot
if (-not (Test-Path (Join-Path $repoRoot 'modules\state.ps1'))) {
    # three-step root resolution: own directory -> parent (tests\) -> production path
    $parent = Split-Path $PSScriptRoot -Parent
    if ($parent -and (Test-Path (Join-Path $parent 'modules\state.ps1'))) { $repoRoot = $parent }
    elseif (Test-Path 'C:\Basalt\companion\modules\state.ps1') { $repoRoot = 'C:\Basalt\companion' }
}
$ModDir = Join-Path $repoRoot 'modules'
$TestRoot = Join-Path $env:TEMP ('basalt-cost-verify-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + $PID)
New-Item -ItemType Directory -Path $TestRoot -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $TestRoot 'analytics') -Force | Out-Null

# ---------- stub the entry script's path variables (the subset these modules need) ----------
$Dir         = $TestRoot
$StateFile   = "$Dir\state.json"
$LogFile     = "$Dir\companion.log"
$FnSeedFile  = "$Dir\fn-local-sha.txt"
$BasaltDir   = $TestRoot
$StatusUrl   = 'http://127.0.0.1:8081/v1/status'
$RunLogDir   = "$TestRoot\runlog"
$HoEngineLog = "$TestRoot\handoff.engine.log"

# ---------- dot-source the real modules (load order as in the entry script) ----------
. "$ModDir\logging.ps1"
. "$ModDir\state.ps1"
. "$ModDir\cost.ps1"

# ---------- tiny test framework (same pattern as the sibling harnesses) ----------
$script:pass = 0; $script:fail = 0
function Check([bool]$cond, [string]$name) {
    if ($cond) { $script:pass++; Write-Host "  PASS: $name" }
    else       { $script:fail++; Write-Host "  FAIL: $name" }
}
function Near([double]$a, [double]$b, [double]$eps) { return [math]::Abs($a - $b) -le $eps }

Write-Host "harness root: $TestRoot"
Write-Host ''

# ============================================================================
Write-Host 'Test (i): the curated model table'
$table = Get-CloudModels
Check ($table.Count -ge 6) "table has >= 6 models ($($table.Count))"
$ids = @{}
$idOk = $true
foreach ($m in $table) {
    if ($ids.ContainsKey($m.id)) { $idOk = $false }
    $ids[$m.id] = $true
    if ([double]$m.inUsd -le 0 -or [double]$m.outUsd -le 0) { $idOk = $false }
    if (-not $m.benchmark -or -not $m.source -or -not $m.asOf) { $idOk = $false }
}
Check $idOk 'unique ids + positive prices + benchmark/source/asOf citations on every row'
$prov = @{}
foreach ($m in $table) { $prov[[string]$m.provider] = $true }
Check ($prov.ContainsKey('OpenAI') -and $prov.ContainsKey('Anthropic') -and $prov.ContainsKey('Google') -and $prov.ContainsKey('xAI')) 'provider coverage: OpenAI + Anthropic + Google + xAI'
Check ($null -ne (Get-CostModelById $script:CostDefaultModelId)) "the default model id ($($script:CostDefaultModelId)) resolves in the table"
Check ($null -eq (Get-CostModelById 'no-such-model')) 'an unknown id resolves to $null'
Check ($null -eq (Get-CostModelById '')) 'an empty id resolves to $null'
Write-Host ''

# ============================================================================
Write-Host 'Test (ii): Get-CostSettings normalization'
$def = Get-CostSettings $null
Check ($def.selectedModel -eq $script:CostDefaultModelId) 'null state -> the default model'
Check ((Near $def.kwhRateEur 0.34 1e-9) -and (Near $def.fxUsdEur 0.85 1e-9) -and (Near $def.dailyTokensM 20.0 1e-9)) 'null state -> the documented defaults (0.34 / 0.85 / 20)'
$stOv = [PSCustomObject]@{ costCompare = [PSCustomObject]@{ selectedModel = 'gpt-5'; kwhRateEur = 0.41; fxUsdEur = 0.92; dailyTokensM = 55.0 } }
$ov = Get-CostSettings $stOv
Check ($ov.selectedModel -eq 'gpt-5' -and (Near $ov.kwhRateEur 0.41 1e-9) -and (Near $ov.fxUsdEur 0.92 1e-9) -and (Near $ov.dailyTokensM 55.0 1e-9)) 'valid overrides are respected'
$stBad = [PSCustomObject]@{ costCompare = [PSCustomObject]@{ selectedModel = 'no-such-model'; kwhRateEur = 'abc'; fxUsdEur = 99; dailyTokensM = -5 } }
$bg = Get-CostSettings $stBad
Check ($bg.selectedModel -eq $script:CostDefaultModelId) 'an unknown selectedModel falls back to the default'
Check ((Near $bg.kwhRateEur 0.34 1e-9) -and (Near $bg.fxUsdEur 0.85 1e-9) -and (Near $bg.dailyTokensM 20.0 1e-9)) 'garbage / out-of-range knobs fall back to the defaults'
$stPart = [PSCustomObject]@{ costCompare = [PSCustomObject]@{ selectedModel = '' } }
$pt = Get-CostSettings $stPart
Check ($pt.selectedModel -eq $script:CostDefaultModelId -and (Near $pt.kwhRateEur 0.34 1e-9)) 'a partial block (only selectedModel) fills the rest from the defaults'
Write-Host ''

# ============================================================================
Write-Host 'Test (iii): Get-CloudDailyCost goldens (85/15 mix + fx)'
# opus: 20M x (0.85 x $4 + 0.15 x $20) = 20 x 6.40 = $128.00 -> x 0.85 = EUR 108.80
$opus = Get-CostModelById 'claude-opus-5.5'
$c1 = Get-CloudDailyCost $opus $def
Check ($null -ne $c1 -and (Near $c1.usd 128.0 1e-6) -and (Near $c1.eur 108.8 1e-6)) 'Claude Opus 5.5 @ 20M tok/day: $128.00/day = EUR 108.80 (fx 0.85)'
# gpt-5: 20M x (0.85 x 1.25 + 0.15 x 10) = 20 x 2.5625 = $51.25 -> EUR 43.5625
$gpt5 = Get-CostModelById 'gpt-5'
$c2 = Get-CloudDailyCost $gpt5 $def
Check ($null -ne $c2 -and (Near $c2.usd 51.25 1e-6) -and (Near $c2.eur 43.5625 1e-6)) 'GPT-5 @ 20M tok/day: $51.25/day = EUR 43.5625'
Check ($null -eq (Get-CloudDailyCost $null $def)) 'a null model -> $null'
Write-Host ''

# ============================================================================
Write-Host 'Test (iv): Get-GpuEnergyFromSamples goldens'
# 3 samples at 10 s cadence, 100 W, one null-power row breaking the chain:
#   only the r1->r2 interval integrates: 100 W x 10 s = 0.2778 Wh; covered 10 s.
$fx = @(
    [PSCustomObject]@{ tsE = 1000; watt = 100.0 },
    [PSCustomObject]@{ tsE = 1010; watt = 100.0 },
    [PSCustomObject]@{ tsE = 1020; watt = $null },
    [PSCustomObject]@{ tsE = 1030; watt = 100.0 }
)
$e1 = Get-GpuEnergyFromSamples $fx
Check ($e1.rows -eq 4 -and $e1.powerN -eq 3) 'rows/powerN counted (the null row counts as a row, not as power)'
Check ((Near $e1.wh 0.28 0.005)) 'wh = 0.28 (one 10 s interval at 100 W)'
Check ((Near $e1.coveredHours 0.003 0.0005)) 'covered = 10 s (rounded to 0.003 h)'
Check ((Near $e1.avgW 100.0 0.01)) 'avgW over the covered span = 100 W'
# the 300 s gap cap: 600 s and 3000 s breaks are NOT attributed
$fx2 = @(
    [PSCustomObject]@{ tsE = 1000; watt = 100.0 },
    [PSCustomObject]@{ tsE = 1600; watt = 100.0 },
    [PSCustomObject]@{ tsE = 4600; watt = 100.0 }
)
$e2 = Get-GpuEnergyFromSamples $fx2
Check ($e2.powerN -eq 3 -and (Near $e2.wh 0.0 1e-9) -and ($null -eq $e2.coveredHours) -and ($null -eq $e2.avgW)) 'gaps > 300 s are not attributed (wh 0, covered/avg null)'
# the hashtable form + no power at all + empty
$e3 = Get-GpuEnergyFromSamples @(@{ tsE = 1000; watt = 50.0 }, @{ tsE = 1010; watt = 50.0 })
Check ((Near $e3.wh 0.14 0.005)) 'the hashtable form integrates too (50 W x 10 s = 0.14 Wh)'
$e4 = Get-GpuEnergyFromSamples @([PSCustomObject]@{ tsE = 1000; gpuPowerW = $null })
Check (($e4.rows -eq 1 -and $e4.powerN -eq 0 -and $null -eq $e4.wh)) 'a row without power -> wh/avg null (engine-down day)'
$e5 = Get-GpuEnergyFromSamples @()
Check (($e5.rows -eq 0 -and $e5.powerN -eq 0 -and $null -eq $e5.wh)) 'empty input -> all-zero/null result, never throws'
Write-Host ''

# ============================================================================
Write-Host 'Test (v): Get-CostComparison composition'
$agg = @{ rows = 4000; powerN = 3978; wh = 812.18; coveredHours = 11.05; avgW = 73.5 }
$cmp = Get-CostComparison $def $agg
Check ($cmp.models.Count -eq $table.Count) 'the full table rides the comparison (the page selector)'
Check ($cmp.selectedModel.id -eq $script:CostDefaultModelId) 'the selected model is the table default'
Check ((Near $cmp.cloudDailyEur 108.8 1e-6) -and (Near $cmp.cloudDailyUsd 128.0 1e-6)) 'cloud side: EUR 108.80/day'
Check ((Near $cmp.energyTodayEur (812.18/1000.0*0.34) 1e-3)) 'energy today priced at 0.34/kWh'
Check ((Near $cmp.proj24Wh (73.5*24.0) 1e-6)) '24 h projection = avgW x 24'
Check ((Near $cmp.localDailyEur (73.5*24.0/1000.0*0.34) 1e-3)) 'local daily cost from the projection'
Check ((Near $cmp.savedDailyEur (108.8 - 73.5*24.0/1000.0*0.34) 1e-3)) 'saved/day = cloud - local'
$expMonthly = (108.8 - 73.5*24.0/1000.0*0.34)*30.4
Check ((Near $cmp.savedMonthlyEur $expMonthly 1e-2)) 'saved/month = saved/day x 30.4'
# the null-power degradation: local fields null, cloud side intact
$cmp2 = Get-CostComparison $def $null
Check (($null -eq $cmp2.localDailyEur) -and ($null -eq $cmp2.savedDailyEur) -and ($null -eq $cmp2.energyTodayWh)) 'null power aggregation -> local fields null'
Check ((Near $cmp2.cloudDailyEur 108.8 1e-6) -and ($cmp2.models.Count -eq $table.Count)) 'null power aggregation -> the cloud side still computes'
# the settings-less path (Get-CostSettings $null inside)
$cmp3 = Get-CostComparison $null $agg
Check ((Near $cmp3.cloudDailyEur 108.8 1e-6)) 'null settings -> defaults composed, never throws'
# the PSCustomObject shape (the ConvertFrom-Json path) composes identically
$aggPo = [PSCustomObject]@{ rows = 4000; powerN = 3978; wh = 812.18; coveredHours = 11.05; avgW = 73.5 }
$cmpPo = Get-CostComparison $def $aggPo
Check ((Near $cmpPo.localDailyEur (73.5*24.0/1000.0*0.34) 1e-3) -and (Near $cmpPo.savedDailyEur (108.8 - 73.5*24.0/1000.0*0.34) 1e-3)) 'the PSCustomObject aggregation shape composes identically'
Write-Host ''

# ============================================================================
Write-Host 'Test (v-bis): Get-DailyCostRows (per-day spend/save from the daily aggregates)'
# golden: 100 Wh at 0.34/kWh = EUR 0.034 local; 0.5M completion tokens scaled by the
# output share (total = 0.5/0.15 = 3.3333M) at Opus 5.5 $4/$20 x fx 0.85 = EUR 18.1333
# cloud; saved = 18.0993. date/gaps/decodeAvg pass through.
$dRows = @(
    @{ date = '2026-12-15'; gaps = 10; decodeAvg = 240.0; energyWh = 100.0; tokOutM = 0.5 },
    @{ date = '2026-12-14'; gaps = 5;  decodeAvg = 230.0; energyWh = $null; tokOutM = 0.5 },
    @{ date = '2026-12-13'; gaps = 0;  decodeAvg = $null; energyWh = 50.0;  tokOutM = $null }
)
$dOut = Get-DailyCostRows $dRows $null $def
Check ($dOut.Count -eq 3) 'every daily row gets a cost row'
Check ((Near $dOut[0].localEur 0.034 1e-6) -and (Near $dOut[0].cloudEur 18.1333 1e-3) -and (Near $dOut[0].savedEur 18.0993 1e-3)) 'golden: local 0.034 / cloud 18.1333 / saved 18.0993'
Check ([string]$dOut[0].date -eq '2026-12-15' -and $dOut[0].gaps -eq 10 -and (Near $dOut[0].decodeAvg 240.0 1e-9)) 'date/gaps/decodeAvg pass through'
Check (($null -eq $dOut[1].localEur) -and ($null -eq $dOut[1].savedEur) -and (Near $dOut[1].cloudEur 18.1333 1e-3)) 'a day without energy data: local/saved null, cloud still computed'
Check ((Near $dOut[2].localEur (50.0/1000.0*0.34) 1e-6) -and ($null -eq $dOut[2].cloudEur) -and ($null -eq $dOut[2].savedEur)) 'a day without token data: cloud/saved null, local computed'
# an idle day (energy, zero tokens) -> saved is NEGATIVE (spent, no cloud work)
$idle = Get-DailyCostRows @(@{ date = '2026-12-12'; gaps = 0; decodeAvg = $null; energyWh = 80.0; tokOutM = 0.0 }) $null $def
Check ((Near $idle[0].cloudEur 0.0 1e-9) -and (Near $idle[0].savedEur (-80.0/1000.0*0.34) 1e-6)) 'an idle day: cloud 0, saved negative (the honest arithmetic)'
# null rows are skipped, never throw
$nullRows = Get-DailyCostRows @($null, @{ date = '2026-12-11'; gaps = 1; decodeAvg = $null; energyWh = 10.0; tokOutM = 0.1 }) $null $def
Check ($nullRows.Count -eq 1) 'null rows are skipped'
Write-Host ''

# ============================================================================
Write-Host 'Test (vi): state.json schema v3 (costCompare migration + validation)'
# (a) a v2 file (no costCompare) migrates up: costCompare appears with the defaults
@{ schemaVersion = 2; mode = 'basalt'; modeSince = $null; strataProfile = 'iq3_s-256k';
   basaltAliasHolder = ''; lastActiveModel = ''; alertNtfyTopic = ''; dashboardGeom = $null } |
    ConvertTo-Json -Depth 4 | Set-Content -Path $StateFile
$stV2 = Load-State
# 2026-12-24: 61e1855 (2026-12-19) bumped $script:StateSchemaVersion v3 -> v4
# (engine.lastRemindAt); this pin was stale at 3 (found by the phase-1 grep).
# 2026-12-28 (quickwins W1): v4 -> v5 (the notifications + voice blocks) - the
# pin follows again (same class as the robustness harness's schema pins).
# 2026-12-29: v5 -> v6 (the suspend block) - it follows once more.
# 2026-12-29 (audit P4): v6 -> v7 (voice.confirmActions) - it follows once more.
Check ($stV2.schemaVersion -eq 7) 'v2 file migrates to schemaVersion 7'
Check ($null -ne $stV2.PSObject.Properties['costCompare'] -and $stV2.costCompare -is [PSCustomObject]) 'migration adds the costCompare block'
Check ([string]$stV2.costCompare.selectedModel -eq '' -and (Near ([double]$stV2.costCompare.kwhRateEur) 0.34 1e-9)) 'the migrated block carries the defaults (empty selectedModel = table default)'
Check ((Test-StateSchema $stV2).Count -eq 0) 'the migrated state passes schema validation'
# (b) a garbage numeric knob is a schema violation (routes through .bad + reseed)
@{ schemaVersion = 3; mode = 'basalt'; costCompare = [PSCustomObject]@{ selectedModel = ''; kwhRateEur = 'abc'; fxUsdEur = 0.85; dailyTokensM = 20.0 } } |
    ConvertTo-Json -Depth 4 | Set-Content -Path $StateFile
$stRaw = Get-Content $StateFile -Raw | ConvertFrom-Json
$iss = @(Test-StateSchema $stRaw)
Check (($iss | Where-Object { $_ -match 'kwhRateEur' }).Count -ge 1) 'a string in kwhRateEur is flagged by Test-StateSchema'
$stBad2 = Load-State
Check ((Test-Path "$StateFile.bad-*")) 'the schema-invalid file was kept as a .bad copy'
Check ($null -ne $stBad2.PSObject.Properties['costCompare'] -and (Near ([double]$stBad2.costCompare.kwhRateEur) 0.34 1e-9)) 'the reseed carries a valid costCompare'
# (c) costCompare of the wrong type is flagged too
$stWrong = [PSCustomObject]@{ mode = 'basalt'; costCompare = 42 }
Check (((Test-StateSchema $stWrong) | Where-Object { $_ -match 'costCompare must be a JSON object' }).Count -ge 1) 'costCompare = 42 is flagged (must be a JSON object or null)'
Write-Host ''

# ============================================================================
Write-Host 'Test (vii): the worker Get-CostPowerAgg (fixture CSV + the 60 s cache)'
# Dot-source the REAL worker.ps1 with 'cancel' pre-set (the sibling worker harness's
# pattern): the main loop exits at its first check; the functions stay callable.
$Cfg = @{
    Dir             = $TestRoot
    BasaltDir       = $TestRoot
    LogFile         = "$TestRoot\companion.log"
    StatusUrl       = 'http://127.0.0.1:8081/v1/status'
    RunLogDir       = "$TestRoot\runlog"
    HoEngineLog     = "$TestRoot\handoff.engine.log"
    EngineCacheRoot = "$TestRoot\cache"
    ModulesDir      = $ModDir
    WorkerScript    = Join-Path $ModDir 'worker.ps1'
    Mode            = 'basalt'
}
$wCtl = New-Object 'System.Collections.Concurrent.ConcurrentDictionary[string,object]'
$null = $wCtl.TryAdd('cancel', $true)
$wQueue = New-Object System.Collections.Concurrent.ConcurrentQueue[object]
. "$ModDir\worker.ps1" -Ctl $wCtl -Queue $wQueue -Cfg $Cfg
Check $true 'worker.ps1 dot-sourced (loop exited via cancel)'
# the fixture: today's dated file, the M10 column contract (ts=0, gpu_power_w=14):
#   r1 10:00:00 100 W / r2 10:00:10 100 W / r3 10:00:20 (no power) / r4 10:00:30 100 W
#   + a short row (skipped) + an unparseable-ts row (skipped)
#   -> rows 4, powerN 3, wh = 100 W x 10 s = 0.28 Wh, covered 10 s, avgW 100
$today = Get-Date -Format 'yyyy-MM-dd'
$csvPath = Join-Path $TestRoot ("analytics\basalt-samples-" + (Get-Date -Format 'yyyyMMdd') + ".csv")
$hdr = 'ts,mode,model,decode_tps,prefill_tps,acc_pct,hit_pct,ram_used_gib,ram_total_gib,vram_used_gib,vram_total_gib,gpu_pct,gap_today,gpu_temp_c,gpu_power_w'
$rows = @(
    "$today 10:00:00,basalt,M,240,450,66,93,40,63.8,14,15.9,0,0,60,100",
    "$today 10:00:10,basalt,M,240,450,66,93,40,63.8,14,15.9,0,0,60,100",
    "$today 10:00:20,basalt,M,240,450,66,93,40,63.8,14,15.9,0,0,60,",
    "$today 10:00:30,basalt,M,240,450,66,93,40,63.8,14,15.9,0,0,60,100",
    'short,row',
    "not-a-date 10:00:40,basalt,M,240,450,66,93,40,63.8,14,15.9,0,0,60,100"
)
Set-Content -Path $csvPath -Value ((@($hdr) + $rows) -join "`r`n") -Encoding UTF8
$aggW = Get-CostPowerAgg
Check ($aggW.rows -eq 4 -and $aggW.powerN -eq 3) 'CSV parse: 4 rows kept (short + bad-ts rows skipped), 3 with power'
Check ((Near $aggW.wh 0.28 0.005) -and (Near $aggW.avgW 100.0 0.01)) 'CSV integration matches the hand computation (0.28 Wh over 10 s at 100 W)'
# the 60 s cache: mutate the file, the cached verdict stands; expire it, it re-reads
Set-Content -Path $csvPath -Value ((@($hdr) + @($rows[0].Replace(',100', ',200'), $rows[1].Replace(',100', ',200'))) -join "`r`n") -Encoding UTF8
$aggCached = Get-CostPowerAgg
Check ((Near $aggCached.wh 0.28 0.005)) 'within 60 s the cached aggregation is returned (the mutated file is not re-read)'
$script:costPowerAt = (Get-Date).AddSeconds(-61)
$aggFresh = Get-CostPowerAgg
Check ((Near $aggFresh.wh (200.0*10.0/3600.0) 0.005) -and (Near $aggFresh.avgW 200.0 0.01)) 'after the cache expires the file is re-read (0.56 Wh at 200 W)'
# Get-DailyAgg: the per-day energy + completion-token integrations (2026-12-16
# follow-up). Fixture: 4 rows at 10 s cadence, 100 W on every row (3 intervals =
# 0.83 Wh), decode 100/100/NULL/100 (one 10 s interval of 100 t/s = 1000 tokens =
# 0.001 M), gaps 7.
$ydayDash = (Get-Date).AddDays(-1).ToString('yyyy-MM-dd')
$ydayIso  = (Get-Date).AddDays(-1).ToString('yyyy-MM-dd')
$ydayFile = Join-Path $TestRoot ("analytics\basalt-samples-" + (Get-Date).AddDays(-1).ToString('yyyyMMdd') + ".csv")
$ydayRows = @(
    "$ydayDash 10:00:00,basalt,M,100,450,66,93,40,63.8,14,15.9,0,7,60,100",
    "$ydayDash 10:00:10,basalt,M,100,450,66,93,40,63.8,14,15.9,0,7,60,100",
    "$ydayDash 10:00:20,basalt,M,,450,66,93,40,63.8,14,15.9,0,7,60,100",
    "$ydayDash 10:00:30,basalt,M,100,450,66,93,40,63.8,14,15.9,0,7,60,100"
)
Set-Content -Path $ydayFile -Value ((@($hdr) + $ydayRows) -join "`r`n") -Encoding UTF8
$aggDaily = Get-DailyAgg
$dRow = @($aggDaily | Where-Object { $_.date -eq $ydayIso }) | Select-Object -First 1
Check ($null -ne $dRow) 'Get-DailyAgg returns a row per daily CSV (the fixture day found)'
Check ((Near $dRow.energyWh 0.83 0.005)) 'per-day energyWh = 0.83 (three 10 s intervals at 100 W)'
Check ((Near $dRow.tokOutM 0.001 1e-6)) 'per-day tokOutM = 0.001 (one 10 s interval of 100 t/s; the null-decode row breaks the chain)'
Check ((Near $dRow.decodeAvg 100.0 1e-9) -and $dRow.gaps -eq 7) 'decodeAvg/gaps keep their old meanings'
Write-Host ''

# ============================================================================
Write-Host 'Test (viii): page + contract pins'
# File resolution for the two pins: the harness's OWN directory first (it sits
# at the repo root in a checkout AND in the production tree - a CI runner has
# no C:\Basalt), then one level up (a loose copy below a repo-like parent),
# then the production tree. The original order skipped the harness's own
# directory and leaned on the C:\Basalt fallback - fine on this box, $null on
# a runner (the 2026-12-29 CI failure).
function Resolve-WebFile([string]$rel) {
    foreach ($base in @($PSScriptRoot, (Split-Path $PSScriptRoot -Parent), 'C:\Basalt\companion')) {
        if (-not $base) { continue }
        $p = Join-Path $base $rel
        if (Test-Path $p) { return $p }
    }
    return $null
}
$htmlPath = Resolve-WebFile 'web\index.html'
# P8c (2026-12-29): the page script was extracted from index.html into
# dashboard.js - the pins below match the page as a whole (html + js).
$html = if ($htmlPath) {
    ((Get-Content $htmlPath -Raw -ErrorAction SilentlyContinue)) + "`n" +
    ((Resolve-WebFile 'web\dashboard.js' | ForEach-Object { Get-Content $_ -Raw -ErrorAction SilentlyContinue }))
} else { $null }
Check ($html -match 'id="costPanel"') 'index.html carries the cost panel'
Check ($html -match 'setCloudModel' -and $html -match 'setCost') 'index.html sends the setCloudModel + setCost cmds'
Check ($html -match 'renderCost' -and $html -match 'costModel') 'index.html renders the cost block + the model selector'
Check ($html -match 'savedEur' -and $html -match 'spend ') 'index.html renders the per-day spend/save lines in the daily row'
$contractPath = Resolve-WebFile 'web\CONTRACT.md'
$contract = if ($contractPath) { Get-Content $contractPath -Raw -ErrorAction SilentlyContinue } else { $null }
Check ($contract -match 'setCloudModel' -and $contract -match 'setCost') 'CONTRACT.md documents the two cmds'
Check ($contract -match '"cost"') 'CONTRACT.md documents the cost state field'
Write-Host ''

# ============================================================================
Write-Host ("RESULT: {0} passed, {1} failed" -f $script:pass, $script:fail)
if ($script:fail -gt 0) { exit 1 }
exit 0
