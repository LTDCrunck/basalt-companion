# verify-companion-robustness.ps1 - headless STA harness for the 2026-12-13 hardening
# pass (entry-script safety net, log rotation, atomic state/config writes).
# Stubs the entry script's path variables into a temp dir, dot-sources the real
# modules (logging/state/models/kv - modules are NEVER edited here), then exercises:
#   (i)   Save-State round-trip: valid JSON, no BOM, no .tmp left behind
#   (ii)  corrupt state.json -> .bad copy kept (+ pruned to 3 newest) + reseed mode=basalt
#   (iii) atomic config writes (Set-BasaltQwen4Alias / Set-BasaltKv /
#         Set-BasaltDefaultOrder): no-BOM UTF-8, parse back, correct content
#   (iv)  CLog rotation at >5 MB (bonus, verifies the logging.ps1 change)
#   (v)   state schema versioning (M4, 2026-12-13): v1->v2 migration, schema
#         validation routes through .bad + reseed, daily snapshot rotation
#   (vi)  M12 (2026-12-13 wave 3): pre-write config validation - unknown KV preset,
#         out-of-range context, malformed/duplicate entries block the write loudly
#         and leave the file untouched
#   (vii) M7 (2026-12-13 wave 3): disk-space guard - volume measurement, silent pass
#         above the threshold, stubbed prompt below it, unreadable measurement
#         degrades to a pass
#   (viii) M5 (2026-12-13 wave 4): structured event log - every events.jsonl line
#         parses; the (vi) rejections and (vii) guard decisions were recorded
#   (ix)  dashboard geometry preservation (final feature): dashboardGeom migration
#         + schema rules; Get/Set/Restore-DashboardGeom validity + round-trip
#   (x)   2026-12-24 (0.11 alignment 1.1+1.2, D2): live kv.supported validation -
#         nvfp4/k8v5 accepted by the Basalt path + written through Set-BasaltKv
#         (the G1 regression pin), the Strata path rejects the Basalt-only modes
#         (qwen4_family.py KV_CHOICES), Get-KvInfo's offline fallback carries the
#         full 0.8.0+ set, the live probe degrades cleanly, all five table copies
#         carry the new modes
#   (xi)  quickwins W2 #24 (2026-12-28): config history - the snapshot-on-write
#         contract: every config writer path produces EXACTLY ONE snapshot with
#         its exact trigger note (+ the .trigger sidecar), a rejected M12 write
#         produces NO snapshot, the snapshot holds the PRE-write config bytes and
#         a config.backup event rides every snapshot
# Run:  pwsh -NoProfile -STA -File C:\Users\<user>\AppData\Local\Temp\opencode\verify-companion-robustness.ps1
# Exit: 0 = all green, 1 = at least one failure (test artifacts kept for inspection).

$ErrorActionPreference = 'Stop'

# WinForms wants an STA thread; if launched without -STA, relaunch ourselves correctly
# (same trick as the companion entry script).
$pwsh7 = 'C:\Program Files\PowerShell\7\pwsh.exe'
if (-not (Test-Path $pwsh7)) { $pwsh7 = (Get-Command pwsh -ErrorAction SilentlyContinue).Source }
if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne [System.Threading.ApartmentState]::STA) {
    Start-Process -FilePath $pwsh7 -NoNewWindow -Wait -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-STA','-File',$PSCommandPath)
    exit $LASTEXITCODE
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# CI-portable (M2): prefer this script's own repo root; fall back to the fixed local path.
$repoRoot = $PSScriptRoot
if (-not (Test-Path (Join-Path $repoRoot 'modules\state.ps1'))) {
    # three-step root resolution: own directory -> parent (tests\) -> production path
    $parent = Split-Path $PSScriptRoot -Parent
    if ($parent -and (Test-Path (Join-Path $parent 'modules\state.ps1'))) { $repoRoot = $parent }
    elseif (Test-Path 'C:\Basalt\companion\modules\state.ps1') { $repoRoot = 'C:\Basalt\companion' }
}
$ModDir = Join-Path $repoRoot 'modules'
$TestRoot = Join-Path $env:TEMP ('basalt-companion-verify-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + $PID)
New-Item -ItemType Directory -Path $TestRoot -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $TestRoot 'logs') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $TestRoot 'strata-launch') -Force | Out-Null

# ---------- stub the entry script's path variables (exact list from basalt-companion.ps1) ----------
$Dir              = $TestRoot
$BasaltDir        = $TestRoot          # stand-in for C:\Basalt (basalt_config.json lives here)
$StateFile        = "$Dir\state.json"
$LogFile          = "$Dir\companion.log"
$FnSeedFile       = "$Dir\fn-local-sha.txt"
$StatusUrl        = 'http://127.0.0.1:8081/v1/status'
$RunLogDir        = "$BasaltDir\logs"
$LauncherPs1      = "$BasaltDir\run-basalt.ps1"
$PwshExe          = $pwsh7
$HandoffPs1       = "$Dir\handoff.ps1"
$HoResultFile     = "$Dir\handoff-result.json"
$HoLogFile        = "$Dir\handoff.log"
$HoEngineLog      = "$env:USERPROFILE\AppData\Local\Strata\launch\iq3_s-256k-handoff.engine.log"
$StrataLaunchDir  = Join-Path $TestRoot 'strata-launch'
$PinnedChatId     = 'Qwen4-35B-A3B'
# 2026-12-24 (0.11 alignment 1.1): + nvfp4 (q4_0's old Basalt spelling) + k8v5 = 8160
# PROVISIONAL (mirrors k8v4; experimental, no published per-token cost) - see the entry script.
$KvBytesPerToken  = @{ fp16 = 20480; int8 = 10560; fp8 = 10560; k8v4 = 8160; q4_0 = 5760; nvfp4 = 5760; k8v5 = 8160 }
$KvIndexerBytes   = 1280

