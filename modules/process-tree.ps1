# basalt-companion module: backend process-tree helpers (entry: basalt-companion.ps1)
# Moved verbatim from the monolith (original lines 169-225) in the module-split refactor.
# Dot-sourced by the entry script - never run standalone.
# ---------- serve-tree helpers (same filter the launcher uses) ----------
function Get-ServeRoots {
    $procs = Get-CimInstance Win32_Process -Filter "Name='basalt.exe' OR Name='python.exe' OR Name='pythonw.exe'" -ErrorAction SilentlyContinue
    $chain = @($procs | Where-Object {
        ($_.Name -eq 'basalt.exe' -and ($_.CommandLine -match '\sserve(\s|$)' -or $_.CommandLine -match '--serve')) -or
        # engine-aware: Strata's owned server also runs "python -m serve.server", but with
        # "--engine strata" - without this exclusion a Basalt stop would kill a live Strata
        ($_.Name -match '^pythonw?\.exe$' -and $_.CommandLine -match 'serve\.server' -and $_.CommandLine -notmatch '--engine\s+strata')
    })
    # Roots = chain members whose PARENT is outside the chain (the top of each subtree) - the same
    # selection run-basalt.ps1 Stop-BasaltTree uses, so taskkill /T takes the whole tree down.
    # NB: picking the leaves instead (no children in the chain) killed only the engine; the router
    # survived and respawned it from its IN-MEMORY config, so config edits (alias swaps) never took
    # effect - 2026-12-08: the abliterated pack never loaded, the official one kept answering.
    $ids = @($chain | ForEach-Object { $_.ProcessId })
    @($chain | Where-Object { $ids -notcontains $_.ParentProcessId })
}
function Get-StrataRoots {
    # The owned Strata server ("python -m serve.server --engine strata ...") and its
    # owner-host supervisor ("python -m strata_control.runtime --host ..."), which would
    # otherwise resurrect whatever we kill.
    $procs = Get-CimInstance Win32_Process -Filter "Name='python.exe'" -ErrorAction SilentlyContinue
    @($procs | Where-Object {
        ($_.CommandLine -match 'serve\.server' -and $_.CommandLine -match '--engine\s+strata') -or
        ($_.CommandLine -match 'strata_control\.runtime' -and $_.CommandLine -match '--host')
    })
}
function Stop-ServeTree {
    $roots = @(Get-ServeRoots)
    foreach ($r in $roots) {
        CLog "killing serve root pid $($r.ProcessId) ($($r.Name))"
        & taskkill.exe /T /F /PID $r.ProcessId 2>$null | Out-Null
    }
    return $roots.Count
}
function Get-LauncherRoots {
    # run-basalt.ps1 is a crash-guard loop: kill the serve tree alone and the launcher resurrects
    # it (3 s backoff), so "Stop" never stays stopped (issue #1, 2026-12-09). Same filter
    # handoff.ps1 uses; never the companion itself.
    @(Get-CimInstance Win32_Process -Filter "Name='pwsh.exe' OR Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match 'run-basalt\.ps1' })
}
function Stop-Launchers {
    # Kill order matters (handoff.ps1's rule): the launcher loop FIRST, then the serve tree -
    # otherwise the loop resurrects Basalt mid-kill.
    $l = @(Get-LauncherRoots)
    foreach ($p in $l) {
        CLog "killing launcher pid $($p.ProcessId) (Stop stays stopped: the loop would resurrect the tree)"
        & taskkill.exe /T /F /PID $p.ProcessId 2>$null | Out-Null
    }
    return $l.Count
}
function Start-Launcher {
    Set-BasaltDefaultOrder   # models[0] preloads: the last-active model, not whatever sat first (issues #2/#5)
    CLog "starting run-basalt.ps1 detached"
    Start-Process -FilePath $PwshExe -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File',$LauncherPs1) -WindowStyle Hidden
}
