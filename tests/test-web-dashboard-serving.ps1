# test-web-dashboard-serving.ps1 - standalone headless probe for the web
# dashboard's PRODUCTION serving path (post-v1.1.0 polish R3, 2026-12-29).
#
# P8c moved the dashboard JS out of web\index.html into web\dashboard.js
# (<script src="dashboard.js">). tests\test-digest-page.ps1 exercises the
# page over file:///, but production (modules\dashboard-wv2.ps1) maps the
# web\ folder to https://app.basalt.local (SetVirtualHostNameToFolderMapping,
# Allow) and navigates to https://app.basalt.local/index.html. This probe
# runs the page over THAT virtual-host mapping (the test-digest-page
# WebView2 pattern: throwaway UDF, DoEvents pump, ExecuteScriptAsync polled -
# results never await promises) and asserts:
#   A) the page navigates + renders over app.basalt.local;
#   B) dashboard.js is served by the virtual host AND executed (the IIFE's
#      unconditional init sets window.__S/__digest to null - a script that
#      never ran leaves them undefined; a missing/mis-served script fails
#      loudly here - the resource-timing status backs the execution check);
#   C) no resource on the page 404s/5xxes (the default favicon request is
#      excluded - the web folder carries no favicon.ico by design).
# Gating (R3 decision): the Edge WebView2 runtime registry key (the
# test-webview2-probe pattern). Without the runtime the probe is a NOTE +
# exit 0 - a local-only check; the CI gate in verify.yml stays untouched.
# Run:  pwsh -NoProfile -STA -File tests\test-web-dashboard-serving.ps1
# Exit: 0 = green (or gated NOTE), 1 = at least one failure.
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
if (-not (Test-Path (Join-Path $Repo 'web\index.html'))) {
    $parent = Split-Path $PSScriptRoot -Parent
    if ($parent -and (Test-Path (Join-Path $parent 'web\index.html'))) { $Repo = $parent }
    elseif (Test-Path 'C:\Basalt\companion\web\index.html') { $Repo = 'C:\Basalt\companion' }
}

# --- gate: the Edge WebView2 runtime must be present (the test-webview2-probe pattern) ---
$edgeClients = @(
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}',
    'HKCU:\Software\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}')
if (-not ($edgeClients | Where-Object { Test-Path $_ })) {
    Write-Host 'NOTE: the Edge WebView2 runtime is not installed - the serving probe is skipped (local-only check).'
    exit 0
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

# ---------- the window (throwaway UDF - the live hosts' UDFs are untouched) ----------
$udf = Join-Path $env:TEMP "opencode\r3-serving-probe-$PID"
New-Item -ItemType Directory -Path $udf -Force | Out-Null
$f = New-Object System.Windows.Forms.Form
$f.Text = 'r3 serving probe'
$f.ClientSize = New-Object System.Drawing.Size(1100, 700)
$f.StartPosition = 'CenterScreen'
$wv = New-Object Microsoft.Web.WebView2.WinForms.WebView2
$wv.Dock = [System.Windows.Forms.DockStyle]::Fill
$f.Controls.Add($wv)
$null = $f.Handle                      # force handle creation before the browser child
$f.Show()

try {
    $envTask = [Microsoft.Web.WebView2.Core.CoreWebView2Environment]::CreateAsync($null, $udf, $null)
    if (-not (Wait-Condition { $envTask.IsCompleted } 30000)) { throw 'the WebView2 env task did not complete in 30 s' }
    if ($envTask.IsFaulted) { throw ('env task faulted: ' + $envTask.Exception) }
    $ensTask = $wv.EnsureCoreWebView2Async($envTask.Result)
    if (-not (Wait-Condition { $ensTask.IsCompleted } 30000)) { throw 'EnsureCoreWebView2Async did not complete in 30 s' }
    if ($ensTask.IsFaulted) { throw ('ensure task faulted: ' + $ensTask.Exception) }
    $core = $wv.CoreWebView2
    if (-not $core) { throw 'no CoreWebView2 after ensure' }

    # THE production path, verbatim from modules\dashboard-wv2.ps1: map the
    # web\ folder to app.basalt.local (Allow - Deny blocks navigation) and
    # navigate to the virtual-host URL.
    $script:navDone = $false
    $core.add_NavigationCompleted({ param($snd, $ev) $script:navDone = [bool]$ev.IsSuccess })
    $core.SetVirtualHostNameToFolderMapping('app.basalt.local', (Join-Path $Repo 'web'), [Microsoft.Web.WebView2.Core.CoreWebView2HostResourceAccessKind]::Allow)
    $core.Navigate('https://app.basalt.local/index.html') | Out-Null
    if (-not (Wait-Condition { $script:navDone } 20000)) { throw 'the virtual-host navigation did not complete in 20 s' }
    Start-Sleep -Milliseconds 400          # the page is stateless; settle anyway
    [System.Windows.Forms.Application]::DoEvents()

    function Eval-Page([string]$expr) {
        $t = $core.ExecuteScriptAsync($expr)
        if (-not (Wait-Condition { $t.IsCompleted } 8000)) { return $null }
        try {
            $v = $t.Result | ConvertFrom-Json
            # an expression whose payload is a STRING (e.g. JSON.stringify(...))
            # is JSON-encoded TWICE - decode the inner JSON one more time.
            if ($v -is [string]) { try { $v = $v | ConvertFrom-Json } catch { } }
            return $v
        } catch { return $t.Result }
    }

    Write-Host ''
    Write-Host 'Probe: the web dashboard over the production virtual-host path'
    $ready = [string](Eval-Page 'document.readyState')
    $hasEl = Eval-Page 'document.getElementById("dlDigest") !== null'
    Check ($script:navDone -and $ready -eq 'complete') "A: the page navigates + finishes loading over app.basalt.local (readyState $ready)"
    Check ([bool]$hasEl) 'A: the page markup renders (the dlDigest element exists)'

    # dashboard.js is wrapped in an IIFE - renderDigest is NOT a global (the
    # digest harness pins the SOURCE text). The unconditional init at the top
    # of the state-plumbing section is the execution signal: window.__S and
    # window.__digest are set to null; a script that never ran leaves them
    # undefined.
    $init = Eval-Page '(window.__S === null) && (window.__digest === null)'
    Check ([bool]$init) 'B: dashboard.js executed (the IIFE init ran: __S/__digest === null)'
    $res = Eval-Page 'JSON.stringify(performance.getEntriesByType("resource").map(function(e){return {n:e.name.split("/").pop(), s:(e.responseStatus === undefined ? -1 : e.responseStatus), t:e.transferSize}}))'
    $dash = $null
    if ($res) { try { $dash = @($res | Where-Object { $_.n -eq 'dashboard.js' })[0] } catch { } }
    $served = ($null -ne $dash) -and ((($dash.s -eq 200) -or ($dash.s -eq -1 -and $dash.t -gt 0)))
    Check ($served) "B: the virtual host served dashboard.js (status $($dash.s), transfer $($dash.t) bytes)"

    # the default favicon request 404s by design (the web folder carries no
    # favicon.ico) - excluded so C pins the REAL mis-served resources.
    $bad = @()
    if ($res) { $bad = @($res | Where-Object { $_.s -ge 400 -and $_.n -ne 'favicon.ico' }) }
    Check ($bad.Count -eq 0) "C: no resource 404/5xx on the page$(if ($bad.Count) { ' (' + (($bad | ForEach-Object { $_.n }) -join ', ') + ')' })"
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

Write-Host ''
Write-Host "RESULT: $($script:pass) passed, $($script:fail) failed"
if ($script:fail -gt 0) { exit 1 } else { exit 0 }
