# basalt-companion module: WebView2 dashboard host (entry: basalt-companion.ps1)
# Tier-2 presentation (2026-12-13): the live dashboard can render as a WebView2 window
# (web\index.html - canvas charts, hover tooltips, the today-binned timeline, the daily
# sparklines). The classic GDI+ window stays the full-featured fallback: if the vendored
# SDK assemblies (lib\webview2\), the Edge WebView2 runtime, or initialization are
# missing/faulty, Show-Dashboard transparently opens the classic window instead.
#
# Mechanics:
#   - The SDK managed DLLs are vendored (MIT) under lib\webview2; WebView2Loader.dll
#     resolves via $env:PATH because DllImport probes PATH, not the assembly folder.
#   - EnsureCoreWebView2Async / CreateCoreWebView2EnvironmentWithOptions are Task-based;
#     the UI thread is STA with a message loop, so NOTHING is ever .Wait()-ed - a 200 ms
#     Forms timer walks the chain (env task -> ensure task -> host mapping -> navigate),
#     and a 30 s timeout falls back to the classic window.
#   - Data flows host -> page via PostWebMessageAsJson (full state, see web\CONTRACT.md),
#     pushed on every snapshot apply + on the page's 'refresh' command. Page -> host is
#     a tiny cmd channel (openWeb / openAnalytics / openEngineLog / openRunLog / refresh /
#     restartGateway / toggleRemote / setCloudModel / setCost - web\CONTRACT.md owns the
#     full table).
# Loaded AFTER dashboard.ps1 (fallback) and BEFORE tray.ps1 (the menu binds Show-Dashboard).

$script:wv2LibDir  = Join-Path $Dir 'lib\webview2'
$script:wv2WebDir  = Join-Path $Dir 'web'
# 2026-12-28: DEDICATED UDF. The voice overlay keeps 'BasaltCompanion\webview2';
# concurrent EnsureCoreWebView2Async calls on one shared UDF could fail
# (0x8007139F) - which is how the voice window probe used to need the live
# dashboard's browser children killed as a workaround. Separate profiles = no
# coupling; the dashboard's localStorage is empty anyway (the page is stateless).
$script:wv2Udf     = Join-Path $env:LOCALAPPDATA 'BasaltCompanion\webview2-dash'
$script:wv2AsmOk   = $null          # $null = not probed yet; $true/$false = cached verdict
$script:wv2Runtime = $null          # installed runtime version once found
$script:wv2Disabled = $false        # missing bits or init failure -> classic only this session
$script:wv2Win = $null; $script:wv2Ctrl = $null
$script:wv2Ready = $false
$script:wv2Wired = $false
$script:wv2PageAlive = $false   # per window generation: has a page cmd arrived since creation?
$script:wv2PushSeq = 0
$script:wv2KvCache = $null; $script:wv2KvAt = [datetime]::MinValue

function Test-Wv2Runtime {
    # The Edge WebView2 runtime ships preinstalled on current Windows 11; probe the
    # standard EdgeUpdate client keys (HKLM both hives + HKCU). pv of 0.0.0.0 = absent.
    foreach ($k in @(
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}',
        'HKLM:\SOFTWARE\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}',
        'HKCU:\Software\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}')) {
        try {
            $pv = (Get-ItemProperty -Path $k -ErrorAction Stop).pv
            if ($pv -and [string]$pv -ne '0.0.0.0') { return [string]$pv }
        } catch {}
    }
    return $null
}
function Ensure-Wv2Assemblies {
    if ($null -ne $script:wv2AsmOk) { return $script:wv2AsmOk }
    $script:wv2AsmOk = $false
    $core = Join-Path $script:wv2LibDir 'Microsoft.Web.WebView2.Core.dll'
    $wf   = Join-Path $script:wv2LibDir 'Microsoft.Web.WebView2.WinForms.dll'
    if (-not ((Test-Path $core) -and (Test-Path $wf))) { CLog 'wv2: vendored SDK missing (lib\webview2) - classic dashboard only'; return $false }
    try {
        if (($env:PATH -split ';') -notcontains $script:wv2LibDir) { $env:PATH = "$($script:wv2LibDir);$env:PATH" }
        Add-Type -Path $core
        Add-Type -Path $wf
        $script:wv2AsmOk = $true
        CLog 'wv2: SDK assemblies loaded'
        return $true
    } catch { CLog "wv2: assembly load failed: $($_.Exception.Message) - classic dashboard only"; return $false }
}
function Test-Wv2Available {
    if ($script:wv2Disabled) { return $false }
    if (-not (Ensure-Wv2Assemblies)) { $script:wv2Disabled = $true; return $false }
    if (-not $script:wv2Runtime) { $script:wv2Runtime = Test-Wv2Runtime }
    if (-not $script:wv2Runtime) { CLog 'wv2: no Edge WebView2 runtime - classic dashboard only'; $script:wv2Disabled = $true; return $false }
    if (-not (Test-Path (Join-Path $script:wv2WebDir 'index.html'))) { CLog 'wv2: web\index.html missing - classic dashboard only'; $script:wv2Disabled = $true; return $false }
    return $true
}

