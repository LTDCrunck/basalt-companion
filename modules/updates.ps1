# basalt-companion module: GitHub / Hugging Face update checks (entry: basalt-companion.ps1)
# Moved verbatim from the monolith (original lines 492-538) in the module-split refactor.
# Dot-sourced by the entry script - never run standalone.
# 2026-12-19 (user decisions): the fixed stable release link + the reminder cadence.
# The menu item and every notice cite $script:ReleaseLatestUrl (GitHub's /latest
# redirect - always the newest release); the DETECTED version stays in the label.
# A pending update re-notices at most once per $script:RemindIntervalHours - the
# 6 h check cadence stays the polling rhythm, the timestamp bounds the noise.
# Reminders stop when basalt.exe --version reports the new version (notified reset).
$script:ReleaseLatestUrl    = 'https://github.com/jesdga95/basalt/releases/latest'
$script:RemindIntervalHours = 24
# ---------- update checks ----------
function Check-Updates {
    CLog "update check starting"
    try {
        $installed = (& "$BasaltDir\bin\basalt.exe" --version 2>$null | Select-Object -First 1)
        if ($installed -match 'v?(\d+\.\d+\.\d+)') { $script:state.engine.installed = $Matches[1] }
        $rel = Invoke-RestMethod 'https://api.github.com/repos/jesdga95/basalt/releases/latest' -TimeoutSec 20 -Headers @{'User-Agent'='basalt-companion'}
        if ($rel.tag_name -match 'v?(\d+\.\d+\.\d+)') {
            $latest = $Matches[1]
            $script:state.engine.latest = $latest
            $script:state.engine.url = $rel.html_url
            $lat = [version]$latest
            $inst = [version]($script:state.engine.installed ? $script:state.engine.installed : '0.0.0')
            if ($lat -gt $inst) {
                # 2026-12-19: first sight of this version fires immediately; after that
                # only re-fire every $script:RemindIntervalHours while still pending
                # (user decision: re-notify every 24 h until installed).
                $firstSight = $script:state.engine.notified -ne $latest
                $due = $firstSight
                if (-not $due) {
                    $lastRemind = $null
                    if ($script:state.engine.lastRemindAt) { try { $lastRemind = [datetime]$script:state.engine.lastRemindAt } catch { $lastRemind = $null } }
                    if (-not $lastRemind -or ((Get-Date) - $lastRemind).TotalHours -ge $script:RemindIntervalHours) { $due = $true }
                }
                if ($due) {
                    $script:state.engine.notified = $latest
                    $script:state.engine.lastRemindAt = (Get-Date).ToString('s')
                    Toast "Basalt $latest available" "You run $($script:state.engine.installed). Released $($rel.published_at). Notes: $script:ReleaseLatestUrl" 'Info'
                    Write-Event 'ui' 'update.pending' @{ from = [string]$script:state.engine.installed; to = [string]$latest; first = [bool]$firstSight; url = $script:ReleaseLatestUrl }
                    CLog "update notice fired (first=$firstSight, latest=$latest)"
                }
            } elseif ($lat -le $inst) {
                $script:state.engine.notified = $null
                $script:state.engine.lastRemindAt = $null
            }
            CLog "engine: installed $($script:state.engine.installed), latest $latest"
        }
    } catch { CLog "github check failed: $($_.Exception.Message)" }
    foreach ($pname in $script:state.packs.PSObject.Properties.Name) {
        $p = $script:state.packs.$pname
        try {
            $tree = Invoke-RestMethod "https://huggingface.co/api/models/$($p.repo)/tree/main" -TimeoutSec 20
            $file = $tree | Where-Object { $_.path -eq $pname } | Select-Object -First 1
            if ($file -and $file.lfs) {
                $oid = $file.lfs.oid
                $script:state.packs.$pname.published = $oid
                if (-not $p.local) {
                    $script:state.packs.$pname.local = $oid
                    CLog "$pname : local hash was unknown - seeded with published $oid"
                }
                if ($oid -ne $p.local -and $script:state.packs.$pname.notified -ne $oid) {
                    $script:state.packs.$pname.notified = $oid
                    Toast "$pname - new revision on HF" "The published pack changed ($($oid.Substring(0,12))...). Re-download from https://huggingface.co/$($p.repo)/tree/main when ready." 'Warning'
                } elseif ($oid -eq $p.local) {
                    $script:state.packs.$pname.notified = $null
                }
                CLog "pack ${pname}: local=$($p.local.Substring(0,12)) published=$($oid.Substring(0,12))"
            }
        } catch { CLog "hf check failed for ${pname}: $($_.Exception.Message)" }
    }
    Save-State
    Update-MenuDynamic
}
