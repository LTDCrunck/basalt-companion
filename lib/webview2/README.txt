Vendored Microsoft.Web.WebView2 SDK
====================================

NuGet package id : Microsoft.Web.WebView2
Version          : 1.0.4370.26 (newest stable release on nuget.org, no prerelease suffix)
Downloaded       : 2026-12-13
Source           : https://api.nuget.org/v3-flatcontainer/microsoft.web.webview2/1.0.4370.26/microsoft.web.webview2.1.0.4370.26.nupkg

NOTE on source paths inside the package: version 1.0.4370.26 no longer ships a
lib\net6.0-windows7.0 folder; the managed assemblies are only under lib\net462
(plus a root-level WinRT .winmd). The managed DLLs were therefore taken from
lib\net462 as the only available managed TFM. They load and instantiate cleanly
under PowerShell 7.6.11 (.NET) - verified by C:\Basalt\companion\test-webview2-probe.ps1.

Files vendored (name | size in bytes | SHA256)
----------------------------------------------
Microsoft.Web.WebView2.Core.dll    |   703328 | 43319ABB99F77A74CC7E05C987E8E3DC9029BFD95BB2BBB9EEF61C4976998313
Microsoft.Web.WebView2.WinForms.dll|    38752 | AD7FA76950F997368C17E8CC83CBAA2E75F8F9B4E66AD793CED7DB82CB66CAEC
WebView2Loader.dll                 |   195424 | 37996D81F0F3A13E93549F74F722FCE25D70B00E93E4A470C34B75D7231BFD1D

Package paths they were copied from:
  lib\net462\Microsoft.Web.WebView2.Core.dll
  lib\net462\Microsoft.Web.WebView2.WinForms.dll
  runtimes\win-x64\native\WebView2Loader.dll

Edge WebView2 runtime status on this machine (checked 2026-12-13)
------------------------------------------------------------------
HKLM:\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5} -> PV = 159.0.4402.55  (runtime installed)
HKCU:\Software\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}             -> key missing
Conclusion: Edge WebView2 runtime IS installed machine-wide (Evergreen 159.0.4402.55).

Verification: pwsh -NoProfile -STA -File C:\Basalt\companion\test-webview2-probe.ps1  (exit 0 = all PASS)

hosted by modules\dashboard-wv2.ps1; classic GDI+ dashboard is the fallback.
