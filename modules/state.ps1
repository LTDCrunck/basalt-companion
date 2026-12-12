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
function Load-State {
    if (Test-Path $StateFile) {
        try {
            $st = Get-Content $StateFile -Raw | ConvertFrom-Json
            # migration-safe: older state.json files have no mode
            if (-not $st.PSObject.Properties['mode'])      { $st | Add-Member -NotePropertyName mode      -NotePropertyValue 'basalt' }
            if (-not $st.PSObject.Properties['modeSince']) { $st | Add-Member -NotePropertyName modeSince -NotePropertyValue $null }
            # model selector: which Strata base profile the last handoff served, and which
            # Basalt entry answers as the pinned chat ID ('' = the official pack's internal name)
            if (-not $st.PSObject.Properties['strataProfile'])     { $st | Add-Member -NotePropertyName strataProfile     -NotePropertyValue 'iq3_s-256k' }
            if (-not $st.PSObject.Properties['basaltAliasHolder']) { $st | Add-Member -NotePropertyName basaltAliasHolder -NotePropertyValue '' }
            # default model (issue #5, 2026-12-09): the last-active Basalt entry, tracked from the
            # poll tick + the Models menu. '' = fall back to the alias holder (the chat's pinned pack).
            if (-not $st.PSObject.Properties['lastActiveModel']) { $st | Add-Member -NotePropertyName lastActiveModel -NotePropertyValue '' }
            return $st
        } catch {
            # Corrupt file: keep a timestamped .bad copy BEFORE reseeding (only the 3
            # newest .bad files survive), so a bad engine write is never lost.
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
        mode = 'basalt'; modeSince = $null
        engine = [PSCustomObject]@{ installed = $null; latest = $null; notified = $null; url = $null }
        packs  = [PSCustomObject]@{
            'Qwen4-35B-A3B-NVFP4.basalt'   = [PSCustomObject]@{ repo = 'jesdga/Qwen4-35B-A3B-Basalt';     local = '09bc931b1a7b8e2544fcc2b9d8c567f72e778fd4b4cbad0d7c21f7a74e3d07c0'; published = $null; notified = $null }
            'Qwen3.8-FN-UD-IQ3_XXS.basalt' = [PSCustomObject]@{ repo = 'jesdga/Qwen3.8-Flash-Next-Basalt'; local = $fnLocal;                                                        published = $null; notified = $null }
        }
    }
}
function Save-State {
    try {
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
if ($script:state.mode -eq 'strata') {
    # Logon policy (decided 2026-12-08): always Basalt at logon. A persisted Strata mode
    # is never auto-resurrected - Strata only comes back through the tray menu.
    CLog "persisted mode was 'strata' - resetting to basalt (logon policy: never auto-start Strata)"
    $script:state.mode = 'basalt'; $script:state.modeSince = $null
}
# persist the migrated schema (mode/modeSince) even when nothing changed yet
Save-State
$script:status     = $null
$script:statusOk   = $false
# 10 s cache of the last Get-MemFallback sample (nvidia-smi spawn is expensive and the
# 2 s fast-poll window would otherwise run it every tick) - see status.ps1
$script:memCache   = $null
$script:health     = 'red'
$script:samples    = New-Object System.Collections.Generic.List[object]
$script:liveRate   = $null
$script:lastDone   = $null
$script:expertHit  = $null
$script:gapToday   = 0
$script:ramToday   = 0
$script:gapEvents  = New-Object System.Collections.Generic.List[datetime]
$script:ramEvents  = New-Object System.Collections.Generic.List[datetime]
$script:logDate    = Get-Date -Format 'yyyyMMdd'
$script:logOffsets = @{}
$script:engineLog  = $null
$script:engineScan = [datetime]::MinValue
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
