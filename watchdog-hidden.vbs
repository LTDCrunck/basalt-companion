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
