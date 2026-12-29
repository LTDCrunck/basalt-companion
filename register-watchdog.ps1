# register-watchdog.ps1 - idempotent registration of the 'Basalt Companion Watchdog'
# scheduled task: every 5 minutes it runs modules\watchdog.ps1 -Once (one mutex
# check; logs nothing while a companion is alive; restarts it only if it is down
# and the exit was not deliberate).
#
# The task runs wscript.exe against watchdog-hidden.vbs (re-written here on every
# registration), NOT pwsh.exe directly: an Interactive task running a console app
# pops a terminal window into the user's session for the ~1 s the check takes -
# every 5 minutes. wscript is a non-console host and the vbs starts pwsh with
# SW_HIDE from birth: zero flash (same pattern as start-hidden.vbs autostart).
#
# This task is BELT-AND-BRACES. The primary mechanism is the persistent watchdog
# the companion self-spawns at startup (modules\watchdog.ps1, single instance kept
# by 'BasaltWatchdogMutex'); this task covers reboots where autostart did not fire
# and the death of the persistent watchdog. Re-running this script is safe: an
# existing task of the same name is unregistered and re-registered.
#
# Run manually (non-admin is fine - current user, interactive logon):
#   pwsh -NoProfile -ExecutionPolicy Bypass -File C:\Basalt\companion\register-watchdog.ps1

$ErrorActionPreference = 'Stop'

# Audit P1 (2026-12-29): the paths resolve from the single config source
# (modules\paths.ps1 + companion.config.json); the fallback is this script's
# own directory. The generated watchdog-hidden.vbs is self-locating (its own
# folder = the repo root), so no absolute path is baked into the task either.
$pp = Join-Path $PSScriptRoot 'modules\paths.ps1'
if (Test-Path -LiteralPath $pp) { try { . $pp; Initialize-CompanionPaths | Out-Null } catch { } }
$CompanionDir = if ($script:CompanionDir) { [string]$script:CompanionDir } else { $PSScriptRoot }

$TaskName   = 'Basalt Companion Watchdog'
$WatchdogPs = Join-Path $CompanionDir 'modules\watchdog.ps1'
$VbsPath    = Join-Path $CompanionDir 'watchdog-hidden.vbs'
$LogFile    = Join-Path $CompanionDir 'companion.log'

function RLog([string]$m) {
    # CLog lives in the companion's scope - append the same line format directly.
    try { ("[{0}] watchdog: {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m) | Add-Content -Path $LogFile -Encoding utf8NoBOM } catch {}
}

try {
    # The hidden launcher (re-written on every registration so it can never drift):
    # wscript.exe runs it with no console window; it starts the watchdog hidden.
    $vbs = @'
' watchdog-hidden.vbs - hidden launcher for the 'Basalt Companion Watchdog' task.
' Task Scheduler runs wscript.exe (a non-console host: no window is ever allocated)
' which starts the watchdog with SW_HIDE from birth - zero flash, not even a frame.
' Same pattern as start-hidden.vbs (the autostart entry). register-watchdog.ps1
' re-writes this file on every registration.
' Self-locating (audit P1, 2026-12-29): the repo root is THIS file's folder, so
' no absolute path is baked in - move or clone the repo and re-registration
' keeps working. pwsh.exe resolves from PATH (the historical shape).
Dim fso, root
Set fso = CreateObject("Scripting.FileSystemObject")
root = fso.GetParentFolderName(WScript.ScriptFullName)
CreateObject("WScript.Shell").Run "pwsh.exe -NoProfile -ExecutionPolicy Bypass -File """ & root & "\modules\watchdog.ps1"" -Once", 0, False
'@
    [System.IO.File]::WriteAllText($VbsPath, $vbs, (New-Object System.Text.UTF8Encoding($false)))
    $action    = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument "`"$VbsPath`""
    $trigger   = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 5) -RepetitionDuration (New-TimeSpan -Days 3650)
    $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
    # Current user, INTERACTIVE logon (the tray needs a desktop session) - deliberately
    # NOT RunLevel Highest.
    $who       = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    $principal = New-ScheduledTaskPrincipal -UserId $who -LogonType Interactive

    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        RLog "scheduled task '$TaskName' replaced (re-registration)"
    }
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Description 'Runs modules\watchdog.ps1 -Once every 5 min (hidden via watchdog-hidden.vbs): restarts the basalt companion if it is down, unless .exited says the exit was deliberate.' | Out-Null
    RLog "scheduled task '$TaskName' registered (every 5 min, -Once, hidden wscript wrapper)"
    Write-Host "OK: scheduled task '$TaskName' registered - watchdog -Once every 5 minutes via $VbsPath (no console flash)."
} catch {
    # Permissions or Task Scheduler trouble is NOT fatal: the self-spawned persistent
    # watchdog remains the primary mechanism.
    RLog "scheduled task registration FAILED: $($_.Exception.Message)"
    Write-Host "WARNING: registration failed: $($_.Exception.Message) - the self-spawned persistent watchdog remains the primary mechanism."
}
exit 0
