# test-digest-page.ps1 - standalone headless probe for the daily digest page
# line (quickwins W3 #26, 2026-12-28). The REAL web\index.html runs in a REAL
# WebView2 window (the test-voice-overlay-window pattern: throwaway UDF, the
# Task-chain via a DoEvents pump, ExecuteScriptAsync polled - the result never
# awaits promises, the page is stateless and the mock renders synchronously):
#   A) ?mock=1 renders the composed digest line under the daily row (the
#      mock block carries the same fields the worker composes);
#   B) ?mock=1&digest=pending renders the PENDING line (the null-until-first-
#      composition contract - never throws);
#   C) ?mock=1&digest=nulls renders '-' per null field (the null tolerance);
#   D) the daily row itself is untouched (regression: the digest line sits
#      UNDER it, it does not replace it);
#   E) source/contract pins: web\CONTRACT.md documents the {type:'digest'}
#      message + the pending contract; index.html routes it; the worker
#      snapshot field + the timers push + the status projection are wired.
# Run:  pwsh -NoProfile -ExecutionPolicy Bypass -STA -File <repo>\test-digest-page.ps1
# Exit: 0 = all green, 1 = at least one failure.
$ErrorActionPreference = 'Stop'

# WinForms + WebView2 want an STA thread; relaunch without -STA correctly.
$pwsh7 = 'C:\Program Files\PowerShell\7\pwsh.exe'
if (-not (Test-Path $pwsh7)) { $pwsh7 = (Get-Command pwsh -ErrorAction SilentlyContinue).Source }
if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne [System.Threading.ApartmentState]::STA) {
    Start-Process -FilePath $pwsh7 -NoNewWindow -Wait -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-STA','-File',$PSCommandPath)
    exit $LASTEXITCODE
}
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# CI-portable: prefer this script's own repo root; fall back to the fixed path.
$Repo = $PSScriptRoot
if (-not (Test-Path (Join-Path $Repo 'modules\worker.ps1'))) {
    # three-step root resolution: own directory -> parent (tests\) -> production path
    $parent = Split-Path $PSScriptRoot -Parent
    if ($parent -and (Test-Path (Join-Path $parent 'modules\worker.ps1'))) { $Repo = $parent }
    elseif (Test-Path 'C:\Basalt\companion\modules\worker.ps1') { $Repo = 'C:\Basalt\companion' }
}
$LibDir = Join-Path $Repo 'lib\webview2'
if (($env:PATH -split ';') -notcontains $LibDir) { $env:PATH = "$LibDir;$env:PATH" }
Add-Type -Path (Join-Path $LibDir 'Microsoft.Web.WebView2.Core.dll')
Add-Type -Path (Join-Path $LibDir 'Microsoft.Web.WebView2.WinForms.dll')
try { [System.Windows.Forms.Application]::SetHighDpiMode([System.Windows.Forms.HighDpiMode]::PerMonitorV2) } catch { }

$script:pass = 0; $script:fail = 0
function Check($cond, [string]$name) {
    if ($cond) { $script:pass++; Write-Host "  PASS: $name" } else { $script:fail++; Write-Host "  FAIL: $name" }
}
# the DoEvents pump: the Task chain + the NavigationCompleted handler need a
# pumped message loop (the probe is standalone - nothing else shares the thread).
function Wait-Condition([scriptblock]$cond, [int]$timeoutMs) {
    $t0 = Get-Date
    while (-not (& $cond)) {
        if (((Get-Date) - $t0).TotalMilliseconds -gt $timeoutMs) { return $false }
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 40
    }
    return $true
}

# ---------- the window (throwaway UDF - the live companion's webview2-dash is untouched) ----------
$udf = Join-Path $env:TEMP "opencode\w3-page-probe-$PID"
New-Item -ItemType Directory -Path $udf -Force | Out-Null
$f = New-Object System.Windows.Forms.Form
$f.Text = 'w3 digest page probe'
$f.ClientSize = New-Object System.Drawing.Size(1100, 700)
$f.StartPosition = 'CenterScreen'
$wv = New-Object Microsoft.Web.WebView2.WinForms.WebView2
$wv.Dock = [System.Windows.Forms.DockStyle]::Fill
$f.Controls.Add($wv)
$null = $f.Handle                      # force handle creation before the browser child
$f.Show()
# NB: NO DoEvents here (isolated 2026-12-28: a one-shot pump AFTER Show forces
# the Dock=Fill WebView2 child HWND into existence before EnsureCoreWebView2Async,
# and the controller's COM initialization then faults on the ICoreWebView2Controller2
# cast - E_NOINTERFACE. The pump INSIDE Wait-Condition is what the Task chain
# needs; this premature one is not.)