# ---------- dot-source the real modules (load order as in the entry script) ----------
. "$ModDir\logging.ps1"
. "$ModDir\icon.ps1"
. "$ModDir\state.ps1"
. "$ModDir\models.ps1"
. "$ModDir\kv.ps1"
. "$ModDir\disk.ps1"
. "$ModDir\events.ps1"
. "$ModDir\dashboard-geom.ps1"
# quickwins W2 #24 (2026-12-28): the config-history module - the writers in
# models.ps1/kv.ps1 call Copy-ConfigSnapshot at runtime (it never throws; the
# snapshot sits beside every atomic write). Dot-sourced here so sections (iii),
# (vi), (x) and (xi) exercise the REAL hook chain.
. "$ModDir\config-history.ps1"

# ---------- tiny test framework ----------
$script:pass = 0; $script:fail = 0
function Check([bool]$cond, [string]$name) {
    if ($cond) { $script:pass++; Write-Host "  PASS: $name" }
    else       { $script:fail++; Write-Host "  FAIL: $name" }
}
function HasNoBom([string]$path) {
    $b = [System.IO.File]::ReadAllBytes($path)
    return -not ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF)
}
# The fresh-install reseed path of Load-State does NOT carry the migration properties
# (strataProfile/basaltAliasHolder/lastActiveModel) - they are only added when an
# existing state.json is loaded. Production code only READS them (lenient); the
# harness must set them the same migration-safe way.
function Set-StateProp([string]$name, $value) {
    if ($script:state.PSObject.Properties[$name]) { $script:state.$name = $value }
    else { $script:state | Add-Member -NotePropertyName $name -NotePropertyValue $value -Force }
}

Write-Host "harness root: $TestRoot"
Write-Host ''

# ---------- (i) Save-State atomic round-trip ----------
Write-Host 'Test (i): Save-State atomic round-trip'
$script:state.mode            = 'basalt'
Set-StateProp 'strataProfile'   'iq3_s-256k'
Set-StateProp 'lastActiveModel' 'Qwen4-35B-A3B-abliterated-NVFP4.basalt'
Save-State
Check (Test-Path $StateFile) 'state.json written'
Check (HasNoBom $StateFile) 'state.json has no BOM (first 3 bytes != EF BB BF)'
Check (-not (Test-Path "$StateFile.tmp")) 'no .tmp left behind'
$parseOk = $true; $round = $null
try { $round = Get-Content $StateFile -Raw | ConvertFrom-Json } catch { $parseOk = $false }
Check $parseOk 'state.json parses back with ConvertFrom-Json'
Check ($round.mode -eq 'basalt') 'round-trip preserves mode'
Check ($round.strataProfile -eq 'iq3_s-256k') 'round-trip preserves strataProfile'
Check ($round.lastActiveModel -eq 'Qwen4-35B-A3B-abliterated-NVFP4.basalt') 'round-trip preserves lastActiveModel'
Write-Host ''

# ---------- (ii) corrupt state.json -> .bad copy + reseed + prune ----------
Write-Host 'Test (ii): corrupt state.json -> .bad copy + reseed'
Set-Content -Path $StateFile -Value '{ this is not json' -NoNewline
$st = Load-State
Check ($st.mode -eq 'basalt') 'reseeds with mode=basalt'
$bad = @(Get-ChildItem "$StateFile.bad-*" -ErrorAction SilentlyContinue)
Check ($bad.Count -ge 1) 'a .bad copy was kept'
Check ((Get-Content $bad[0].FullName -Raw) -match 'this is not json') 'the .bad copy holds the corrupt content'
# prune check: 5 old-dated .bad files + today's -> a fresh corrupt load must leave only 3 newest
foreach ($d in @('20260101-100000','20260102-100000','20260103-100000','20260104-100000','20260105-100000')) {
    Set-Content -Path "$StateFile.bad-$d" -Value 'old' -NoNewline
}
Set-Content -Path $StateFile -Value '{ broken again' -NoNewline
$st2 = Load-State
Check ($st2.mode -eq 'basalt') 'second corrupt load reseeds with mode=basalt'
$bad2 = @(Get-ChildItem "$StateFile.bad-*" -ErrorAction SilentlyContinue)
Check ($bad2.Count -eq 3) 'pruned to the 3 newest .bad files'
Check (-not ($bad2 | Where-Object { $_.Name -match '2026010[123]' })) 'oldest .bad files pruned'
Write-Host ''

# ---------- (iii) atomic config writes via the real functions ----------
Write-Host 'Test (iii): atomic config writes (models.ps1 + kv.ps1)'
$cfgPath = "$BasaltDir\basalt_config.json"
@'
{
  "models": [
    { "model": "Qwen4-35B-A3B-NVFP4.basalt", "kv": "int8", "max-context": 1048576 },
    { "model": "Qwen4-35B-A3B-abliterated-NVFP4.basalt", "kv": "int8", "max-context": 1048576 },
    { "model": "Qwen3.8-FN-UD-IQ3_XXS.basalt", "kv": "int8" }
  ]
}
'@ | Set-Content -Path $cfgPath -Encoding UTF8

