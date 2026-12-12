# basalt-companion module: logging (entry: basalt-companion.ps1)
# Moved verbatim from the monolith (original lines 67-74) in the module-split
# refactor. The single-instance mutex block (original lines 76-78) lives in the
# entry script right after this module, because `exit` inside a dot-sourced
# file does not stop the caller (verified 2026-12-09).
# 2026-12-13: CLog gained >5 MB rotation (companion.log.1/.2/.3) - no longer verbatim.
function CLog([string]$m) {
    try {
        # Rotation before every append: keep companion.log.{1,2,3} (~5 MB each). The
        # recursive CLog below writes the rotation line into the fresh file - it cannot
        # re-trigger (the oversized file was just moved away, so Test-Path fails).
        try {
            if ((Test-Path $LogFile) -and ((Get-Item $LogFile).Length -gt 5MB)) {
                $l3 = "$LogFile.3"; $l2 = "$LogFile.2"; $l1 = "$LogFile.1"
                if (Test-Path $l3) { Remove-Item $l3 -Force -ErrorAction SilentlyContinue }
                if (Test-Path $l2) { Move-Item $l2 $l3 -Force }
                if (Test-Path $l1) { Move-Item $l1 $l2 -Force }
                Move-Item $LogFile $l1 -Force
                CLog 'companion.log rotated (>5 MB) - older copies kept as .1/.2/.3'
            }
        } catch {}
        ("[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m) | Add-Content -Path $LogFile -Encoding UTF8
    } catch {}
}
function Log-Throttled([string]$tag, [string]$msg) {
    $now = Get-Date
    if (($now - $script:lastDrawErr).TotalSeconds -gt 60) { $script:lastDrawErr = $now; CLog "$tag : $msg" }
}
CLog "=== companion starting (pid $PID, ShowDashboard=$ShowDashboard) ==="
