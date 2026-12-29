' start-hidden.vbs - hidden autostart for the basalt companion (HKCU ...\Run key:
' wscript.exe "<repo>\start-hidden.vbs").
' Self-locating (audit P1, 2026-12-29): the repo root is THIS file's folder, so
' no absolute path is baked in - move or clone the repo and autostart keeps
' working. pwsh.exe resolves from PATH (the historical shape).
Dim fso, root
Set fso = CreateObject("Scripting.FileSystemObject")
root = fso.GetParentFolderName(WScript.ScriptFullName)
CreateObject("WScript.Shell").Run "pwsh.exe -NoProfile -ExecutionPolicy Bypass -STA -File """ & root & "\basalt-companion.ps1""", 0, False