Set-BasaltQwen4Alias ''
$j = Get-Content $cfgPath -Raw | ConvertFrom-Json
Check (HasNoBom $cfgPath) 'no BOM after Set-BasaltQwen4Alias'
Check (-not (Test-Path "$cfgPath.tmp")) 'no .tmp left behind'
Check ([string](($j.models | Where-Object { $_.model -eq 'Qwen4-35B-A3B-NVFP4.basalt' }).alias) -eq 'Qwen4-35B-A3B') 'official pack carries the pinned alias'
Check ([string](($j.models | Where-Object { $_.model -eq 'Qwen4-35B-A3B-abliterated-NVFP4.basalt' }).alias) -eq 'Qwen4-35B-A3B abliterated') 'abliterated pack carries the suffixed alias'

Set-BasaltKv 'Qwen4-35B-A3B-NVFP4.basalt' 'fp16' 0 524288
$j = Get-Content $cfgPath -Raw | ConvertFrom-Json
$official = $j.models | Where-Object { $_.model -eq 'Qwen4-35B-A3B-NVFP4.basalt' }
Check (HasNoBom $cfgPath) 'no BOM after Set-BasaltKv'
Check ([string]$official.kv -eq 'fp16') 'kv updated'
Check ([int]$official.'max-context' -eq 524288) 'max-context updated'
Check (-not ($official.PSObject.Properties['kv-resident'])) 'kv-resident stays removed (resident=0)'

Set-StateProp 'lastActiveModel' 'Qwen4-35B-A3B-abliterated-NVFP4.basalt'
Set-BasaltDefaultOrder
$j = Get-Content $cfgPath -Raw | ConvertFrom-Json
Check (HasNoBom $cfgPath) 'no BOM after Set-BasaltDefaultOrder'
Check ([string]$j.models[0].model -eq 'Qwen4-35B-A3B-abliterated-NVFP4.basalt') 'default entry moved to models[0]'
Check (@($j.models).Count -eq 3) 'all entries preserved'
Check (-not (Test-Path "$cfgPath.tmp")) 'no .tmp left behind after reorder'
Write-Host ''

# ---------- (iv) CLog rotation at >5 MB ----------
Write-Host 'Test (iv): CLog rotation at >5 MB'
[System.IO.File]::AppendAllText($LogFile, ('x' * (5 * 1MB)) + "`r`n")
Check ((Get-Item $LogFile).Length -gt 5MB) 'log grew past 5 MB'
CLog 'rotation probe line'
Check (Test-Path "$LogFile.1") 'companion.log.1 created by rotation'
Check ((Get-Item $LogFile).Length -lt 4096) 'fresh companion.log is small again'
Check ((Get-Content $LogFile -Raw) -match 'rotated') 'rotation logged via CLog'
Check ((Get-Content $LogFile -Raw) -match 'rotation probe line') 'the triggering line landed in the fresh log'
Write-Host ''

# ---------- (v) state schema versioning + migration + daily snapshots (M4) ----------
Write-Host 'Test (v): state schema versioning, migration, validation, daily snapshots'
# (a) v1 file (valid JSON, no schemaVersion) migrates up on load
@{ mode = 'basalt'; modeSince = $null; strataProfile = 'iq3_s-256k'; basaltAliasHolder = ''; lastActiveModel = '' } |
    ConvertTo-Json -Depth 4 | Set-Content -Path $StateFile
$stV1 = Load-State
# 2026-12-24: the pins follow $script:StateSchemaVersion = 4 - 61e1855 (2026-12-19)
# bumped v3 -> v4 (engine.lastRemindAt) and left these literals stale at 3 (found by
# the phase-1 baseline run: 73/75). Future bumps must update these pins.
# 2026-12-28 (quickwins W1): v4 -> v5 (the notifications + voice blocks) - the
# pins follow again. 2026-12-29: v5 -> v6 (the suspend block) - they follow
# once more. 2026-12-29 (audit P4): v6 -> v7 (voice.confirmActions) - they
# follow once more.
Check ($stV1.schemaVersion -eq 7) 'v1 file (no schemaVersion) migrates to schemaVersion 7'
Check ($stV1.mode -eq 'basalt' -and $stV1.strataProfile -eq 'iq3_s-256k') 'migration preserves existing values'
Check ((Test-StateSchema $stV1).Count -eq 0) 'migrated v1 state passes schema validation'
# v4 -> v7 (2026-12-28/29): a v4 file gains the notifications + voice + suspend
# blocks with defaults (test-notify-policy.ps1 + test-suspend.ps1 pin the full
# contracts; these are the section-(v) pins)
@{ mode = 'basalt'; modeSince = $null; schemaVersion = 4; strataProfile = 'balanced-256k'; basaltAliasHolder = ''; lastActiveModel = ''; alertNtfyTopic = '' } |
    ConvertTo-Json -Depth 4 | Set-Content -Path $StateFile