# ---------- dispatcher (tray left-click + both menu entries) ----------
function Show-Dashboard {
    if (Test-Wv2Available) {
        try { Show-Wv2Dashboard; return } catch {
            CLog "wv2 show failed: $($_.Exception.Message) | stack: $($_.ScriptStackTrace) - falling back to classic"
            Fail-Wv2 -quiet $true
        }
    }
    Show-ClassicDashboard
}

function Show-Wv2Dashboard {
    if ($script:wv2Win -and $script:wv2Win -is [System.Windows.Forms.Form]) {
        if ($script:wv2Win.IsDisposed) {
            $script:wv2Win = $null; $script:wv2Ctrl = $null; $script:wv2Ready = $false; $script:wv2Wired = $false
        } elseif (-not $script:wv2PageAlive) {
            # 2026-12-28 ghost-window fix: the form can outlive its WebView2 browser
            # children (e.g. a harness killing them to free a UDF lock, or a crash of
            # the renderer process). No page cmd has arrived for THIS window
            # generation -> the renderer is dead and the form would re-show as an
            # empty husk. Dispose the husk (Dispose bypasses the FormClosing
            # hide-cancel) and rebuild a fresh window below.
            CLog 'wv2: re-show hit a window with no live renderer - rebuilding'
            try { if ($script:wv2Ctrl -and -not $script:wv2Ctrl.IsDisposed) { $script:wv2Ctrl.Dispose() } } catch {}
            try { if (-not $script:wv2Win.IsDisposed) { $script:wv2Win.Dispose() } } catch {}
            $script:wv2Win = $null; $script:wv2Ctrl = $null; $script:wv2Ready = $false; $script:wv2Wired = $false
        } else {
            if (-not $script:wv2Win.Visible) { $script:wv2Win.Show(); Fix-Visibility $script:wv2Win }
            $script:wv2Win.Activate()
            Push-Wv2State
            return
        }
    }
    try {
        if (-not (Test-Path $script:wv2Udf)) { New-Item -ItemType Directory -Path $script:wv2Udf -Force | Out-Null }
        $f = New-Object System.Windows.Forms.Form
        $f.Text = 'Basalt companion - live'
        Set-BasaltFormIcon $f
        $f.BackColor = $Col.bg
        $f.ClientSize = New-Object System.Drawing.Size(1100, 680)
        $f.StartPosition = 'CenterScreen'
        $f.MinimumSize = New-Object System.Drawing.Size(430, 400)
        # final feature: remember size+place across restarts (state.json dashboardGeom)
        Restore-DashboardGeom 'wv2' $f
        Register-DashboardGeomSave 'wv2' $f
        $f.Add_FormClosing({ param($s, $e) if (-not $script:reallyExit) { $e.Cancel = $true; $s.Hide() } })
        $wv = [Microsoft.Web.WebView2.WinForms.WebView2]::new()
        $wv.Dock = [System.Windows.Forms.DockStyle]::Fill
        $f.Controls.Add($wv)
        $script:wv2Win = $f; $script:wv2Ctrl = $wv
        $script:wv2Ready = $false; $script:wv2Wired = $false; $script:wv2PageAlive = $false
        $script:wv2EnvTask = $null; $script:wv2EnsuredTask = $null; $script:wv2InitStarted = $null
        $f.Show(); $f.Activate()
        Fix-Visibility $f
        Kick-Wv2Init
        CLog "wv2: window shown (runtime $($script:wv2Runtime))"
    } catch {
        $script:wv2Win = $null; $script:wv2Ctrl = $null
        throw
    }
}

