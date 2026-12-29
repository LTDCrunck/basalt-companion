REM Basalt voice companion launcher - starts the tray companion (if not already
REM running) and opens the floating voice overlay at startup.
REM Equivalent tray path: right-click the tray icon -> "Voice companion".
REM The voice sidecar (port 8378) starts lazily on the first overlay open and
REM stays resident afterwards; "Exit companion" stops it.
REM Self-locating (audit P1, 2026-12-29): %~dp0 is this file's own folder, so
REM no absolute path is baked in - the launcher works in any checkout.
pwsh -NoProfile -ExecutionPolicy Bypass -STA -File "%~dp0basalt-companion.ps1" -ShowVoiceOverlay
