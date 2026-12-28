# basalt-companion module: model selector (Basalt entries + Strata profiles) (entry: basalt-companion.ps1)
# Moved verbatim from the monolith (original lines 822-1051) in the module-split refactor.
# Dot-sourced by the entry script - never run standalone.
# ---------- model selector + KV cache ----------
# The tray's "Models" menu is the full-stack selector: every Basalt models[] entry plus every
# Strata base run config, current marked. Basalt serves all its entries through one server (the
# router parks/swaps per request); the chat pins one ID ($PinnedChatId), so selecting a Basalt
# Qwen4 pack means deciding WHICH pack answers as that ID (alias swap + restart). Strata models
# go through handoff.ps1 (ToStrata / SwitchProfile), which aliases every pinned ID onto 8081.
$script:modelPretty = @{
    'Qwen4-35B-A3B-NVFP4.basalt'             = 'Qwen4-35B-A3B (NVFP4, official)'
    'Qwen4-35B-A3B-abliterated-NVFP4.basalt' = 'Qwen4-35B-A3B abliterated (NVFP4, uncensored)'
    'Qwen3.8-FN-UD-IQ3_XXS.basalt'           = 'Qwen3.8-FN UD-IQ3_XXS'
}
$script:strataPretty = @{
    # iq3_s-256k / iq3_s-128k retired 2026-12-21. The remaining FN Strata assets (turbo-unc
    # GGUFs, swift/turbo packs, dflash2, mtp) retired 2026-12-26 - records archived in
    # C:\Strata-archive\retire-fn-20261226 (the C:\PolyStrata repo incl. .retired-iq3s is gone).
    # The surviving profile (balanced-256k) takes its label from its launch config's
    # display_name - no entry needed here.
}
# file-stem (normalised) -> reported ID (normalised): the FN pack's internal name abbreviates
function Get-NormKey([string]$s) { return ($s -replace '[^A-Za-z0-9]', '').ToLower() }
$script:idHints = @{ (Get-NormKey 'Qwen3.8-FN-UD-IQ3_XXS.basalt') = (Get-NormKey 'Qwen3.8-Flash-Next UD-IQ3_XXS') }