function Kick-Wv2Init {
    if ($script:wv2InitTimer) { return }
    $script:wv2InitStarted = Get-Date
    $script:wv2InitTimer = New-Object System.Windows.Forms.Timer
    $script:wv2InitTimer.Interval = 200
    $script:wv2InitTimer.Add_Tick({ try { Init-Wv2Step } catch { CLog "wv2 init step: $($_.Exception.Message)"; Fail-Wv2 } })
    $script:wv2InitTimer.Start()
}
function Stop-Wv2InitTimer {
    try { if ($script:wv2InitTimer) { $script:wv2InitTimer.Stop(); $script:wv2InitTimer.Dispose(); $script:wv2InitTimer = $null } } catch {}
}
function Init-Wv2Step {
    # 200 ms state machine - the STA message loop drives it; nothing blocks.
    if ((Get-Date) - $script:wv2InitStarted -gt [timespan]::FromSeconds(30)) {
        CLog 'wv2: init timed out after 30 s - falling back to classic'
        Fail-Wv2; return
    }
    if (-not $script:wv2EnvTask) {
        # .NET managed SDK: the static factory is CreateAsync (the COM name
        # CreateCoreWebView2EnvironmentWithOptions does not exist on this class).
        $script:wv2EnvTask = [Microsoft.Web.WebView2.Core.CoreWebView2Environment]::CreateAsync($null, $script:wv2Udf, $null)
        return
    }
    if ($script:wv2EnvTask.IsFaulted -or $script:wv2EnvTask.IsCanceled) { throw ('env task failed: ' + $script:wv2EnvTask.Exception) }
    if (-not $script:wv2EnvTask.IsCompleted) { return }
    if (-not $script:wv2EnsuredTask) {
        $script:wv2EnsuredTask = $script:wv2Ctrl.EnsureCoreWebView2Async($script:wv2EnvTask.Result)
        return
    }
    if ($script:wv2EnsuredTask.IsFaulted -or $script:wv2EnsuredTask.IsCanceled) { throw ('ensure task failed: ' + $script:wv2EnsuredTask.Exception) }
    if (-not $script:wv2EnsuredTask.IsCompleted) { return }
    $core = $script:wv2Ctrl.CoreWebView2
    if (-not $core) { return }
    if (-not $script:wv2Wired) {
        $script:wv2Wired = $true
        $core.add_WebMessageReceived({ param($snd, $ev) try { Handle-Wv2Message $ev } catch { Log-Throttled 'wv2 msg' $_.Exception.Message } })
        $core.add_NavigationCompleted({
            param($snd, $ev)
            try {
                if ($ev.IsSuccess) { $script:wv2Ready = $true; CLog 'wv2: dashboard page loaded'; Push-Wv2State }
                else { throw "navigation failed: $($ev.WebErrorStatus)" }
            } catch { CLog "wv2: $($_.Exception.Message) - falling back to classic"; Fail-Wv2 }
        })
        $core.add_NewWindowRequested({ param($snd, $ev) $ev.Handled = $true })   # no popups
        # Static files only, no host filesystem exposure: the page can only load its own
        # folder via app.basalt.local. Access kind must be Allow - Deny blocks navigation.
        $core.SetVirtualHostNameToFolderMapping('app.basalt.local', $script:wv2WebDir, [Microsoft.Web.WebView2.Core.CoreWebView2HostResourceAccessKind]::Allow)
        $core.Navigate('https://app.basalt.local/index.html') | Out-Null
    }
    Stop-Wv2InitTimer
}
function Fail-Wv2([switch]$quiet) {
    # Mark the session classic-only, tear the half-built window down, open the fallback.
    $script:wv2Disabled = $true
    Stop-Wv2InitTimer
    # Dispose, not Close: FormClosing cancels Close into a Hide, which would leave
    # the half-built window around as a visible empty ghost (the 2026-12-28
    # empty-dashboard bug). Dispose tears the husk down for real.
    try { if ($script:wv2Ctrl -and -not $script:wv2Ctrl.IsDisposed) { $script:wv2Ctrl.Dispose() } } catch {}
    try { if ($script:wv2Win -and -not $script:wv2Win.IsDisposed) { $script:wv2Win.Dispose() } } catch {}
    $script:wv2Win = $null; $script:wv2Ctrl = $null; $script:wv2Ready = $false; $script:wv2Wired = $false
    try { if (-not $quiet) { Toast 'Dashboard' 'The web dashboard could not start - opened the classic dashboard instead.' 'Warning' } } catch {}
    try { Show-ClassicDashboard } catch { CLog "classic fallback failed: $($_.Exception.Message)" }
}

