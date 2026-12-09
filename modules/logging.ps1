# basalt-companion module: logging (entry: basalt-companion.ps1)
# Moved verbatim from the monolith (original lines 67-74) in the module-split
# refactor. The single-instance mutex block (original lines 76-78) lives in the
# entry script right after this module, because `exit` inside a dot-sourced
# file does not stop the caller (verified 2026-12-09).
function CLog([string]$m) {
    try { ("[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m) | Add-Content -Path $LogFile -Encoding UTF8 } catch {}
}
function Log-Throttled([string]$tag, [string]$msg) {
    $now = Get-Date
    if (($now - $script:lastDrawErr).TotalSeconds -gt 60) { $script:lastDrawErr = $now; CLog "$tag : $msg" }
}
CLog "=== companion starting (pid $PID, ShowDashboard=$ShowDashboard) ==="
