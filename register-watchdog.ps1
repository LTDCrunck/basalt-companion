# register-watchdog.ps1 - idempotent registration of the 'Basalt Companion Watchdog'
# scheduled task: every 5 minutes it runs modules\watchdog.ps1 -Once (one mutex
# check; logs nothing while a companion is alive; restarts it only if it is down
# and the exit was not deliberate).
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

$TaskName   = 'Basalt Companion Watchdog'
$PwshExe    = 'C:\Program Files\PowerShell\7\pwsh.exe'
$WatchdogPs = 'C:\Basalt\companion\modules\watchdog.ps1'
$LogFile    = 'C:\Basalt\companion\companion.log'

function RLog([string]$m) {
    # CLog lives in the companion's scope - append the same line format directly.
    try { ("[{0}] watchdog: {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m) | Add-Content -Path $LogFile -Encoding utf8NoBOM } catch {}
}

try {
    $action    = New-ScheduledTaskAction -Execute $PwshExe -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$WatchdogPs`" -Once"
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
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Description 'Runs modules\watchdog.ps1 -Once every 5 min: restarts the basalt companion if it is down, unless .exited says the exit was deliberate.' | Out-Null
    RLog "scheduled task '$TaskName' registered (every 5 min, -Once)"
    Write-Host "OK: scheduled task '$TaskName' registered - modules\watchdog.ps1 -Once every 5 minutes."
} catch {
    # Permissions or Task Scheduler trouble is NOT fatal: the self-spawned persistent
    # watchdog remains the primary mechanism.
    RLog "scheduled task registration FAILED: $($_.Exception.Message)"
    Write-Host "WARNING: registration failed: $($_.Exception.Message) - the self-spawned persistent watchdog remains the primary mechanism."
}
exit 0
