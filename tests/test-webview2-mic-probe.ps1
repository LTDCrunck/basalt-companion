# test-webview2-mic-probe.ps1 - standalone probe: does getUserMedia (microphone)
# actually work INSIDE the vendored WebView2 runtime on this box? The floating voice
# companion overlay captures its mic from inside a WebView2 page (same pattern as the
# Voice Playroom), so this must be proven before the overlay ships.
#
# What it does: creates a hidden WebView2 window (same UDF + assembly load path as
# modules\dashboard-wv2.ps1), navigates to a data: URL whose script:
#   1. calls navigator.mediaDevices.getUserMedia({audio:true})
#   2. opens an AudioContext + ScriptProcessorNode and collects 8 mic frames
#   3. reports {ok, sampleRate, frames, peak} back via PostWebMessageAsJson
# The probe walks the Task chain on a 200 ms Forms timer (never .Wait() - the STA
# message loop drives it), exactly like Kick-Wv2Init in dashboard-wv2.ps1.
#
# Run:  pwsh -NoProfile -STA -File C:\Basalt\companion\tests\test-webview2-mic-probe.ps1
# Exit code 0 only when the mic pipeline produced audio frames.
$ErrorActionPreference = 'Stop'
$libBase = $PSScriptRoot
if (-not (Test-Path (Join-Path $libBase 'lib\webview2'))) {
    # three-step root resolution: own directory -> parent (tests\) -> production path
    $parent = Split-Path $PSScriptRoot -Parent
    if ($parent -and (Test-Path (Join-Path $parent 'lib\webview2'))) { $libBase = $parent }
    elseif (Test-Path 'C:\Basalt\companion\lib\webview2') { $libBase = 'C:\Basalt\companion' }
}
$libDir = Join-Path $libBase 'lib\webview2'
if (($env:PATH -split ';') -notcontains $libDir) { $env:PATH = "$libDir;$env:PATH" }
Add-Type -AssemblyName System.Windows.Forms
Add-Type -Path (Join-Path $libDir 'Microsoft.Web.WebView2.Core.dll')
Add-Type -Path (Join-Path $libDir 'Microsoft.Web.WebView2.WinForms.dll')

$udf = Join-Path $env:LOCALAPPDATA 'BasaltCompanion\webview2-micprobe'
if (-not (Test-Path $udf)) { New-Item -ItemType Directory -Path $udf -Force | Out-Null }

$probeJs = @'
(() => {
  const post = (o) => { try { window.chrome.webview.postMessage(o); } catch (e) { document.title = 'post failed: ' + e; } };
  try {
    if (!window.chrome || !window.chrome.webview) { post({ stage: 'loaded', ok: false, err: 'window.chrome.webview absent' }); return; }
    post({ stage: 'loaded', ok: true, hasMediaDevices: !!(navigator.mediaDevices && navigator.mediaDevices.getUserMedia) });
    if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) { post({ stage: 'nomediacdevices', ok: false, err: 'navigator.mediaDevices.getUserMedia absent' }); return; }
    let done = false;
    const finish = (ok, err, extra) => {
      if (done) return; done = true;
      post(Object.assign({ stage: 'result', ok: ok, err: err || null }, extra || {}));
    };
    // Register the timeout BEFORE the await: a hung getUserMedia promise (the
    // first version did this after the await and could never report) still
    // gets reported.
    const guard = setTimeout(() => finish(false, 'getUserMedia/frames timeout (10 s)'), 10000);
    navigator.mediaDevices.getUserMedia({ audio: true }).then((st) => {
      const ac = new (window.AudioContext || window.webkitAudioContext)();
      const resume = ac.state === 'suspended' ? ac.resume() : Promise.resolve();
      resume.then(() => {
        const src = ac.createMediaStreamSource(st);
        const proc = ac.createScriptProcessor(4096, 1, 1);
        let frames = 0, peak = 0;
        proc.onaudioprocess = (e) => {
          const d = e.inputBuffer.getChannelData(0);
          let m = 0;
          for (let i = 0; i < d.length; i++) { const v = Math.abs(d[i]); if (v > m) m = v; }
          if (m > peak) peak = m;
          if (++frames >= 8) {
            clearTimeout(guard);
            try { proc.disconnect(); src.disconnect(); } catch (_) {}
            try { st.getTracks().forEach(t => t.stop()); } catch (_) {}
            finish(true, null, { sampleRate: ac.sampleRate, frames: frames, peak: peak, ctxState: ac.state });
          }
        };
        src.connect(proc);
        proc.connect(ac.destination);
        // second guard: frames never arriving
        setTimeout(() => finish(false, 'no audio frames within 6 s of mic grant (frames=' + frames + ')'), 6000);
      }).catch((e) => { clearTimeout(guard); finish(false, 'audio context: ' + ((e && e.message) || e)); });
    }).catch((e) => {
      clearTimeout(guard);
      finish(false, 'getUserMedia rejected: ' + String((e && e.message) || e), { name: String((e && e.name) || '') });
    });
  } catch (e) {
    post({ stage: 'result', ok: false, err: String((e && e.message) || e), name: String((e && e.name) || '') });
  }
})()
'@
# NB: a plain </script> - inside a single-quoted here-string there is no HTML
# parser to confuse; the '<\/script>' trick is only for </script> appearing
# INSIDE a JS string literal (dashboard-wv2's embedded markup), and it breaks
# the JS parse here (the backslash makes it a stray operator).
$probeHtml = '<!DOCTYPE html><html><head><meta charset="utf-8"></head><body><script>' + $probeJs + '</script></body></html>'
# Served over https://app.basalt.local (the dashboard's virtual-host mapping):
# navigator.mediaDevices only exists in a SECURE CONTEXT, and a data: URL is
# NOT one in Chromium (probe finding 2026-12-15 - the data: variant reports
# mediaDevices absent). http://127.0.0.1 (the real overlay origin, served by
# the voice sidecar) IS potentially-trustworthy, so the overlay is unaffected.
$probeFile = Join-Path $udf 'probe.html'
Set-Content -Path $probeFile -Value $probeHtml -Encoding UTF8
$probeUrl = 'https://app.basalt.local/probe.html'

