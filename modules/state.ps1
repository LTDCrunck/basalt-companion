# basalt-companion module: palette + persisted/runtime state (entry: basalt-companion.ps1)
# Moved verbatim from the monolith (original lines 80-167) in the module-split
# refactor. Dot-sourced by the entry script - never run standalone.
# Uses $script:-scoped state; the entry script defines the path variables.
# ---------- palette ----------
# Visual-fidelity pass (2026-12-12): deeper bg, softer panel with clearer separation,
# higher-contrast text, muted tones still >= 4.5:1 on panel, cohesive accent set.
# Every original key name is kept (other modules reference them); the keys marked
# [ADD] are new (dashboard/tray use them).
$Col = @{
    bg      = [System.Drawing.Color]::FromArgb(13, 15, 22)      # deeper than before (was 20,22,31)
    panel   = [System.Drawing.Color]::FromArgb(31, 34, 48)      # softer, still clearly separated from bg
    text    = [System.Drawing.Color]::FromArgb(233, 236, 244)   # higher contrast
    muted   = [System.Drawing.Color]::FromArgb(152, 160, 180)   # ~6:1 on panel
    grid    = [System.Drawing.Color]::FromArgb(47, 52, 70)      # fainter gridlines
    green   = [System.Drawing.Color]::FromArgb(72, 226, 140)    # healthy / decode
    blue    = [System.Drawing.Color]::FromArgb(102, 166, 255)   # prefill
    amber   = [System.Drawing.Color]::FromArgb(251, 191, 66)    # acceptance / warning
    violet  = [System.Drawing.Color]::FromArgb(172, 147, 255)   # cache hit
    pink    = [System.Drawing.Color]::FromArgb(247, 122, 190)   # RAM
    cyan    = [System.Drawing.Color]::FromArgb(45, 212, 240)    # VRAM
    red     = [System.Drawing.Color]::FromArgb(244, 82, 82)     # errors
    darkred = [System.Drawing.Color]::FromArgb(190, 38, 42)     # RAM low/critical
    # --- [ADD] keys (fidelity pass) ---
    panelBorder = [System.Drawing.Color]::FromArgb(58, 63, 84)      # 1px hairline for chips/callouts
    hoverBg     = [System.Drawing.Color]::FromArgb(42, 46, 64)      # chip / hover-callout background
    chipOk      = [System.Drawing.Color]::FromArgb(28, 108, 78)     # status chip: HEALTHY fill
    chipOkFg    = [System.Drawing.Color]::FromArgb(224, 251, 238)   #   ... text
    chipWarn    = [System.Drawing.Color]::FromArgb(146, 106, 20)    #   DEGRADED fill
    chipWarnFg  = [System.Drawing.Color]::FromArgb(254, 243, 205)   #   ... text
    chipDown    = [System.Drawing.Color]::FromArgb(150, 42, 48)     #   DOWN fill
    chipDownFg  = [System.Drawing.Color]::FromArgb(254, 226, 226)   #   ... text
}

# ---------- state ----------
# Schema versioning (M4, 2026-12-13 MoSCoW wave 1): bump $script:StateSchemaVersion
# whenever the shape of state.json changes. Load-State migrates older files up to it
# (the per-property defaults are the v0->v1 history; the schemaVersion marker itself
# is v1->v2) and Test-StateSchema rejects JSON that parses but breaks the types
# production dereferences - both route through the .bad + reseed path below.
# Save-State additionally keeps ONE daily snapshot (state.json.daily-<yyyyMMdd>,
# 7 newest kept) so a valid-but-wrong commit is recoverable too: the .bad copies
# only fire on files that stopped parsing.
# v4 (2026-12-19): engine.lastRemindAt - the 24 h update-reminder throttle
# (modules\updates.ps1; user decision 2026-12-19). $null = remind on the next check.
# v5 (2026-12-28, quickwins W1): the notifications block (the notification-policy
# subsystem: gate-announce damper knobs, quiet hours, stop-aware alerts; plan
# basalt-companion-quickwins-2026-12-28.md) + the voice block (the push-to-talk
# hotkey - Wave 4 consumes it; it rides the SAME migration so there is no v6
# churn). The defaults mirror $script:NotifyDefaults in modules\notify.ps1.
# v6 (2026-12-29): the suspend block - the dashboard's suspend/resume memory
# switch (modules\suspend.ps1): it records WHAT was running at suspend time
# (the backend mode, the voice sidecar, the overlay) so "resume" restores the
# last state exactly, + the reclaim accounting (reclaimedGiB).
# v7 (2026-12-29, audit P4): voice.confirmActions - the confirm-before-act
# knob for the voice desktop tools (open_app / activate_window). The sidecar
# reads it live from state.json (60 s cache); OFF by default (the owner
# opts in via the tray Voice group).
$script:StateSchemaVersion = 7