# ---------- page -> host ----------
function Handle-Wv2Message($ev) {
    $msg = $null
    try { $msg = $ev.WebMessageAsJson | ConvertFrom-Json } catch { return }
    if (-not $msg -or [string]$msg.type -ne 'cmd') { return }
    # Liveness handshake: the page posts 'refresh' on load (and its refresh button
    # re-posts) - any cmd proves THIS window generation's renderer is alive, which
    # is what the re-show path above trusts.
    $script:wv2PageAlive = $true
    switch ([string]$msg.cmd) {
        'openWeb' {
            try { Start-Process 'http://127.0.0.1:8081/' } catch { Toast 'Companion' "Could not open the browser: $($_.Exception.Message)" 'Error' }
        }
        'openAnalytics' {
            try {
                if (-not (Test-Path $AnalyticsDir)) { New-Item -ItemType Directory -Path $AnalyticsDir -Force | Out-Null }
                Invoke-Item $AnalyticsDir
            } catch { Toast 'Companion' "Could not open the analytics folder: $($_.Exception.Message)" 'Error' }
        }
        'openEngineLog' {
            $p = if ($script:mode -eq 'strata') { $HoEngineLog } else { $script:engineLog }
            if ($p -and (Test-Path $p)) { Start-Process notepad.exe $p } else { Toast 'Companion' 'Engine log not found.' 'Warning' }
        }
        'openRunLog' {
            $p = Join-Path $RunLogDir ("run-$(Get-Date -Format yyyyMMdd).log")
            if (Test-Path $p) { Start-Process notepad.exe $p } else { Toast 'Basalt' 'No run-log for today yet.' 'Warning' }
        }
        'refresh' { Request-WorkerPoll; Push-Wv2State }
        # Wave A (G4): the page's "Restart gateway" button. The recipe runs in a hidden
        # runner (Start-GatewayRestart in tray.ps1) - validate -> kill -> autostart.vbs ->
        # verify - so the STA thread never blocks; one corr GUID through the events.
        'restartGateway' { try { Start-GatewayRestart 'web' } catch { Toast 'Gateway' "Could not start the gateway restart: $($_.Exception.Message)" 'Error' } }
        # Wave B (S4): the page's "turn remote on/off" button - the SAME toggle as the
        # tray item (Set-GatewayWanted in tray.ps1): intent flag + Ctl mirror + marker
        # file, then kill caddy / start it via autostart.vbs.
        'toggleRemote' {
            try {
                $cur = if ($null -ne $script:GatewayWanted) { [bool]$script:GatewayWanted } else { $true }
                Set-GatewayWanted (-not $cur) 'web'
            } catch { Toast 'Gateway' "Could not toggle remote access: $($_.Exception.Message)" 'Error' }
        }
        # 2026-12-29: the page's MEMORY panel toggle - the SAME op as the tray
        # Server-group item (Start-Suspend/Resume-Suspend in suspend.ps1):
        # record + stop engine/voice + reclaim their RAM/VRAM, or restore the
        # recorded last state. The op toasts its own outcome; the push below
        # refreshes the panel's chip/label immediately.
        'toggleSuspend' {
            try {
                if (Test-SuspendActive) { Resume-Suspend 'web' } else { Start-Suspend 'web' }
                Push-Wv2State
            } catch { Toast 'Companion' "Could not toggle suspend: $($_.Exception.Message)" 'Error' }
        }
        # Cost comparison (2026-12-16): the page's model selector + the assumption
        # knobs. Both write state.json's costCompare block (the single source of
        # truth), log one cost.changed event, and push fresh state immediately.
        # Get-CostSettings re-validates every value on read, so a bad write degrades
        # to the default rather than breaking the panel.
        'setCloudModel' {
            try {
                $id = if ($msg.PSObject.Properties['model']) { [string]$msg.model } else { '' }
                $m = Get-CostModelById $id
                if (-not $m) { return }
                if (-not $script:state.PSObject.Properties['costCompare']) {
                    $script:state | Add-Member -NotePropertyName 'costCompare' -NotePropertyValue ([PSCustomObject]@{ selectedModel = ''; kwhRateEur = 0.34; fxUsdEur = 0.85; dailyTokensM = 20.0 }) -Force
                }
                $script:state.costCompare.selectedModel = $id
                Save-State
                Write-Event 'ui' 'cost.changed' @{ selectedModel = $id } ''
                CLog "cost: selected cloud model -> $id ($($m.name))"
                Push-Wv2State
            } catch { Toast 'Companion' "Could not set the cost model: $($_.Exception.Message)" 'Error' }
        }
        'setCost' {
            try {
                if (-not $script:state.PSObject.Properties['costCompare']) {
                    $script:state | Add-Member -NotePropertyName 'costCompare' -NotePropertyValue ([PSCustomObject]@{ selectedModel = ''; kwhRateEur = 0.34; fxUsdEur = 0.85; dailyTokensM = 20.0 }) -Force
                }
                # Each knob: numeric + in-range wins (the same bounds Get-CostSettings
                # enforces on read); anything else is ignored. One event per change batch.
                $changed = @{}
                $bounds = @{ kwhRateEur = @(0.01, 5.0); fxUsdEur = @(0.01, 3.0); dailyTokensM = @(0.01, 5000.0) }
                foreach ($name in @('kwhRateEur', 'fxUsdEur', 'dailyTokensM')) {
                    if (-not $msg.PSObject.Properties[$name] -or $null -eq $msg.$name) { continue }
                    $v = $null
                    try { $v = [double]$msg.$name } catch { continue }
                    $b = $bounds[$name]
                    if ($v -ge $b[0] -and $v -le $b[1]) {
                        $script:state.costCompare.$name = $v
                        $changed[$name] = $v
                    }
                }
                if ($changed.Count -gt 0) {
                    Save-State
                    Write-Event 'ui' 'cost.changed' $changed ''
                    CLog "cost: assumptions updated ($($changed.Keys -join ', '))"
                    Push-Wv2State
                }
            } catch { Toast 'Companion' "Could not update the cost assumptions: $($_.Exception.Message)" 'Error' }
        }
    }
}