$envTask = $null; $ensTask = $null; $core = $null
try {
    $envTask = [Microsoft.Web.WebView2.Core.CoreWebView2Environment]::CreateAsync($null, $udf, $null)
    if (-not (Wait-Condition { $envTask.IsCompleted } 30000)) { throw 'the WebView2 env task did not complete in 30 s' }
    if ($envTask.IsFaulted) { throw ('env task faulted: ' + $envTask.Exception) }
    $ensTask = $wv.EnsureCoreWebView2Async($envTask.Result)
    if (-not (Wait-Condition { $ensTask.IsCompleted } 30000)) { throw 'EnsureCoreWebView2Async did not complete in 30 s' }
    if ($ensTask.IsFaulted) {
        # First-attempt fault guard: a direct probe has no 200 ms state machine
        # to retry across ticks for free (the voice overlay gets that for free);
        # one immediate retry covers a transient browser-host startup fault.
        Write-Host "  first ensure attempt faulted: $($ensTask.Exception.GetBaseException().Message) - retrying once"
        $ensTask = $wv.EnsureCoreWebView2Async($null)
        if (-not (Wait-Condition { $ensTask.IsCompleted } 30000)) { throw 'the ensure retry did not complete in 30 s' }
        if ($ensTask.IsFaulted) { throw ('ensure task faulted after the retry: ' + $ensTask.Exception) }
    }
    $core = $wv.CoreWebView2
    if (-not $core) { throw 'no CoreWebView2 after ensure' }
    $script:navDone = $false
    $core.add_NavigationCompleted({ param($snd, $ev) $script:navDone = [bool]$ev.IsSuccess })

    # navigate + settle + evaluate one expression (the result is JSON-encoded -
    # decode it; ExecuteScriptAsync results are polled, never awaited).
    function Get-PageEval([string]$url, [string]$expr) {
        $script:navDone = $false
        $core.Navigate($url) | Out-Null
        $null = Wait-Condition { $script:navDone } 20000
        Start-Sleep -Milliseconds 250          # the mock render is synchronous; settle anyway
        [System.Windows.Forms.Application]::DoEvents()
        $t = $core.ExecuteScriptAsync($expr)
        $null = Wait-Condition { $t.IsCompleted } 8000
        if (-not $t.IsCompleted) { return $null }
        try { return ($t.Result | ConvertFrom-Json) } catch { return $t.Result }
    }
    $fileBase = 'file:///' + ((Join-Path $Repo 'web\index.html') -replace '\\', '/')

    # ---- A: the composed mock digest line ----
    Write-Host ''
    Write-Host 'Probe A: ?mock=1 renders the composed digest line'
    $txtA = [string](Get-PageEval ($fileBase + '?mock=1') 'document.getElementById("dlDigest").textContent')
    $dgA = [string](Get-PageEval ($fileBase + '?mock=1') 'window.__digest ? "set" : "null"')
    Write-Host "  rendered: $txtA"
    Check ($txtA -match 'yesterday') 'A: the digest line renders (the "yesterday" prefix)'
    Check ($txtA -match 'uptime 96\.4%') 'A: the uptime field renders from the digest'
    Check ($txtA -match 'alerts 1' -and $txtA -match 'gates 2') 'A: the alert/gate counts render'
    Check ($txtA -match [regex]::Escape('saved ' + [char]0x20AC + '54.10')) 'A: the saved EUR renders via the page eur() helper'
    Check ($dgA -eq 'set') 'A: window.__digest carries the digest object'

    # ---- B: the pending state (null until the first composition) ----
    Write-Host ''
    Write-Host 'Probe B: ?digest=pending renders the pending line'
    $txtB = [string](Get-PageEval ($fileBase + '?mock=1&digest=pending') 'document.getElementById("dlDigest").textContent')
    $dgB = [string](Get-PageEval ($fileBase + '?mock=1&digest=pending') 'window.__digest === null ? "null" : "set"')
    Write-Host "  rendered: $txtB"
    Check ($txtB -match 'digest pending') 'B: the pending line renders (never throws, never blank)'
    Check ($txtB -match 'after 00:30') 'B: the pending line names the composition cadence'
    Check ($dgB -eq 'null') 'B: window.__digest is null (the pending contract)'

    # ---- C: the null-field tolerance ('-' per field) ----
    Write-Host ''
    Write-Host 'Probe C: ?digest=nulls renders "-" per null field'
    $txtC = [string](Get-PageEval ($fileBase + '?mock=1&digest=nulls') 'document.getElementById("dlDigest").textContent')
    Write-Host "  rendered: $txtC"
    Check ($txtC -match 'yesterday') 'C: the line still renders (null fields do not suppress it)'
    Check ($txtC -match 'uptime -' -and $txtC -match 'gaps -') 'C: the null numeric fields render "-"'
    Check ($txtC -match 'alerts -' -and $txtC -match 'gates -') 'C: the null count fields render "-"'
    Check ($txtC -notmatch [regex]::Escape('saved ' + [char]0x20AC)) 'C: the null EUR field renders "-" (no euro figure)'

    # ---- D: the daily row regression ----
    Write-Host ''
    Write-Host 'Probe D: the daily row is untouched'
    $rowN = Get-PageEval ($fileBase + '?mock=1') 'document.getElementById("dlRow").childElementCount'
    Check ([int]$rowN -ge 7) "D: the daily row still renders its cells (count $rowN >= 7)"
} catch {
    Write-Host "  PROBE ERROR: $($_.Exception.Message)"
    $script:fail++
} finally {
    # disposal order (the AGENTS.md pitfall): the WebView2 CONTROL dies BEFORE
    # the form, or the exit pump throws 'invalid COM object'-class exceptions.
    try { if ($wv -and -not $wv.IsDisposed) { $wv.Dispose() } } catch { }
    try { if ($f -and -not $f.IsDisposed) { $f.Dispose() } } catch { }
    Remove-Item $udf -Recurse -Force -ErrorAction SilentlyContinue
}

