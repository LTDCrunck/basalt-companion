# modules\paths.ps1 - the ONE machine-path config source (audit P1, 2026-12-29)
#
# Every machine-specific absolute path the companion needs used to be re-declared
# as a literal in basalt-companion.ps1, handoff.ps1, doctor.ps1,
# register-watchdog.ps1, modules\watchdog.ps1, modules\crash-report.ps1,
# modules\gateway.ps1, modules\ops.ps1, modules\tray.ps1 and both .vbs launchers.
# They now resolve from ONE place, in this order (first hit wins):
#
#   1. Environment overrides (per-key, win over everything):
#        BASALT_COMPANION_CONFIG  an alternate config file path
#        BASALT_DIR               the Basalt engine tree (default: repo parent)
#        BASALT_GATEWAY_REPO      the tailnet gateway repo
#        BASALT_PWSH_EXE          the PowerShell 7 exe
#   2. companion.config.json next to the entry script (GITIGNORED - machine-
#      local; companion.config.example.json is the committed template: copy
#      it and fill in YOUR machine's values - on ANOTHER machine that one
#      file is the only edit; a configless checkout degrades to the defaults
#      below + a warning - never a hard failure (the graceful-degradation
#      value). %VAR% expansion is applied to config values.
#   3. $PSScriptRoot-relative defaults: the repo root is THIS file's parent, so
#      the tree is location-independent; a moved/second checkout derives the
#      same shape without any config file at all.
#
# Load-time side effect: ONE - $script:CompanionPathDefaults +
# $script:CompanionPathRepoRoot (the historical literals live in exactly this
# hashtable now). Everything else is functions.
#
# Usage:
#   . "$PSScriptRoot\paths.ps1"          (or the repo-root-relative path)
#   Initialize-CompanionPaths | Out-Null # projects the resolved paths as
#                                        # $script: variables in the CALLER's
#                                        # scope (the names every consumer
#                                        # already uses: $CompanionDir,
#                                        # $BasaltDir, $PwshExe, $Gateway*,
#                                        # $StrataLaunchDir, $HoEngineLog,
#                                        # $CrashReportDir, $TtsSetupExe, ...)
#   Get-CompanionResolvedPaths           # pure: the same hashtable, no projection
#
# Consumers: the entry script (first), the standalone runners (handoff.ps1,
# doctor.ps1, register-watchdog.ps1, modules\watchdog.ps1 - guarded dot-source +
# CLI parameters keep winning), the worker pipeline (via worker-host's $Cfg
# seam), mcp-server.ps1 (via modules\ops.ps1) and the guarded default mirrors
# in modules\gateway.ps1 / modules\ops.ps1 / modules\tray.ps1 (pre-set
# $script: variables still win there - the harness stub seam is unchanged).
# The .vbs launchers self-locate via WScript.ScriptFullName instead (they
# cannot read JSON; their $PSScriptRoot-relative equivalent is the file's own
# folder).

# ---------- built-in defaults (the ONLY place the historical literals live) ----------
$script:CompanionPathSelfDir  = $PSScriptRoot
$script:CompanionPathRepoRoot = Split-Path -Parent $script:CompanionPathSelfDir
$script:CompanionPathDefaults = [ordered]@{
    PwshExe        = 'C:\Program Files\PowerShell\7\pwsh.exe'
    GatewayRepoDir = 'D:\_code\basalt-tailnet-gateway'
    TailscaleExe   = 'C:\Program Files\Tailscale\tailscale.exe'
    # The OpenChamber session build of the kokoro-sapi TTS exe. P2 (2026-12-29):
    # the committed voice\setup.exe is the second candidate - the session folder
    # being cleaned up no longer breaks TTS silently.
    TtsSessionExe  = (Join-Path $env:USERPROFILE '.config\openchamber\chats\2026-11-25\session-80e9cb2a-649d-4c9c-92b5-7c4ad0c3dc0e\kokoro-sapi-src\kokoro-sapi-0.1.0\target\release\setup.exe')
    # The Strata base-config stem the entry script tails (matches handoff.ps1's
    # default - iq3_s-256k retired 2026-12-21).
    HoBaseStem     = 'balanced-256k'
}
$script:CompanionConfigWarnings = @()

