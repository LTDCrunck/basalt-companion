# basalt-companion module: application identity and shared window icon.
# Dot-sourced by the entry script after logging.ps1 and BEFORE the first Form is
# created. SetCurrentProcessExplicitAppUserModelID must run before any window
# handle exists so Windows groups the taskbar button as Basalt Companion rather
# than as a generic PowerShell process.
#
# The committed assets\basalt-icon.ico reuses the faceted hexagon already used by
# the tray mark. It contains independent 16/24/32/48/64/256 PNG entries, so the
# title bar, taskbar preview and high-DPI surfaces all use a crisp app icon.
# The tray keeps its separate green/amber/red health-coloured icons.

$script:appIcon = $null

function Get-BasaltAppIcon {
    if ($null -eq $script:appIcon) {
        $repoRoot = if ($Dir) { $Dir } else { Split-Path $PSScriptRoot -Parent }
        $iconPath = Join-Path $repoRoot 'assets\basalt-icon.ico'
        try {
            $script:appIcon = New-Object System.Drawing.Icon($iconPath)
        } catch {
            CLog "app-icon: could not load $iconPath - $($_.Exception.Message)"
            return $null
        }
    }
    return $script:appIcon
}

function Set-BasaltFormIcon($form) {
    if ($null -eq $form) { return }
    $icon = Get-BasaltAppIcon
    if ($null -eq $icon) { return }
    try {
        $form.Icon = $icon
    } catch {
        CLog "app-icon: could not assign icon to $($form.Text) - $($_.Exception.Message)"
    }
}

function Initialize-BasaltAppIdentity {
    try {
        if (-not ('BasaltCompanion.W32AppIdentity' -as [type])) {
            Add-Type -Namespace BasaltCompanion -Name W32AppIdentity -MemberDefinition @'
  [System.Runtime.InteropServices.DllImport("shell32.dll", SetLastError = true)]
  public static extern uint SetCurrentProcessExplicitAppUserModelID(string appId);
'@
        }
        $hr = [BasaltCompanion.W32AppIdentity]::SetCurrentProcessExplicitAppUserModelID('Basalt.Companion')
        if ($hr -ne 0) { CLog "app-identity: SetCurrentProcessExplicitAppUserModelID returned 0x$('{0:X8}' -f $hr)" }
        else { CLog 'app-identity: Basalt.Companion registered for taskbar grouping' }
    } catch {
        CLog "app-identity: could not set Basalt.Companion - $($_.Exception.Message)"
    }
}