# ---- E: the source/contract pins (documentation is part of the contract) ----
Write-Host ''
Write-Host 'Probe E: source + contract pins'
$contract = Get-Content (Join-Path $Repo 'web\CONTRACT.md') -Raw
# P8c (2026-12-29): the page script was extracted from index.html into
# dashboard.js - the source pins match the page as a whole (html + js).
$pageSrc  = (Get-Content (Join-Path $Repo 'web\index.html') -Raw) + "`n" +
            (Get-Content (Join-Path $Repo 'web\dashboard.js') -Raw)
$workerSrc = Get-Content (Join-Path $Repo 'modules\worker.ps1') -Raw
$timersSrc = Get-Content (Join-Path $Repo 'modules\timers.ps1') -Raw
$statusSrc = Get-Content (Join-Path $Repo 'modules\status.ps1') -Raw
Check ($contract.Contains('"type": "digest"')) 'E: CONTRACT.md documents the digest message shape'
Check ($contract.Contains('null until the first composition')) 'E: CONTRACT.md carries the pending contract'
Check ($pageSrc.Contains("s.type==='digest'")) 'E: the page routes the digest message type'
Check ($pageSrc.Contains('function renderDigest')) 'E: the page carries renderDigest'
Check ($workerSrc.Contains('digest = $script:digest')) 'E: the worker snapshot carries the digest field'
Check ($timersSrc.Contains('Push-Wv2Digest')) 'E: the timers module posts the digest message'
Check ($statusSrc.Contains('$script:digest = $snap.digest')) 'E: status.ps1 projects the digest field'
Check ($statusSrc.Contains('digest.daily') -or $workerSrc.Contains('digest.daily')) 'E: the digest.daily event is wired'

Write-Host ''
Write-Host "RESULT: $($script:pass) passed, $($script:fail) failed"
if ($script:fail -gt 0) { exit 1 } else { exit 0 }