# ---------- resolution helpers (pure; never throw) ----------
function Get-CompanionConfigFile {
    # $env:BASALT_COMPANION_CONFIG > <repoRoot>\companion.config.json
    $envCfg = ''
    try { $envCfg = ([string]$env:BASALT_COMPANION_CONFIG).Trim() } catch { }
    if ($envCfg) { return $envCfg }
    return (Join-Path $script:CompanionPathRepoRoot 'companion.config.json')
}

function Get-CompanionConfigJson {
    # Tolerant read of the config file: $null when absent/unreadable/invalid
    # (a missing DEFAULT file is normal - the defaults below cover it; a
    # missing EXPLICITLY-REQUESTED file warns).
    $file = Get-CompanionConfigFile
    $explicit = $false
    try { $explicit = -not [string]::IsNullOrWhiteSpace([string]$env:BASALT_COMPANION_CONFIG) } catch { }
    if (-not $file -or -not (Test-Path -LiteralPath $file)) {
        if ($explicit) { $script:CompanionConfigWarnings += "companion config not found: $file - using defaults" }
        return $null
    }
    try {
        $j = Get-Content -LiteralPath $file -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if ($j -is [System.Array]) {
            $script:CompanionConfigWarnings += "companion config is a JSON array, not an object - using defaults: $file"
            return $null
        }
        return $j
    } catch {
        $script:CompanionConfigWarnings += "companion config unreadable/invalid JSON - using defaults: $file ($($_.Exception.Message))"
        return $null
    }
}

function Get-CompanionCfgValue($cfg, [string]$key) {
    # One config key -> a trimmed non-empty string or $null (%VAR% expanded).
    if (-not $cfg) { return $null }
    try {
        $p = $cfg.PSObject.Properties[$key]
        if ($p) {
            $v = [Environment]::ExpandEnvironmentVariables([string]$p.Value)
            if ($v.Trim()) { return $v.Trim() }
        }
    } catch { }
    return $null
}