function Set-StateField($st, [string]$name, $value) {
    # Assign-or-add (Add-Member -Force). Named Set-StateField to stay distinct from
    # the robustness harness's own Set-StateProp helper (dot-sourcing shares scope).
    if ($st.PSObject.Properties[$name]) { $st.$name = $value }
    else { $st | Add-Member -NotePropertyName $name -NotePropertyValue $value -Force }
}
function Migrate-State($st) {
    # v0 -> v1: older state.json files have no mode / model-selector properties.
    if (-not $st.PSObject.Properties['mode'])          { Set-StateField $st 'mode' 'basalt' }
    if (-not $st.PSObject.Properties['modeSince'])     { Set-StateField $st 'modeSince' $null }
    # model selector: which Strata base profile the last handoff served, and which
    # Basalt entry answers as the pinned chat ID ('' = the official pack's internal name)
    if (-not $st.PSObject.Properties['strataProfile'])     { Set-StateField $st 'strataProfile' 'balanced-256k' }
    if (-not $st.PSObject.Properties['basaltAliasHolder']) { Set-StateField $st 'basaltAliasHolder' '' }
    # default model (issue #5, 2026-12-09): the last-active Basalt entry, tracked from the
    # poll tick + the Models menu. '' = fall back to the alias holder (the chat's pinned pack).
    if (-not $st.PSObject.Properties['lastActiveModel'])   { Set-StateField $st 'lastActiveModel' '' }
    # M3 (2026-12-13 wave 5): the ntfy escalation topic. '' = local-only alerts.
    if (-not $st.PSObject.Properties['alertNtfyTopic'])    { Set-StateField $st 'alertNtfyTopic' '' }
    # final feature (2026-12-13): dashboard window geometry preservation - one
    # {x,y,w,h} record per window ('wv2'/'classic'), $null until first save
    if (-not $st.PSObject.Properties['dashboardGeom'])     { Set-StateField $st 'dashboardGeom' $null }
    # v2 -> v3 (2026-12-16): the cloud-vs-local cost comparison block. selectedModel
    # '' = fall back to the table default in modules\cost.ps1 ($script:CostDefaultModelId
    # - the literals there win; this reseed only needs to parse and be schema-valid).
    # The numeric knobs' defaults mirror $script:CostDefaults in cost.ps1.
    if (-not $st.PSObject.Properties['costCompare']) {
        Set-StateField $st 'costCompare' ([PSCustomObject]@{
            selectedModel = ''
            kwhRateEur    = 0.34
            fxUsdEur      = 0.85
            dailyTokensM  = 20.0
        })
    }
    # v3 -> v4 (2026-12-19): engine.lastRemindAt - the 24 h update-reminder throttle
    # (modules\updates.ps1; user decision 2026-12-19). Production writers assign the
    # property directly, and PSCustomObject assignment throws on a missing property,
    # so the field must exist before the first Check-Updates after an upgrade.
    if ($st.PSObject.Properties['engine'] -and $st.engine) {
        if (-not $st.engine.PSObject.Properties['lastRemindAt']) { Set-StateField $st.engine 'lastRemindAt' $null }
    }
    # v4 -> v5 (2026-12-28, quickwins W1): the notifications block - the
    # notification-policy subsystem (the gate-announce damper knobs, quiet
    # hours, stop-aware alerts). The defaults mirror $script:NotifyDefaults in
    # modules\notify.ps1. Partial-block completion (the v3->v4
    # engine.lastRemindAt pattern): a block that exists but lost a nested key
    # (hand edit) is completed, never rejected - the schema stays lenient about
    # absence and strict about the types present.
    if (-not $st.PSObject.Properties['notifications']) {
        Set-StateField $st 'notifications' ([PSCustomObject]@{
            quietHours       = [PSCustomObject]@{ enabled = $false; start = '22:00'; end = '08:00' }
            gateMinHoldSec   = 30
            gateCooldownMin  = 10
            stopAwareAlerts  = $true
            stoppedAtUser    = $null
            scheduledStart   = $null
        })
    }
    if ($st.PSObject.Properties['notifications'] -and $st.notifications) {
        $nn = $st.notifications
        if (-not $nn.PSObject.Properties['quietHours'])      { Set-StateField $nn 'quietHours'      ([PSCustomObject]@{ enabled = $false; start = '22:00'; end = '08:00' }) }
        if (-not $nn.PSObject.Properties['gateMinHoldSec'])  { Set-StateField $nn 'gateMinHoldSec'  30 }
        if (-not $nn.PSObject.Properties['gateCooldownMin']) { Set-StateField $nn 'gateCooldownMin' 10 }
        if (-not $nn.PSObject.Properties['stopAwareAlerts']) { Set-StateField $nn 'stopAwareAlerts' $true }
        if (-not $nn.PSObject.Properties['stoppedAtUser'])   { Set-StateField $nn 'stoppedAtUser'   $null }
        if (-not $nn.PSObject.Properties['scheduledStart'])  { Set-StateField $nn 'scheduledStart'  $null }
        $qh = $nn.quietHours
        if ($qh -and $qh -is [PSCustomObject]) {
            if (-not $qh.PSObject.Properties['enabled']) { Set-StateField $qh 'enabled' $false }
            if (-not $qh.PSObject.Properties['start'])   { Set-StateField $qh 'start' '22:00' }
            if (-not $qh.PSObject.Properties['end'])     { Set-StateField $qh 'end' '08:00' }
        }
    }
    # v4 -> v5: the voice block - the push-to-talk hotkey knob (Wave 4 consumes
    # it; the plan ships the block + validators NOW in the same v4->v5 pass).
    # Default vk 0x70 = 112 = F1 (safe: no app claims a bare F1 hold;
    # remappable via the tray - Wave 4).
    if (-not $st.PSObject.Properties['voice']) {
        Set-StateField $st 'voice' ([PSCustomObject]@{
            hotkey = [PSCustomObject]@{ enabled = $true; vk = 112; modifiers = 'Ctrl' }
        })
    }
    if ($st.PSObject.Properties['voice'] -and $st.voice) {
        if (-not $st.voice.PSObject.Properties['hotkey']) { Set-StateField $st.voice 'hotkey' ([PSCustomObject]@{ enabled = $true; vk = 112; modifiers = 'Ctrl' }) }
        $hk = $st.voice.hotkey
        if ($hk -and $hk -is [PSCustomObject]) {
            if (-not $hk.PSObject.Properties['enabled'])   { Set-StateField $hk 'enabled' $true }
            if (-not $hk.PSObject.Properties['vk'])        { Set-StateField $hk 'vk' 112 }
            if (-not $hk.PSObject.Properties['modifiers']) { Set-StateField $hk 'modifiers' 'Ctrl' }
        }
    }
    # v5 -> v6 (2026-12-29): the suspend block - the suspend/resume memory
    # switch (modules\suspend.ps1). The was* flags are the restore recipe
    # ("resume in the last state"); reclaimedGiB is the accounting the suspend
    # op reports. Partial-block completion (the v3->v4 engine.lastRemindAt
    # pattern): a block that exists but lost a nested key is completed.
    if (-not $st.PSObject.Properties['suspend']) {
        Set-StateField $st 'suspend' ([PSCustomObject]@{
            active            = $false
            at                = $null
            mode              = ''
            engineWasUp       = $false
            voiceWasUp        = $false
            overlayWasVisible = $false
            intentionalWas    = $false
            reclaimedGiB      = $null
        })
    }
    if ($st.PSObject.Properties['suspend'] -and $st.suspend) {
        $sp = $st.suspend
        if (-not $sp.PSObject.Properties['active'])            { Set-StateField $sp 'active'            $false }
        if (-not $sp.PSObject.Properties['at'])                { Set-StateField $sp 'at'                $null }
        if (-not $sp.PSObject.Properties['mode'])              { Set-StateField $sp 'mode'              '' }
        if (-not $sp.PSObject.Properties['engineWasUp'])       { Set-StateField $sp 'engineWasUp'       $false }
        if (-not $sp.PSObject.Properties['voiceWasUp'])        { Set-StateField $sp 'voiceWasUp'        $false }
        if (-not $sp.PSObject.Properties['overlayWasVisible']) { Set-StateField $sp 'overlayWasVisible' $false }
        if (-not $sp.PSObject.Properties['intentionalWas'])    { Set-StateField $sp 'intentionalWas'    $false }
        if (-not $sp.PSObject.Properties['reclaimedGiB'])      { Set-StateField $sp 'reclaimedGiB'      $null }
    }
    # v6 -> v7 (2026-12-29, audit P4): voice.confirmActions - the confirm-
    # before-act knob for the voice desktop tools (open_app / activate_window).
    # Partial-block completion (the v3->v4 engine.lastRemindAt pattern): a
    # voice block that exists but lost the key is completed, never rejected.
    if (-not $st.PSObject.Properties['voice']) {
        Set-StateField $st 'voice' ([PSCustomObject]@{
            hotkey         = [PSCustomObject]@{ enabled = $true; vk = 112; modifiers = 'Ctrl' }
            confirmActions = $false
        })
    }
    if ($st.PSObject.Properties['voice'] -and $st.voice -and -not $st.voice.PSObject.Properties['confirmActions']) {
        Set-StateField $st.voice 'confirmActions' $false
    }
    # v1 -> v2 (M4): the explicit schema marker. Missing or unparseable values migrate
    # up; future shape changes add a branch here + bump $script:StateSchemaVersion.
    $sv = 0
    if ($st.PSObject.Properties['schemaVersion']) { try { $sv = [int]$st.schemaVersion } catch { $sv = 0 } }
    if ($sv -lt $script:StateSchemaVersion) { Set-StateField $st 'schemaVersion' $script:StateSchemaVersion }
}
function Test-StateSchema($st) {
    # Returns a list of human-readable problems (empty = schema-valid). Deliberately
    # LENIENT about optional blocks (engine/packs may be absent on a fresh file) and
    # strict about the types production code dereferences.
    $issues = New-Object System.Collections.Generic.List[string]
    if (-not $st.PSObject.Properties['mode'] -or $st.mode -isnot [string]) { $issues.Add('mode must be a string') }
    if ($st.PSObject.Properties['modeSince'] -and $null -ne $st.modeSince -and $st.modeSince -isnot [string]) { $issues.Add('modeSince must be a string or null') }
    foreach ($opt in @('strataProfile', 'basaltAliasHolder', 'lastActiveModel', 'alertNtfyTopic')) {
        if ($st.PSObject.Properties[$opt] -and $null -ne $st.$opt -and $st.$opt -isnot [string]) { $issues.Add("$opt must be a string or null") }
    }
    if ($st.PSObject.Properties['dashboardGeom'] -and $null -ne $st.dashboardGeom -and $st.dashboardGeom -isnot [System.Management.Automation.PSCustomObject]) {
        $issues.Add('dashboardGeom must be a JSON object or null')
    }
    # v3 (2026-12-16): costCompare - lenient about absence (older files migrate), strict
    # about the types the cost module dereferences. Numbers must coerce to [double];
    # a string/bool in a numeric knob is the realistic corruption (hand edits).
    if ($st.PSObject.Properties['costCompare']) {
        if ($null -ne $st.costCompare -and $st.costCompare -isnot [System.Management.Automation.PSCustomObject]) {
            $issues.Add('costCompare must be a JSON object or null')
        } else {
            if ($st.costCompare) {
                if ($st.costCompare.PSObject.Properties['selectedModel'] -and $null -ne $st.costCompare.selectedModel -and $st.costCompare.selectedModel -isnot [string]) {
                    $issues.Add('costCompare.selectedModel must be a string or null')
                }
                foreach ($num in @('kwhRateEur', 'fxUsdEur', 'dailyTokensM')) {
                    if ($st.costCompare.PSObject.Properties[$num] -and $null -ne $st.costCompare.$num) {
                        $okNum = $false
                        try { $null = [double]$st.costCompare.$num; $okNum = $true } catch { }
                        if (-not $okNum) { $issues.Add("costCompare.$num must be a number or null") }
                    }
                }
            }
        }
    }
    if ($st.PSObject.Properties['schemaVersion']) {
        try { $null = [int]$st.schemaVersion } catch { $issues.Add('schemaVersion must be an integer') }
    }
    foreach ($obj in @('engine', 'packs')) {
        if ($st.PSObject.Properties[$obj] -and $null -ne $st.$obj -and $st.$obj -isnot [System.Management.Automation.PSCustomObject]) {
            $issues.Add("$obj must be a JSON object")
        }
    }
    # v4 (2026-12-19): engine.lastRemindAt - lenient about absence, strict about the type.
    # LESSON (2026-12-19 22:07 incident): PS7's ConvertFrom-Json parses ISO-8601 strings
    # ("2026-12-19T21:57:43") into [DateTime] objects - the first version of this check
    # (-isnot [string]) false-positived on a perfectly valid file, and the .bad+reseed
    # path wiped the good state. Accept both types; updates.ps1 casts to [datetime]
    # either way.
    if ($st.PSObject.Properties['engine'] -and $st.engine -and $st.engine.PSObject.Properties['lastRemindAt'] -and $null -ne $st.engine.lastRemindAt -and $st.engine.lastRemindAt -isnot [string] -and $st.engine.lastRemindAt -isnot [datetime]) {
        $issues.Add('engine.lastRemindAt must be a string, a DateTime or null')
    }
    # v5 (2026-12-28, quickwins W1): the notifications + voice blocks - lenient
    # about absence (older files migrate), strict about the types production
    # dereferences (the same discipline as costCompare above). A wrong type
    # routes through the .bad + reseed path like every schema break; Get-NotifyPolicy
    # additionally normalizes garbage at READ time (the cost.ps1 pattern), so the
    # two layers agree on what "valid" means.
    if ($st.PSObject.Properties['notifications']) {
        if ($null -ne $st.notifications -and $st.notifications -isnot [System.Management.Automation.PSCustomObject]) {
            $issues.Add('notifications must be a JSON object or null')
        } elseif ($st.notifications) {
            $nn = $st.notifications
            if ($nn.PSObject.Properties['quietHours']) {
                if ($null -ne $nn.quietHours -and $nn.quietHours -isnot [System.Management.Automation.PSCustomObject]) {
                    $issues.Add('notifications.quietHours must be a JSON object or null')
                } elseif ($nn.quietHours) {
                    if ($nn.quietHours.PSObject.Properties['enabled'] -and $null -ne $nn.quietHours.enabled -and $nn.quietHours.enabled -isnot [bool]) {
                        $issues.Add('notifications.quietHours.enabled must be a bool or null')
                    }
                    foreach ($tk in @('start', 'end')) {
                        if ($nn.quietHours.PSObject.Properties[$tk] -and $null -ne $nn.quietHours.$tk -and $nn.quietHours.$tk -isnot [string]) {
                            $issues.Add("notifications.quietHours.$tk must be a string or null")
                        }
                    }
                }
            }
            foreach ($num in @('gateMinHoldSec', 'gateCooldownMin')) {
                if ($nn.PSObject.Properties[$num] -and $null -ne $nn.$num) {
                    $okNum = $false
                    try { $null = [double]$nn.$num; $okNum = $true } catch { }
                    if (-not $okNum) { $issues.Add("notifications.$num must be a number or null") }
                }
            }
            if ($nn.PSObject.Properties['stopAwareAlerts'] -and $null -ne $nn.stopAwareAlerts -and $nn.stopAwareAlerts -isnot [bool]) {
                $issues.Add('notifications.stopAwareAlerts must be a bool or null')
            }
            # stoppedAtUser: the lastRemindAt lesson (2026-12-19) - PS7's
            # ConvertFrom-Json parses ISO-8601 strings into DateTime; accept
            # string, DateTime or null.
            if ($nn.PSObject.Properties['stoppedAtUser'] -and $null -ne $nn.stoppedAtUser -and $nn.stoppedAtUser -isnot [string] -and $nn.stoppedAtUser -isnot [datetime]) {
                $issues.Add('notifications.stoppedAtUser must be a string, a DateTime or null')
            }
            # scheduledStart: the one-shot schedule ({date,time} object or null;
            # Wave 1 optional phase 2). date/time carry the same string/DateTime/
            # null tolerance (the tray writes 'yyyy-MM-dd' / 'HH:mm'; the ISO
            # date may come back parsed as a DateTime).
            if ($nn.PSObject.Properties['scheduledStart']) {
                if ($null -ne $nn.scheduledStart -and $nn.scheduledStart -isnot [System.Management.Automation.PSCustomObject]) {
                    $issues.Add('notifications.scheduledStart must be a JSON object or null')
                } elseif ($nn.scheduledStart) {
                    foreach ($sf in @('date', 'time')) {
                        if ($nn.scheduledStart.PSObject.Properties[$sf] -and $null -ne $nn.scheduledStart.$sf -and $nn.scheduledStart.$sf -isnot [string] -and $nn.scheduledStart.$sf -isnot [datetime]) {
                            $issues.Add("notifications.scheduledStart.$sf must be a string, a DateTime or null")
                        }
                    }
                }
            }
        }
    }
    if ($st.PSObject.Properties['voice']) {
        if ($null -ne $st.voice -and $st.voice -isnot [System.Management.Automation.PSCustomObject]) {
            $issues.Add('voice must be a JSON object')
        } elseif ($st.voice -and $st.voice.PSObject.Properties['hotkey'] -and $null -ne $st.voice.hotkey) {
            $hk = $st.voice.hotkey
            if ($hk -isnot [System.Management.Automation.PSCustomObject]) {
                $issues.Add('voice.hotkey must be a JSON object or null')
            } else {
                if ($hk.PSObject.Properties['enabled'] -and $null -ne $hk.enabled -and $hk.enabled -isnot [bool]) {
                    $issues.Add('voice.hotkey.enabled must be a bool or null')
                }
                if ($hk.PSObject.Properties['vk'] -and $null -ne $hk.vk) {
                    $okNum = $false
                    try { $null = [int]$hk.vk; $okNum = $true } catch { }
                    if (-not $okNum) { $issues.Add('voice.hotkey.vk must be a number or null') }
                }
                if ($hk.PSObject.Properties['modifiers'] -and $null -ne $hk.modifiers -and $hk.modifiers -isnot [string]) {
                    $issues.Add('voice.hotkey.modifiers must be a string or null')
                }
            }
        }
        # v7 (2026-12-29, audit P4): voice.confirmActions - lenient about
        # absence (older files migrate), strict about the type the sidecar
        # and the tray toggle dereference (a bool or null; garbage routes
        # through the .bad + reseed path like every schema break).
        if ($st.voice.PSObject.Properties['confirmActions'] -and $null -ne $st.voice.confirmActions -and $st.voice.confirmActions -isnot [bool]) {
            $issues.Add('voice.confirmActions must be a bool or null')
        }
    }
    # v6 (2026-12-29): the suspend block - lenient about absence (older files
    # migrate), strict about the types modules\suspend.ps1 dereferences. The
    # timestamp follows the stoppedAtUser lesson (2026-12-19): PS7's
    # ConvertFrom-Json parses ISO-8601 into DateTime - accept string, DateTime
    # or null; Get-SuspendInfo casts to [string] either way.
    if ($st.PSObject.Properties['suspend']) {
        if ($null -ne $st.suspend -and $st.suspend -isnot [System.Management.Automation.PSCustomObject]) {
            $issues.Add('suspend must be a JSON object or null')
        } elseif ($st.suspend) {
            $sp = $st.suspend
            if ($sp.PSObject.Properties['active'] -and $null -ne $sp.active -and $sp.active -isnot [bool]) {
                $issues.Add('suspend.active must be a bool or null')
            }
            if ($sp.PSObject.Properties['at'] -and $null -ne $sp.at -and $sp.at -isnot [string] -and $sp.at -isnot [datetime]) {
                $issues.Add('suspend.at must be a string, a DateTime or null')
            }
            if ($sp.PSObject.Properties['mode'] -and $null -ne $sp.mode -and $sp.mode -isnot [string]) {
                $issues.Add('suspend.mode must be a string or null')
            }
            foreach ($bf in @('engineWasUp', 'voiceWasUp', 'overlayWasVisible', 'intentionalWas')) {
                if ($sp.PSObject.Properties[$bf] -and $null -ne $sp.$bf -and $sp.$bf -isnot [bool]) {
                    $issues.Add("suspend.$bf must be a bool or null")
                }
            }
            if ($sp.PSObject.Properties['reclaimedGiB'] -and $null -ne $sp.reclaimedGiB) {
                $okNum = $false
                try { $null = [double]$sp.reclaimedGiB; $okNum = $true } catch { }
                if (-not $okNum) { $issues.Add('suspend.reclaimedGiB must be a number or null') }
            }
        }
    }
    return $issues
}
function Load-State {
    if (Test-Path $StateFile) {
        try {
            $st = Get-Content $StateFile -Raw | ConvertFrom-Json
            if ($null -eq $st) { throw 'state.json root is null' }
            if ($st -isnot [System.Management.Automation.PSCustomObject]) { throw "state.json root is not a JSON object ($($st.GetType().Name))" }
            Migrate-State $st
            $issues = Test-StateSchema $st
            if ($issues.Count -gt 0) { throw "state.json schema invalid: $($issues -join '; ')" }
            return $st
        } catch {
            # Corrupt OR schema-invalid file: keep a timestamped .bad copy BEFORE
            # reseeding (only the 3 newest .bad files survive), so a bad engine write
            # is never lost.
            $errMsg = $_.Exception.Message
            try {
                $bad = "$StateFile.bad-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
                Copy-Item -Path $StateFile -Destination $bad -Force -ErrorAction Stop
                Get-ChildItem "$StateFile.bad-*" -ErrorAction SilentlyContinue |
                    Sort-Object Name -Descending | Select-Object -Skip 3 |
                    ForEach-Object { Remove-Item $_.FullName -Force }
                CLog "state.json unreadable - corrupt copy kept as $(Split-Path $bad -Leaf)"
            } catch { }
            CLog "state.json unreadable, reseeding: $errMsg"
        }
    }
    $fnLocal = $null
    if (Test-Path $FnSeedFile) { $fnLocal = (Get-Content $FnSeedFile -Raw).Trim() }
    [PSCustomObject]@{
        schemaVersion = $script:StateSchemaVersion
        mode = 'basalt'; modeSince = $null
        engine = [PSCustomObject]@{ installed = $null; latest = $null; notified = $null; url = $null; lastRemindAt = $null }
        packs  = [PSCustomObject]@{
            'Qwen4-35B-A3B-NVFP4.basalt'   = [PSCustomObject]@{ repo = 'jesdga/Qwen4-35B-A3B-Basalt';     local = '09bc931b1a7b8e2544fcc2b9d8c567f72e778fd4b4cbad0d7c21f7a74e3d07c0'; published = $null; notified = $null }
            'Qwen3.8-FN-UD-IQ3_XXS.basalt' = [PSCustomObject]@{ repo = 'jesdga/Qwen3.8-Flash-Next-Basalt'; local = $fnLocal;                                                        published = $null; notified = $null }
        }
        # the optional fields Migrate-State adds to older files - the reseed is
        # already current-schema, so it carries them too (PSCustomObject property
        # assignment throws on a missing property; production writers assign these)
        # iq3_s-256k retired 2026-12-21 (7592bd8); the reseed default was a leftover of that wave
        strataProfile = 'balanced-256k'; basaltAliasHolder = ''; lastActiveModel = ''
        alertNtfyTopic = ''
        dashboardGeom = $null
        costCompare = [PSCustomObject]@{ selectedModel = ''; kwhRateEur = 0.34; fxUsdEur = 0.85; dailyTokensM = 20.0 }
        # v5 (2026-12-28, quickwins W1): the notification-policy + voice blocks -
        # the defaults mirror $script:NotifyDefaults in modules\notify.ps1 and
        # the Migrate-State branches above (the reseed is already
        # current-schema, so it carries them too).
        notifications = [PSCustomObject]@{
            quietHours       = [PSCustomObject]@{ enabled = $false; start = '22:00'; end = '08:00' }
            gateMinHoldSec   = 30
            gateCooldownMin  = 10
            stopAwareAlerts  = $true
            stoppedAtUser    = $null
            scheduledStart   = $null
        }
        voice = [PSCustomObject]@{ hotkey = [PSCustomObject]@{ enabled = $true; vk = 112; modifiers = 'Ctrl' }; confirmActions = $false }
        # v6 (2026-12-29): the suspend block - the defaults mirror the
        # Migrate-State branch above (the reseed is already current-schema,
        # so it carries it too).
        suspend = [PSCustomObject]@{
            active = $false; at = $null; mode = ''
            engineWasUp = $false; voiceWasUp = $false; overlayWasVisible = $false
            intentionalWas = $false; reclaimedGiB = $null
        }
    }
}
function Save-State {
    try {
        # Daily snapshot BEFORE the overwrite (M4): at most one per calendar day,
        # 7 newest kept. See the schema-versioning note above.
        $daily = "$StateFile.daily-$(Get-Date -Format 'yyyyMMdd')"
        if (-not (Test-Path $daily) -and (Test-Path $StateFile)) {
            Copy-Item -Path $StateFile -Destination $daily -Force
            Get-ChildItem "$StateFile.daily-*" -ErrorAction SilentlyContinue |
                Sort-Object Name -Descending | Select-Object -Skip 7 |
                ForEach-Object { Remove-Item $_.FullName -Force }
        }
        $json = $script:state | ConvertTo-Json -Depth 8
        # Atomic write: tmp file + Move-Item (a same-volume rename), so a crash or a
        # power loss mid-write can never leave a half-written state.json. Written
        # UTF-8 no-BOM for consistency with the config files (BOM-free everywhere).
        [System.IO.File]::WriteAllText("$StateFile.tmp", $json, (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -Force "$StateFile.tmp" "$StateFile"
    } catch { CLog "save state failed: $($_.Exception.Message)" }
}
$script:state = Load-State

# ---------- runtime model ----------
$script:mode        = 'basalt'   # basalt | strata - which backend owns port 8081
$script:hoDirection = ''         # direction of the handoff currently running
$script:hoCorr = ''              # M5: correlation GUID of the handoff episode in flight
if ($script:state.mode -eq 'strata') {
    # Logon policy (decided 2026-12-08): always Basalt at logon. A persisted Strata mode
    # is never auto-resurrected - Strata only comes back through the tray menu.
    CLog "persisted mode was 'strata' - resetting to basalt (logon policy: never auto-start Strata)"
    $script:state.mode = 'basalt'; $script:state.modeSince = $null
}
# persist the migrated schema (mode/modeSince) even when nothing changed yet
Save-State
# ---------- display state (2026-12-13 UI-thread split) ----------
# The worker (modules\worker.ps1) owns the real polling state; Update-FromSnapshot
# (status.ps1) projects each snapshot onto the variables below - the ONLY writer, so
# every consumer (dashboard head, tray, menu, charts, web dashboard) reads the same truth.
$script:status     = $null
$script:statusOk   = $false
# RAM/VRAM fallback from the worker's OS sample (null = status.machine covered telemetry)
$script:memFb      = $null
# GPU thermal/power (M10, 2026-12-13): the worker probes nvidia-smi on a 10 s cache
# (the engine's status block does not report thermal); the UI projects it from snapshots
$script:thermal    = $null
# M3 escalating alerts (2026-12-13 wave 5): the worker owns the escalation engine;
# these knobs are forwarded to it via worker-host's $Cfg. The topic persists in
# state.json (alertNtfyTopic, migrated to '' on older files); '' = local-only
# alerts (toast + events.jsonl). USER DECISION 2026-12-13: ntfy channel, and ONLY
# RED escalates - the yellow knob exists but ships off (re-enable by setting
# AlertYellowOn = $true here if DEGRADED escalation is ever wanted back).
$script:AlertNtfyTopic   = [string]$script:state.alertNtfyTopic
$script:AlertRealertMin  = 30.0
$script:AlertRedMin      = 5.0
$script:AlertYellowMin   = 30.0
$script:AlertYellowOn    = $false
# Quickwins W1 #7 (2026-12-28): stop-aware alerts - the intentional-stop
# marker survives a companion restart (the tray Stop handler persists it to
# notifications.stoppedAtUser; the Start/Restart handlers + the timers.ps1
# self-heal clear it). The per-tick mirror (timers.ps1) forwards it to the
# worker's Ctl - the S4 gatewayWanted pattern (separate runspaces: a
# $script: assignment in the UI does NOT propagate). The worker's
# Invoke-AlertCheck suppresses the red escalation while it is set.
$script:IntentionalStop  = [bool]($script:state.notifications.stoppedAtUser)
$script:health     = 'red'
$script:healthWhy  = ''          # human reason for yellow/red (chip tooltip, head line 3)
$script:samples    = New-Object System.Collections.Generic.List[object]
$script:liveRate   = $null
$script:lastDone   = $null
$script:expertHit  = $null
$script:gapToday   = 0
$script:ramToday   = 0
$script:gapEvents  = New-Object System.Collections.Generic.List[datetime]
$script:ramEvents  = New-Object System.Collections.Generic.List[datetime]
# raw unix-epoch event arrays exactly as the worker publishes them (the web page wants
# epochs; re-converting them UI-side would need a ::new call inside compiled handlers)
$script:gapEpoch   = @()
$script:ramEpoch   = @()
$script:logDate    = Get-Date -Format 'yyyyMMdd'
$script:logOffsets = @{}
$script:engineLog  = $null
$script:engineScan = [datetime]::MinValue
# worker plumbing + projected process counts (op-watch reads these instead of CIM)
$script:workerCtl  = $null
$script:workerQ    = $null
$script:workerPS   = $null
$script:workerAsync = $null
$script:workerRespawnAt = [datetime]::MinValue
$script:lastSnapAt = [datetime]::MinValue
$script:serveTreeCount = 0
$script:launcherCount  = 0
$script:dailyAgg   = $null
$script:op         = $null
$script:opT0       = [datetime]::MinValue
$script:opPhase    = 0
$script:opKills    = 0
$script:lastErrLog = [datetime]::MinValue
$script:lastDrawErr = [datetime]::MinValue
$script:dashboard  = $null
$script:reallyExit = $false
$script:miHeader   = $null
$script:miGaps     = $null
$script:menuUpdates = @{}