# ---------- model-default switch: debounce + confirmation (task t_87056bc1, 2026-12-09) ----------
# Two paths rewrite models[0]/aliases in basalt_config.json on a "switch": the Models menu
# (Select-BasaltModel) and the poll tick's last-active tracking (Update-BasaltLastActive).
# On 2026-12-09 11:19-11:24 five reorder rewrites landed in five minutes (an agent alternating
# the two Qwen4 packs). Rule: ONE committed switch per $ModelSwitchCooldownSec on a shared
# clock - a re-selection inside the window is ignored (throttled 'model-debounce' log line,
# no toast: toasts log on every call and would re-create the spam). A switch that would
# restart the server asks for confirmation FIRST, so cancelling leaves config + state
# untouched. Every committed switch stamps the clock, whichever path made it. The Start /
# Restart / Stop, handoff and KV paths deliberately have NO guard: they must reorder before
# the server comes back up.
$script:ModelSwitchCooldownSec = 60
$script:lastModelSwitchAt = [datetime]::MinValue
function Test-ModelSwitchCooldown([string]$what) {
    if ($script:lastModelSwitchAt -eq [datetime]::MinValue) { return $false }
    $elapsed = [int]((Get-Date) - $script:lastModelSwitchAt).TotalSeconds
    if ($elapsed -lt $script:ModelSwitchCooldownSec) {
        Log-Throttled 'model-debounce' "$what ignored - ${elapsed}s after the previous switch (cooldown $($script:ModelSwitchCooldownSec)s)"
        return $true
    }
    return $false
}
function Mark-ModelSwitch { $script:lastModelSwitchAt = Get-Date }
function Confirm-ModelSwitch([string]$text, [string]$caption) {
    # Yes/No gate in front of every restart-triggering switch. Separate function so the
    # test harness can stub it without WinForms dialogs.
    $r = [System.Windows.Forms.MessageBox]::Show($text, $caption,
        [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
    return ($r -eq [System.Windows.Forms.DialogResult]::Yes)
}
function Update-BasaltLastActive {
    # Poll-tick hook (timers.ps1): a loaded Basalt model that is NOT the config's first entry
    # was swapped in by a request - record it as last-active and move it to models[0] so the
    # next start/restart preloads it (issue #5). Debounced on the shared clock: inside the
    # cooldown NOTHING is written (state included, so the next tick re-fires once the window
    # passes - the reorder is deferred, never lost).
    if (-not ($script:status -and $script:status.loaded -and -not $script:status.loading -and [string]$script:status.model)) { return }
    try {
        $lm = @(Get-BasaltModels)
        if ($lm.Count -eq 0) { return }
        $le = $null
        foreach ($m in $lm) { if (Test-BasaltEntryLoaded $m ([string]$script:status.model) $lm) { $le = $m; break } }
        if (-not $le -or $le.file -eq [string]$lm[0].file -or [string]$script:state.lastActiveModel -eq $le.file) { return }
        if (Test-ModelSwitchCooldown "last-active tracking for $($le.name)") { return }
        $script:state.lastActiveModel = $le.file; Save-State
        Set-BasaltDefaultOrder -Via 'last-active'   # quickwins W2 #24: the snapshot's trigger note names the caller
        Mark-ModelSwitch
        Write-Event 'ui' 'model.switch' @{ via = 'last-active'; to = $le.file } ''   # M5
        CLog "last-active Basalt model -> $($le.file) (moved to models[0]; next start preloads it)"
    } catch { CLog "last-active tracking: $($_.Exception.Message)" }
}

function Get-BasaltModels {
    try {
        $cfg = Get-Content "$BasaltDir\basalt_config.json" -Raw | ConvertFrom-Json
        @($cfg.models | ForEach-Object {
            $file = [string]$_.model
            @{ file = $file
               name = Split-Path $file -Leaf
               alias = if ($_.PSObject.Properties['alias']) { [string]$_.alias } else { '' }
               exists = (Test-Path (Join-Path $BasaltDir $file)) }
        })
    } catch { CLog "Get-BasaltModels: $($_.Exception.Message)"; @() }
}
function Get-BasaltDefaultEntry {
    # The entry the next start should preload: state.lastActiveModel (tracked from the poll tick +
    # the Models menu), else the alias holder - the chat's pinned pack ('' = the official pack).
    $models = @(Get-BasaltModels)
    if (-not $models -or $models.Count -eq 0) { return $null }
    $la = [string]$script:state.lastActiveModel
    if ($la) { foreach ($m in $models) { if ($m.file -eq $la) { return $m } } }
    $holder = [string]$script:state.basaltAliasHolder
    if ($holder) { foreach ($m in $models) { if ($m.file -eq $holder) { return $m } } }
    foreach ($m in $models) { if ($m.name -match 'Qwen4-35B-A3B-NVFP4\.basalt$') { return $m } }   # holder '' = official
    return $null
}
function Get-BasaltKvTargetEntry {
    # The KV window tunes the model the machine actually runs - the last-active entry, else the
    # alias holder, else whatever is loaded, else the first entry. NOT simply the loaded model:
    # after a restart the preload target loads first, and KV edits cascaded onto it instead of
    # the chat model (issue #3, 2026-12-09 - the window showed/edited FN).
    $models = @(Get-BasaltModels)
    if (-not $models -or $models.Count -eq 0) { return $null }
    $def = Get-BasaltDefaultEntry
    if ($def) { return $def }
    $loaded = ''; if ($script:status -and $script:status.loaded) { $loaded = [string]$script:status.model }
    if ($loaded) { foreach ($m in $models) { if (Test-BasaltEntryLoaded $m $loaded $models) { return $m } } }
    return $models[0]
}
function Set-BasaltDefaultOrder {
    param([string]$Via = 'model-switch')
    # Basalt preloads models[0] at startup (serve\server.py: registry.slots[0].svc; the launcher
    # passes no --lazy). Start / reboot / KV-restart therefore loaded whatever sat at index 0 -
    # always Flash Next, never the model the chat actually runs (issues #2/#5, 2026-12-09).
    # Move the default (last-active) entry to the front so the preload is the model the user wants.
    # The config file is the only thing that survives a reboot, so the order is written here.
    # $Via names the CALLER for the config-history snapshot's trigger note
    # (quickwins W2 #24): 'last-active' / 'restart' / 'handoff-to-basalt' from the
    # call sites; the default 'model-switch' covers the menu path.
    try {
        $path = "$BasaltDir\basalt_config.json"
        $j = Get-Content $path -Raw | ConvertFrom-Json
        $models = @($j.models)
        if ($models.Count -lt 2) { return }
        $def = Get-BasaltDefaultEntry
        if (-not $def) { return }
        $idx = -1
        for ($i = 0; $i -lt $models.Count; $i++) { if ([string]$models[$i].model -eq $def.file) { $idx = $i; break } }
        if ($idx -le 0) { return }   # already first (or the entry is gone from the config)
        $new = New-Object 'System.Collections.Generic.List[object]'
        $new.Add($models[$idx]) | Out-Null
        for ($i = 0; $i -lt $models.Count; $i++) { if ($i -ne $idx) { $new.Add($models[$i]) | Out-Null } }
        $j.models = $new.ToArray()
        Assert-BasaltConfigShape $j   # M12 (wave 3): validate BEFORE the atomic write
        # Quickwins W2 #24 (2026-12-28): snapshot before the write (the M12
        # validator above already threw on rejection - no snapshot then). The
        # hook lives HERE (inside the writer), never at the call sites: the
        # restart/handoff paths that call this function inherit exactly one
        # snapshot per write. NB [void]: keep the path out of the callers'
        # pipelines (this function's own catch would swallow an emission error
        # anyway - the write must not depend on the snapshot).
        [void](Copy-ConfigSnapshot -TriggerNote ([string]$Via))
        # Atomic write (tmp + Move-Item): the engine reads this file at startup, so a
        # half-written config would fail the python parse. UTF-8 no-BOM is load-bearing
        # (the engine's python parser refuses a BOM - AGENTS.md/RUNBOOK).
        [System.IO.File]::WriteAllText("$path.tmp", ($j | ConvertTo-Json -Depth 20), (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -Force "$path.tmp" $path
        CLog "config order: $($def.name) moved to models[0] (default model preloads at next start)"
    } catch { CLog "Set-BasaltDefaultOrder: $($_.Exception.Message)" }
}
function Get-StrataChoices {
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($f in (Get-ChildItem $StrataLaunchDir -Filter '*.json' -ErrorAction SilentlyContinue |
                Where-Object { $_.BaseName -notmatch '-handoff$' -and $_.BaseName -notmatch '\.choices$' } |
                Sort-Object Name)) {
        $stem = $f.BaseName
        $label = $stem
        if ($script:strataPretty.ContainsKey($stem)) { $label = $script:strataPretty[$stem] }
        else {
            try { $j = Get-Content $f.FullName -Raw | ConvertFrom-Json
                  if ($j.PSObject.Properties['display_name'] -and $j.display_name) { $label = [string]$j.display_name }
                  elseif ($j.PSObject.Properties['model_name'] -and $j.model_name) { $label = [string]$j.model_name } } catch {}
        }
        $out.Add(@{ stem = $stem; path = $f.FullName; label = $label })
    }
    return $out
}
# Does a Basalt models[] entry answer as the reported model ID ($loaded)? In order: an alias
# exact match (if ANY entry holds it, only that one answers); the normalised stem exact match
# or an abbreviation hint (the reported ID is the pack's internal name); else a containment
# fallback where the shortest stem - the plain pack - wins over a modifier-heavy one.
function Test-BasaltEntryLoaded($m, [string]$loadedModel, [object[]]$allModels) {
    if (-not $loadedModel) { return $false }
    if ($m.alias -and $m.alias -eq $loadedModel) { return $true }
    foreach ($x in $allModels) { if ($x.alias -and $x.alias -eq $loadedModel) { return $false } }
    $nLoaded = Get-NormKey $loadedModel
    foreach ($x in $allModels) {
        $n = Get-NormKey ([System.IO.Path]::GetFileNameWithoutExtension($x.name))
        if ($n -eq $nLoaded) { return $x.file -eq $m.file }
        $hk = Get-NormKey $x.name
        if ($script:idHints.ContainsKey($hk) -and $script:idHints[$hk] -eq $nLoaded) { return $x.file -eq $m.file }
    }
    # Containment, forward only (a stem like "Qwen4-35B-A3B-NVFP4" contains the reported
    # "Qwen4-35B-A3B"): the reverse direction let a one-letter stem match everything.
    $cands = @()
    foreach ($x in $allModels) {
        $n = Get-NormKey ([System.IO.Path]::GetFileNameWithoutExtension($x.name))
        if ($n.Contains($nLoaded)) { $cands += $x }
    }
    if ($cands.Count -gt 0) {
        $shortest = ($cands | Sort-Object { (Get-NormKey ([System.IO.Path]::GetFileNameWithoutExtension($_.name))).Length } | Select-Object -First 1)
        return $shortest.file -eq $m.file
    }
    return $false
}
function Restart-BasaltForConfig([string]$reason) {
    if (-not (Confirm-DiskSpace 'the server restart')) { return }   # M7 disk guard (wave 3)
    Set-BasaltDefaultOrder -Via 'restart'   # the launcher's resurrection re-reads the config: default model first
                                           # (quickwins W2 #24: the config-history snapshot's trigger names the caller)
    Stop-ServeTree | Out-Null
    $script:op = 'restart'; $script:opT0 = Get-Date; $script:opPhase = 0
    Toast 'Basalt' "$reason Restarting the server (~1-4 min); the chat pauses meanwhile." 'Info'
}
function Set-BasaltQwen4Alias([string]$holderFile) {
    # Both Qwen4 entries ALWAYS carry explicit aliases: the two packs store the same internal
    # name ("Qwen4-35B-A3B"), and the server refuses two entries that answer as one name
    # (serve\server.py check_models: "names two models: give each its own alias").
    # $holderFile '' = the official pack answers as $PinnedChatId; a path = that entry does,
    # and the other yields to a suffixed alias ("... official" / "... abliterated").
    $path = "$BasaltDir\basalt_config.json"
    $j = Get-Content $path -Raw | ConvertFrom-Json
    foreach ($m in @($j.models)) {
        $m.PSObject.Properties.Remove('alias')
        $isOfficial = ($m.model -match 'Qwen4-35B-A3B-NVFP4\.basalt$')
        $isAbil     = ($m.model -match 'abliterated.*\.basalt$')
        if (-not ($isOfficial -or $isAbil)) { continue }
        if ($holderFile) {
            if ($isAbil)     { $m | Add-Member -NotePropertyName alias -NotePropertyValue $PinnedChatId }
            else             { $m | Add-Member -NotePropertyName alias -NotePropertyValue "$PinnedChatId official" }
        } else {
            if ($isOfficial) { $m | Add-Member -NotePropertyName alias -NotePropertyValue $PinnedChatId }
            else             { $m | Add-Member -NotePropertyName alias -NotePropertyValue "$PinnedChatId abliterated" }
        }
    }
    Assert-BasaltConfigShape $j   # M12 (wave 3): validate BEFORE the atomic write
    # Quickwins W2 #24 (2026-12-28): snapshot before the write (the M12 validator
    # above already threw on rejection - no snapshot then). NB [void]: the path
    # stays out of the callers' pipelines.
    [void](Copy-ConfigSnapshot -TriggerNote 'alias-swap')
    # Atomic write (tmp + Move-Item) - see Set-BasaltDefaultOrder; UTF-8 no-BOM is
    # load-bearing (the engine's python parser refuses a BOM).
    [System.IO.File]::WriteAllText("$path.tmp", ($j | ConvertTo-Json -Depth 20), (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -Force "$path.tmp" $path
    CLog "basalt Qwen4 alias holder: $(if ($holderFile) { $holderFile } else { '(official)' })"
}
function Select-BasaltModel($m) {
    if ($script:op) { Toast 'Companion' 'Another operation is already running.' 'Warning'; return }
    $isQ4 = ($m.name -match 'Qwen4-35B-A3B')
    $want = if ($isQ4 -and ($m.name -match 'abliterated')) { $m.file } else { '' }
    if ($script:mode -eq 'strata') {
        if ($isQ4 -and -not $m.exists) { Toast 'Basalt' "The pack file is not on disk yet ($($m.name))." 'Warning'; return }
        if ($isQ4 -and [string]$script:state.basaltAliasHolder -ne $want) {
            Write-Event 'ui' 'model.switch' @{ via = 'menu-strata-return'; to = $m.file; holderTo = $want } ''   # M5
            Set-BasaltQwen4Alias $want
            $script:state.basaltAliasHolder = $want
        }
        # the choice is also the default the returning Basalt start preloads (models[0])
        if ($isQ4 -and [string]$script:state.lastActiveModel -ne $m.file) { $script:state.lastActiveModel = $m.file }
        if ($isQ4) { Save-State }
        Start-Handoff 'ToBasalt' -baseConfig (Get-StrataBaseConfig)   # reorders the config for the Basalt start
        return
    }
    if (-not $isQ4) {
        Toast 'Basalt' "Basalt serves every configured model at once - the chat's model picker switches between them and the router loads one on demand (no restart)." 'Info'
        return
    }
    if (-not $m.exists) { Toast 'Basalt' "The pack file is not on disk yet ($($m.name))." 'Warning'; return }
    # Debounce (task t_87056bc1): a re-selection inside the cooldown window of the previous
    # committed switch is ignored - throttled 'model-debounce' log line only, no toast, no write.
    if (Test-ModelSwitchCooldown "selection of $($m.name)") { return }
    if ([string]$script:state.basaltAliasHolder -eq $want) {
        # Still record the choice: it is the default the next start preloads (models[0]).
        # Stamp the shared clock only when the choice actually changes the tracked default -
        # a pure no-op click must not lock out a real switch for the rest of the window.
        if ([string]$script:state.lastActiveModel -ne $m.file) { $script:state.lastActiveModel = $m.file; Save-State; Mark-ModelSwitch }
        Set-BasaltDefaultOrder
        Toast 'Basalt' "$($m.name) already answers as $PinnedChatId - kept as the default model." 'Info'
        return
    }
    # Alias swap => the server must restart to load it: confirm FIRST (task t_87056bc1), so
    # cancelling leaves basalt_config.json and state.json untouched.
    $what = if ($want) { 'the abliterated pack' } else { 'the official pack' }
    $pretty = if ($script:modelPretty.ContainsKey($m.name)) { $script:modelPretty[$m.name] } else { $m.name }
    if (-not (Confirm-ModelSwitch "$pretty will become the default model ($PinnedChatId will answer as $what).`n`nBasalt must restart to load it - that takes ~1-4 min and the chat pauses meanwhile.`n`nRestart now?" 'Switch default model')) {
        CLog "model switch to $pretty cancelled at the confirmation prompt - config untouched"
        Toast 'Basalt' "Switch to $pretty cancelled - the config is untouched." 'Info'
        return
    }
    $holderFrom = [string]$script:state.basaltAliasHolder
    Set-BasaltQwen4Alias $want
    $script:state.basaltAliasHolder = $want
    $script:state.lastActiveModel = $m.file
    Save-State
    Mark-ModelSwitch
    Write-Event 'ui' 'model.switch' @{ via = 'menu'; to = $m.file; holderFrom = $holderFrom; holderTo = $want; restart = $true } ''   # M5
    Restart-BasaltForConfig "$PinnedChatId now answers as $what."
}
function Select-StrataModel($s) {
    if ($script:op) { Toast 'Companion' 'Another operation is already running.' 'Warning'; return }
    if (-not (Test-Path $s.path)) { Toast 'Strata' "run config missing: $($s.path)" 'Error'; return }
    if ($script:mode -eq 'basalt') { Start-Handoff 'ToStrata' -baseConfig $s.path; return }
    if ($s.stem -eq [string]$script:state.strataProfile) { Toast 'Strata' "$($s.label) is already the active profile." 'Info'; return }
    Start-Handoff 'SwitchProfile' -baseConfig $s.path -fromProfile "$($script:state.strataProfile)-handoff"
}
function Build-ModelsSubmenu($mi) {
    $mi.DropDownItems.Clear()
    $loaded = ''; if ($script:status -and $script:status.loaded) { $loaded = [string]$script:status.model }
    $hdr = New-Object System.Windows.Forms.ToolStripMenuItem(("Current: $script:mode" + $(if ($loaded) { " - $loaded" } else { ' - server down' })))
    $hdr.Enabled = $false; $mi.DropDownItems.Add($hdr) | Out-Null
    $mi.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null

    $sec = New-Object System.Windows.Forms.ToolStripMenuItem('Basalt - one server, the router swaps models per request')
    $sec.Enabled = $false; $mi.DropDownItems.Add($sec) | Out-Null
    $models = @(Get-BasaltModels)
    foreach ($m in $models) {
        $label = if ($script:modelPretty.ContainsKey($m.name)) { $script:modelPretty[$m.name] } else { [System.IO.Path]::GetFileNameWithoutExtension($m.name) }
        $isCur = ($script:mode -eq 'basalt') -and (Test-BasaltEntryLoaded $m $loaded $models)
        $text = $(if ($isCur) { [char]0x25CF + ' ' } else { '' }) + $label
        if (-not $m.exists) { $text += '  (file not on disk)' }
        if ($m.alias) { $text += "  [alias: $($m.alias)]" }
        $it = New-Object System.Windows.Forms.ToolStripMenuItem($text)
        $it.Tag = $m; $it.Enabled = (-not $script:op) -and $m.exists
        $it.Add_Click({ param($s) try { Select-BasaltModel $s.Tag } catch { CLog "select basalt model: $($_.Exception.Message)" } })
        $mi.DropDownItems.Add($it) | Out-Null
    }

    $mi.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null
    $sec2 = New-Object System.Windows.Forms.ToolStripMenuItem('Strata - handoff takes port 8081 with aliases for the pinned IDs')
    $sec2.Enabled = $false; $mi.DropDownItems.Add($sec2) | Out-Null
    foreach ($s in @(Get-StrataChoices)) {
        $isCur = ($script:mode -eq 'strata') -and ($s.stem -eq [string]$script:state.strataProfile)
        $it = New-Object System.Windows.Forms.ToolStripMenuItem(($(if ($isCur) { [char]0x25CF + ' ' } else { '' })) + $s.label)
        $it.Tag = $s; $it.Enabled = -not $script:op
        $it.Add_Click({ param($s2) try { Select-StrataModel $s2.Tag } catch { CLog "select strata model: $($_.Exception.Message)" } })
        $mi.DropDownItems.Add($it) | Out-Null
    }
}
