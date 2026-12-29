# test-webview2-probe.ps1 - headless verification of the vendored Microsoft.Web.WebView2 SDK
# Run with:  pwsh -NoProfile -STA -File C:\Basalt\companion\tests\test-webview2-probe.ps1
# Exit code 0 only when every check passes.
$ErrorActionPreference = 'Stop'

$libBase       = $PSScriptRoot
if (-not (Test-Path (Join-Path $libBase 'lib\webview2'))) {
    # three-step root resolution: own directory -> parent (tests\) -> production path
    $parent = Split-Path $PSScriptRoot -Parent
    if ($parent -and (Test-Path (Join-Path $parent 'lib\webview2'))) { $libBase = $parent }
    elseif (Test-Path 'C:\Basalt\companion\lib\webview2') { $libBase = 'C:\Basalt\companion' }
}
$libDir       = Join-Path $libBase 'lib\webview2'
$nugetVersion = '1.0.4370.26'   # nuget id: Microsoft.Web.WebView2
$allPass      = $true

function Write-Pass([string]$msg) { Write-Output ("PASS: {0}" -f $msg) }
function Write-Fail([string]$msg) { $script:allPass = $false; Write-Output ("FAIL: {0}" -f $msg) }

Write-Output "WebView2 vendored-SDK probe (nuget Microsoft.Web.WebView2 $nugetVersion)"

# --- PATH: lib folder first so WebView2Loader.dll is found by bare name ---
if ("$env:PATH".Split(';')[0] -ne $libDir) { $env:PATH = "$libDir;$env:PATH" }
if ($env:PATH.Split(';')[0] -eq $libDir) { Write-Pass "PATH prepended with $libDir" }
else { Write-Fail "could not prepend $libDir to PATH" }

# --- managed assemblies (Core first) ---
try {
    Add-Type -Path (Join-Path $libDir 'Microsoft.Web.WebView2.Core.dll')
    Write-Pass 'Add-Type Microsoft.Web.WebView2.Core.dll'
} catch { Write-Fail "Add-Type Microsoft.Web.WebView2.Core.dll - $($_.Exception.Message)" }

try {
    Add-Type -Path (Join-Path $libDir 'Microsoft.Web.WebView2.WinForms.dll')
    Write-Pass 'Add-Type Microsoft.Web.WebView2.WinForms.dll'
} catch { Write-Fail "Add-Type Microsoft.Web.WebView2.WinForms.dll - $($_.Exception.Message)" }

# --- WinForms control instantiates and disposes ---
try {
    $wv = [Microsoft.Web.WebView2.WinForms.WebView2]::new()
    if ($null -ne $wv) { $wv.Dispose() }
    Write-Pass 'Microsoft.Web.WebView2.WinForms.WebView2 created and disposed'
} catch { Write-Fail "WebView2 WinForms control instantiation - $($_.Exception.Message)" }

# --- native loader loads via NativeLibrary.TryLoad ([IntPtr] out param) ---
try {
    $hLoad = [IntPtr]::Zero
    if ([System.Runtime.InteropServices.NativeLibrary]::TryLoad('WebView2Loader.dll', [ref] $hLoad)) {
        if ($hLoad -ne [IntPtr]::Zero) {
            Write-Pass 'WebView2Loader.dll loaded natively via NativeLibrary.TryLoad'
            [void][System.Runtime.InteropServices.NativeLibrary]::Free($hLoad)
        } else { Write-Fail 'WebView2Loader.dll TryLoad returned true but handle was zero' }
    } else { Write-Fail 'NativeLibrary.TryLoad(WebView2Loader.dll) returned false' }
} catch { Write-Fail "NativeLibrary.TryLoad(WebView2Loader.dll) - $($_.Exception.Message)" }

# --- Edge WebView2 runtime presence (registry client {F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}) ---
try {
    $pv = $null
    foreach ($reg in @(
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}',
        'HKCU:\Software\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}')) {
        if (Test-Path $reg) {
            $candidate = (Get-ItemProperty -Path $reg -ErrorAction SilentlyContinue).PV
            if ($candidate -and $candidate -ne '0.0.0.0') { $pv = $candidate; break }
        }
    }
    if ($pv) { Write-Pass "Edge WebView2 runtime installed (PV=$pv)" }
    else     { Write-Fail 'Edge WebView2 runtime not installed (PV missing or 0.0.0.0)' }
} catch { Write-Fail "reading Edge WebView2 runtime registry - $($_.Exception.Message)" }

if ($allPass) { Write-Output 'RESULT: ALL PASS'; exit 0 }
else          { Write-Output 'RESULT: FAILURES PRESENT'; exit 1 }