$stV4 = Load-State
Check ($stV4.schemaVersion -eq 7 -and $null -ne $stV4.notifications -and $stV4.notifications.gateMinHoldSec -eq 30 -and $stV4.voice.hotkey.vk -eq 112 -and $null -ne $stV4.suspend -and $stV4.voice.confirmActions -eq $false) 'a v4 file migrates to v7 carrying the notifications + voice + suspend blocks + the confirm knob'
Check ((Test-StateSchema $stV4).Count -eq 0) 'the migrated v4 state passes schema validation'
# (b) structurally valid but schema-invalid JSON -> .bad copy + reseed (same path as corrupt)
'{"mode": 42, "engine": "not-an-object"}' | Set-Content -Path $StateFile -NoNewline
$stBad = Load-State
Check ($stBad.mode -eq 'basalt') 'schema-invalid state (mode=42) reseeds with mode=basalt'
Check ($stBad.schemaVersion -eq 7) 'reseed carries schemaVersion 7'
$badV = @(Get-ChildItem "$StateFile.bad-*" -ErrorAction SilentlyContinue)
Check (($badV | Where-Object { (Get-Content $_.FullName -Raw) -match '"mode": 42' }).Count -ge 1) 'the schema-invalid content was kept as a .bad copy'
# (c) Save-State keeps ONE daily snapshot per day (state.json.daily-<yyyyMMdd>), 7 newest kept
$today = Get-Date -Format 'yyyyMMdd'
$dailyPath = "$StateFile.daily-$today"
if (Test-Path $dailyPath) { Remove-Item $dailyPath -Force }   # test (i)'s save may have created one
foreach ($d in @('20260101','20260102','20260103','20260104','20260105','20260106','20260107','20260108','20260109')) {
    Set-Content -Path "$StateFile.daily-$d" -Value 'old snapshot' -NoNewline
}
Save-State
Check (Test-Path $dailyPath) 'daily snapshot created on first save of the day'
$dailies = @(Get-ChildItem "$StateFile.daily-*" -ErrorAction SilentlyContinue)
Check ($dailies.Count -eq 7) 'daily snapshots pruned to the 7 newest'
Check (-not ($dailies | Where-Object { $_.Name -match '2026010[123]$' })) 'oldest daily snapshots pruned'
# a second Save-State the same day must not re-snapshot (count stays 7)
Save-State
$dailies2 = @(Get-ChildItem "$StateFile.daily-*" -ErrorAction SilentlyContinue)
Check ($dailies2.Count -eq 7) 'second save same day: snapshot count unchanged'
Write-Host ''

# ---------- (vi) M12 pre-write config validation ----------
Write-Host 'Test (vi): pre-write config validation (M12)'
# (a) input validation: unknown preset / out-of-range context are rejected loudly
$threw = $false; try { Set-BasaltKv 'Qwen4-35B-A3B-NVFP4.basalt' 'bogus-kv' 0 0 } catch { $threw = ($_.Exception.Message -match 'unknown') }
Check $threw 'Set-BasaltKv rejects an unknown KV preset'
$threw = $false; try { Set-BasaltKv 'Qwen4-35B-A3B-NVFP4.basalt' 'int8' 0 100 } catch { $threw = ($_.Exception.Message -match 'out of range') }
Check $threw 'Set-BasaltKv rejects max-context below 32768'
$threw = $false; try { Set-StrataKv "$TestRoot\strata-vi.json" 'nope' -1 0 } catch { $threw = $true }
Check $threw 'Set-StrataKv rejects an unknown KV preset before touching the file'
# (b) shape validation: a malformed entry blocks the write and the file stays untouched
'{"models": [{"model": "A.basalt", "kv": "int8"}, {"kv": "int8"}]}' | Set-Content -Path $cfgPath -NoNewline
$threw = $false; try { Set-BasaltKv 'A.basalt' 'fp16' 0 0 } catch { $threw = ($_.Exception.Message -match 'validation failed') }
Check $threw 'a malformed entry (no model name) blocks the write'
$j2 = Get-Content $cfgPath -Raw | ConvertFrom-Json
Check ([string]$j2.models[0].kv -eq 'int8') 'the rejected write left the file untouched'
# (c) duplicate detection
'{"models": [{"model": "A.basalt"}, {"model": "A.basalt"}]}' | Set-Content -Path $cfgPath -NoNewline
$threw = $false; try { Set-BasaltKv 'A.basalt' 'int8' 0 0 } catch { $threw = ($_.Exception.Message -match 'duplicate') }
Check $threw 'duplicate model entries block the write'
# (d) direct validator unit checks
$okJ = '{"models": [{"model": "A.basalt", "kv": "int8", "max-context": 1048576}]}' | ConvertFrom-Json
$threw = $true; try { Assert-BasaltConfigShape $okJ; $threw = $false } catch { }
Check (-not $threw) 'Assert-BasaltConfigShape passes a well-formed config'
$badS = '{"args": ["serve", "--kv", "bogus"]}' | ConvertFrom-Json
$threw = $false; try { Assert-StrataConfigShape $badS } catch { $threw = ($_.Exception.Message -match 'known preset') }
Check $threw 'Assert-StrataConfigShape flags an unknown --kv value'
# restore the test (iii) config so later sections never trip over it
@'
{
  "models": [
    { "model": "Qwen4-35B-A3B-NVFP4.basalt", "kv": "int8", "max-context": 1048576 },
    { "model": "Qwen4-35B-A3B-abliterated-NVFP4.basalt", "kv": "int8", "max-context": 1048576 },
    { "model": "Qwen3.8-FN-UD-IQ3_XXS.basalt", "kv": "int8" }
  ]
}
'@ | Set-Content -Path $cfgPath -Encoding UTF8
Write-Host ''

