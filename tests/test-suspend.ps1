# test-suspend.ps1 - headless harness for the suspend/resume memory switch
# (2026-12-29) + the tray menu declutter. Pins:
#   A) state schema v5 -> v6: migration adds the suspend block with defaults,
#      partial blocks complete, Test-StateSchema rejects wrong types (the
#      stoppedAtUser DateTime lesson included), the reseed carries the block.
#   B) Get-SuspendInfo / Test-SuspendActive normalization (garbage degrades to
#      the defaults, never throws - the cost.ps1 pattern).
#   C) Start-Suspend with a stubbed kill/start surface: records the running
#      state exactly, sets the intentional-stop marker, emits server.suspend,
#      hides the overlay, stops the sidecar, kills launcher + serve tree IN
#      ORDER, sets the op='stop' watch, flips the tray label, refuses while
#      already suspended / while another op runs, and handles the "nothing
#      was running" case without setting the op watch.
#   D) Resume-Suspend: refuses when not suspended or while another op runs
#      (op='stop' - the suspend's own tail - is allowed); restores the
#      recorded backend via Invoke-StartServer; does NOT start the engine when
#      engineWasUp=$false (restores the recorded marker instead); restores
#      voice + overlay per the record (the recorded way); emits
#      server.resume; clears the block; the strata record names Strata.
#   E) the tray menu: the seven groups exist at top level, the suspend item
#      lives in the Server group, its label flips with the suspend state, and
#      the moved items are no longer top-level.
#   F) source contracts: the entry dot-sources suspend.ps1 after
#      voice-overlay; the wv2 host handles toggleSuspend + pushes the suspend
#      field; timers routes the stop toast through the suspend state;
#      index.html + CONTRACT.md carry the panel and the cmd.
# Run:  pwsh -NoProfile -ExecutionPolicy Bypass -STA -File <repo>\tests\test-suspend.ps1
# Exit: 0 = all green, 1 = at least one failure (test artifacts kept).
$ErrorActionPreference = 'Stop'

# WinForms types resolve inside tray.ps1's menu build; STA per the sibling
# harnesses (harmless headless - no real window is ever shown).
$pwsh7 = 'C:\Program Files\PowerShell\7\pwsh.exe'
if (-not (Test-Path $pwsh7)) { $pwsh7 = (Get-Command pwsh -ErrorAction SilentlyContinue).Source }
if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne [System.Threading.ApartmentState]::STA) {
    Start-Process -FilePath $pwsh7 -NoNewWindow -Wait -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-STA','-File',$PSCommandPath)
    exit $LASTEXITCODE
}
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# CI-portable: prefer this script's own repo root; fall back to the fixed path.
$repoRoot = $PSScriptRoot
if (-not (Test-Path (Join-Path $repoRoot 'modules\suspend.ps1'))) {
    $parent = Split-Path $PSScriptRoot -Parent
    if ($parent -and (Test-Path (Join-Path $parent 'modules\suspend.ps1'))) { $repoRoot = $parent }
    elseif (Test-Path 'C:\Basalt\companion\modules\suspend.ps1') { $repoRoot = 'C:\Basalt\companion' }
}
$ModDir = Join-Path $repoRoot 'modules'

