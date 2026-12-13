' watchdog-hidden.vbs - hidden launcher for the 'Basalt Companion Watchdog' task.
' Task Scheduler runs wscript.exe (a non-console host: no window is ever allocated)
' which starts the watchdog with SW_HIDE from birth - zero flash, not even a frame.
' Same pattern as start-hidden.vbs (the autostart entry). register-watchdog.ps1
' re-writes this file on every registration.
CreateObject("WScript.Shell").Run "pwsh.exe -NoProfile -ExecutionPolicy Bypass -File ""C:\Basalt\companion\modules\watchdog.ps1"" -Once", 0, False