# ---------- (vii) M7 disk-space guard ----------
Write-Host 'Test (vii): disk-space guard (M7)'
$free = Get-FreeDiskGiB $Dir
Check ($null -ne $free -and $free -gt 0) "Get-FreeDiskGiB measures the volume holding the config ($([math]::Round($free,1)) GiB free)"
# the prompt is stubbed (Confirm-DiskPrompt is its own function - the Confirm-ModelSwitch pattern)
$script:diskPromptAnswer = $true; $script:diskPromptCalled = $false; $script:diskPromptText = $null
function Confirm-DiskPrompt([string]$text) { $script:diskPromptText = $text; $script:diskPromptCalled = $true; return $script:diskPromptAnswer }
# above the threshold -> silent pass, no dialog
$script:DiskGuardMinGiB = 1.0
Check (Confirm-DiskSpace 'test-above') 'free space above the threshold: proceed'
Check (-not $script:diskPromptCalled) 'free space above the threshold passes silently (no dialog)'
# below the threshold -> the (stubbed) dialog decides
$script:DiskGuardMinGiB = 999999.0
Check (Confirm-DiskSpace 'test-below-yes') 'low space + user override: proceed'
Check ($script:diskPromptText -match 'test-below-yes') 'the low-space prompt names the operation'
$script:diskPromptAnswer = $false
Check (-not (Confirm-DiskSpace 'test-below-no')) 'low space + user cancel: the operation is blocked'
# an unreadable measurement degrades to a pass (the guard never blocks by breaking itself)
$savedDir = $Dir; $Dir = 'not-a-rooted-path'
Check (Confirm-DiskSpace 'test-unreadable') 'unreadable measurement degrades to a pass'
$Dir = $savedDir
$script:DiskGuardMinGiB = 10.0
Write-Host ''

# ---------- (viii) M5 structured event log ----------
Write-Host 'Test (viii): structured event log (M5)'
$evFile = Join-Path $Dir 'events.jsonl'
Check (Test-Path $evFile) 'events.jsonl written'
$evs = @(); $evOk = $true
foreach ($ln in @(Get-Content $evFile)) { if ($ln) { try { $evs += ($ln | ConvertFrom-Json) } catch { $evOk = $false } } }
Check $evOk 'every line parses as JSON'
$names = @($evs | ForEach-Object { [string]$_.event })
Check (($names -contains 'config.reject')) 'config.reject events present (from test vi)'
Check (($names -contains 'disk.guard')) 'disk.guard events present (from test vii)'
$rej = @($evs | Where-Object { [string]$_.event -eq 'config.reject' })
Check (@($rej | Where-Object { ($_.detail.problems | Out-String) -match 'unknown|duplicate|no model name' }).Count -ge 2) 'reject events carry the problem lists'
$dg = @($evs | Where-Object { [string]$_.event -eq 'disk.guard' })
Check (@($dg | Where-Object { $_.detail.decision -eq 'override' }).Count -ge 1) 'disk.guard records the override decision'
Check (@($dg | Where-Object { $_.detail.decision -eq 'cancel' }).Count -ge 1) 'disk.guard records the cancel decision'
Write-Host ''

