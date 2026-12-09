# basalt-companion module: GitHub / Hugging Face update checks (entry: basalt-companion.ps1)
# Moved verbatim from the monolith (original lines 492-538) in the module-split refactor.
# Dot-sourced by the entry script - never run standalone.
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
            if ($lat -gt $inst -and $script:state.engine.notified -ne $latest) {
                $script:state.engine.notified = $latest
                Toast "Basalt $latest available" "You run $($script:state.engine.installed). Released $($rel.published_at). Notes: $($rel.html_url)" 'Info'
            } elseif ($lat -le $inst) {
                $script:state.engine.notified = $null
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