$result = $null
$script:probeDone = $false
$script:probeLog = @()
# NB: EVERY variable the tick handler reads or writes is $script:-qualified -
# a script block invoked as an event handler runs in a per-invocation child
# scope, so bare assignments die with the invocation (AGENTS.md Pitfalls).
$script:envTask = $null
$script:ensTask = $null
$script:wired = $false
$script:started = $false
$script:t0 = Get-Date
$f = New-Object System.Windows.Forms.Form
$f.Text = 'mic probe'
$f.ClientSize = New-Object System.Drawing.Size(320, 200)
$f.ShowInTaskbar = $false
$wv = [Microsoft.Web.WebView2.WinForms.WebView2]::new()
$wv.Dock = [System.Windows.Forms.DockStyle]::Fill
$f.Controls.Add($wv)

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 200

$timer.Add_Tick({
    try {
        if ($script:probeDone) { $timer.Stop(); return }
        if (((Get-Date) - $script:t0).TotalSeconds -gt 30) {
            $script:result = @{ ok = $false; err = 'probe timed out (30 s)'; log = $script:probeLog }
            $timer.Stop(); return
        }
        if (-not $script:envTask) {
            $script:envTask = [Microsoft.Web.WebView2.Core.CoreWebView2Environment]::CreateAsync($null, $udf, $null)
            return
        }
        if ($script:envTask.IsFaulted -or $script:envTask.IsCanceled) { throw ('env: ' + $script:envTask.Exception) }
        if (-not $script:envTask.IsCompleted) { return }
        if (-not $script:ensTask) {
            $script:probeLog += 'env ready; ensuring core'
            $script:ensTask = $wv.EnsureCoreWebView2Async($script:envTask.Result)
            return
        }
        if ($script:ensTask.IsFaulted -or $script:ensTask.IsCanceled) { throw ('ensure: ' + $script:ensTask.Exception) }
        if (-not $script:ensTask.IsCompleted) { return }
        $core = $wv.CoreWebView2
        if (-not $core) { return }
        if (-not $script:wired) {
            $script:wired = $true
            $script:probeLog += 'core ready; wiring events + navigating'
            $core.add_NavigationCompleted({
                param($snd, $ev)
                $script:probeLog += "nav completed: success=$($ev.IsSuccess) status=$($ev.WebErrorStatus) uri=$($ev.Uri)"
            })
            $core.add_WebMessageReceived({
                param($snd, $ev)
                try {
                    $m = $ev.WebMessageAsJson | ConvertFrom-Json
                    if ([string]$m.stage -eq 'loaded') {
                        $script:probeLog += "page loaded: hasMediaDevices=$($m.hasMediaDevices)"
                        return
                    }
                    $script:result = $m
                    if ([string]$m.stage -in @('result', 'nomediacdevices')) { $script:probeDone = $true }
                } catch { $script:result = @{ ok = $false; err = 'bad message: ' + $_.Exception.Message }; $script:probeDone = $true }
            })
            # WebView2 raises PermissionRequested for getUserMedia; without an
            # explicit allow the request can be denied. Handle mic + audio capture.
            $core.add_PermissionRequested({
                param($snd, $ev)
                try {
                    if ($ev.PermissionKind -in @('Microphone', 'AudioCapture', 'Camera', 'PersistentCamera')) {
                        $ev.State = [Microsoft.Web.WebView2.Core.CoreWebView2PermissionState]::Allow
                    }
                } catch {}
            })
            $core.SetVirtualHostNameToFolderMapping('app.basalt.local', $udf, [Microsoft.Web.WebView2.Core.CoreWebView2HostResourceAccessKind]::Allow)
            $core.Navigate($probeUrl) | Out-Null
            $script:started = $true
        }
        if ($script:started -and $script:probeDone) { $timer.Stop() }
    } catch {
        $script:result = @{ ok = $false; err = $_.Exception.Message }
        $script:probeDone = $true
        $timer.Stop()
    }
})

try {
    $f.Show()
    [System.Windows.Forms.Application]::DoEvents()
    $timer.Start()
    $deadline = (Get-Date).AddSeconds(35)
    while (-not $script:probeDone -and (Get-Date) -lt $deadline) {
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 50
    }
} finally {
    try { $timer.Stop(); $timer.Dispose() } catch {}
    # dispose order (voice-overlay's Close-VoiceOverlay lesson, 2026-12-15):
    # the WebView2 control's HWND must not die while its controller is live
    try { $wv.Dispose() } catch {}
    try { $f.Close() } catch {}
}

foreach ($l in $script:probeLog) { Write-Output "  probe: $l" }
if ($null -eq $result) { Write-Output 'FAIL: no probe result (loop ended)'; exit 1 }
Write-Output ("probe result: " + ($result | ConvertTo-Json -Compress))
if ($result.ok -and $result.frames -ge 8) {
    Write-Output ("PASS: getUserMedia + AudioContext + ScriptProcessorNode work inside WebView2 (sampleRate $($result.sampleRate), peak $($result.peak))")
    exit 0
} else {
    Write-Output "FAIL: mic pipeline did not produce frames (err=$($result.err) name=$($result.name))"
    exit 1
}