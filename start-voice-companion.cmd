@echo off
REM Basalt voice companion launcher - starts the tray companion (if not already
REM running) and opens the floating voice overlay at startup.
REM Equivalent tray path: right-click the tray icon -> "Voice companion".
REM The voice sidecar (port 8378) starts lazily on the first overlay open and
REM stays resident afterwards; "Exit companion" stops it.
pwsh -NoProfile -ExecutionPolicy Bypass -STA -File C:\Basalt\companion\basalt-companion.ps1 -ShowVoiceOverlay