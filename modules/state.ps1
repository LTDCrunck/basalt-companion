# basalt-companion module: palette + persisted/runtime state (entry: basalt-companion.ps1)
# Moved verbatim from the monolith (original lines 80-167) in the module-split
# refactor. Dot-sourced by the entry script - never run standalone.
# Uses $script:-scoped state; the entry script defines the path variables.
# ---------- palette ----------
$Col = @{
    bg      = [System.Drawing.Color]::FromArgb(20, 22, 31)
    panel   = [System.Drawing.Color]::FromArgb(30, 33, 46)
    text    = [System.Drawing.Color]::FromArgb(222, 226, 236)
    muted   = [System.Drawing.Color]::FromArgb(142, 150, 170)
    grid    = [System.Drawing.Color]::FromArgb(52, 57, 74)
    green   = [System.Drawing.Color]::FromArgb(74, 222, 128)
    blue    = [System.Drawing.Color]::FromArgb(96, 165, 250)
    amber   = [System.Drawing.Color]::FromArgb(251, 191, 36)
    violet  = [System.Drawing.Color]::FromArgb(167, 139, 250)
    pink    = [System.Drawing.Color]::FromArgb(244, 114, 182)
    cyan    = [System.Drawing.Color]::FromArgb(34, 211, 238)
    red     = [System.Drawing.Color]::FromArgb(239, 68, 68)
    darkred = [System.Drawing.Color]::FromArgb(185, 28, 28)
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
        } catch { CLog "state.json unreadable, reseeding: $($_.Exception.Message)" }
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
    try { $script:state | ConvertTo-Json -Depth 8 | Set-Content -Path $StateFile -Encoding UTF8 } catch { CLog "save state failed: $($_.Exception.Message)" }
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