function Get-CompanionResolvedPaths {
    # The pure resolver: config file > env overrides > $PSScriptRoot-relative
    # defaults. Warnings land in $script:CompanionConfigWarnings. Returns the
    # resolved ordered hashtable (never $null, never throws).
    $script:CompanionConfigWarnings = @()
    $d   = $script:CompanionPathDefaults
    $cfg = Get-CompanionConfigJson

    $companionDir = Get-CompanionCfgValue $cfg 'companionDir'
    if (-not $companionDir) { $companionDir = $script:CompanionPathRepoRoot }

    $basaltDir = Get-CompanionCfgValue $cfg 'basaltDir'
    try { if (-not [string]::IsNullOrWhiteSpace([string]$env:BASALT_DIR)) { $basaltDir = ([string]$env:BASALT_DIR).Trim() } } catch { }
    if (-not $basaltDir) { $basaltDir = Split-Path -Parent $companionDir }

    $pwsh = Get-CompanionCfgValue $cfg 'pwshExe'
    try { if (-not [string]::IsNullOrWhiteSpace([string]$env:BASALT_PWSH_EXE)) { $pwsh = ([string]$env:BASALT_PWSH_EXE).Trim() } } catch { }
    if (-not $pwsh) {
        # Reproduce today's value when the historical path exists; otherwise
        # degrade to the pwsh actually running this script (never a hard failure).
        $pwsh = if (Test-Path -LiteralPath ([string]$d.PwshExe)) { [string]$d.PwshExe }
                else { try { (Get-Process -Id $PID).Path } catch { 'pwsh.exe' } }
    }

    $gwRepo = Get-CompanionCfgValue $cfg 'gatewayRepoDir'
    try { if (-not [string]::IsNullOrWhiteSpace([string]$env:BASALT_GATEWAY_REPO)) { $gwRepo = ([string]$env:BASALT_GATEWAY_REPO).Trim() } } catch { }
    if (-not $gwRepo) { $gwRepo = [string]$d.GatewayRepoDir }

    $gwDir = Get-CompanionCfgValue $cfg 'gatewayDir'
    if (-not $gwDir) { $gwDir = Join-Path $basaltDir 'gateway' }

    $tailscale = Get-CompanionCfgValue $cfg 'tailscaleExe'
    if (-not $tailscale) { $tailscale = [string]$d.TailscaleExe }

    $crashDir = Get-CompanionCfgValue $cfg 'crashReportDir'
    if (-not $crashDir) { $crashDir = Join-Path $basaltDir 'crash-reports' }

    $strataHome = Get-CompanionCfgValue $cfg 'strataHome'
    if (-not $strataHome) { $strataHome = Join-Path $env:LOCALAPPDATA 'Strata' }
    $strataLaunch = Join-Path $strataHome 'launch'

    $engineCache = Get-CompanionCfgValue $cfg 'engineCacheRoot'
    if (-not $engineCache) { $engineCache = Join-Path $env:USERPROFILE '.cache\basalt' }

    $openCode = Get-CompanionCfgValue $cfg 'openCodeJson'
    if (-not $openCode) { $openCode = Join-Path $env:USERPROFILE '.config\opencode\opencode.jsonc' }

    # The TTS exe (P2, 2026-12-29): config override > the OpenChamber session
    # build > the committed in-repo fallback. First EXISTING candidate wins;
    # when none exists the session path is returned (today's behavior) plus a
    # warning naming every candidate - the sidecar fails loudly on its own too.
    $tts = Get-CompanionCfgValue $cfg 'ttsSetupExe'
    if (-not $tts) {
        $cands = @([string]$d.TtsSessionExe, (Join-Path $companionDir 'voice\setup.exe'))
        $tts = @($cands | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1)
        if (-not $tts -or -not $tts[0]) {
            $tts = $cands[0]
            $script:CompanionConfigWarnings += "TTS exe not found (looked in: $($cands -join ' | ')) - voice TTS will report the failure until one is in place"
        } else { $tts = [string]$tts[0] }
    }

    return [ordered]@{
        CompanionDir       = $companionDir
        BasaltDir          = $basaltDir
        PwshExe            = $pwsh
        GatewayRepoDir     = $gwRepo
        GatewayCaddyfile   = (Join-Path $gwRepo 'gateway\Caddyfile')
        GatewayTokenFile   = (Join-Path $gwDir 'basalt-token.txt')
        GatewayAccessLog   = (Join-Path $gwDir 'access.log')
        GatewayStartupLog  = (Join-Path $gwDir 'caddy-startup.log')
        GatewayAutostart   = (Join-Path $gwRepo 'gateway\autostart.vbs')
        GatewayVerifyPs    = (Join-Path $gwRepo 'scripts\verify.ps1')
        GatewayRotatePs    = (Join-Path $gwRepo 'scripts\rotate-token.ps1')
        TailscaleExe       = $tailscale
        CrashReportDir     = $crashDir
        EngineCacheRoot    = $engineCache
        StrataHome         = $strataHome
        StrataLaunchDir    = $strataLaunch
        OpenCodeJson       = $openCode
        HoEngineLog        = (Join-Path $strataLaunch "$($d.HoBaseStem)-handoff.engine.log")
        HoResultFile       = (Join-Path $companionDir 'handoff-result.json')
        HoLogFile          = (Join-Path $companionDir 'handoff.log')
        StateFile          = (Join-Path $companionDir 'state.json')
        LogFile            = (Join-Path $companionDir 'companion.log')
        TtsSetupExe        = [string]$tts
        ConfigFile         = (Get-CompanionConfigFile)
    }
}

function Initialize-CompanionPaths {
    # Resolve + project into the CALLER's scope: every resolved key becomes a
    # $script: variable under its conventional name (the entry script, the
    # standalone runners and the modules all consume exactly these names).
    # Also sets $script:CompanionConfig (the full hashtable) and
    # $script:CompanionConfigWarnings. Returns the hashtable.
    $p = Get-CompanionResolvedPaths
    Set-Variable -Name CompanionConfig         -Scope Script -Value $p
    Set-Variable -Name CompanionConfigWarnings -Scope Script -Value @($script:CompanionConfigWarnings)
    foreach ($k in @($p.Keys)) { Set-Variable -Name $k -Scope Script -Value $p[$k] }
    return $p
}
