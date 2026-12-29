# modules\watchdog.ps1 - standalone restart watchdog for the basalt companion.
# NEVER dot-sourced, no WinForms, no dependencies: CLog lives in the companion's
# scope, so log lines are formatted here and appended straight to companion.log
# with the same "[yyyy-MM-dd HH:mm:ss] ..." prefix (plus the "watchdog: " tag the
# companion's own hardening lines use).
#
# Modes:
#   -Once      one check, then exit 0. This is what the scheduled task registered
#              by register-watchdog.ps1 runs every 5 minutes (belt-and-braces).
#   (default)  persistent loop every -IntervalSec seconds (default 300). The
#              companion's entry script spawns one of these at startup - the
#              primary resilience mechanism. A second persistent instance finds
#              'BasaltWatchdogMutex' already held and exits immediately.
#
# Check logic: try to take the companion's single-instance mutex
# 'BasaltCompanionMutex' with WaitOne(0).
#   - mutex NOT taken -> a companion is alive: log nothing, keep looping (or exit 0).
#   - mutex taken     -> no companion is running. The mutex is released straight
#     away (holding it would make the companion we start exit with "another
#     instance is running"), then:
#       a) .exited present -> the user exited deliberately via the tray: log it and
#          LEAVE IT DOWN (persistent mode exits; -Once exits 0).
#       b) otherwise start the companion hidden and log the new pid.
param(
    [switch]$Once,
    [int]$IntervalSec = 300
)

$ErrorActionPreference = 'Continue'

# Audit P1 (2026-12-29): the companion dir + pwsh resolve from the single
# path-config source (modules\paths.ps1 + companion.config.json). Without it
# (or the config file) the $PSScriptRoot-relative defaults keep the watchdog
# working in any checkout - no absolute literal is re-declared here.
$pp = Join-Path $PSScriptRoot 'paths.ps1'
if (Test-Path -LiteralPath $pp) { try { . $pp; Initialize-CompanionPaths | Out-Null } catch { } }
$CompanionDir = if ($script:CompanionDir) { [string]$script:CompanionDir } else { Split-Path -Parent $PSScriptRoot }
$LogFile      = Join-Path $CompanionDir 'companion.log'
$ExitedFile   = Join-Path $CompanionDir '.exited'
$PwshExe      = if ($script:PwshExe) { [string]$script:PwshExe } else { try { (Get-Process -Id $PID).Path } catch { 'pwsh.exe' } }
$CompanionPs1 = Join-Path $CompanionDir 'basalt-companion.ps1'
$MutexName    = 'BasaltCompanionMutex'
$WdMutexName  = 'BasaltWatchdogMutex'

function WLog([string]$m) {
    try {
        ("[{0}] watchdog: {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m) |
            Add-Content -Path $LogFile -Encoding utf8NoBOM
    } catch {}
}

function Test-CompanionDown {
    # $true = the companion's mutex could be taken, i.e. no companion is running.
    $mtx = New-Object System.Threading.Mutex($false, $MutexName)
    try {
        if ($mtx.WaitOne(0, $false)) {
            try { $mtx.ReleaseMutex() } catch {}   # never block the companion's own acquisition
            return $true
        }
        return $false
    } finally { $mtx.Dispose() }
}

# Persistent mode: exactly ONE watchdog. The mutex is deliberately NOT released -
# the handle (and thus the mutex) lives as long as this process does.
if (-not $Once) {
    $wdMutex = New-Object System.Threading.Mutex($false, $WdMutexName)
    if (-not $wdMutex.WaitOne(0, $false)) { exit 0 }   # a persistent watchdog already runs
}

while ($true) {
    if (Test-CompanionDown) {
        if (Test-Path $ExitedFile) {
            WLog 'companion deliberately exited - leaving it down'
            break                                   # -Once: exit 0; persistent: exit too
        }
        try {
            $p = Start-Process -FilePath $PwshExe -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-STA','-File',$CompanionPs1) -WindowStyle Hidden -PassThru
            WLog "started companion (pid $($p.Id))"
        } catch {
            WLog "start failed: $($_.Exception.Message)"
        }
    }
    if ($Once) { break }
    Start-Sleep -Seconds $IntervalSec
}
exit 0
