# verify-companion-binder.ps1 - headless STA harness for the pwsh dynamic-binder
# regression class (M11, 2026-12-13 MoSCoW wave 1). Pins the workaround patterns that
# production code depends on INSIDE COMPILED WinForms event handlers - the context where
# the pwsh 7.6/.NET 10 PSEnumerableBinder.MaybeDebase bug bites (see AGENTS.md pitfalls;
# it threw "Argument types do not match" 20x on the wv2 push path before the fix):
#   (hard) foreach ($x in $list) and foreach ($x in $list.ToArray()) over List[T]
#   (hard) [DateTimeOffset]::FromUnixTimeSeconds (worker.ps1 precomputes tsE for this)
#   (hard) quoted New-Object 'System.Collections.Concurrent.ConcurrentDictionary[string,object]'
#   (hard) compound -match: $Matches holds only the RIGHT operand's groups
#   (hard) the production-shaped sample projection (List[PSCustomObject] -> hashtable
#          array, the dashboard-wv2 Get-Wv2State pattern that shipped broken once)
#   (soft) @($list) over List[T] - currently THROWS; if a pwsh update ever fixes it the
#          harness says so instead of failing (the workarounds stay valid either way)
#   (soft) [DateTimeOffset]::new(...) inside a handler - documented as context-dependent;
#          noted only, never a failure.
# The handler runs under Button.PerformClick(): the compiled PS-delegate path a real
# tray/timer handler takes, without needing a message loop.
# Run:  pwsh -NoProfile -STA -File <repo>\verify-companion-binder.ps1
# Exit: 0 = all green, 1 = at least one failure.
$ErrorActionPreference = 'Stop'

# WinForms wants an STA thread; if launched without -STA, relaunch ourselves correctly.
$pwsh7 = 'C:\Program Files\PowerShell\7\pwsh.exe'
if (-not (Test-Path $pwsh7)) { $pwsh7 = (Get-Command pwsh -ErrorAction SilentlyContinue).Source }
if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne [System.Threading.ApartmentState]::STA) {
    Start-Process -FilePath $pwsh7 -NoNewWindow -Wait -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-STA','-File',$PSCommandPath)
    exit $LASTEXITCODE
}

Add-Type -AssemblyName System.Windows.Forms
Write-Host "pwsh: $($PSVersionTable.PSVersion) / .NET $([System.Environment]::Version)"

# ---------- the compiled-handler probe ----------
$script:probe = @{
    result = @{}
    list   = (New-Object 'System.Collections.Generic.List[object]')
}
foreach ($i in 1..3) {
    $script:probe.list.Add([PSCustomObject]@{ tsE = $i; decode = $(if ($i -eq 2) { $null } else { 400.0 + $i }) })
}
$btn = New-Object System.Windows.Forms.Button
$btn.Add_Click({
    $r = $script:probe.result
    $list = $script:probe.list
    $r.ran = $true
    # (soft) @($list) - the regression itself
    try { $x = @($list); $r.atThrows = $false; $r.atN = @($x).Count }
    catch { $r.atThrows = $true; $r.atErr = $_.Exception.Message }
    # (hard) enumeration workarounds
    try { $n = 0; foreach ($y in $list) { $n++ }; $r.foreachN = $n } catch { $r.foreachN = -1 }
    try { $n = 0; foreach ($y in $list.ToArray()) { $n++ }; $r.toArrayN = $n } catch { $r.toArrayN = -1 }
    # (hard) epoch conversion inside the handler (the production FromUnixTimeSeconds pattern)
    try { $r.fromUnix = [DateTimeOffset]::FromUnixTimeSeconds(1765584600).ToUnixTimeSeconds() } catch { $r.fromUnix = -1 }
    # (soft) ::new constructor inside the handler
    try { $r.newCtor = [DateTimeOffset]::new([datetime]'2026-01-01T00:00:00').ToUnixTimeSeconds() } catch { $r.newCtor = -1 }
    # (hard) quoted generic New-Object
    try {
        $d = New-Object 'System.Collections.Concurrent.ConcurrentDictionary[string,object]'
        $d['k'] = 42; $r.concDict = [int]$d['k']
    } catch { $r.concDict = -1 }
    # (hard) the production-shaped projection: List[PSCustomObject] -> hashtable array
    # (the Get-Wv2State samples pattern; one decode is $null on purpose - null passthrough)
    try {
        $proj = foreach ($y in $list.ToArray()) {
            @{ ts = [long]$y.tsE; decode = $y.decode }
        }
        $r.projN = @($proj).Count
        $r.projOk = ($proj[0].ts -eq 1 -and ($null -eq $proj[1].decode) -and $proj[2].ts -eq 3)
    } catch { $r.projN = -1; $r.projErr = $_.Exception.Message }
})
$btn.PerformClick()

# ---------- (hard) compound -match semantics (scope-independent pitfall) ----------
$rightGroup = $null
if ('basalt gap: warning: slot=1 cause=cpu_offload' -match 'cause=(\S+)' -and 'gap_ms=81.5' -match 'gap_ms=([\d.]+)') {
    $rightGroup = $Matches[1]
}

# ---------- checks ----------
$script:pass = 0; $script:fail = 0
function Check([bool]$cond, [string]$name) {
    if ($cond) { $script:pass++; Write-Host "  PASS: $name" }
    else       { $script:fail++; Write-Host "  FAIL: $name" }
}
$r = $script:probe.result
Check ([bool]$r.ran) 'the compiled handler ran (PerformClick raised the wired script block)'
Check ($r.foreachN -eq 3) 'foreach ($x in $list) enumerates all 3 items inside the handler'
Check ($r.toArrayN -eq 3) 'foreach ($x in $list.ToArray()) enumerates all 3 items inside the handler'
Check ($r.fromUnix -eq 1765584600) '[DateTimeOffset]::FromUnixTimeSeconds works inside the handler'
Check ($r.concDict -eq 42) 'quoted New-Object generic + set/get works inside the handler'
Check ($r.projN -eq 3 -and [bool]$r.projOk) 'production-shaped sample projection survives (3 rows, null passthrough)'
Check ($rightGroup -eq '81.5') 'compound -match: $Matches holds only the right operand (documented pitfall)'
Write-Host ''
# soft pins: current behavior of the two documented regressions (notes, never failures)
if ($null -ne $r.atThrows) {
    if ($r.atThrows) { Write-Host "  NOTE: pinned - @(`$list) over List[T] still throws '$($r.atErr)' inside compiled handlers (the production workaround stays required)" }
    else { Write-Host "  NOTE: this pwsh build handles @(`$list) in compiled handlers ($($r.atN) items) - the MaybeDebase regression is gone here; the workarounds can be revisited" }
} else { Write-Host '  NOTE: the @($list) probe did not report - handler problem?' }
if ($r.newCtor -eq -1) { Write-Host '  NOTE: [DateTimeOffset]::new(...) still throws inside compiled handlers (worker precomputes tsE - pinned)' }
else { Write-Host "  NOTE: [DateTimeOffset]::new(...) works inside compiled handlers on this build (epoch $($r.newCtor))" }

Write-Host ''
Write-Host ("RESULT: {0} passed, {1} failed" -f $script:pass, $script:fail)
exit $(if ($script:fail -eq 0) { 0 } else { 1 })