# ---------- host -> page ----------
function Get-Wv2State {
    $s = $script:status
    $down = -not ($script:statusOk -and $s)
    # decode rate mirrors the head/tray exactly
    $dec = $null
    if (-not $down) {
        if ($script:mode -eq 'strata') {
            if ($s.last_timings -and $s.last_timings.predicted_per_second) { $dec = $s.last_timings.predicted_per_second }
            elseif ($script:lastDone -and $script:lastDone.tg) { $dec = $script:lastDone.tg }
        } else {
            if ($script:liveRate) { $dec = $script:liveRate }
            elseif ($s.last_timings) { $dec = $s.last_timings.predicted_per_second }
        }
    }
    $pre = $null; $acc = $null; $hit = $null
    if (-not $down) {
        if ($s.last_timings -and $s.last_timings.prompt_per_second) { $pre = $s.last_timings.prompt_per_second }
        if ($s.last_timings -and $s.last_timings.draft_n -gt 0) { $acc = 100.0 * [double]$s.last_timings.draft_n_accepted / [double]$s.last_timings.draft_n }
        if ($script:lastDone -and $null -ne $script:lastDone.acc) { $acc = $script:lastDone.acc }
        if ($script:lastDone -and $null -ne $script:lastDone.hit) { $hit = $script:lastDone.hit }
        if ($null -eq $hit -and $script:mode -eq 'strata' -and $null -ne $script:expertHit) { $hit = $script:expertHit }
    }
    # KV chip (30 s cache - Get-KvInfo reads config files)
    if ((Get-Date) -gt $script:wv2KvAt.AddSeconds(30) -or -not $script:wv2KvCache) {
        try { $script:wv2KvCache = Get-KvInfo } catch { $script:wv2KvCache = $null }
        $script:wv2KvAt = Get-Date
    }
    $kv = $null
    if ($script:wv2KvCache) { $k = $script:wv2KvCache; $kv = @{ backend = $k.backend; modelLabel = $k.modelLabel; kv = $k.kv; ctx = $k.ctx; resident = $k.resident } }

    # Samples carry tsE (worker-precomputed unix seconds - see worker.ps1 Add-Sample);
    # the raw event epoch arrays were stashed verbatim by Update-FromSnapshot. NO
    # ::new / DateTime conversions here: this function runs inside compiled event and
    # timer handlers where the constructor binder throws "Argument types do not match".
    # NB: .ToArray() - do NOT wrap the List in @(): pwsh 7.6 on .NET 10 has a dynamic-binder
    # regression (PSEnumerableBinder.MaybeDebase -> Expression.Condition) that throws
    # "Argument types do not match" for @($someList). Arrays/snapshots wrap fine.
    $samples = foreach ($x in $script:samples.ToArray()) {
        $tsE = if ($x.PSObject.Properties['tsE']) { [long]$x.tsE } else { continue }
        @{
            ts        = $tsE
            decode    = $x.decode
            prefill   = $x.prefill
            acc       = $x.acc
            hit       = $x.hit
            ram       = $x.ram
            ramTotal  = $x.ramTotal
            vram      = $x.vram
            vramTotal = $x.vramTotal
            gpu       = $x.gpu
        }
    }

    $opInfo = $null
    if ($script:op) {
        $opInfo = @{
            kind      = [string]$script:op
            direction = [string]$script:hoDirection
            lastLine  = $(if ($script:op -eq 'handoff') { [string](Get-HoLastLine) } else { '' })
            phase     = $(if ($script:op -eq 'handoff') { [string](Get-HoPhase) } else { '' })   # M8: milestone/progress phase
            sinceAgo  = ('{0:0.0} min' -f (((Get-Date) - $script:opT0).TotalMinutes))
        }
        # Wave B S6: the remote/local in-flight split for the op banner. GC's worker
        # publishes gatewayAccess.remoteInFlight when the engine's in_flight can be
        # split by origin; otherwise the page falls back to the TOTAL + remoteToday
        # context (Get-HoRemoteSplitTxt in handoff-ui.ps1 is the same rule for the
        # classic surfaces). Absent entirely until the worker's first probe.
        if ($script:op -eq 'handoff') {
            $rsTotal = $null
            try {
                if ($script:statusOk -and $script:status -and $script:status.activity -and $script:status.activity.PSObject.Properties['in_flight']) { $rsTotal = [int]$script:status.activity.in_flight }
            } catch { }
            $rsRemote = Get-OptInt (Get-SnapField $script:gatewayAccess 'remoteInFlight')
            $rsToday = Get-OptInt (Get-SnapField $script:gatewayAccess 'remoteToday')
            if ($null -ne $rsTotal -or $null -ne $rsRemote -or $null -ne $rsToday) {
                $opInfo.remoteSplit = @{ total = $rsTotal; remote = $rsRemote; remoteToday = $rsToday }
            }
        }
    }

    $machineMem = $null
    if (-not $down -and $s.machine -and $s.machine.ram -and $s.machine.gpu) {
        $machineMem = @{
            ramUsed  = [math]::Round([double]$s.machine.ram.used_gib, 2)
            ramTotal = $(if ($s.machine.ram.PSObject.Properties['total_gib']) { [double]$s.machine.ram.total_gib } else { $null })
            vramUsed = [math]::Round([double]$s.machine.gpu.used_mib / 1024.0, 2)
            vramTotal = $(if ($s.machine.gpu.PSObject.Properties['total_mib']) { [double]$s.machine.gpu.total_mib / 1024.0 } else { $null })
            gpuPct   = $s.machine.gpu.util_pct
        }
    } elseif ($script:memFb) {
        $fb = $script:memFb
        $machineMem = @{ ramUsed = [math]::Round($fb.ramUsed, 2); ramTotal = $fb.ramTotal; vramUsed = [math]::Round($fb.vramGiB, 2); vramTotal = $fb.vramTotalGiB; gpuPct = $fb.gpuPct }
    }

    # M10 (2026-12-13 wave 4): GPU thermal/power from the worker's nvidia-smi probe
    # (null on GPU-less hosts). The page appends "GPU 67 C / 210 W" to the meta line.
    $thermal = $null
    if ($script:thermal -and ($null -ne $script:thermal.gpuTempC -or $null -ne $script:thermal.gpuPowerW)) {
        $thermal = @{ gpuTempC = $script:thermal.gpuTempC; gpuPowerW = $script:thermal.gpuPowerW }
    }

    # Wave A (G2): the composite remote-access verdict, projected by status.ps1 from the
    # worker's slow-cadence gateway probe. $script:gatewayState is $null until the first
    # probe (the companion starts before it) and stays null when the gateway module is
    # absent - the page renders PENDING either way (web\CONTRACT.md). Property access on
    # a hashtable tolerates missing keys; each component may legitimately be null.
    $gw = $null
    if ($script:gatewayState) {
        $g = $script:gatewayState
        $gw = @{
            verdict     = $(if ($g.verdict) { [string]$g.verdict } else { $null })
            detail      = $(if ($g.detail) { [string]$g.detail } else { $null })
            caddyUp     = $(if ($null -ne $g.caddyUp) { [bool]$g.caddyUp } else { $null })
            scopeOk     = $(if ($null -ne $g.scopeOk) { [bool]$g.scopeOk } else { $null })
            tokenOk     = $(if ($null -ne $g.tokenOk) { [bool]$g.tokenOk } else { $null })
            tailscaleUp = $(if ($null -ne $g.tailscaleUp) { [bool]$g.tailscaleUp } else { $null })
            ipDrift     = $(if ($null -ne $g.ipDrift) { [bool]$g.ipDrift } else { $null })
            backendOk   = $(if ($null -ne $g.backendOk) { [bool]$g.backendOk } else { $null })
            ip          = $(if ($g.ip) { [string]$g.ip } else { $null })
            port        = $(if ($null -ne $g.port) { [int]$g.port } else { $null })
            # Since 2026-12-29 the production Caddyfile binds {$BASALT_TAILNET_IP}
            # (the config pins the PORT only): ip may be null while the gateway is
            # healthy - the page falls back to this (the machine's live tailscale IP).
            liveIp      = $(if ($g.liveIp) { [string]$g.liveIp } else { $null })
        }
    }

    # Wave B (S1+S2): the remote-access analytics + tailnet peers, projected by
    # status.ps1 from the worker's snapshot. Same null-until-first-probe contract as
    # 'gateway' above; every field may individually be null - the page renders '-'.
    # Get-SnapField/Get-OptInt (handoff-ui.ps1) are the one tolerant field pattern.
    $ga = $null
    if ($script:gatewayAccess) {
        $gao = $script:gatewayAccess
        $rt = Get-OptInt (Get-SnapField $gao 'remoteToday')
        $lt = Get-OptInt (Get-SnapField $gao 'localToday')
        $u4 = Get-OptInt (Get-SnapField $gao 'unauth401')
        $lra = Get-SnapField $gao 'lastRemoteAgo'
        $rif = Get-OptInt (Get-SnapField $gao 'remoteInFlight')
        $ga = @{
            remoteToday    = $rt
            localToday     = $lt
            unauth401      = $u4
            lastRemoteAgo  = $(if ($lra) { [string]$lra } else { $null })
            remoteInFlight = $rif
        }
    }
    $gpeers = $null
    if ($script:gatewayPeers) {
        $plist = New-Object System.Collections.Generic.List[object]
        foreach ($p in $script:gatewayPeers) {
            if (-not $p) { continue }
            $plist.Add(@{
                dnsName  = $(if (Get-SnapField $p 'dnsName') { [string](Get-SnapField $p 'dnsName') } else { $null })
                online   = $(if ($null -ne (Get-SnapField $p 'online')) { [bool](Get-SnapField $p 'online') } else { $null })
                lastSeen = $(if (Get-SnapField $p 'lastSeen') { [string](Get-SnapField $p 'lastSeen') } else { $null })
            })
        }
        # NB: ToArray, NOT @() - the MaybeDebase binder regression (AGENTS.md
        # Pitfalls) bites @($list) inside the compiled poll-tick handler.
        $gpeers = $plist.ToArray()
    }

    $act = $null
    if (-not $down -and $s.activity) {
        $srv = $null; $q = $null; $fl = $null
        if ($s.concurrency) {
            if ($s.concurrency.PSObject.Properties['serving']) { $srv = [int]$s.concurrency.serving }
            if ($s.concurrency.PSObject.Properties['queued'])  { $q  = [int]$s.concurrency.queued }
        }
        if ($s.activity.PSObject.Properties['in_flight']) { $fl = [int]$s.activity.in_flight }
        $act = @{
            requests      = $(if ($s.activity.PSObject.Properties['requests']) { [int]$s.activity.requests } else { $null })
            serving       = $srv
            queued        = $q
            inFlight      = $fl
            lastRequestAgo = $(if ($s.activity.PSObject.Properties['last_request_at'] -and $s.activity.last_request_at) { Format-Ago $s.activity.last_request_at } else { 'n/a' })
        }
    }

    # Cost comparison (2026-12-16): the cloud-vs-local panel. Pure composition from
    # state.json (modules\cost.ps1 Get-CostSettings/Get-CostComparison) + the worker's
    # projected today-GPU-energy integration ($script:costPower, $null until the first
    # ~60 s cycle - the local fields then render '-' while the cloud side still works).
    # The live GPU wattage rides the existing 'thermal' field; nothing here does I/O.
    $cost = $null
    $costSet = $null
    try {
        $costSet = Get-CostSettings $script:state
        $cost = Get-CostComparison $costSet $script:costPower
        if ($script:thermal -and $null -ne $script:thermal.gpuPowerW) { $cost.currentGpuW = [double]$script:thermal.gpuPowerW }
    } catch { Log-Throttled 'wv2 cost' $_.Exception.Message }

    # Daily row, per-day spend/save (2026-12-16 user follow-up): the worker's raw
    # daily aggregates (date/gaps/decodeAvg/energyWh/tokOutM) become the full per-day
    # money rows via the PURE Get-DailyCostRows against the selected hosted model.
    # Falls back to the raw rows when the composition fails (the page renders '-' per
    # field - never throws). $costSet is shared with the headline comparison above.
    $dailyOut = $null
    try {
        if ($script:dailyAgg -and @($script:dailyAgg).Count -gt 0) {
            $dailyOut = Get-DailyCostRows $script:dailyAgg $null $costSet
        }
    } catch { Log-Throttled 'wv2 daily cost' $_.Exception.Message }

    # Suspend/resume (2026-12-29): the normalized suspend block (modules\
    # suspend.ps1 Get-SuspendInfo - garbage degrades to the v6 defaults, the
    # cost.ps1 pattern). ALWAYS a hashtable - the page renders the
    # ACTIVE/SUSPENDED chip from it and never needs a null check.
    $sus = @{ active = $false; at = $null; mode = ''; engineWasUp = $false; voiceWasUp = $false; overlayWasVisible = $false; reclaimedGiB = $null }
    try {
        $si = Get-SuspendInfo
        $sus = @{
            active            = [bool]$si.active
            at                = $(if ($si.at) { [string]$si.at } else { $null })
            mode              = [string]$si.mode
            engineWasUp       = [bool]$si.engineWasUp
            voiceWasUp        = [bool]$si.voiceWasUp
            overlayWasVisible = [bool]$si.overlayWasVisible
            reclaimedGiB      = $(if ($null -ne $si.reclaimedGiB) { [double]$si.reclaimedGiB } else { $null })
        }
    } catch { Log-Throttled 'wv2 suspend' $_.Exception.Message }

    $state = @{
        type = 'state'
        seq  = [int]($script:wv2PushSeq + 1)
        ts   = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        health    = [string]$script:health
        healthWhy = [string]$script:healthWhy
        mode      = [string]$script:mode
        backend   = $(if ($script:mode -eq 'strata') { 'Strata' } else { 'Basalt' })
        engine    = $(if ($down) { $null } elseif ($s.PSObject.Properties['engine']) { [string]$s.engine } else { $null })
        model     = $(if ($down) { $null } else { [string]$s.model })
        loaded    = $(if ($down) { $false } else { [bool]$s.loaded })
        loading   = $(if ($down) { $false } else { [bool]$s.loading })
        op        = [bool]$script:op
        opInfo    = $opInfo
        rates     = @{ decode = $dec; prefill = $pre; acc = $acc; hit = $hit; expertHit = $script:expertHit }
        mem       = $machineMem
        thermal   = $thermal
        act       = $act
        counts    = @{ gapToday = [int]$script:gapToday; ramToday = [int]$script:ramToday }
        kv        = $kv
        gateway   = $gw
        # Wave B (S1/S2/S4/S5): the analytics + peers + alert + intent flag. All four
        # are null-safe: gatewayAccess/gatewayPeers/gatewayAlert are $null until the
        # worker's first probe; remoteWanted is ALWAYS a bool (the UI-side intent,
        # gateway.ps1 initialises it $true; the marker file survives restarts).
        gatewayAccess = $ga
        gatewayPeers  = $gpeers
        gatewayAlert  = $(if ($script:gatewayAlert) { [string]$script:gatewayAlert } else { $null })
        remoteWanted  = $(if ($null -ne $script:GatewayWanted) { [bool]$script:GatewayWanted } else { $true })
        # 2026-12-29: the suspend state (always a hashtable - see above).
        suspend       = $sus
        samples   = @($samples)
        gapEvents = @($script:gapEpoch)
        ramEvents = @($script:ramEpoch)
        # Daily row: the enriched per-day money rows when composed, the raw worker
        # aggregates otherwise (2026-12-16; the page renders '-' per missing field).
        daily     = $(if ($dailyOut) { $dailyOut } else { @($script:dailyAgg) })
        # Cost comparison (2026-12-16): null-safe - $null before the first successful
        # composition (the page renders its pending state and never throws).
        cost      = $cost
    }
    return $state
}
function Push-Wv2State {
    if (-not $script:wv2Ready) { return }
    if (-not $script:wv2Win -or $script:wv2Win.IsDisposed -or -not $script:wv2Win.Visible) { return }
    try {
        $core = $script:wv2Ctrl.CoreWebView2
        if (-not $core) { return }
        $state = Get-Wv2State
        $json = ConvertTo-Json $state -Depth 6 -Compress
        $script:wv2PushSeq = [int]$state.seq
        $core.PostWebMessageAsJson($json)
    } catch { Log-Throttled 'wv2 push' "$($_.Exception.Message) | stack: $($_.ScriptStackTrace)" }
}
function Close-Wv2Dashboard {
    try {
        Stop-Wv2InitTimer
        if ($script:wv2Win -and -not $script:wv2Win.IsDisposed) { $script:wv2Win.Close() }
    } catch {}
    $script:wv2Win = $null; $script:wv2Ctrl = $null; $script:wv2Ready = $false; $script:wv2Wired = $false
}