# ---------- (ix) dashboard geometry preservation ----------
Write-Host 'Test (ix): dashboard window geometry preservation'
# migration: an older state object gets the dashboardGeom default
$legacy = [PSCustomObject]@{ mode = 'basalt'; modeSince = $null }
Migrate-State $legacy
Check ($legacy.PSObject.Properties['dashboardGeom'] -and $null -eq $legacy.dashboardGeom) 'Migrate-State adds dashboardGeom=$null'
# schema rules
$sOk = [PSCustomObject]@{ mode = 'basalt'; dashboardGeom = [PSCustomObject]@{ wv2 = $null; classic = $null } }
Check ((@(Test-StateSchema $sOk)).Count -eq 0) 'dashboardGeom as an object passes schema'
$sBad = [PSCustomObject]@{ mode = 'basalt'; dashboardGeom = 'not-an-object' }
Check ((@(Test-StateSchema $sBad)).Count -eq 1) 'dashboardGeom as a string is rejected'
$sNull = [PSCustomObject]@{ mode = 'basalt'; dashboardGeom = $null }
Check ((@(Test-StateSchema $sNull)).Count -eq 0) 'dashboardGeom=$null passes schema'
# Get-DashboardGeom validity rules
$script:state.dashboardGeom = $null
Check ($null -eq (Get-DashboardGeom 'classic')) 'no record -> no geometry'
$script:state.dashboardGeom = [PSCustomObject]@{ wv2 = $null; classic = [PSCustomObject]@{ x = 120; y = 90; w = 980; h = 620 } }
$g1 = Get-DashboardGeom 'classic'
Check (($null -ne $g1) -and ($g1.x -eq 120) -and ($g1.w -eq 980)) 'a valid record returns integer geometry'
$script:state.dashboardGeom = [PSCustomObject]@{ classic = [PSCustomObject]@{ x = 'abc'; y = 1; w = 2; h = 3 } }
Check ($null -eq (Get-DashboardGeom 'classic')) 'non-numeric fields -> no geometry'
$script:state.dashboardGeom = [PSCustomObject]@{ classic = [PSCustomObject]@{ x = 10; y = 10; w = 50; h = 3 } }
Check ($null -eq (Get-DashboardGeom 'classic')) 'below the size floor -> no geometry'
# Set-DashboardGeom round-trip (form bounds -> state -> file -> back)
$tf = New-Object System.Windows.Forms.Form
$null = $tf.Handle
$script:state.dashboardGeom = $null
$tf.Location = New-Object System.Drawing.Point(140, 110)
$tf.Size = New-Object System.Drawing.Size(860, 540)
Set-DashboardGeom 'classic' $tf
$g2 = Get-DashboardGeom 'classic'
Check (($null -ne $g2) -and ($g2.x -eq 140) -and ($g2.y -eq 110) -and ($g2.w -eq 860) -and ($g2.h -eq 540)) 'Set-DashboardGeom captures the form bounds'
$rt = Get-Content $StateFile -Raw | ConvertFrom-Json
Check ($null -ne $rt.dashboardGeom.classic -and [int]$rt.dashboardGeom.classic.x -eq 140) 'the record round-trips through state.json'
# Restore-DashboardGeom: valid record applies; off-screen record is ignored
$script:state.dashboardGeom = [PSCustomObject]@{ classic = [PSCustomObject]@{ x = 200; y = 150; w = 900; h = 560 } }
$rf = New-Object System.Windows.Forms.Form
Restore-DashboardGeom 'classic' $rf
Check (($rf.StartPosition -eq [System.Windows.Forms.FormStartPosition]::Manual) -and ($rf.Location.X -eq 200) -and ($rf.Size.Width -eq 900)) 'a valid record restores position+size'
$script:state.dashboardGeom = [PSCustomObject]@{ classic = [PSCustomObject]@{ x = 99999; y = 99999; w = 900; h = 560 } }
$rf2 = New-Object System.Windows.Forms.Form
Restore-DashboardGeom 'classic' $rf2
Check ($rf2.StartPosition -eq [System.Windows.Forms.FormStartPosition]::WindowsDefaultLocation) 'an off-screen record is ignored (the default placement stands)'
# the debounced save fires through the message loop (Register-DashboardGeomSave)
$script:state.dashboardGeom = $null
$df = New-Object System.Windows.Forms.Form
$null = $df.Handle
Register-DashboardGeomSave 'classic' $df
$df.Show()
$df.Location = New-Object System.Drawing.Point(260, 170)
$df.Size = New-Object System.Drawing.Size(820, 520)
for ($i = 0; $i -lt 25 -and $null -eq (Get-DashboardGeom 'classic'); $i++) {
    [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 100
}
$g3 = Get-DashboardGeom 'classic'
Check (($null -ne $g3) -and ($g3.x -eq 260) -and ($g3.w -eq 820)) 'the debounced save fires through the message loop'
$tf.Dispose(); $rf.Dispose(); $rf2.Dispose(); $df.Close(); $df.Dispose()
$script:state.dashboardGeom = $null
Write-Host ''

# ---------- (x) 2026-12-24 (0.11 alignment 1.1+1.2, D2): live kv.supported validation ----------
Write-Host 'Test (x): KV mode validation - live kv.supported + the offline fallback (0.11 alignment)'
# (a) the validator accepts the 0.8.0+ Basalt modes the old table lacked (G1 regression:
#     Apply with nvfp4 used to throw "KV preset 'nvfp4' unknown"). No probe runs (the
#     no-cache no-Refresh path never blocks), so this is deterministic with or without
#     the engine - exactly the poll-tick contract.
$threw = $false; try { Test-KvPresetInputs 'nvfp4' 0 0 'basalt' } catch { $threw = $true }
Check (-not $threw) 'Test-KvPresetInputs accepts nvfp4 (basalt, offline-fallback mode)'
$threw = $false; try { Test-KvPresetInputs 'k8v5' 0 0 'basalt' } catch { $threw = $true }
Check (-not $threw) 'Test-KvPresetInputs accepts k8v5 (basalt, offline-fallback mode)'
# (b) the joined-problems message still joins (garbage preset + out-of-range ctx)
$threw = $false
try { Set-BasaltKv 'Qwen4-35B-A3B-NVFP4.basalt' 'bogus-kv' 0 100 } catch { $threw = ($_.Exception.Message -match 'unknown' -and $_.Exception.Message -match 'out of range') }
Check $threw 'a garbage preset + bad ctx throw with BOTH problems joined'
# (c) Set-BasaltKv writes nvfp4 through the stub tree - the G1 fix end-to-end
Set-BasaltKv 'Qwen4-35B-A3B-NVFP4.basalt' 'nvfp4' 0 524288
$j = Get-Content $cfgPath -Raw | ConvertFrom-Json
$officialX = $j.models | Where-Object { $_.model -eq 'Qwen4-35B-A3B-NVFP4.basalt' }
Check ([string]$officialX.kv -eq 'nvfp4') 'Set-BasaltKv writes nvfp4 (the G1 regression pin)'
Check (HasNoBom $cfgPath) 'no BOM after the nvfp4 write'
Check (-not (Test-Path "$cfgPath.tmp")) 'no .tmp left behind after the nvfp4 write'
# (d) the Strata writer REJECTS the Basalt-only modes (qwen4_family.py KV_CHOICES:
#     int8/fp16/k8v4/fp8/q4_0 - verified against the live Strata control bundle
#     0.1.82 on 2026-12-24; nvfp4/k8v5 are Basalt 0.8.0+ additions)
$threw = $false; try { Set-StrataKv "$TestRoot\strata-x.json" 'nvfp4' -1 0 } catch { $threw = ($_.Exception.Message -match 'unknown') }
Check $threw 'Set-StrataKv rejects nvfp4 (Basalt-only mode)'
$threw = $false; try { Set-StrataKv "$TestRoot\strata-x.json" 'k8v5' -1 0 } catch { $threw = ($_.Exception.Message -match 'unknown') }
Check $threw 'Set-StrataKv rejects k8v5 (Basalt-only mode)'
$threw = $false; try { Assert-StrataConfigShape ('{"args": ["--kv", "nvfp4"]}' | ConvertFrom-Json) } catch { $threw = ($_.Exception.Message -match 'known preset') }
Check $threw 'Assert-StrataConfigShape rejects --kv nvfp4'
$threw = $false; try { Test-KvPresetInputs 'q4_0' 0 0 'strata' } catch { $threw = $true }
Check (-not $threw) 'the Strata path still accepts q4_0'
$threw = $false; try { Test-KvPresetInputs 'fp8' 0 0 'strata' } catch { $threw = $true }
Check (-not $threw) 'the Strata path still accepts fp8'
# (e) Get-KvInfo with no live probe (the poll-tick path: no cache -> no probe ->
#     the offline set) carries the full 0.8.0+ mode list + the experimental marker
$script:kvModesCache = $null   # deterministic: no cached result, no probe on this path
$info = Get-KvInfo
Check ($null -ne $info) 'Get-KvInfo readable from the stub tree'
Check ((@($info.kvOptions) -contains 'nvfp4') -and (@($info.kvOptions) -contains 'k8v4') -and (@($info.kvOptions) -contains 'k8v5')) 'Get-KvInfo returns the offline set incl. nvfp4/k8v4/k8v5 (engine-unreachable path)'
Check ((@($info.kvExperimental) -contains 'k8v5') -and (@($info.kvOptions) -notcontains 'k8v5 (experimental)')) 'k8v5 is exposed as experimental separately; the option VALUES stay clean'
# (f) the live probe itself (tolerant: the engine may be absent on CI)
$m = Get-KvSupportedModes -Refresh
if ($m.source -eq 'live') {
    Check ((@($m.modes) -contains 'nvfp4') -and (@($m.modes) -contains 'k8v5')) 'the live /v1/models probe parses kv.supported (incl. nvfp4/k8v5)'
    Check ((@($m.experimental) -contains 'k8v5')) 'the live probe parses kv.experimental (k8v5)'
    # the target projection: the served id IS the config's alias when set
    $proj = Get-KvSupportedModes -ForId 'Qwen4-35B-A3B'
    Check (($proj.source -eq 'live') -and (@($proj.modes).Count -gt 0)) 'the -ForId projection returns a mode set for a served id'
} else {
    Check ($m.source -eq 'fallback') 'the live probe degrades to the offline fallback when the engine is unreachable (CI)'
}
# (g) all five $KvBytesPerToken copies carry the new modes (text pin across the repo)
$repoRootX = Split-Path $ModDir -Parent
$allCopiesOk = $true; $missingCopies = @()
foreach ($c in @('basalt-companion.ps1', 'doctor.ps1', 'test-gate-window.ps1', 'verify-companion-fidelity.ps1', 'verify-companion-robustness.ps1')) {
    # the harness copies live NEXT TO this harness (tests\); the entry + doctor at the root
    $cPath = if (Test-Path (Join-Path $PSScriptRoot $c)) { Join-Path $PSScriptRoot $c } else { Join-Path $repoRootX $c }
    $txt = Get-Content $cPath -Raw
    if ($txt -notmatch 'nvfp4 = 5760' -or $txt -notmatch 'k8v5 = 8160') { $allCopiesOk = $false; $missingCopies += $c }
}
Check $allCopiesOk "all five KvBytesPerToken copies carry nvfp4=5760 + k8v5=8160$(if (-not $allCopiesOk) { " (missing: $($missingCopies -join ', '))" })"
# restore the test (iii) config for any later reader
@'
{
  "models": [
    { "model": "Qwen4-35B-A3B-NVFP4.basalt", "kv": "int8", "max-context": 1048576 },
    { "model": "Qwen4-35B-A3B-abliterated-NVFP4.basalt", "kv": "int8", "max-context": 1048576 },
    { "model": "Qwen3.8-FN-UD-IQ3_XXS.basalt", "kv": "int8" }
  ]
}
'@ | Set-Content -Path $cfgPath -Encoding UTF8
Write-Host ''

# ---------- (xi) quickwins W2 #24: config history - the snapshot-on-write contract ----------
Write-Host 'Test (xi): config history - snapshot-on-write (quickwins W2 #24)'
# (a) the module loaded; the helpers exist
Check ($null -ne (Get-Command Copy-ConfigSnapshot -ErrorAction SilentlyContinue)) 'config-history.ps1 loaded (Copy-ConfigSnapshot defined)'
Check ($null -ne (Get-Command Get-ConfigHistory -ErrorAction SilentlyContinue)) 'config-history.ps1 loaded (Get-ConfigHistory defined)'
# the history dir holds whatever sections (iii)/(vi)/(x) already produced - measure DELTAS
function Get-HistSnapshots {
    @(Get-ChildItem (Join-Path $Dir 'config-history') -Filter 'basalt_config.*.json' -ErrorAction SilentlyContinue)
}
function Get-HistCount { (Get-HistSnapshots).Count }
$baseXi = Get-HistCount
$evXi0 = @(Get-Content (Join-Path $Dir 'events.jsonl') -ErrorAction SilentlyContinue | Where-Object { $_ -match '"config\.backup"' }).Count
# (b) Set-BasaltKv: exactly one snapshot, exact trigger note, PRE-write bytes
$preBytes = [System.IO.File]::ReadAllBytes($cfgPath)
Set-BasaltKv 'Qwen4-35B-A3B-NVFP4.basalt' 'int8' 0 524288
Check ((Get-HistCount) -eq ($baseXi + 1)) 'Set-BasaltKv produces exactly one snapshot'
$latestXi = @(Get-ConfigHistory | Select-Object -First 1)
Check ($latestXi.trigger -eq 'kv-apply int8') 'the snapshot carries the exact trigger note (kv-apply int8)'
Check (([string](Get-Content "$($latestXi.path).trigger" -Raw)).Trim() -eq 'kv-apply int8') 'the .trigger sidecar carries the note'
$postBytes = [System.IO.File]::ReadAllBytes($latestXi.path)
$preHash = [BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash($preBytes))
$postHash = [BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash($postBytes))
Check ($preHash -eq $postHash) 'the snapshot holds the PRE-write config bytes (not the written one)'
# (c) Set-StrataKv: the basalt_config snapshot rides the Strata writer too, note names the backend
$baseXi = Get-HistCount
@'
{ "args": ["serve", "--kv", "int8", "--max-context", "262144"] }
'@ | Set-Content -Path "$TestRoot\strata-xi.json" -Encoding UTF8
Set-StrataKv "$TestRoot\strata-xi.json" 'fp16' -1 0
Check ((Get-HistCount) -eq ($baseXi + 1)) 'Set-StrataKv produces exactly one snapshot'
$latestXi = @(Get-ConfigHistory | Select-Object -First 1)
Check ($latestXi.trigger -eq 'kv-apply strata fp16') 'the Strata write''s snapshot note names the backend (kv-apply strata fp16)'
# (d) Set-BasaltDefaultOrder: the default note + the -Via context from the call sites
Set-StateProp 'lastActiveModel' 'Qwen4-35B-A3B-abliterated-NVFP4.basalt'
$baseXi = Get-HistCount
Set-BasaltDefaultOrder
Check ((Get-HistCount) -eq ($baseXi + 1)) 'Set-BasaltDefaultOrder produces exactly one snapshot'
Check ((@(Get-ConfigHistory | Select-Object -First 1)).trigger -eq 'model-switch') 'the default trigger note is model-switch'
Set-StateProp 'lastActiveModel' 'Qwen3.8-FN-UD-IQ3_XXS.basalt'
$baseXi = Get-HistCount
Set-BasaltDefaultOrder -Via 'restart'
Check ((Get-HistCount) -eq ($baseXi + 1)) 'Set-BasaltDefaultOrder -Via restart produces exactly one snapshot'
Check ((@(Get-ConfigHistory | Select-Object -First 1)).trigger -eq 'restart') 'the -Via context becomes the trigger note (restart)'
# (e) the alias-swap writer
$baseXi = Get-HistCount
Set-BasaltQwen4Alias ''
Check ((Get-HistCount) -eq ($baseXi + 1)) 'Set-BasaltQwen4Alias produces exactly one snapshot'
Check ((@(Get-ConfigHistory | Select-Object -First 1)).trigger -eq 'alias-swap') 'the alias-swap note is exact'
# (f) a REJECTED write produces NO snapshot (both validation layers)
$baseXi = Get-HistCount
$threw = $false; try { Set-BasaltKv 'Qwen4-35B-A3B-NVFP4.basalt' 'bogus-kv' 0 0 } catch { $threw = $true }
Check ($threw -and ((Get-HistCount) -eq $baseXi)) 'a rejected KV write (unknown preset) produces no snapshot'
$baseXi = Get-HistCount
@'
{ "models": [ { "model": "A.basalt" }, { "model": "A.basalt" } ] }
'@ | Set-Content -Path $cfgPath -Encoding UTF8
$threw = $false; try { Set-BasaltKv 'A.basalt' 'int8' 0 0 } catch { $threw = ($_.Exception.Message -match 'duplicate') }
Check ($threw -and ((Get-HistCount) -eq $baseXi)) 'a rejected write (shape validation) produces no snapshot'
# (g) every snapshot carried a config.backup event (path + trigger)
$evXi1 = @(Get-Content (Join-Path $Dir 'events.jsonl') -ErrorAction SilentlyContinue | Where-Object { $_ -match '"config\.backup"' }).Count
Check (($evXi1 - $evXi0) -eq 5) "every snapshot write emitted a config.backup event (+$($evXi1 - $evXi0))"
$backupEv = @(Get-Content (Join-Path $Dir 'events.jsonl') -ErrorAction SilentlyContinue |
    Where-Object { $_ -match '"config\.backup"' } | Select-Object -Last 1 | ConvertFrom-Json)
Check (($null -ne $backupEv.detail.path) -and ($null -ne $backupEv.detail.trigger)) 'the config.backup event carries path + trigger'
# restore the test (iii) config for any later reader
@'
{
  "models": [
    { "model": "Qwen4-35B-A3B-NVFP4.basalt", "kv": "int8", "max-context": 1048576 },
    { "model": "Qwen4-35B-A3B-abliterated-NVFP4.basalt", "kv": "int8", "max-context": 1048576 },
    { "model": "Qwen3.8-FN-UD-IQ3_XXS.basalt", "kv": "int8" }
  ]
}
'@ | Set-Content -Path $cfgPath -Encoding UTF8
Write-Host ''

# ---------- summary ----------
Write-Host ('RESULT: {0} passed, {1} failed' -f $script:pass, $script:fail)
if ($script:fail -eq 0) {
    Remove-Item $TestRoot -Recurse -Force
    Write-Host 'test artifacts cleaned up'
} else {
    Write-Host "test artifacts kept at: $TestRoot"
}
exit $(if ($script:fail -eq 0) { 0 } else { 1 })