$TestRoot = Join-Path $env:TEMP ('basalt-suspend-verify-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + $PID)
New-Item -ItemType Directory -Path $TestRoot -Force | Out-Null

$script:harnessPass = 0; $script:harnessFail = 0
function Check([bool]$cond, [string]$name) {
    if ($cond) { $script:harnessPass++; Write-Host "  PASS: $name" }
    else       { $script:harnessFail++; Write-Host "  FAIL: $name" }
}

# the entry script's path variables (stubbed - the harness root only; the
# gate-window harness pattern)
$Dir          = $TestRoot
$BasaltDir    = 'C:\Basalt'
$StateFile    = "$TestRoot\state.json"
$LogFile      = "$TestRoot\companion.log"
$FnSeedFile   = "$TestRoot\fn-local-sha.txt"
$StatusUrl    = 'http://127.0.0.1:8081/v1/status'
$RunLogDir    = "$BasaltDir\logs"
$LauncherPs1  = "$BasaltDir\run-basalt.ps1"
$PwshExe      = $pwsh7
$HandoffPs1   = "$Dir\handoff.ps1"
$HoResultFile = "$Dir\handoff-result.json"
$HoLogFile    = "$Dir\handoff.log"
$HoEngineLog  = "$Dir\strata\handoff.engine.log"
$VoiceDir     = Join-Path $Dir 'voice'
$VoiceSvcPort = 8378
$ShowDashboard = $false

# ============================================================================
Write-Host 'Section 0: dot-source the module chain (entry order, subset)'
foreach ($m in @('logging', 'state', 'process-tree', 'events', 'suspend', 'tray-voice', 'tray')) {
    try { . (Join-Path $ModDir "$m.ps1"); Write-Host "  sourced: $m" }
    catch { Check $false "dot-source $m`: $($_.Exception.Message)" }
}
Check ($null -ne (Get-Command Start-Suspend -ErrorAction SilentlyContinue)) 'suspend.ps1 loaded (Start-Suspend defined)'
Check ($null -ne (Get-Command Resume-Suspend -ErrorAction SilentlyContinue)) 'suspend.ps1 loaded (Resume-Suspend defined)'

# ---------- the stubbed surface (function redefinitions shadow the real ones;
# the ops under test are the RECORD/RESTORE/ORCHESTRATION contracts, not the
# taskkill mechanics - those are pinned by the production runs) ----------
$script:stubCalls = New-Object System.Collections.Generic.List[string]
$script:stubToasts = New-Object System.Collections.Generic.List[string]
$script:stubServeUp = $false; $script:stubLauncherUp = $false
$script:stubVoiceDict = @{ proc = $null }
$script:stubFreeN = 0

function Get-ServeRoots { if ($script:stubServeUp) { @([PSCustomObject]@{ ProcessId = 4242; Name = 'basalt.exe' }) } else { @() } }
function Get-LauncherRoots { if ($script:stubLauncherUp) { @([PSCustomObject]@{ ProcessId = 4343; Name = 'pwsh.exe' }) } else { @() } }
function Get-StrataRoots { @([PSCustomObject]@{ ProcessId = 5150; Name = 'python.exe' }) }
function Stop-Launchers { $script:stubCalls.Add('stop-launchers'); return 1 }
function Stop-ServeTree { $script:stubCalls.Add('stop-serve-tree'); return 1 }
function Stop-VoiceService([string]$trigger) { $script:stubCalls.Add('stop-voice') }
function Start-VoiceService([string]$trigger) { $script:stubCalls.Add('start-voice') }
function Show-VoiceOverlay([string]$trigger) { $script:stubCalls.Add('show-voice-overlay') }
function Invoke-StartServer([string]$trigger) {
    $script:stubCalls.Add("invoke-start-server:$trigger")
    # mimic the real contract: the start path clears the stop-aware marker
    if ($script:IntentionalStop) { Set-IntentionalStop $false "stub-start ($trigger)" }
}
function Start-Handoff([string]$direction) { $script:stubCalls.Add("start-handoff:$direction") }
function Get-StrataBaseConfig { return 'balanced-256k' }
function Get-VoiceSvcDict { return $script:stubVoiceDict }
function Request-WorkerPoll { }
function Confirm-DiskSpace { return $true }
function Get-FreeRamGiB { $script:stubFreeN++; if ($script:stubFreeN -eq 1) { return 10.0 } else { return 25.0 } }
function Start-Sleep { param($Milliseconds, $Seconds, $ArgumentList) $script:stubCalls.Add('sleep') }
function Toast([string]$title, [string]$text, [string]$kind) { $script:stubToasts.Add("[$kind] $title :: $text") }

# the overlay stand-in (a real form - Visible is the honest test; close=HIDE
# in production keeps the window alive, Hide() mirrors it here)
$ovForm = New-Object System.Windows.Forms.Form
$ovForm.ShowInTaskbar = $false
$ovForm.Text = 'suspend-probe-overlay'
$script:voiceOvWin = $ovForm

function Reset-SuspendState {
    # the resting shape + clean stub counters
    Set-StateField $script:state 'suspend' ([PSCustomObject]@{
        active = $false; at = $null; mode = ''
        engineWasUp = $false; voiceWasUp = $false; overlayWasVisible = $false
        intentionalWas = $false; reclaimedGiB = $null
    })
    $script:stubCalls = New-Object System.Collections.Generic.List[string]
    $script:stubToasts = New-Object System.Collections.Generic.List[string]
    $script:stubServeUp = $false; $script:stubLauncherUp = $false
    $script:stubVoiceDict = @{ proc = $null }
    $script:stubFreeN = 0
    $script:statusOk = $false; $script:status = $null
    $script:mode = 'basalt'; $script:op = $null; $script:IntentionalStop = $false
    $script:voiceSvcState = $null
    $ovForm.Visible = $false
}

# ============================================================================
Write-Host ''
Write-Host 'Section A: state schema v5 -> v7 (fixture copies)'
# A1: a v5 file (no suspend) migrates with the block defaults
@{ mode = 'basalt'; modeSince = $null; schemaVersion = 5
   strataProfile = 'balanced-256k'; basaltAliasHolder = ''; lastActiveModel = ''; alertNtfyTopic = ''
   dashboardGeom = $null
   costCompare = [PSCustomObject]@{ selectedModel = ''; kwhRateEur = 0.34; fxUsdEur = 0.85; dailyTokensM = 20.0 }
   engine = [PSCustomObject]@{ installed = $null; latest = $null; notified = $null; url = $null; lastRemindAt = $null }
   notifications = [PSCustomObject]@{
       quietHours = [PSCustomObject]@{ enabled = $false; start = '22:00'; end = '08:00' }
       gateMinHoldSec = 30; gateCooldownMin = 10; stopAwareAlerts = $true
       stoppedAtUser = $null; scheduledStart = $null }
   voice = [PSCustomObject]@{ hotkey = [PSCustomObject]@{ enabled = $true; vk = 112; modifiers = 'Ctrl' } } } |
    ConvertTo-Json -Depth 6 | Set-Content -Path $StateFile
$stV5 = Load-State
Check ($stV5.schemaVersion -eq 7) 'a v5 file migrates to schemaVersion 7'
Check ($stV5.voice.PSObject.Properties['confirmActions'] -and $stV5.voice.confirmActions -eq $false) 'the migration adds voice.confirmActions to an existing voice block (v7, audit P4)'
Check ($null -ne $stV5.suspend -and $stV5.suspend.active -eq $false -and [string]$stV5.suspend.mode -eq '' -and
       $stV5.suspend.engineWasUp -eq $false -and $stV5.suspend.voiceWasUp -eq $false -and
       $stV5.suspend.overlayWasVisible -eq $false -and $stV5.suspend.intentionalWas -eq $false -and
       $null -eq $stV5.suspend.reclaimedGiB) 'the migration adds the suspend block with defaults'
Check ((@(Test-StateSchema $stV5)).Count -eq 0) 'the migrated v5 state passes schema validation'
# A2: a partial suspend block completes (the engine.lastRemindAt pattern)
$partial = [PSCustomObject]@{ mode = 'basalt'; schemaVersion = 5
    suspend = [PSCustomObject]@{ active = $true; mode = 'strata' } }
Migrate-State $partial
Check ($partial.suspend.active -eq $true -and [string]$partial.suspend.mode -eq 'strata') 'a partial block keeps its present values'
Check ($partial.suspend.engineWasUp -eq $false -and $partial.suspend.voiceWasUp -eq $false -and
       $partial.suspend.overlayWasVisible -eq $false -and $partial.suspend.intentionalWas -eq $false -and
       $null -eq $partial.suspend.at -and $null -eq $partial.suspend.reclaimedGiB) 'the missing nested keys complete with defaults'
Check ($partial.voice.PSObject.Properties['confirmActions'] -and $partial.voice.confirmActions -eq $false) 'a state without a voice block gains one with confirmActions (v7)'
Check ((@(Test-StateSchema $partial)).Count -eq 0) 'the completed partial state passes schema validation'
# A3: wrong types are rejected (the .bad + reseed path)
$sBad = [PSCustomObject]@{ mode = 'basalt'; suspend = [PSCustomObject]@{
    active = 'yes'; at = 42; mode = 42; engineWasUp = 'yes'; voiceWasUp = 7
    overlayWasVisible = 'x'; intentionalWas = 1; reclaimedGiB = 'abc' } }
$iss = @(Test-StateSchema $sBad)
Check (($iss | Where-Object { $_ -match 'suspend\.active' }).Count -ge 1) 'suspend.active as a string is rejected'
Check (($iss | Where-Object { $_ -match 'suspend\.at' }).Count -ge 1) 'suspend.at as a number is rejected'
Check (($iss | Where-Object { $_ -match 'suspend\.mode' }).Count -ge 1) 'suspend.mode as a number is rejected'
Check (($iss | Where-Object { $_ -match 'suspend\.engineWasUp' }).Count -ge 1) 'suspend.engineWasUp as a string is rejected'
Check (($iss | Where-Object { $_ -match 'suspend\.reclaimedGiB' }).Count -ge 1) 'suspend.reclaimedGiB as a string is rejected'
$sBadObj = [PSCustomObject]@{ mode = 'basalt'; suspend = 'not-an-object' }
Check ((@(Test-StateSchema $sBadObj) | Where-Object { $_ -match '^suspend must be' }).Count -ge 1) 'suspend as a string is rejected'
$sBadCf = [PSCustomObject]@{ mode = 'basalt'; voice = [PSCustomObject]@{ confirmActions = 'yes' } }
Check ((@(Test-StateSchema $sBadCf) | Where-Object { $_ -match 'voice\.confirmActions' }).Count -ge 1) 'voice.confirmActions as a string is rejected (v7)'
# the DateTime (the PS7 ConvertFrom-Json ISO-8601 lesson) is ACCEPTED
$sOkDt = [PSCustomObject]@{ mode = 'basalt'; suspend = [PSCustomObject]@{ active = $true; at = [datetime]'2026-12-29 03:00:00'; reclaimedGiB = 15.2 } }
Check ((@(Test-StateSchema $sOkDt)).Count -eq 0) 'a DateTime in suspend.at passes (the stoppedAtUser lesson)'
# A4: the corrupt-file reseed carries the block
'{"mode": 42}' | Set-Content -Path $StateFile -NoNewline
$stReseed = Load-State
Check ($stReseed.schemaVersion -eq 7 -and $null -ne $stReseed.suspend -and $stReseed.suspend.active -eq $false) 'the reseed carries schemaVersion 7 + the suspend block (v6 feature)'

# ============================================================================
Write-Host ''
Write-Host 'Section B: Get-SuspendInfo / Test-SuspendActive normalization'
Reset-SuspendState
$info = Get-SuspendInfo
Check ($info.active -eq $false -and [string]$info.mode -eq '' -and $null -eq $info.reclaimedGiB) 'Get-SuspendInfo over the resting state -> the defaults'
$sav = $script:state.suspend
$script:state.suspend = 'not-an-object'
$info2 = Get-SuspendInfo
Check ($info2.active -eq $false -and $null -eq $info2.at -and (Test-SuspendActive) -eq $false) 'a string suspend degrades to the defaults (never throws)'
$script:state.suspend = $null
Check ((Test-SuspendActive) -eq $false) 'Test-SuspendActive over $null -> $false'
$script:state.suspend = [PSCustomObject]@{ active = $true; mode = 'basalt'; engineWasUp = $true }
$info3 = Get-SuspendInfo
Check ($info3.active -eq $true -and $info3.engineWasUp -eq $true -and $info3.voiceWasUp -eq $false -and $null -eq $info3.reclaimedGiB) 'a partial active block normalizes (missing keys -> defaults)'
$script:state.suspend = $sav

# ============================================================================
Write-Host ''
Write-Host 'Section C: Start-Suspend (stubbed kill/start surface)'
# C0: the full episode - engine + voice + overlay all running
Reset-SuspendState
$script:stubServeUp = $true; $script:stubLauncherUp = $true
$script:voiceSvcState = @{ up = $true; detail = 'ok'; engineModel = $null }
$ovForm.Visible = $true
$r = Start-Suspend 'probe'
Check ($r -eq $true) 'Start-Suspend returns $true'
$iL = $script:stubCalls.IndexOf('stop-launchers'); $iT = $script:stubCalls.IndexOf('stop-serve-tree')
Check (($iL -ge 0) -and ($iT -ge 0) -and ($iL -lt $iT)) 'the launcher is killed FIRST, then the serve tree (handoff order)'
Check ($script:stubCalls.Contains('stop-voice')) 'the voice sidecar is stopped'
Check ($ovForm.Visible -eq $false) 'the overlay is hidden'
Check ($script:IntentionalStop -eq $true) 'the intentional-stop marker is set (the alert-suppression seam)'
$stDisk = Get-Content $StateFile -Raw | ConvertFrom-Json
Check ($stDisk.suspend.active -eq $true -and $stDisk.suspend.engineWasUp -eq $true -and $stDisk.suspend.voiceWasUp -eq $true -and
       $stDisk.suspend.overlayWasVisible -eq $true -and $stDisk.suspend.intentionalWas -eq $false -and
       [math]::Abs([double]$stDisk.suspend.reclaimedGiB - 15.0) -lt 0.01) 'state.json carries the exact suspend record (incl. the reclaim accounting)'
$evFile = Join-Path $TestRoot 'events.jsonl'
$evs = @()
foreach ($ln in @(Get-Content $evFile)) { if ($ln) { try { $evs += ($ln | ConvertFrom-Json) } catch { } } }
$suspEv = @($evs | Where-Object { [string]$_.event -eq 'server.suspend' } | Select-Object -Last 1)
Check ($suspEv.Count -ge 1 -and [string]$suspEv[0].detail.trigger -eq 'probe' -and
       $suspEv[0].detail.engineWasUp -eq $true -and $suspEv[0].detail.voiceWasUp -eq $true) 'the server.suspend event carries the record + the trigger'
$to = ($script:stubToasts | Where-Object { $_ -match 'Suspended' } | Select-Object -Last 1)
Check ($null -ne $to -and $to -match '15 GiB' -and $to -match 'the voice sidecar') 'the toast names what stopped + the reclaim'
Check ($script:op -eq 'stop') 'the op=stop watch is set (the timers completion path)'
Check ($script:miSuspend.Text -eq 'Resume - restore last state') 'the tray label flipped to Resume (Update-MenuLabels ran)'
# C1: idempotent refusal
$r2 = Start-Suspend 'probe-c1'
Check ($r2 -eq $false) 'a second suspend is refused (idempotent)'
Check (($script:stubToasts | Where-Object { $_ -match 'Already suspended' }).Count -ge 1) 'the refusal names the state'
# C2: op refusal
$script:op = 'restart'
$r3 = Start-Suspend 'probe-c2'
Check ($r3 -eq $false) 'a suspend while another op runs is refused'
Check (($script:stubToasts | Where-Object { $_ -match 'Another operation' }).Count -ge 1) 'the refusal names the running op'
$script:op = $null
# C3: nothing was running
Reset-SuspendState
$ovForm.Visible = $false
$r4 = Start-Suspend 'probe-c3'
Check ($r4 -eq $true) 'suspend with nothing running still records the episode'
$stDisk2 = Get-Content $StateFile -Raw | ConvertFrom-Json
Check ($stDisk2.suspend.active -eq $true -and $stDisk2.suspend.engineWasUp -eq $false -and
       $stDisk2.suspend.voiceWasUp -eq $false -and $null -eq $stDisk2.suspend.reclaimedGiB) 'the record is all-false with no reclaim figure'
Check ($script:op -eq $null) 'no op watch when there was nothing to stop'
Check (-not $script:stubCalls.Contains('stop-launchers')) 'no kills were attempted'
Check (($script:stubToasts | Where-Object { $_ -match 'nothing was running' }).Count -ge 1) 'the toast is honest about "nothing was running"'

# ============================================================================
Write-Host ''
Write-Host 'Section D: Resume-Suspend (restore the last state)'
# D0: refuse when not suspended
Reset-SuspendState
$r = Resume-Suspend 'probe-d0'
Check ($r -eq $false) 'a resume without a suspend is refused'
Check (($script:stubToasts | Where-Object { $_ -match 'Not suspended' }).Count -ge 1) 'the refusal names the state'
# D1: the recorded engine comes back through the normal start path
Reset-SuspendState
Set-StateField $script:state 'suspend' ([PSCustomObject]@{
    active = $true; at = '2026-12-29 03:00:00'; mode = 'basalt'
    engineWasUp = $true; voiceWasUp = $false; overlayWasVisible = $false
    intentionalWas = $false; reclaimedGiB = 15.0 })
Save-State
$script:IntentionalStop = $true
$r = Resume-Suspend 'probe-d1'
Check ($r -eq $true) 'Resume-Suspend returns $true'
Check (($script:stubCalls | Where-Object { $_ -like 'invoke-start-server:*' }).Count -eq 1) 'the recorded engine is restored via Invoke-StartServer'
Check (($script:stubCalls | Where-Object { $_ -match 'resume-suspend' }).Count -ge 1) 'the start trigger names the resume'
$stDisk3 = Get-Content $StateFile -Raw | ConvertFrom-Json
Check ($stDisk3.suspend.active -eq $false -and $null -eq $stDisk3.suspend.at) 'the suspend block clears on resume'
Check ($script:IntentionalStop -eq $false) 'the start path cleared the intentional-stop marker (the real contract, mimicked by the stub)'
$evs2 = @()
foreach ($ln in @(Get-Content $evFile)) { if ($ln) { try { $evs2 += ($ln | ConvertFrom-Json) } catch { } } }
$resumeEv = @($evs2 | Where-Object { [string]$_.event -eq 'server.resume' } | Select-Object -Last 1)
Check ($resumeEv.Count -ge 1 -and [string]$resumeEv[0].detail.trigger -eq 'probe-d1' -and $resumeEv[0].detail.engineWasUp -eq $true) 'the server.resume event carries the record + the trigger'
Check (-not $script:stubCalls.Contains('stop-voice')) 'no voice traffic on an engine-only resume'
# D2: engineWasUp=false -> the marker is restored, the voice comes back its recorded way
Reset-SuspendState
Set-StateField $script:state 'suspend' ([PSCustomObject]@{
    active = $true; at = '2026-12-29 04:00:00'; mode = 'basalt'
    engineWasUp = $false; voiceWasUp = $true; overlayWasVisible = $true
    intentionalWas = $true; reclaimedGiB = $null })
$script:IntentionalStop = $true
$r = Resume-Suspend 'probe-d2'
Check ($r -eq $true) 'resume with the engine already down succeeds'
Check (-not ($script:stubCalls | Where-Object { $_ -like 'invoke-start-server:*' })) 'the engine is NOT started (it was down at suspend time)'
Check ($script:IntentionalStop -eq $true) 'the pre-suspend marker state is restored exactly'
Check ($script:stubCalls.Contains('show-voice-overlay')) 'the visible overlay is re-shown (the recorded way)'
Check (-not $script:stubCalls.Contains('start-voice')) 'the sidecar is not separately started behind a re-shown overlay'
# D3: headless voice restore + marker restore to false
Reset-SuspendState
Set-StateField $script:state 'suspend' ([PSCustomObject]@{
    active = $true; at = '2026-12-29 05:00:00'; mode = 'basalt'
    engineWasUp = $false; voiceWasUp = $true; overlayWasVisible = $false
    intentionalWas = $false; reclaimedGiB = $null })
$script:IntentionalStop = $true
$r = Resume-Suspend 'probe-d3'
Check ($script:stubCalls.Contains('start-voice')) 'the headless sidecar is restarted (Start-VoiceService)'
Check ($script:IntentionalStop -eq $false) 'the marker restores to the recorded false'
# D4: op guards
Reset-SuspendState
Set-StateField $script:state 'suspend' ([PSCustomObject]@{
    active = $true; at = '2026-12-29 06:00:00'; mode = 'basalt'
    engineWasUp = $true; voiceWasUp = $false; overlayWasVisible = $false
    intentionalWas = $false; reclaimedGiB = $null })
$script:op = 'handoff'
$r = Resume-Suspend 'probe-d4'
Check ($r -eq $false) 'a resume while a handoff runs is refused'
$script:op = 'stop'
$r = Resume-Suspend 'probe-d4b'
Check ($r -eq $true) 'the suspend own op=stop tail does NOT block the resume'
# D5: the strata record names Strata
Reset-SuspendState
Set-StateField $script:state 'suspend' ([PSCustomObject]@{
    active = $true; at = '2026-12-29 07:00:00'; mode = 'strata'
    engineWasUp = $true; voiceWasUp = $false; overlayWasVisible = $false
    intentionalWas = $false; reclaimedGiB = $null })
$script:mode = 'strata'
$r = Resume-Suspend 'probe-d5'
Check (($script:stubToasts | Where-Object { $_ -match 'Strata' }).Count -ge 1) 'the resume toast names Strata for the strata record'

# ============================================================================
Write-Host ''
Write-Host 'Section E: the tray menu declutter structure'
Reset-SuspendState
foreach ($gt in @('Server', 'Voice', 'Remote access', 'Notifications', 'Files & logs', 'Health & repair', 'Help & about')) {
    Check (@($script:cms.Items | Where-Object { $_ -is [System.Windows.Forms.ToolStripMenuItem] -and $_.Text -eq $gt }).Count -eq 1) "top-level group: $gt"
}
$gAboutTray = @($script:cms.Items | Where-Object { $_ -is [System.Windows.Forms.ToolStripMenuItem] -and $_.Text -eq 'Help & about' } | Select-Object -First 1)
$aboutTrayItems = if ($gAboutTray.Count -eq 1) { @($gAboutTray[0].DropDownItems | Where-Object { $_ -is [System.Windows.Forms.ToolStripMenuItem] }) } else { @() }
Check (($aboutTrayItems.Count -eq 1) -and ($aboutTrayItems[0].Text -eq 'About Basalt Companion...')) 'Help & about contains only About Basalt Companion...'
Check (($aboutTrayItems.Count -eq 1) -and [object]::ReferenceEquals($aboutTrayItems[0], $script:miAbout)) 'About menu item is projected as $script:miAbout'
$gSrv = @($script:cms.Items | Where-Object { $_ -is [System.Windows.Forms.ToolStripMenuItem] -and $_.Text -eq 'Server' } | Select-Object -First 1)
$susItems = @()
if ($gSrv.Count -gt 0) { $susItems = @($gSrv[0].DropDownItems | Where-Object { $_ -is [System.Windows.Forms.ToolStripMenuItem] -and ($_.Text -like 'Suspend memory*' -or $_.Text -like 'Resume - restore*') }) }
Check ($susItems.Count -eq 1) 'the suspend/resume item lives in the Server group'
Check (($susItems.Count -eq 1) -and [object]::ReferenceEquals($susItems[0], $script:miSuspend)) 'it is the projected $script:miSuspend item'
# the label flips with the state
Set-StateField $script:state 'suspend' ([PSCustomObject]@{
    active = $true; at = '2026-12-29 08:00:00'; mode = 'basalt'
    engineWasUp = $true; voiceWasUp = $false; overlayWasVisible = $false
    intentionalWas = $false; reclaimedGiB = $null })
Update-MenuLabels
Check ($script:miSuspend.Text -eq 'Resume - restore last state') 'the label flips to Resume while suspended'
Set-StateField $script:state 'suspend' ([PSCustomObject]@{
    active = $false; at = $null; mode = ''
    engineWasUp = $false; voiceWasUp = $false; overlayWasVisible = $false
    intentionalWas = $false; reclaimedGiB = $null })
Update-MenuLabels
Check ($script:miSuspend.Text -eq 'Suspend memory') 'the label flips back'
# the declutter itself: moved items are no longer top-level, primaries stay
$topTexts = @($script:cms.Items | Where-Object { $_ -is [System.Windows.Forms.ToolStripMenuItem] } | ForEach-Object { $_.Text })
Check (-not ($topTexts -contains 'Companion health')) 'Companion health is no longer top-level'
Check (-not ($topTexts -contains 'Run doctor (self-diagnostic)')) 'doctor is no longer top-level'
Check (-not ($topTexts -contains 'Basalt on GitHub')) 'GitHub is no longer top-level'
Check (-not ($topTexts -contains 'Stop server')) 'Stop server is no longer top-level'
Check ($topTexts -contains 'Open dashboard') 'Open dashboard stays top-level'
Check ($topTexts -contains 'Voice companion') 'Voice companion stays top-level'
Check ($topTexts -contains 'Memory and resource usage...') 'the resource window stays top-level'
Check ($topTexts -contains 'Exit companion') 'Exit companion stays top-level'

# ============================================================================
Write-Host ''
Write-Host 'Section F: source contracts'
$entry = Get-Content (Join-Path $repoRoot 'basalt-companion.ps1') -Raw
$iVo = $entry.IndexOf('. "$PSScriptRoot\modules\voice-overlay.ps1"')
$iSusp = $entry.IndexOf('. "$PSScriptRoot\modules\suspend.ps1"')
$iTray = $entry.IndexOf('. "$PSScriptRoot\modules\tray.ps1"')
Check (($iSusp -ge 0) -and ($iVo -ge 0) -and ($iTray -ge 0) -and ($iSusp -gt $iVo) -and ($iSusp -lt $iTray)) 'the entry dot-sources suspend.ps1 after voice-overlay, before tray'
$iAbout = $entry.IndexOf('. "$PSScriptRoot\modules\about.ps1"')
Check (($iAbout -ge 0) -and ($iAbout -lt $iTray)) 'the entry dot-sources about.ps1 before tray'
$wv2 = Get-Content (Join-Path $ModDir 'dashboard-wv2.ps1') -Raw
Check ($wv2.Contains("'toggleSuspend'")) 'the wv2 host handles the toggleSuspend cmd'
Check ($wv2.Contains('Resume-Suspend') -and $wv2.Contains('Start-Suspend')) 'the wv2 host routes both directions'
Check ($wv2 -match 'suspend\s+=\s+\$sus') 'Get-Wv2State pushes the suspend field'
$timers = Get-Content (Join-Path $ModDir 'timers.ps1') -Raw
Check ($timers.Contains('Test-SuspendActive')) 'the timers stop-completion toast routes through the suspend state'
# P8c (2026-12-29): the page script was extracted from index.html into
# dashboard.js - the pins below match the page as a whole (html + js).
$html = (Get-Content (Join-Path $repoRoot 'web\index.html') -Raw) + "`n" +
        (Get-Content (Join-Path $repoRoot 'web\dashboard.js') -Raw)
Check ($html.Contains('id="suspendPanel"') -and $html.Contains('id="susToggle"')) 'index.html carries the MEMORY panel + the toggle'
Check ($html.Contains("cmd('toggleSuspend')")) 'the toggle sends the cmd'
Check ($html.Contains('renderSuspend')) 'the page renders the suspend state'
Check ($html -match 'suspend:\{active:false') 'the mock feed carries the suspend field'
$contract = Get-Content (Join-Path $repoRoot 'web\CONTRACT.md') -Raw
Check ($contract.Contains('toggleSuspend')) 'CONTRACT.md documents the cmd'

# ============================================================================
Write-Host ''
Write-Host ("RESULT: {0} passed, {1} failed" -f $script:harnessPass, $script:harnessFail)
if ($script:harnessFail -eq 0) {
    Remove-Item $TestRoot -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host 'test artifacts cleaned up'
    exit 0
}
Write-Host "test artifacts kept at: $TestRoot"
exit 1
