# basalt-companion module: tray icon, toast, context menu, menu rebuild (entry: basalt-companion.ps1)
# Moved verbatim from the monolith (original lines 261-291 + 1296-1297 + 1330-1502) in the module-split refactor.
# Dot-sourced by the entry script - never run standalone.
# Visual-fidelity pass (2026-12-12): crafted multi-size tray icon, WinRT native toasts
# (with the legacy balloon as fallback), 'Companion health' menu item. Signatures kept:
# Toast(title, text, kind), Set-TrayText, Rebuild-Menu, Update-MenuLabels,
# Update-MenuDynamic; $script:icons stays @{green/yellow/red}.
#
# Audit P1 (2026-12-29): the gateway-path fallbacks in Start-GatewayRestart /
# Start-GatewayRotate / Show-TokenRotated / Set-GatewayRemote resolve from the
# single path-config source (sibling modules\paths.ps1) instead of re-declared
# literals. In production the entry script's projected constants win (the
# Wave A seam); the fallbacks only serve partial dot-sources (harnesses, older
# trees) - and they now read the same config the entry script does.
if (-not $script:CompanionPathDefaults) {
    try { $pathsMod = Join-Path $PSScriptRoot 'paths.ps1'; if (Test-Path -LiteralPath $pathsMod) { . $pathsMod } } catch { }
}
$script:TrayPathDefaults = $null
if (Get-Command Get-CompanionResolvedPaths -ErrorAction SilentlyContinue) {
    try { $script:TrayPathDefaults = Get-CompanionResolvedPaths } catch { }
}

function Set-TrayText([string]$t) {
    # NotifyIcon.Text has a hard 127-char cap - exceeding it threw the poll tick
    # while a handoff progress line was showing.
    try {
        if ($t -and $t.Length -gt 127) { $t = $t.Substring(0, 124) + '...' }
        # 2026-12-21: assign only on change - the 2 s poll tick re-set the text
        # every tick and the constant tray churn closed the open context menu
        # (the reported "right-click menu closes every few seconds").
        if ($script:tray.Text -ne $t) { $script:tray.Text = $t }
    } catch { }
}

# ---------- tray icon (fidelity pass) ----------
# A crafted geometric "basalt" mark: pointy-top hexagon with a soft status-coloured
# glow, dark crystal body, crisp status ring and a faceted inner gem. Rendered at a
# 48 px master; New-HIcon scales it down into a multi-size ICO.
function New-HexPoints([double]$cx, [double]$cy, [double]$r) {
    $pts = New-Object System.Collections.Generic.List[System.Drawing.PointF]
    for ($k = 0; $k -lt 6; $k++) {
        $ang = [math]::PI / 180.0 * (90 + 60 * $k)
        $pts.Add((New-Object System.Drawing.PointF([single]($cx + $r * [math]::Cos($ang)), [single]($cy - $r * [math]::Sin($ang)))))
    }
    return $pts.ToArray()
}
function Render-BasaltMaster([System.Drawing.Color]$c) {
    $bmp = New-Object System.Drawing.Bitmap(48, 48)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    try {
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.Clear([System.Drawing.Color]::Transparent)
        $cx = 24.0; $cy = 24.0
        $hexOuter = New-Object System.Drawing.Drawing2D.GraphicsPath
        $hexOuter.AddPolygon([System.Drawing.PointF[]]@(New-HexPoints $cx $cy 16.0))
        # soft outer glow (wide, faint stroke)
        $penGlow = New-Object System.Drawing.Pen((New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(70, $c.R, $c.G, $c.B))), 7.0)
        $penGlow.LineJoin = [System.Drawing.Drawing2D.LineJoin]::Round
        $g.DrawPath($penGlow, $hexOuter)
        $penGlow.Dispose()
        # dark crystal body
        $brushBody = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(245, 22, 24, 33))
        $g.FillPath($brushBody, $hexOuter); $brushBody.Dispose()
        # crisp status ring
        $penRing = New-Object System.Drawing.Pen((New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(240, $c.R, $c.G, $c.B))), 2.5)
        $penRing.LineJoin = [System.Drawing.Drawing2D.LineJoin]::Round
        $g.DrawPath($penRing, $hexOuter); $penRing.Dispose()
        # faceted inner gem: solid status colour + a white facet highlight
        $gem = New-Object System.Drawing.Drawing2D.GraphicsPath
        $gem.AddPolygon([System.Drawing.PointF[]]@(New-HexPoints $cx $cy 8.0))
        $brushGem = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(245, $c.R, $c.G, $c.B))
        $g.FillPath($brushGem, $gem); $brushGem.Dispose()
        $facet = New-Object System.Drawing.Drawing2D.GraphicsPath
        $facet.AddPolygon([System.Drawing.PointF[]]@(
            (New-Object System.Drawing.PointF([single]$cx, [single]($cy - 8.0))),
            (New-Object System.Drawing.PointF([single]($cx - 6.93), [single]($cy - 4.0))),
            (New-Object System.Drawing.PointF([single]$cx, [single]$cy))
        ))
        $brushFacet = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(70, 255, 255, 255))
        $g.FillPath($brushFacet, $facet); $brushFacet.Dispose()
        $facet.Dispose(); $gem.Dispose(); $hexOuter.Dispose()
    } finally { $g.Dispose() }
    return $bmp
}
function New-HIcon([System.Drawing.Color]$c) {
    # Multi-size ICO (16/24/32/48) built by hand: ICONDIR + one ICONDIRENTRY per size
    # with PNG-compressed entries - System.Drawing.Icon cannot be assembled from
    # multiple sizes directly in PowerShell. The bytes go to a temp file and load via
    # New-Object System.Drawing.Icon($path) (verified 2026-12-12: the icon data is
    # copied into the handle, the file need not stay). Any failure falls back to a
    # single sharp 32 px icon (the old GetHicon path).
    $master = Render-BasaltMaster $c
    try {
        $sizes = @(16, 24, 32, 48)
        $pngs = @{}
        foreach ($s in $sizes) {
            $scaled = New-Object System.Drawing.Bitmap($s, $s)
            $gs = [System.Drawing.Graphics]::FromImage($scaled)
            $gs.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
            $gs.DrawImage($master, 0, 0, $s, $s)
            $gs.Dispose()
            $ms = New-Object System.IO.MemoryStream
            $scaled.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
            $pngs[$s] = $ms.ToArray()
            $ms.Dispose(); $scaled.Dispose()
        }
        $headerSize = 6 + 16 * $sizes.Count
        $msIco = New-Object System.IO.MemoryStream
        $bw = New-Object System.IO.BinaryWriter($msIco)
        $bw.Write([uint16]0)               # reserved
        $bw.Write([uint16]1)               # type: icon
        $bw.Write([uint16]$sizes.Count)
        $offset = $headerSize
        foreach ($s in $sizes) {
            $bw.Write([byte]($s -band 255))        # width  (0 would mean 256)
            $bw.Write([byte]($s -band 255))        # height
            $bw.Write([byte]0)                     # colour count
            $bw.Write([byte]0)                     # reserved
            $bw.Write([uint16]1)                   # planes
            $bw.Write([uint16]32)                  # bits per pixel
            $bw.Write([uint32]$pngs[$s].Length)    # bytes in resource
            $bw.Write([uint32]$offset)             # resource offset
            $offset += $pngs[$s].Length
        }
        foreach ($s in $sizes) { $bw.Write($pngs[$s], 0, $pngs[$s].Length) }
        $bw.Flush()
        $icoBytes = $msIco.ToArray(); $msIco.Dispose()
        $tmp = Join-Path $env:TEMP ('basalt-tray-' + [guid]::NewGuid().ToString('N') + '.ico')
        [System.IO.File]::WriteAllBytes($tmp, $icoBytes)
        return New-Object System.Drawing.Icon($tmp)
    } catch {
        # fallback: single sharp 32 px icon
        try {
            $bmp32 = New-Object System.Drawing.Bitmap(32, 32)
            $g32 = [System.Drawing.Graphics]::FromImage($bmp32)
            $g32.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
            $g32.DrawImage($master, 0, 0, 32, 32)
            $g32.Dispose()
            $hicon = $bmp32.GetHicon()
            $bmp32.Dispose()
            return [System.Drawing.Icon]::FromHandle($hicon)
        } catch { return $null }
    }
    finally { $master.Dispose() }
}
$script:icons = @{ green = New-HIcon $Col.green; yellow = New-HIcon $Col.amber; red = New-HIcon $Col.red }

# ---------- toast (fidelity pass) ----------
# Delivery chain: (1) in-process WinRT projection, (2) a Windows PowerShell 5.1
# subprocess - pwsh 7 carries NO WinRT projection at all (PowerShell/PowerShell#13042)
# but 5.1 does; this is the path verified working on this machine (2026-12-12), with
# the toast text handed over via environment variables (no quoting hazards).
# (3) the legacy balloon tip on any failure. Bounded wait so the UI thread never hangs.
$script:toastWinRtInner = @'
$ErrorActionPreference = 'Stop'
try {
    try {
        Add-Type -Name Win32 -Namespace Native -MemberDefinition '[DllImport("shell32.dll")] public static extern void SetCurrentProcessExplicitAppUserModelID([MarshalAs(UnmanagedType.LPWStr)] string id);'
        [Native.Win32]::SetCurrentProcessExplicitAppUserModelID('Basalt.Companion')
    } catch {}
    [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType=WindowsRuntime] | Out-Null
    [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom, ContentType=WindowsRuntime] | Out-Null
    $t1 = [System.Security.SecurityElement]::Escape([string]$env:BASALT_TOAST_TITLE)
    $t2 = [System.Security.SecurityElement]::Escape([string]$env:BASALT_TOAST_BODY)
    $xmlText = "<toast><visual><binding template=""ToastText02""><text id=""1"">$t1</text><text id=""2"">$t2</text></binding></visual></toast>"
    $doc = New-Object Windows.Data.Xml.Dom.XmlDocument
    $doc.LoadXml($xmlText)
    $toast = New-Object Windows.UI.Notifications.ToastNotification($doc)
    [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier('Basalt Companion').Show($toast)
    exit 0
} catch {
    exit 1
}
'@
function Toast([string]$title, [string]$text, [string]$kind = 'Info') {
    CLog "TOAST [$kind] $title :: $text"
    $prefix = ''
    if ($kind -eq 'Warning') { $prefix = [string][char]0x26A0 + ' ' }      # warning sign
    elseif ($kind -eq 'Error') { $prefix = [string][char]0x2716 + ' ' }    # heavy multiplication X
    # (1) in-process WinRT (only possible on runtimes that carry the projection)
    try {
        [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType=WindowsRuntime] | Out-Null
        $tmpl = [Windows.UI.Notifications.ToastTemplateType]::ToastText02
        $xml = [Windows.UI.Notifications.ToastNotificationManager]::GetTemplateContent($tmpl)
        $texts = $xml.GetElementsByTagName('text')
        [void]$texts.Item(0).AppendChild($xml.CreateTextNode($title))
        [void]$texts.Item(1).AppendChild($xml.CreateTextNode($prefix + $text))
        $toast = New-Object Windows.UI.Notifications.ToastNotification($xml)
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier('Basalt Companion').Show($toast)
        return
    } catch { }
    # (2) WinRT through a Windows PowerShell 5.1 subprocess.
    #     2026-12-13 performance pass: FIRE-AND-FORGET. The old WaitForExit(4000) blocked
    #     the UI thread for up to 4 s on every toast (pwsh 7 has no WinRT projection at
    #     all - PowerShell/PowerShell#13042 - so path (1) always throws and path (2) is
    #     the one that runs). A successful spawn means the hidden 5.1 process carries the
    #     text; the exit code is deliberately not observed (its only old use was the
    #     balloon retry, which reintroduced the blocking wait).
    try {
        $env:BASALT_TOAST_TITLE = [string]$title
        $env:BASALT_TOAST_BODY = $prefix + [string]$text
        $enc = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($script:toastWinRtInner))
        Start-Process -FilePath "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $enc) -WindowStyle Hidden | Out-Null
        return
    } catch { }
    # (3) legacy balloon-tip fallback - reached only when even spawning 5.1 failed
    $tip = switch ($kind) { 'Warning' { [System.Windows.Forms.ToolTipIcon]::Warning } 'Error' { [System.Windows.Forms.ToolTipIcon]::Error } default { [System.Windows.Forms.ToolTipIcon]::Info } }
    try { $script:tray.ShowBalloonTip(12000, $title, $text, $tip) } catch {}
}

# ---------- companion health (fidelity pass) ----------
function Show-CompanionHealth {
    # Read-only health panel: small dark form, monospace label, Close button.
    try {
        $lines = New-Object System.Collections.Generic.List[string]
        $start = $null
        try { $start = (Get-Process -Id $PID).StartTime } catch { }
        if ($start) {
            $age = (Get-Date) - $start
            $lines.Add(("companion uptime : {0}d {1}h {2}m  (since {3:yyyy-MM-dd HH:mm})" -f [math]::Floor($age.TotalDays), $age.Hours, $age.Minutes, $start))
        } else { $lines.Add('companion uptime : n/a') }
        $lines.Add("companion pid    : $PID")
        if ($script:statusOk -and $script:status) {
            $lines.Add("engine          : $($script:status.engine)")
            $lines.Add("model           : $($script:status.model)")
        } else {
            $lines.Add('engine          : not responding')
            $lines.Add('model           : -')
        }
        $lines.Add("health / mode   : $script:health / $script:mode")
        if ($script:lastErrLog -and $script:lastErrLog -ne [datetime]::MinValue) {
            $lines.Add("last status err  : $($script:lastErrLog.ToString('yyyy-MM-dd HH:mm:ss'))")
        } else { $lines.Add('last status err  : none') }
        $wdState = 'not registered'
        try {
            $task = Get-ScheduledTask -TaskName 'Basalt Companion Watchdog' -ErrorAction Stop
            if ($task) { $wdState = [string]$task.State }
        } catch { }
        $lines.Add("watchdog task    : $wdState")
        # worker + web-dashboard state (2026-12-13 UI-thread split)
        $wst = 'not started'
        try { if ($script:workerPS) { $wst = [string]$script:workerPS.InvocationStateInfo.State } } catch {}
        $snapTxt = 'none yet'
        try { if ($script:lastSnapAt -ne [datetime]::MinValue) { $snapTxt = "last $($script:lastSnapAt.ToString('HH:mm:ss'))" } } catch {}
        $lines.Add("poll worker      : $wst ($snapTxt)")
        $wv2s = 'not started (classic mode)'
        if ($script:wv2Disabled) { $wv2s = 'disabled this session - classic in use' }
        elseif ($script:wv2Ready) { $wv2s = "ready (runtime $($script:wv2Runtime))" }
        elseif ($script:wv2Win) { $wv2s = 'initialising' }
        $lines.Add("web dashboard    : $wv2s")
        # Wave A (G2): the composite remote-access verdict ($null until the first probe)
        $gws = 'pending (waiting for the first gateway probe)'
        try { if ($script:gatewayState -and $script:gatewayState.verdict) { $gws = "$($script:gatewayState.verdict)  -  $($script:gatewayState.detail)" } } catch {}
        $lines.Add("gateway          : $gws")
        # Wave B (S1+S2): the remote-access analytics + tailnet peers ($null until the
        # worker's first probe -> 'pending', individual fields degrade to '-')
        try {
            $ga = $script:gatewayAccess
            if ($ga) {
                $rt = Get-OptInt (Get-SnapField $ga 'remoteToday')
                $lt = Get-OptInt (Get-SnapField $ga 'localToday')
                $u4 = Get-OptInt (Get-SnapField $ga 'unauth401')
                $lra = Get-SnapField $ga 'lastRemoteAgo'
                $lines.Add(("remote traffic  : {0} remote / {1} local today - {2} unauth 401s - last remote {3}" -f $(if ($null -ne $rt) { $rt } else { '-' }), $(if ($null -ne $lt) { $lt } else { '-' }), $(if ($null -ne $u4) { $u4 } else { '-' }), $(if ($lra) { [string]$lra } else { 'never' })))
            } else { $lines.Add('remote traffic  : pending (waiting for the first gateway probe)') }
            $gp = $script:gatewayPeers
            if ($gp) {
                $pn = New-Object System.Collections.Generic.List[string]
                foreach ($p in $gp) {
                    if (-not $p) { continue }
                    $dn = [string](Get-SnapField $p 'dnsName')
                    if (-not $dn) { $dn = '?' }
                    $di = $dn.IndexOf('.')
                    if ($di -gt 0) { $dn = $dn.Substring(0, $di) }
                    $pon = Get-SnapField $p 'online'
                    $pn.Add("$dn $(if ($null -ne $pon -and $pon) { 'online' } else { 'offline' })")
                }
                $lines.Add("tailnet peers   : $(if ($pn.Count -gt 0) { $pn -join ', ' } else { 'none reported' })")
            } else { $lines.Add('tailnet peers   : pending') }
        } catch { $lines.Add('remote traffic  : - (projection error)') }
        $eng = $script:state.engine
        $lines.Add(("engine version  : installed {0}  latest {1}" -f $(if ($eng.installed) { $eng.installed } else { 'unknown' }), $(if ($eng.latest) { $eng.latest } else { 'unknown' })))
        $lines.Add('')
        $lines.Add("log             : $LogFile")
        $lines.Add("state           : $StateFile")
        $lines.Add("config          : $BasaltDir\basalt_config.json")

        $f = New-Object System.Windows.Forms.Form
        $f.Text = 'Companion health'
        $f.BackColor = $Col.bg
        $f.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
        # 2026-12-14 (Wave B S1+S2): two extra lines (remote traffic + tailnet peers)
        # - the form grew with them so the button row never overlaps the text.
        $f.ClientSize = New-Object System.Drawing.Size(420, 332)
        $f.StartPosition = 'CenterScreen'
        $f.ShowInTaskbar = $false
        $lbl = New-Object System.Windows.Forms.Label
        $lbl.AutoSize = $true
        $lbl.MaximumSize = New-Object System.Drawing.Size(392, 0)
        $lbl.Font = New-Object System.Drawing.Font('Consolas', 9)
        $lbl.ForeColor = $Col.text
        $lbl.Location = New-Object System.Drawing.Point(14, 12)
        $lbl.Text = [string]::Join("`r`n", $lines)
        $f.Controls.Add($lbl)
        $btn = New-Object System.Windows.Forms.Button
        $btn.Text = 'Close'
        $btn.Size = New-Object System.Drawing.Size(84, 26)
        $btn.Location = New-Object System.Drawing.Point(322, 292)
        $btn.Add_Click({ $f.Close() })
        $f.Controls.Add($btn)
        [void]$f.ShowDialog()
        $f.Dispose()
    } catch { CLog "health panel failed: $($_.Exception.Message)" }
}

# ---------- gateway restart (Wave A G4 - the runbook recipe, fire-and-forget) ----------
# The recipe (gateway repo docs\runbook.md): caddy validate --config <Caddyfile> ->
# kill caddy -> wscript.exe gateway\autostart.vbs -> pwsh -File scripts\verify.ps1.
# It runs in a HIDDEN runner (the handoff pattern: spawn + result file + events - the
# STA thread never blocks; validate + the verify gauntlet take a few seconds). The UI
# poll-tick (timers.ps1) watches the result file and toasts; ONE correlation GUID spans
# gateway.restart -> gateway.restart.result/.stuck in events.jsonl (M5/G3). If validate
# fails the runner does NOT kill caddy (the running gateway keeps serving). The token
# value never crosses a boundary: the runner does not even read it (the repo's
# verify.ps1 does); details carry fingerprints/paths only.
$script:gwRestartRunnerPs = @'
# basalt-companion: the hidden gateway-restart runner (spawned by Start-GatewayRestart
# in modules\tray.ps1). All paths arrive via environment variables; writes ONE result
# JSON (tmp + Move-Item, UTF-8 no BOM) that the UI poll-tick watches. Exit code is
# always 0 - the result file carries the truth (the handoff.ps1 convention).
$ErrorActionPreference = 'Continue'
$caddyfile   = $env:BASALT_GW_CADDYFILE
$autostart   = $env:BASALT_GW_AUTOSTART
$verifyPs    = $env:BASALT_GW_VERIFYPS
$startupLog  = $env:BASALT_GW_STARTUPLOG
$resultFile  = $env:BASALT_GW_RESULT
$pwshExe     = $env:BASALT_GW_PWSH

$res = [ordered]@{ ok = $false; stage = 'start'; message = ''; validateOk = $null; killed = $null
                   started = $null; verifyExit = $null; verifyTail = ''; startupErrors = ''
                   at = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') }
function Write-GwResult($r) {
    try {
        $tmp = "$resultFile.tmp"
        [System.IO.File]::WriteAllText($tmp, ($r | ConvertTo-Json -Depth 5), (New-Object System.Text.UTF8Encoding($false)))
        Move-Item $tmp $resultFile -Force
    } catch { }
}
# caddy-startup.log is where a silent start crash traces (autostart appends caddy's
# stdout+stderr there) - surface its error lines whatever the outcome.
function Get-GwStartupErrors {
    try {
        if ($startupLog -and (Test-Path $startupLog)) {
            $errs = @(Get-Content $startupLog -Tail 60 | Where-Object { $_ -match '(?i)error|panic|fatal|forbidden|denied' })
            return (($errs | Select-Object -Last 2) -join ' | ')
        }
    } catch { }
    return ''
}

# 0 - the Caddyfile must exist (the repo owns the config; the companion never
#     re-implements it - depth boundary).
if (-not (Test-Path $caddyfile)) {
    $res.stage = 'validate'; $res.message = "Caddyfile not found: $caddyfile (is the gateway repo present?)"
    Write-GwResult $res; exit 0
}
# the bind ip:port comes from the Caddyfile itself (parsed live - design decision 3)
$gwPort = 8443
try { if ((Get-Content $caddyfile -Raw) -match '(?m)^\s*(?:https?)://([\d\.]+):(\d+)') { $gwPort = [int]$Matches[2] } } catch { }

# 1 - locate caddy.exe: the path autostart.vbs uses is the source of truth (the repo
#     owns its config); fall back to PATH, then the known WinGet links dir.
$caddy = $null
try {
    $vbsTxt = Get-Content $autostart -Raw -ErrorAction Stop
    if ($vbsTxt -match 'caddy\s*=\s*"([^"]+)"') { $caddy = $Matches[1] }
} catch { }
if ($caddy -and -not (Test-Path $caddy)) { $caddy = $null }
if (-not $caddy) { $cmd = Get-Command caddy.exe -ErrorAction SilentlyContinue; if ($cmd) { $caddy = $cmd.Source } }
if (-not $caddy) {
    $cand = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Links\caddy.exe'
    if (Test-Path $cand) { $caddy = $cand }
}
if (-not $caddy) {
    $res.stage = 'validate'; $res.message = 'caddy.exe not found (checked autostart.vbs, PATH and the WinGet links dir) - nothing validated, nothing killed'
    Write-GwResult $res; exit 0
}

# 2 - VALIDATE FIRST: never start what you didn't validate. A validate failure does NOT
#     kill caddy - the running gateway keeps serving.
$vo = & $caddy validate --config $caddyfile 2>&1 | Out-String
$validateOk = ($LASTEXITCODE -eq 0)
$res.validateOk = $validateOk
if (-not $validateOk) {
    $tail = (($vo -split "`n" | Where-Object { $_.Trim() } | Select-Object -Last 3) -join ' | ')
    $res.stage = 'validate'; $res.message = "caddy validate FAILED - caddy left running. $tail"
    Write-GwResult $res; exit 0
}

# 3 - kill caddy, wait for the process to exit, start via autostart.vbs (the ONLY
#     supported start path - it injects BASALT_GATEWAY_TOKEN), then wait for the bind.
$procs = @(Get-Process -Name caddy -ErrorAction SilentlyContinue)
$res.killed = $procs.Count
foreach ($p in $procs) { try { Stop-Process -Id $p.Id -Force -ErrorAction Stop } catch { } }
$deadline = (Get-Date).AddSeconds(10)
while ((Get-Date) -lt $deadline) {
    if (-not @(Get-Process -Name caddy -ErrorAction SilentlyContinue).Count) { break }
    Start-Sleep -Milliseconds 250
}
Start-Process -FilePath 'wscript.exe' -ArgumentList "`"$autostart`"" | Out-Null
$res.started = $true
$deadline = (Get-Date).AddSeconds(15)   # caddy binds within ~1 s; 15 s is generous
$backUp = $false
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 500
    if (@(Get-NetTCPConnection -State Listen -LocalPort $gwPort -ErrorAction SilentlyContinue).Count -gt 0) { $backUp = $true; break }
}
if (-not $backUp) {
    $res.stage = 'start'
    $res.message = "caddy did not re-bind :$gwPort within 15 s - read caddy-startup.log"
    $res.startupErrors = Get-GwStartupErrors
    Write-GwResult $res; exit 0
}

# 4 - run the repo's gauntlet (the reference verify.ps1: bind scope + 401/200 +
#     loopback + LAN refusal; exit 0 = all checks passed).
if ($verifyPs -and (Test-Path $verifyPs)) {
    $vOut = & $pwshExe -NoProfile -File $verifyPs 2>&1 | Out-String
    $res.verifyExit = $LASTEXITCODE
    $res.verifyTail = (($vOut -split "`n" | Where-Object { $_.Trim() } | Select-Object -Last 4) -join ' | ')
    if ($LASTEXITCODE -eq 0) {
        $res.ok = $true; $res.stage = 'done'
        $res.message = 'Gateway restarted: validate ok, caddy re-bound, verify.ps1 all checks passed.'
    } else {
        $res.stage = 'verify'
        $res.message = "Gateway restarted (caddy re-bound) but verify.ps1 exited $($LASTEXITCODE) - see the gateway runbook. $($res.verifyTail)"
    }
} else {
    $res.ok = $true; $res.stage = 'done'
    $res.message = 'Gateway restarted: validate ok, caddy re-bound (verify.ps1 absent - gauntlet skipped).'
}
Write-GwResult $res
exit 0
'@

function Start-GatewayRestart([string]$trigger) {
    if ($script:gwRestartCorr) { Toast 'Gateway' 'A gateway restart is already in progress.' 'Info'; return }
    # Path constants come from the entry script (the Wave A foundation); the fallbacks
    # keep this usable when they are absent (harnesses, older trees) - audit P1:
    # they resolve from the single config source ($script:TrayPathDefaults).
    $gwRepo     = if ($GatewayRepoDir)    { $GatewayRepoDir }    else { [string]$script:TrayPathDefaults.GatewayRepoDir }
    $caddyfile  = if ($GatewayCaddyfile)  { $GatewayCaddyfile }  else { Join-Path $gwRepo 'gateway\Caddyfile' }
    $autostart  = if ($GatewayAutostart)  { $GatewayAutostart }  else { Join-Path $gwRepo 'gateway\autostart.vbs' }
    $verifyPs   = if ($GatewayVerifyPs)   { $GatewayVerifyPs }   else { Join-Path $gwRepo 'scripts\verify.ps1' }
    $startupLog = if ($GatewayStartupLog) { $GatewayStartupLog } else { [string]$script:TrayPathDefaults.GatewayStartupLog }
    $resultFile = Join-Path $Dir 'gateway-restart-result.json'
    $corr = [guid]::NewGuid().ToString()
    $script:gwRestartCorr = $corr
    $script:gwRestartT0 = Get-Date
    try { Remove-Item $resultFile -Force -ErrorAction SilentlyContinue } catch {}
    # M5 (G3): the action-point event; the result/stuck events close the episode
    # (timers.ps1). Detail carries NO token value - paths/triggers only.
    Write-Event 'ui' 'gateway.restart' @{ trigger = [string]$trigger; caddyfile = [string]$caddyfile } $corr
    try {
        $runner = Join-Path $env:TEMP ('basalt-gw-restart-' + [guid]::NewGuid().ToString('N') + '.ps1')
        [System.IO.File]::WriteAllText($runner, $script:gwRestartRunnerPs, (New-Object System.Text.UTF8Encoding($false)))
        $env:BASALT_GW_CADDYFILE  = $caddyfile
        $env:BASALT_GW_AUTOSTART  = $autostart
        $env:BASALT_GW_VERIFYPS   = $verifyPs
        $env:BASALT_GW_STARTUPLOG = $startupLog
        $env:BASALT_GW_RESULT     = $resultFile
        $env:BASALT_GW_PWSH       = $PwshExe
        # FIRE-AND-FORGET (the toast lesson: never WaitForExit on the UI thread)
        Start-Process -FilePath $PwshExe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $runner) -WindowStyle Hidden | Out-Null
        Toast 'Gateway' 'Restarting the gateway - validating the Caddyfile, then caddy + verify.ps1 (a few seconds)...' 'Info'
    } catch {
        $script:gwRestartCorr = ''
        Toast 'Gateway' "Could not start the gateway restart: $($_.Exception.Message)" 'Error'
        Write-Event 'ui' 'gateway.restart.error' @{ message = [string]$_.Exception.Message } $corr
    }
}

# ---------- gateway token rotation (Wave B S3 - the repo's rotate-token.ps1) ----------
# rotate-token.ps1 is the ONLY supported rotation path (plan 2026-12-14): it writes
# the token file, re-grants the user+SYSTEM ACL, restarts caddy via autostart.vbs and
# verifies the new token with curl. The companion never re-implements it - it spawns
# it in a HIDDEN runner (the gateway-restart pattern: result file + events; the STA
# thread never blocks) and surfaces the outcome. The raw token NEVER crosses a
# result-file boundary (the file lives in $Dir - secrets stay out of this repo,
# ADR-4): the runner records only a fingerprint; on success the UI reads the token
# file ITSELF for the clipboard + the dialog.
$script:gwRotateRunnerPs = @'
# basalt-companion: the hidden token-rotation runner (spawned by Start-GatewayRotate
# in modules\tray.ps1). All paths arrive via environment variables; writes ONE result
# JSON (tmp + Move-Item, UTF-8 no BOM) that the UI poll-tick watches. Exit code is
# always 0 - the result file carries the truth (the handoff/restart convention).
# The token VALUE never enters the result file: only its fingerprint + length.
$ErrorActionPreference = 'Continue'
$rotatePs   = $env:BASALT_GW_ROTATEPS
$tokenFile  = $env:BASALT_GW_TOKENFILE
$resultFile = $env:BASALT_GW_RESULT
$pwshExe    = $env:BASALT_GW_PWSH

$res = [ordered]@{ ok = $false; stage = 'rotate'; message = ''; tokenFingerprint = ''; tokenLength = 0; at = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') }
function Write-GwResult($r) {
    try {
        $tmp = "$resultFile.tmp"
        [System.IO.File]::WriteAllText($tmp, ($r | ConvertTo-Json -Depth 5), (New-Object System.Text.UTF8Encoding($false)))
        Move-Item $tmp $resultFile -Force
    } catch { }
}

if (-not $rotatePs -or -not (Test-Path $rotatePs)) {
    $res.message = "rotate-token.ps1 not found: $rotatePs (is the gateway repo present?)"
    Write-GwResult $res; exit 0
}

# Run the repo's script and capture its output. It prints the verification line
# ('Gateway restarted and accepts the new token.' = success) and then the new token
# (the token rides the captured output in THIS process only - never the result file).
$out = & $pwshExe -NoProfile -ExecutionPolicy Bypass -File $rotatePs 2>&1 | Out-String
$ok = ($out -match 'accepts the new token')

# fingerprint from the token file (the first-4 + length form - the ONLY token
# representation allowed past this boundary)
try {
    if ($tokenFile -and (Test-Path $tokenFile)) {
        $tok = ([string](Get-Content $tokenFile -Raw)).Trim()
        if ($tok) {
            $res.tokenLength = $tok.Length
            $res.tokenFingerprint = ('{0}... ({1} chars)' -f $tok.Substring(0, [math]::Min(4, $tok.Length)), $tok.Length)
        }
    }
} catch { }

if ($ok) {
    $res.ok = $true; $res.stage = 'done'
    $res.message = 'Token rotated - the gateway restarted and accepts the new token.'
} else {
    $tail = (($out -split "`n" | Where-Object { $_.Trim() } | Select-Object -Last 3) -join ' | ')
    $res.message = "Token rotation did not verify - the token file may hold a token the gateway does not accept. $tail"
}
Write-GwResult $res
exit 0
'@

function Start-GatewayRotate([string]$trigger) {
    if ($script:gwRotateCorr) { Toast 'Gateway' 'A token rotation is already in progress.' 'Info'; return }
    if ($script:gwRestartCorr) { Toast 'Gateway' 'A gateway restart is in progress - wait for it, then rotate.' 'Warning'; return }
    # Path constants come from the entry script (the Wave A foundation); the fallbacks
    # keep this usable when they are absent (harnesses, older trees) - the same pattern
    # as Start-GatewayRestart (audit P1: they resolve from the single config source).
    $rotatePs   = if ($GatewayRotatePs)   { $GatewayRotatePs }   else { [string]$script:TrayPathDefaults.GatewayRotatePs }
    $tokenFile  = if ($GatewayTokenFile)  { $GatewayTokenFile }  else { [string]$script:TrayPathDefaults.GatewayTokenFile }
    $resultFile = Join-Path $Dir 'gateway-rotate-result.json'
    $corr = [guid]::NewGuid().ToString()
    $script:gwRotateCorr = $corr
    $script:gwRotateT0 = Get-Date
    try { Remove-Item $resultFile -Force -ErrorAction SilentlyContinue } catch {}
    # M5: the action-point event; token.rotated / token.rotate.failed close the episode
    # (timers.ps1). Detail carries NO token value - paths/triggers only.
    Write-Event 'ui' 'token.rotate' @{ trigger = [string]$trigger; tokenFile = [string]$tokenFile } $corr
    try {
        $runner = Join-Path $env:TEMP ('basalt-gw-rotate-' + [guid]::NewGuid().ToString('N') + '.ps1')
        [System.IO.File]::WriteAllText($runner, $script:gwRotateRunnerPs, (New-Object System.Text.UTF8Encoding($false)))
        $env:BASALT_GW_ROTATEPS  = $rotatePs
        $env:BASALT_GW_TOKENFILE = $tokenFile
        $env:BASALT_GW_RESULT    = $resultFile
        $env:BASALT_GW_PWSH      = $PwshExe
        # FIRE-AND-FORGET (the toast lesson: never WaitForExit on the UI thread)
        Start-Process -FilePath $PwshExe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $runner) -WindowStyle Hidden | Out-Null
        Toast 'Gateway' 'Rotating the token - the repo rotate-token.ps1 writes it, restarts the gateway and verifies (~10 s)...' 'Info'
    } catch {
        $script:gwRotateCorr = ''
        Toast 'Gateway' "Could not start the token rotation: $($_.Exception.Message)" 'Error'
        Write-Event 'ui' 'token.rotate.failed' @{ message = [string]$_.Exception.Message; stage = 'spawn' } $corr
    }
}

function Show-TokenRotated {
    # Surface the NEW token (S3): the token file is the source - the result file
    # deliberately carries only the fingerprint (secrets stay out of this repo
    # directory). Copy-to-clipboard + the client-apiKey reminder. The token string
    # rides $script: scope for the Copy button's closure (a function-local would
    # resolve to $null once this function returns - the debounce-timer pitfall).
    $tokFile = if ($GatewayTokenFile) { $GatewayTokenFile } else { [string]$script:TrayPathDefaults.GatewayTokenFile }
    $tok = ''
    try { if (Test-Path $tokFile) { $tok = ([string](Get-Content $tokFile -Raw -ErrorAction Stop)).Trim() } } catch { }
    $script:gwShownToken = $tok
    $copied = $false
    if ($tok) { try { [System.Windows.Forms.Clipboard]::SetText($tok); $copied = $true } catch { } }
    try {
        $f = New-Object System.Windows.Forms.Form
        $f.Text = 'Gateway token rotated'
        $f.BackColor = $Col.bg
        $f.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
        $f.ClientSize = New-Object System.Drawing.Size(470, 190)
        $f.StartPosition = 'CenterScreen'
        $f.ShowInTaskbar = $false
        $lbl = New-Object System.Windows.Forms.Label
        $lbl.AutoSize = $true
        $lbl.MaximumSize = New-Object System.Drawing.Size(442, 0)
        $lbl.Font = New-Object System.Drawing.Font('Consolas', 10.5)
        $lbl.ForeColor = $Col.green
        $lbl.Location = New-Object System.Drawing.Point(14, 12)
        $lbl.Text = if ($tok) { $tok } else { "(token file unreadable - check $tokFile)" }
        $f.Controls.Add($lbl)
        $rem = New-Object System.Windows.Forms.Label
        $rem.AutoSize = $true
        $rem.MaximumSize = New-Object System.Drawing.Size(442, 0)
        $rem.Font = New-Object System.Drawing.Font('Segoe UI', 9)
        $rem.ForeColor = $Col.text
        $rem.Location = New-Object System.Drawing.Point(14, 46)
        $rem.Text = 'Update every client machine''s apiKey to the new token (e.g. .config/opencode/opencode.json on your client machine).' + $(if ($copied) { ' It is on the clipboard.' } else { ' (Clipboard copy failed - select the token above manually.)' })
        $f.Controls.Add($rem)
        $btnCopy = New-Object System.Windows.Forms.Button
        $btnCopy.Text = 'Copy token'
        $btnCopy.Size = New-Object System.Drawing.Size(100, 28)
        $btnCopy.Location = New-Object System.Drawing.Point(14, 130)
        $btnCopy.Add_Click({ param($s) try { [System.Windows.Forms.Clipboard]::SetText([string]$script:gwShownToken) } catch { } })
        $f.Controls.Add($btnCopy)
        $btnClose = New-Object System.Windows.Forms.Button
        $btnClose.Text = 'Close'
        $btnClose.Size = New-Object System.Drawing.Size(100, 28)
        $btnClose.Location = New-Object System.Drawing.Point(356, 130)
        $btnClose.Add_Click({ param($s) $s.FindForm().Close() })
        $f.Controls.Add($btnClose)
        $f.AcceptButton = $btnClose
        [void]$f.ShowDialog()
        $f.Dispose()
    } catch { CLog "token dialog failed: $($_.Exception.Message)" }
}

# ---------- remote access enable/disable (Wave B S4) ----------
# AGENTS.md: S4 is runtime state, NOT persisted state - but a companion restart (the
# watchdog restarts it every 5 min when it dies!) must not silently resurrect 'off'
# into a mystery 'down'. The intent flag therefore rides a small marker file OUTSIDE
# the repo (%LOCALAPPDATA%\BasaltCompanion - same home as the wv2 UDF; no .gitignore
# churn). Read at load, BEFORE the menu is built; Set-GatewayWanted maintains it.
$script:GwOffMarker = Join-Path $env:LOCALAPPDATA 'BasaltCompanion\gateway-off.marker'
try {
    if (Test-Path $script:GwOffMarker) {
        $script:GatewayWanted = $false
        CLog 'remote access: gateway-off.marker present - GatewayWanted=false at start (deliberately off)'
    }
} catch { }

function Set-GatewayWanted([bool]$wanted, [string]$trigger) {
    # The intent flag the worker's Get-GatewayStatus reads for the 'off' verdict
    # (gateway.ps1 initialises it $true in BOTH processes; the worker process has its
    # OWN copy). Two mirrors keep them in step:
    #   - the Ctl dictionary ($script:workerCtl['gatewayWanted']) - the worker's probe
    #     reads it via Get-Ctl (timers.ps1 also re-mirrors every tick, self-healing
    #     across worker respawns and companion restarts);
    #   - the marker file (above) - survives a companion restart.
    # OFF: kill caddy (the autostart Run key only runs at logon, so it stays down).
    # ON:  the ONLY supported start path is autostart.vbs (it injects
    # BASALT_GATEWAY_TOKEN - the repo owns its config, depth boundary).
    $cur = if ($null -ne $script:GatewayWanted) { [bool]$script:GatewayWanted } else { $true }
    if ($cur -eq $wanted) {
        Toast 'Gateway' $(if ($wanted) { 'Remote access is already ON.' } else { 'Remote access is already OFF.' }) 'Info'
        return
    }
    $script:GatewayWanted = $wanted
    try { if ($script:workerCtl) { $script:workerCtl['gatewayWanted'] = $wanted } } catch { Log-Throttled 'gateway wanted ctl' $_.Exception.Message }
    try {
        if ($wanted) { Remove-Item $script:GwOffMarker -Force -ErrorAction SilentlyContinue }
        else {
            $md = Split-Path -Parent $script:GwOffMarker
            if (-not (Test-Path $md)) { New-Item -ItemType Directory -Path $md -Force | Out-Null }
            Set-Content -Path $script:GwOffMarker -Value (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') -NoNewline -ErrorAction Stop
        }
    } catch { Log-Throttled 'gateway off marker' $_.Exception.Message }
    Write-Event 'ui' 'gateway.remote' @{ wanted = $wanted; trigger = [string]$trigger } ''
    $autostart = if ($GatewayAutostart) { $GatewayAutostart } else { [string]$script:TrayPathDefaults.GatewayAutostart }
    $caddyUp = [bool](@(Get-Process -Name caddy -ErrorAction SilentlyContinue).Count -gt 0)
    if (-not $wanted) {
        if ($caddyUp) {
            foreach ($p in @(Get-Process -Name caddy -ErrorAction SilentlyContinue)) { try { Stop-Process -Id $p.Id -Force -ErrorAction Stop } catch { } }
            $deadline = (Get-Date).AddSeconds(5)
            while ((Get-Date) -lt $deadline) {
                if (-not @(Get-Process -Name caddy -ErrorAction SilentlyContinue).Count) { break }
                Start-Sleep -Milliseconds 200
            }
        }
        Toast 'Gateway' 'Remote access OFF - caddy stopped on purpose. The probe will report OFF (a first-class state, not a mystery outage); the tray menu turns it back on.' 'Info'
    } else {
        if (-not $caddyUp) {
            Start-Process -FilePath 'wscript.exe' -ArgumentList "`"$autostart`"" | Out-Null
            Toast 'Gateway' 'Remote access ON - starting caddy via autostart.vbs; it re-binds within ~1 s and the next probe confirms.' 'Info'
        } else {
            Toast 'Gateway' 'Remote access ON - caddy is already running; nothing to start (the next probe will confirm).' 'Info'
        }
    }
    CLog "remote access wanted -> $wanted (trigger $trigger; caddy was $(if ($caddyUp) { 'up' } else { 'down' }))"
}

# ---------- stop-aware alerts (quickwins W1 #7, 2026-12-28) ----------
function Set-IntentionalStop([bool]$stopped, [string]$trigger) {
    # The intentional-stop marker - ALL THREE pieces in one place (the plan:
    # "sets $script:IntentionalStop + persists notifications.stoppedAtUser +
    # forwards a Ctl key"; the Start/Restart handlers + the timers.ps1
    # self-heal clear them). The Ctl key is the S4-pattern seam (the UI and
    # the worker are SEPARATE runspaces - a $script: assignment does NOT
    # propagate); the per-tick mirror (timers.ps1) re-forwards it across
    # worker respawns. The timestamp persists so the marker survives a
    # companion restart (the watchdog restarts it every 5 min when it dies).
    $script:IntentionalStop = $stopped
    try {
        if ($script:state -and $script:state.PSObject.Properties['notifications'] -and $script:state.notifications) {
            Set-StateField $script:state.notifications 'stoppedAtUser' $(if ($stopped) { Get-Date -Format 'yyyy-MM-dd HH:mm:ss' } else { $null })
            Save-State
        }
    } catch { Log-Throttled 'intentional stop persist' $_.Exception.Message }
    try { if ($script:workerCtl) { $script:workerCtl['intentionalStop'] = $stopped } } catch { Log-Throttled 'intentional stop ctl' $_.Exception.Message }
    CLog "intentional stop -> $stopped (trigger $trigger)"
}

# ---------- the tray Start path (shared with the scheduled start) ----------
function Invoke-StartServer([string]$trigger) {
    # The tray 'Start server' click path, extracted verbatim so the scheduled
    # start (the timers.ps1 poll tick, quickwins W1 #7 phase 2) fires the SAME
    # code: mode-aware (strata -> handoff), disk-guarded (M7), launcher + op
    # tracking + the toast. $trigger is for the log only. The modal disk
    # prompt re-enters the poll tick (the Show-GateWindow precedent: the modal
    # loop keeps pumping it) - the scheduled start's date-latch clears its
    # marker BEFORE calling this, so the re-entry cannot double-fire.
    CLog "start server (trigger $trigger)"
    if ($script:mode -eq 'strata') {
        if ($script:statusOk) { Toast 'Strata' 'The server is already running.' 'Info'; return }
        if ($script:IntentionalStop) { Set-IntentionalStop $false "start (trigger $trigger)" }
        Start-Handoff 'ToStrata' -baseConfig (Get-StrataBaseConfig); return
    }
    if (((Get-ServeRoots).Count -gt 0) -or $script:statusOk) { Toast 'Basalt' 'The server is already running.' 'Info'; return }
    if (-not (Confirm-DiskSpace 'the server start')) { return }   # M7 disk guard (wave 3)
    if ($script:IntentionalStop) { Set-IntentionalStop $false "start (trigger $trigger)" }
    $def = Get-BasaltDefaultEntry
    $defLbl = if ($def -and $script:modelPretty.ContainsKey($def.name)) { $script:modelPretty[$def.name] } elseif ($def) { $def.name } else { '' }
    Start-Launcher
    $script:op = 'restart'; $script:opT0 = Get-Date; $script:opPhase = 0
    Toast 'Basalt' $(if ($defLbl) { "Starting the server - $defLbl preloads first (the default model); load takes a few minutes." } else { 'Starting the server (run-basalt.ps1)... model load takes a few minutes.' }) 'Info'
}

# ---------- notification policy UI (quickwins W1 #11 + #7 phase 2) ----------
function Show-QuietHoursSettings {
    # The quiet-hours settings form: enable checkbox + two time selectors
    # (DateTimePicker spin boxes pinned to HH:mm - the Show-TokenRotated
    # pattern: FixedDialog, ShowDialog blocks so the controls stay alive, the
    # result rides the form (Add-Member - the closure-over-locals trap), OK/
    # Cancel resolve through the sender). OK persists to
    # notifications.quietHours + Save-State + a notify.quiet event; the tray
    # label refreshes immediately.
    try {
        $pol = Get-NotifyPolicy $script:state
        $f = New-Object System.Windows.Forms.Form
        $f.Text = 'Quiet hours'
        $f.BackColor = $Col.bg
        $f.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
        $f.ClientSize = New-Object System.Drawing.Size(320, 190)
        $f.StartPosition = 'CenterScreen'
        $f.ShowInTaskbar = $false
        $chk = New-Object System.Windows.Forms.CheckBox
        $chk.Text = 'Quiet hours on'
        $chk.Checked = [bool]$pol.quietEnabled
        $chk.AutoSize = $true
        $chk.ForeColor = $Col.text
        $chk.Location = New-Object System.Drawing.Point(16, 14)
        $f.Controls.Add($chk)
        $mkTimePicker = {
            param($initTs)
            $p = New-Object System.Windows.Forms.DateTimePicker
            $p.Format = [System.Windows.Forms.DateTimePickerFormat]::Custom
            $p.CustomFormat = 'HH:mm'
            $p.ShowUpDown = $true
            $p.Value = (Get-Date).Date.Add($initTs)
            return $p
        }
        $lblS = New-Object System.Windows.Forms.Label
        $lblS.Text = 'From'; $lblS.AutoSize = $true; $lblS.ForeColor = $Col.muted
        $lblS.Location = New-Object System.Drawing.Point(16, 52)
        $f.Controls.Add($lblS)
        $spkS = & $mkTimePicker (Parse-NotifyTime $pol.quietStart)
        $spkS.Location = New-Object System.Drawing.Point(80, 48)
        $f.Controls.Add($spkS)
        $lblE = New-Object System.Windows.Forms.Label
        $lblE.Text = 'To'; $lblE.AutoSize = $true; $lblE.ForeColor = $Col.muted
        $lblE.Location = New-Object System.Drawing.Point(16, 86)
        $f.Controls.Add($lblE)
        $spkE = & $mkTimePicker (Parse-NotifyTime $pol.quietEnd)
        $spkE.Location = New-Object System.Drawing.Point(80, 82)
        $f.Controls.Add($spkE)
        $note = New-Object System.Windows.Forms.Label
        $note.Text = 'Local toasts + the gate-window auto-open wait until the window ends. ntfy keeps firing.'
        $note.MaximumSize = New-Object System.Drawing.Size(288, 0)
        $note.Font = New-Object System.Drawing.Font('Segoe UI', 8)
        $note.ForeColor = $Col.muted
        $note.Location = New-Object System.Drawing.Point(16, 116)
        $f.Controls.Add($note)
        $f | Add-Member -NotePropertyName QuietOk -NotePropertyValue $false -Force
        $btnOk = New-Object System.Windows.Forms.Button
        $btnOk.Text = 'OK'
        $btnOk.Size = New-Object System.Drawing.Size(84, 26)
        $btnOk.Location = New-Object System.Drawing.Point(128, 150)
        $btnOk.Add_Click({ param($s) $frm = $s.FindForm(); $frm.QuietOk = $true; $frm.Close() })
        $f.Controls.Add($btnOk)
        $btnCancel = New-Object System.Windows.Forms.Button
        $btnCancel.Text = 'Cancel'
        $btnCancel.Size = New-Object System.Drawing.Size(84, 26)
        $btnCancel.Location = New-Object System.Drawing.Point(220, 150)
        $btnCancel.Add_Click({ param($s) $s.FindForm().Close() })
        $f.Controls.Add($btnCancel)
        $f.AcceptButton = $btnOk
        $f.CancelButton = $btnCancel
        [void]$f.ShowDialog()
        if ($f.QuietOk) {
            $inv = [System.Globalization.CultureInfo]::InvariantCulture
            $newStart = $spkS.Value.ToString('HH:mm', $inv)
            $newEnd   = $spkE.Value.ToString('HH:mm', $inv)
            $newOn    = [bool]$chk.Checked
            Set-StateField $script:state.notifications 'quietHours' ([PSCustomObject]@{ enabled = $newOn; start = $newStart; end = $newEnd })
            Save-State
            Write-Event 'ui' 'notify.quiet' @{ enabled = $newOn; start = $newStart; end = $newEnd; trigger = 'tray-settings' } ''
            try { Update-MenuLabels } catch {}
            Toast 'Companion' $(if ($newOn) { "Quiet hours on ($newStart-$newEnd) - local toasts wait; ntfy keeps firing." } else { 'Quiet hours off.' }) 'Info'
        }
        $f.Dispose()
    } catch { CLog "quiet-hours settings failed: $($_.Exception.Message)" }
}

function Show-ScheduleStartDialog {
    # The one-shot scheduled start (quickwins W1 #7 phase 2): a date+time
    # picker -> notifications.scheduledStart {date,time}. The poll tick
    # (timers.ps1) fires the Start path ONCE when the clock passes
    # (date-latched: the marker clears before the start fires) and emits
    # server.scheduled-start. A past time fires on the next tick (the user
    # wanted the server up); re-scheduling overwrites the marker.
    try {
        $f = New-Object System.Windows.Forms.Form
        $f.Text = 'Schedule server start'
        $f.BackColor = $Col.bg
        $f.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
        $f.ClientSize = New-Object System.Drawing.Size(330, 160)
        $f.StartPosition = 'CenterScreen'
        $f.ShowInTaskbar = $false
        $note = New-Object System.Windows.Forms.Label
        $note.Text = 'Starts the server ONCE when the clock passes (one-shot). A past time fires immediately.'
        $note.MaximumSize = New-Object System.Drawing.Size(300, 0)
        $note.Font = New-Object System.Drawing.Font('Segoe UI', 8.5)
        $note.ForeColor = $Col.muted
        $note.Location = New-Object System.Drawing.Point(14, 12)
        $f.Controls.Add($note)
        $dtp = New-Object System.Windows.Forms.DateTimePicker
        $dtp.Format = [System.Windows.Forms.DateTimePickerFormat]::Custom
        $dtp.CustomFormat = 'yyyy-MM-dd HH:mm'
        $dtp.Value = (Get-Date).AddHours(1)
        $dtp.Location = New-Object System.Drawing.Point(80, 52)
        $f.Controls.Add($dtp)
        $f | Add-Member -NotePropertyName SchedOk -NotePropertyValue $false -Force
        $btnOk = New-Object System.Windows.Forms.Button
        $btnOk.Text = 'OK'
        $btnOk.Size = New-Object System.Drawing.Size(84, 26)
        $btnOk.Location = New-Object System.Drawing.Point(130, 118)
        $btnOk.Add_Click({ param($s) $frm = $s.FindForm(); $frm.SchedOk = $true; $frm.Close() })
        $f.Controls.Add($btnOk)
        $btnCancel = New-Object System.Windows.Forms.Button
        $btnCancel.Text = 'Cancel'
        $btnCancel.Size = New-Object System.Drawing.Size(84, 26)
        $btnCancel.Location = New-Object System.Drawing.Point(222, 118)
        $btnCancel.Add_Click({ param($s) $s.FindForm().Close() })
        $f.Controls.Add($btnCancel)
        $f.AcceptButton = $btnOk
        $f.CancelButton = $btnCancel
        [void]$f.ShowDialog()
        if ($f.SchedOk) {
            $inv = [System.Globalization.CultureInfo]::InvariantCulture
            $sDate = $dtp.Value.ToString('yyyy-MM-dd', $inv)
            $sTime = $dtp.Value.ToString('HH:mm', $inv)
            Set-StateField $script:state.notifications 'scheduledStart' ([PSCustomObject]@{ date = $sDate; time = $sTime })
            Save-State
            Write-Event 'ui' 'server.scheduled' @{ date = $sDate; time = $sTime; trigger = 'tray' } ''
            try { Update-MenuLabels } catch {}
            Toast 'Basalt' "Scheduled start: $sDate $sTime (one-shot)." 'Info'
        }
        $f.Dispose()
    } catch { CLog "schedule dialog failed: $($_.Exception.Message)" }
}

# ---------- voice push-to-talk + quick-prompts tray surfaces (quickwins W4
# #18/#19, 2026-12-29) ----------
# #18: a GLOBAL hold-to-talk hotkey (state.json voice.hotkey - schema v5 ships
# the knob; this is its first consumer). RegisterHotKey on a HIDDEN owner
# form's handle + Application.AddMessageFilter: WM_HOTKEY (0x0312) arrives on
# the UI thread's queue and the filter dispatches it - NOT a visible-form
# subclass (the micro-recipe facts, AGENTS.md). PROBE-VERIFIED 2026-12-29:
# WM_HOTKEY fires on the key DOWN only (never on key up) - the release is
# therefore detected by a 30 ms GetAsyncKeyState poll while the key is held.
# Down -> show/restore the overlay (+ the lazy sidecar start via
# Show-VoiceOverlay) + {type:"cmd",cmd:"ptt",on:true} to the page; up ->
# {type:"cmd",cmd:"ptt",on:false}. The page routes both into its EXISTING mic
# handlers (web\voice\CONTRACT.md). A disabled knob registers NOTHING.
# #19: the "Voice quick prompts..." item focuses the overlay and posts
# {type:"cmd",cmd:"showMacros"} - the macros panel is PAGE-SIDE only
# (localStorage basalt.voice.macros; web\voice\index.html).
# Host->page messages that cannot be delivered yet (the page not ready - the
# cold-start race when the overlay has never been opened) ride a small pending
# queue drained by a 250 ms timer (Post-VoiceOvHostMsg).
$script:voicePttOn = $false             # the key is held (authoritative host-side state)
$script:voicePttOwnerForm = $null       # the hidden owner window (RegisterHotKey needs a real HWND)
$script:voicePttFilter = $null
$script:voicePttFilterAdded = $false
$script:voicePttPollTimer = $null       # the 30 ms release detector
$script:voicePttRegistered = $false     # the last RegisterHotKey outcome
$script:voicePttRegFailed = ''          # the failure reason (the tray label)
$script:voiceOvPendingMsgs = $null      # undelivered host->page messages (List[string])
$script:voiceOvPendingTimer = $null

if (-not ('BasaltPttHotkey' -as [type])) {
    # NB: pwsh 7.6/.NET 10 - Add-Type's default references do NOT include
    # System.Windows.Forms, and Message is TYPE-FORWARDED to
    # System.Windows.Forms.Primitives: both references are mandatory (the
    # probe-verified 2026-12-29 failure modes). -ReferencedAssemblies REPLACES
    # the default set - keep the C# below to the WinForms/core surface.
    Add-Type -ReferencedAssemblies @('System.Windows.Forms', 'System.Windows.Forms.Primitives', 'System.Runtime') @'
using System;
using System.Runtime.InteropServices;
using System.Windows.Forms;
public static class BasaltPttHotkey {
  public const int WM_HOTKEY = 0x0312;
  public static int Id = 0x9177;
  public static Func<int, bool> Pressed;        // (hotkey id) -> consumed
  public class Filter : IMessageFilter {
    public bool PreFilterMessage(ref Message m) {
      try {
        if (m.Msg == WM_HOTKEY && m.WParam.ToInt32() == Id) {
          try { if (Pressed != null) return Pressed(Id); } catch { }
          return true;
        }
      } catch { }
      return false;
    }
  }
  [DllImport("user32.dll")] public static extern bool RegisterHotKey(IntPtr hWnd, int id, uint fsModifiers, uint vk);
  [DllImport("user32.dll")] public static extern bool UnregisterHotKey(IntPtr hWnd, int id);
  [DllImport("user32.dll")] public static extern short GetAsyncKeyState(int vKey);
}
'@
    # The filter's dispatch hook (assigned ONCE per process; the script block
    # keeps its origin scope when C# invokes it - the function lookup resolves
    # through the dot-sourced chain). The handler is $script:-safe by design.
    if ($null -eq [BasaltPttHotkey]::Pressed) {
        [BasaltPttHotkey]::Pressed = [Func[int,bool]]{
            param($id)
            try { return [bool](Invoke-VoicePttHotkey $id) } catch { return $true }
        }
    }
}

function Get-VkName([int]$vk) {
    # A human name for the tray label (the dialog's capture writes the numeric
    # vk; the label only needs to be readable). Unknown codes fall back to hex.
    if ($vk -ge 0x70 -and $vk -le 0x87) { return "F$($vk - 0x6F)" }          # F1-F24
    if ($vk -ge 0x30 -and $vk -le 0x39) { return [string][char]$vk }         # 0-9
    if ($vk -ge 0x41 -and $vk -le 0x5A) { return [string][char]$vk }         # A-Z
    if ($vk -ge 0x60 -and $vk -le 0x69) { return "Num$($vk - 0x60)" }        # numpad 0-9
    switch ($vk) {
        0x09 { 'Tab' } 0x1B { 'Esc' } 0x20 { 'Space' }
        0x21 { 'PageUp' } 0x22 { 'PageDown' } 0x23 { 'End' } 0x24 { 'Home' }
        0x25 { 'Left' } 0x26 { 'Up' } 0x27 { 'Right' } 0x28 { 'Down' }
        0x2D { 'Insert' } 0x2E { 'Del' }
        0x6B { 'Num+' } 0x6D { 'Num-' } 0x6F { 'Num/' } 0x6E { 'Num*' }
        0xBB { '+' } 0xBC { ',' } 0xBD { '-' } 0xBE { '.' }
        default { "0x$($vk.ToString('X2'))" }
    }
}

function Get-VoicePttKnob {
    # state.json voice.hotkey normalized (the settings-normalization pattern -
    # garbage degrades to the v5 defaults: enabled, F1, Ctrl). Returns
    # @{enabled; vk; modifiers; modFlags; label}. modFlags are the
    # RegisterHotKey MOD_* bits (Alt 0x1, Ctrl 0x2, Shift 0x4, Win 0x8).
    $hk = $null
    try {
        if ($script:state -and $script:state.PSObject.Properties['voice'] -and $script:state.voice -and
            $script:state.voice.PSObject.Properties['hotkey'] -and $script:state.voice.hotkey) {
            $hk = $script:state.voice.hotkey
        }
    } catch { }
    $enabled = $true; $vk = 112; $mods = 'Ctrl'
    if ($hk) {
        try {
            if ($null -ne $hk.PSObject.Properties['enabled'] -and $null -ne $hk.enabled) { $enabled = [bool]$hk.enabled }
            if ($null -ne $hk.PSObject.Properties['vk'] -and $null -ne $hk.vk) { $vk = [int]$hk.vk }
            if ($null -ne $hk.PSObject.Properties['modifiers'] -and $null -ne $hk.modifiers) { $mods = [string]$hk.modifiers }
        } catch { }
    }
    if ($vk -lt 1 -or $vk -gt 254) { $vk = 112 }
    $modFlags = 0
    foreach ($part in (@($mods -split '[+,; ]') | Where-Object { $_.Trim() })) {
        switch ($part.Trim().ToLowerInvariant()) {
            { $_ -in @('ctrl', 'control') } { $modFlags = $modFlags -bor 0x0002 }
            'alt'   { $modFlags = $modFlags -bor 0x0001 }
            'shift' { $modFlags = $modFlags -bor 0x0004 }
            { $_ -in @('win', 'meta', 'super') } { $modFlags = $modFlags -bor 0x0008 }
        }
    }
    $modLabels = @()
    if ($modFlags -band 0x1) { $modLabels += 'Alt' }
    if ($modFlags -band 0x2) { $modLabels += 'Ctrl' }
    if ($modFlags -band 0x4) { $modLabels += 'Shift' }
    if ($modFlags -band 0x8) { $modLabels += 'Win' }
    $label = (@($modLabels) + (Get-VkName $vk)) -join '+'
    return @{ enabled = $enabled; vk = $vk; modifiers = ($modLabels -join '+'); modFlags = $modFlags; label = $label }
}

function Get-VoiceConfirmKnob {
    # Audit P4 (2026-12-29): the state.json voice.confirmActions knob (schema
    # v7) - confirm-before-act for the voice desktop tools (open_app /
    # activate_window). The sidecar reads the SAME knob live from state.json
    # (60 s cache); this reader serves the tray projection/toggle. The
    # settings-normalization pattern (like Get-VoicePttKnob): absent/invalid
    # = $false - OFF by default, the owner opts in.
    try {
        if ($script:state -and $script:state.PSObject.Properties['voice'] -and $script:state.voice -and
            $script:state.voice.PSObject.Properties['confirmActions']) {
            return [bool]$script:state.voice.confirmActions
        }
    } catch { }
    return $false
}

function Register-VoicePttHotkey([string]$trigger) {
    # (Re-)register the global hotkey per the knob. A DISABLED knob unregisters
    # and registers nothing (the acceptance criterion). The owner: a HIDDEN
    # form's handle (RegisterHotKey needs a real HWND; the message filter sees
    # the thread's whole queue - WM_HOTKEY arrives regardless of which window
    # owns it). Idempotent: every call unregisters the old registration first.
    # Returns $true only on a live registration.
    try {
        if (-not $script:voicePttOwnerForm -or $script:voicePttOwnerForm.IsDisposed) {
            $of = New-Object System.Windows.Forms.Form
            $of.ShowInTaskbar = $false
            $null = $of.Handle                          # force the handle WITHOUT showing
            $script:voicePttOwnerForm = $of
        }
        if (-not $script:voicePttFilterAdded) {
            $script:voicePttFilter = New-Object BasaltPttHotkey+Filter
            [System.Windows.Forms.Application]::AddMessageFilter($script:voicePttFilter)
            $script:voicePttFilterAdded = $true
            CLog 'voice-ptt: message filter installed (WM_HOTKEY dispatch)'
        }
        try { [void][BasaltPttHotkey]::UnregisterHotKey($script:voicePttOwnerForm.Handle, [BasaltPttHotkey]::Id) } catch { }
        $knob = Get-VoicePttKnob
        $script:voicePttRegistered = $false
        $script:voicePttRegFailed = ''
        if (-not $knob.enabled) {
            CLog "voice-ptt: knob disabled - nothing registered (trigger $trigger)"
            try { Update-MenuLabels } catch { }
            return $false
        }
        $ok = [BasaltPttHotkey]::RegisterHotKey($script:voicePttOwnerForm.Handle, [BasaltPttHotkey]::Id, [uint32]$knob.modFlags, [uint32]$knob.vk)
        $script:voicePttRegistered = [bool]$ok
        if (-not $ok) {
            $err = 0
            try { $err = [System.Runtime.InteropServices.Marshal]::GetLastPInvokeError() } catch { }
            $script:voicePttRegFailed = "not registered (the combination is likely taken by another app - win32 err $err)"
            CLog "voice-ptt: RegisterHotKey($($knob.label)) FAILED $script:voicePttRegFailed (trigger $trigger)"
        } else {
            CLog "voice-ptt: registered $($knob.label) (id 0x$([BasaltPttHotkey]::Id.ToString('X4')), trigger $trigger)"
        }
        try { Update-MenuLabels } catch { }
        return [bool]$ok
    } catch {
        CLog "voice-ptt: registration failed: $($_.Exception.Message)"
        try { Update-MenuLabels } catch { }
        return $false
    }
}

function Unregister-VoicePttHotkey {
    # The exit-path cleanup (the process exit releases the registration anyway;
    # this keeps a deliberate restart clean). Never throws.
    try {
        if ($script:voicePttPollTimer) { $script:voicePttPollTimer.Stop() }
        if ($script:voicePttOwnerForm -and -not $script:voicePttOwnerForm.IsDisposed) {
            [void][BasaltPttHotkey]::UnregisterHotKey($script:voicePttOwnerForm.Handle, [BasaltPttHotkey]::Id)
        }
        $script:voicePttRegistered = $false
    } catch { }
}

function Initialize-VoicePttHotkey {
    # The entry script's run-section hook (BEFORE Application.Run - the filter
    # must be in the loop): install the message filter + register per the knob.
    # A failure never stops the companion (the tray item remaps; the label
    # projects the failure).
    try {
        CLog 'voice-ptt: initializing'
        [void](Register-VoicePttHotkey 'startup')
    } catch { CLog "voice-ptt: init failed: $($_.Exception.Message)" }
}

function Invoke-VoicePttHotkey([int]$id) {
    # The WM_HOTKEY dispatch (the filter's Pressed callback - runs on the UI
    # thread inside the message loop). WM_HOTKEY fires on the key DOWN only
    # (probe-verified 2026-12-29): a second message while the key is held is
    # the auto-repeat (idempotent no-op). The key is re-checked here because a
    # sub-30 ms tap can land with the key already up - such a tap is ignored
    # (push-to-TALK, not a toggle; documented). Everything $script:-qualified
    # (the per-invocation child scope).
    try {
        if ($id -ne [BasaltPttHotkey]::Id) { return $false }
        $knob = Get-VoicePttKnob
        $kas = [int][BasaltPttHotkey]::GetAsyncKeyState($knob.vk)
        if ((($kas -band 0x8000) -eq 0)) { return $true }     # already up: a tap, ignored
        if ($script:voicePttOn) { return $true }              # auto-repeat: idempotent
        $script:voicePttOn = $true
        CLog 'voice-ptt: key down -> ptt on'
        # 1) show/restore the overlay + the lazy sidecar start (Show-VoiceOverlay
        #    is idempotent: it adopts a live window and adopts or spawns the
        #    sidecar - the same path the tray item takes).
        try { Show-VoiceOverlay 'ptt' } catch { CLog "voice-ptt: overlay show failed: $($_.Exception.Message)" }
        # 2) the page cmd (the pending queue carries it when the page is not
        #    ready yet - the cold-start race).
        Post-VoiceOvHostMsg ((@{ type = 'cmd'; cmd = 'ptt'; on = $true } | ConvertTo-Json -Compress))
        # 3) arm the release detector (WM_HOTKEY never fires on key up).
        Start-VoicePttPollTimer
        return $true
    } catch {
        Log-Throttled 'voice-ptt hotkey' $_.Exception.Message
        return $true
    }
}

function Invoke-VoicePttRelease {
    # The key came up (the poll timer's verdict). Send the page ptt off; the
    # page finishes the utterance (the full buffered audio) and restores the
    # mic state PTT found.
    if (-not $script:voicePttOn) { return }
    $script:voicePttOn = $false
    CLog 'voice-ptt: key up -> ptt off'
    Post-VoiceOvHostMsg ((@{ type = 'cmd'; cmd = 'ptt'; on = $false } | ConvertTo-Json -Compress))
    Stop-VoicePttPollTimer
}

function Start-VoicePttPollTimer {
    # The 30 ms release detector: GetAsyncKeyState on the UI thread is a cheap
    # P/Invoke (no I/O - the poll tick's rule holds). The tick handler resolves
    # everything through $script: (the per-invocation child scope).
    if ($script:voicePttPollTimer) { try { $script:voicePttPollTimer.Start() } catch { } ; return }
    $t = New-Object System.Windows.Forms.Timer
    $t.Interval = 30
    $t.Add_Tick({
        param($snd, $e)
        try {
            if (-not $script:voicePttOn) { $snd.Stop(); return }
            $knob = Get-VoicePttKnob
            $kas = [int][BasaltPttHotkey]::GetAsyncKeyState($knob.vk)
            if ((($kas -band 0x8000) -eq 0)) { Invoke-VoicePttRelease }
        } catch { }
    })
    $script:voicePttPollTimer = $t
    try { $t.Start() } catch { }
}
function Stop-VoicePttPollTimer {
    try { if ($script:voicePttPollTimer) { $script:voicePttPollTimer.Stop() } } catch { }
}

function Post-VoiceOvHostMsg([string]$json) {
    # Deliver a host->page message: immediately when the page is ready
    # ($script:voiceOvReady - NavigationCompleted succeeded, so the page's
    # message listener is registered), otherwise QUEUE it - a 250 ms timer
    # drains the queue when the page becomes ready. The cold-start race: a PTT
    # press or a quick-prompts click while the overlay has never been opened
    # (the window + the sidecar + the page take a few seconds to exist) must
    # not lose the message.
    try {
        if ($script:voiceOvReady -and $script:voiceOvCtrl) {
            $core = $null
            try { $core = $script:voiceOvCtrl.CoreWebView2 } catch { }
            if ($core) {
                $core.PostWebMessageAsJson($json)
                return
            }
        }
    } catch { Log-Throttled 'voice-ptt post' $_.Exception.Message }
    if (-not $script:voiceOvPendingMsgs) {
        $script:voiceOvPendingMsgs = New-Object 'System.Collections.Generic.List[string]'
    }
    $script:voiceOvPendingMsgs.Add($json)
    if (-not $script:voiceOvPendingTimer) {
        $t = New-Object System.Windows.Forms.Timer
        $t.Interval = 250
        $t.Add_Tick({
            param($snd, $e)
            try {
                if (-not $script:voiceOvReady) { return }
                $list = $script:voiceOvPendingMsgs
                if (-not $list -or $list.Count -eq 0) { $snd.Stop(); return }
                $core = $null
                try { $core = $script:voiceOvCtrl.CoreWebView2 } catch { }
                if (-not $core) { return }
                foreach ($m in $list.ToArray()) { $core.PostWebMessageAsJson($m) }   # .ToArray(): the binder trap
                $list.Clear()
                $snd.Stop()
                CLog 'voice-ptt: pending host->page queue drained (the page is ready)'
            } catch { }
        })
        $script:voiceOvPendingTimer = $t
    }
    try { $script:voiceOvPendingTimer.Start() } catch { }
}

function Show-PttKeyDialog {
    # The tray 'Voice: set push-to-talk key...' dialog: captures the NEXT key
    # + the held modifiers (KeyPreview), writes voice.hotkey, re-registers the
    # global hotkey, emits voice.hotkey + toasts. FixedDialog; the captured
    # state rides the FORM (Add-Member - the closure-over-locals trap); OK/
    # Cancel resolve through the sender. The global hotkey is unregistered
    # while the dialog is open (capturing Ctrl+F1 must not fire the OLD
    # registration behind the dialog) and re-registered on close.
    try {
        $knob = Get-VoicePttKnob
        Unregister-VoicePttHotkey      # capturing Ctrl+F1 must not fire the OLD registration behind the dialog
        $f = New-Object System.Windows.Forms.Form
        $f.Text = 'Push-to-talk key'
        $f.BackColor = $Col.bg
        $f.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
        $f.ClientSize = New-Object System.Drawing.Size(360, 230)
        $f.StartPosition = 'CenterScreen'
        $f.ShowInTaskbar = $false
        $f.KeyPreview = $true
        $hdr = New-Object System.Windows.Forms.Label
        $hdr.Text = 'Push-to-talk key'
        $hdr.AutoSize = $true
        $hdr.ForeColor = $Col.text
        $hdr.Font = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
        $hdr.Location = New-Object System.Drawing.Point(14, 12)
        $f.Controls.Add($hdr)
        $cur = New-Object System.Windows.Forms.Label
        $cur.Text = "Current: $(if ($knob.enabled) { $knob.label } else { 'off' })"
        $cur.AutoSize = $true
        $cur.ForeColor = $Col.muted
        $cur.Location = New-Object System.Drawing.Point(14, 38)
        $f.Controls.Add($cur)
        $cap = New-Object System.Windows.Forms.Label
        $cap.Text = 'Press a key combination (with Ctrl/Alt/Shift/Win held)...'
        $cap.AutoSize = $true
        $cap.MaximumSize = New-Object System.Drawing.Size(332, 0)
        $cap.ForeColor = $Col.muted
        $cap.Location = New-Object System.Drawing.Point(14, 62)
        $f.Controls.Add($cap)
        $capVal = New-Object System.Windows.Forms.Label
        $capVal.Text = '(nothing captured yet)'
        $capVal.AutoSize = $true
        $capVal.ForeColor = $Col.green
        $capVal.Location = New-Object System.Drawing.Point(14, 84)
        $f.Controls.Add($capVal)
        $chk = New-Object System.Windows.Forms.CheckBox
        $chk.Text = 'Push-to-talk enabled'
        $chk.Checked = [bool]$knob.enabled
        $chk.AutoSize = $true
        $chk.ForeColor = $Col.text
        $chk.Location = New-Object System.Drawing.Point(14, 116)
        $f.Controls.Add($chk)
        $note = New-Object System.Windows.Forms.Label
        $note.Text = 'Hold the key to talk; release to send. Esc cancels.'
        $note.AutoSize = $true
        $note.ForeColor = $Col.muted
        $note.Font = New-Object System.Drawing.Font('Segoe UI', 8)
        $note.Location = New-Object System.Drawing.Point(14, 142)
        $f.Controls.Add($note)
        # the captured state rides the FORM (the closure trap - the handler
        # resolves through the sender, never a function local)
        $f | Add-Member -NotePropertyName PttOk -NotePropertyValue $false -Force
        $f | Add-Member -NotePropertyName PttCapVk -NotePropertyValue 0 -Force
        $f | Add-Member -NotePropertyName PttCapMods -NotePropertyValue '' -Force
        $f | Add-Member -NotePropertyName PttCapLabel -NotePropertyValue '' -Force
        $f | Add-Member -NotePropertyName PttCapLabelControl -NotePropertyValue $capVal -Force
        $f.Add_KeyDown({
            param($s, $e)
            try {
                if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Escape) { $s.Close(); return }
                $kc = $e.KeyCode
                if ($kc -in @([System.Windows.Forms.Keys]::ControlKey, [System.Windows.Forms.Keys]::ShiftKey,
                              [System.Windows.Forms.Keys]::Menu, [System.Windows.Forms.Keys]::LWin,
                              [System.Windows.Forms.Keys]::RWin)) { return }     # a modifier alone: wait for the real key
                # KeyEventArgs.Modifiers carries VK codes (not bit flags) - the
                # boolean properties + a GetAsyncKeyState probe for Win are the
                # reliable reads. Canonical order: Alt, Ctrl, Shift, Win.
                $mods = @()
                if ($e.Alt) { $mods += 'Alt' }
                if ($e.Control) { $mods += 'Ctrl' }
                if ($e.Shift) { $mods += 'Shift' }
                $winDown = ((([int][BasaltPttHotkey]::GetAsyncKeyState(0x5B) -band 0x8000) -ne 0) -or
                            (([int][BasaltPttHotkey]::GetAsyncKeyState(0x5C) -band 0x8000) -ne 0))
                if ($winDown) { $mods += 'Win' }
                $s.PttCapVk = [int]$e.KeyValue
                $s.PttCapMods = ($mods -join '+')
                $s.PttCapLabel = ((@($mods) + (Get-VkName ([int]$e.KeyValue))) -join '+')
                $s.PttCapLabelControl.Text = "Captured: $($s.PttCapLabel)   (press OK to keep)"
            } catch { }
        })
        $btnOk = New-Object System.Windows.Forms.Button
        $btnOk.Text = 'OK'
        $btnOk.Size = New-Object System.Drawing.Size(84, 26)
        $btnOk.Location = New-Object System.Drawing.Point(168, 176)
        $btnOk.Add_Click({ param($s) $frm = $s.FindForm(); $frm.PttOk = $true; $frm.Close() })
        $f.Controls.Add($btnOk)
        $btnCancel = New-Object System.Windows.Forms.Button
        $btnCancel.Text = 'Cancel'
        $btnCancel.Size = New-Object System.Drawing.Size(84, 26)
        $btnCancel.Location = New-Object System.Drawing.Point(260, 176)
        $btnCancel.Add_Click({ param($s) $s.FindForm().Close() })
        $f.Controls.Add($btnCancel)
        $f.AcceptButton = $btnOk
        $f.CancelButton = $btnCancel
        [void]$f.ShowDialog()
        $ok = [bool]$f.PttOk
        $newOn = [bool]$chk.Checked
        $newVk = if ($f.PttCapVk -gt 0) { [int]$f.PttCapVk } else { $knob.vk }
        $newMods = if ($f.PttCapMods) { [string]$f.PttCapMods } else { $knob.modifiers }
        $f.Dispose()
        if ($ok) {
            Set-StateField $script:state.voice 'hotkey' ([PSCustomObject]@{ enabled = $newOn; vk = $newVk; modifiers = $newMods })
            Save-State
            $newLabel = ((@($newMods -split '\+' | Where-Object { $_ }) + (Get-VkName $newVk)) -join '+')
            Write-Event 'ui' 'voice.hotkey' @{ enabled = $newOn; vk = $newVk; modifiers = $newMods; label = $newLabel; trigger = 'tray-dialog' } ''
            [void](Register-VoicePttHotkey 'tray-dialog')
            Toast 'Companion' $(if ($newOn) { "Push-to-talk key: $newLabel (hold to talk, release to send)." } else { 'Push-to-talk disabled - the hotkey is unregistered.' }) 'Info'
        } else {
            [void](Register-VoicePttHotkey 'tray-dialog-cancel')
        }
    } catch {
        CLog "ptt key dialog failed: $($_.Exception.Message)"
        try { [void](Register-VoicePttHotkey 'tray-dialog-error') } catch { }
    }
}

# ---------- tray + menu ----------
$script:cms = New-Object System.Windows.Forms.ContextMenuStrip

function Add-MenuGroup([string]$label, [string]$tip) {
    # A top-level GROUP item: enabled, opens its own submenu (the dropdown must
    # exist at build time - the empty-dropdown leaf trap noted below). The
    # 2026-12-29 declutter routes every non-primary item through one of these;
    # the fidelity harness (section 10) pins the structure.
    $g = New-Object System.Windows.Forms.ToolStripMenuItem($label)
    if ($tip) { $g.ToolTipText = $tip }
    $script:cms.Items.Add($g) | Out-Null
    return $g
}

function Rebuild-Menu {
    # 2026-12-29 declutter (user report: the flat ~24-item menu was "very
    # crowded and noisy"): THREE primary actions + SIX named groups; every item
    # keeps its handler + $script:mi* projection variable and its relative
    # order inside its group - only the PLACEMENT changed. The fidelity harness
    # (section 10) pins the new structure; the gate-window harness pins the
    # GitHub item's new home.
    $script:cms.Items.Clear()
    $script:miHeader = New-Object System.Windows.Forms.ToolStripMenuItem('(status)')
    $script:miHeader.Enabled = $false
    $script:cms.Items.Add($script:miHeader) | Out-Null
    $script:cms.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null

    # ---- the three primary actions (everything else lives in a group) ----
    $miDash = New-Object System.Windows.Forms.ToolStripMenuItem('Open dashboard')
    $miDash.Add_Click({ Show-Dashboard })
    $script:cms.Items.Add($miDash) | Out-Null

    # Floating voice companion (2026-12-15): opens the frameless topmost
    # overlay (web\voice\index.html via the voice sidecar on 8378). The sidecar
    # starts lazily on the first open and stays resident afterwards.
    $miVoice = New-Object System.Windows.Forms.ToolStripMenuItem('Voice companion')
    $miVoice.Add_Click({
        try { Show-VoiceOverlay 'tray' }
        catch { Toast 'Companion' "Could not open the voice overlay: $($_.Exception.Message)" 'Error' }
    })
    $script:cms.Items.Add($miVoice) | Out-Null

    # Resource gates (2026-12-19): the memory/GPU/disk window - PERMANENT, opens
    # any time (the same window the gate announcement auto-opens: what is
    # consuming the blocked resource + the End buttons to free it). Promoted to
    # a primary action by the declutter - it is the frequent one.
    $miRes = New-Object System.Windows.Forms.ToolStripMenuItem('Memory and resource usage...')
    $miRes.Add_Click({
        try { Show-GateWindow }
        catch { Toast 'Companion' "Could not open the resource window: $($_.Exception.Message)" 'Error' }
    })
    $script:cms.Items.Add($miRes) | Out-Null

    $script:cms.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null

    # ---- Server: the engine lifecycle + the suspend switch + the selectors +
    # the two secondary surfaces (the classic dashboard, the engine web UI) ----
    $gServer = Add-MenuGroup 'Server' 'Start / restart / stop, suspend memory, schedule, handoff, models, KV cache'

    # Start/Restart/Stop are mode-aware: in Strata mode they route through handoff.ps1
    # (the engine-aware tree filters never touch the other backend). The Start
    # path lives in Invoke-StartServer (shared with the scheduled start -
    # quickwins W1 #7 phase 2); Start/Restart clear the stop-aware marker,
    # Stop sets it (quickwins W1 #7: the red episode about a user-created
    # down state must not escalate).
    $script:miStart = New-Object System.Windows.Forms.ToolStripMenuItem('Start server')
    $script:miStart.Add_Click({
        try { Invoke-StartServer 'tray' }
        catch { Toast 'Companion' "Could not start the server: $($_.Exception.Message)" 'Error' }
    })
    $gServer.DropDownItems.Add($script:miStart) | Out-Null

    $script:miRestart = New-Object System.Windows.Forms.ToolStripMenuItem('Restart server')
    $script:miRestart.Add_Click({
        if ($script:mode -eq 'strata') {
            if ($script:IntentionalStop) { Set-IntentionalStop $false 'tray restart' }
            Start-Handoff 'RestartStrata' -baseConfig (Get-StrataBaseConfig); return
        }
        if (-not (Confirm-DiskSpace 'the server restart')) { return }   # M7 disk guard (wave 3)
        if ($script:IntentionalStop) { Set-IntentionalStop $false 'tray restart' }
        Set-BasaltDefaultOrder -Via 'restart'   # the resurrection re-reads the config: default model preloads, not FN
                                                # (quickwins W2 #24: the config-history snapshot's trigger names the caller)
        Stop-ServeTree | Out-Null
        $script:op = 'restart'; $script:opT0 = Get-Date; $script:opPhase = 0
        Toast 'Basalt' 'Restarting... if your launcher terminal is open it comes back by itself (~1-4 min).' 'Info'
    })
    $gServer.DropDownItems.Add($script:miRestart) | Out-Null

    $script:miStop = New-Object System.Windows.Forms.ToolStripMenuItem('Stop server')
    $script:miStop.Add_Click({
        # The stop-aware marker FIRST (quickwins W1 #7): the worker sees the
        # user-created down state the moment it lands and suppresses the red
        # escalation. Both modes - a Strata -LeaveDown handoff is the same
        # "stays down until you start it" intent.
        Set-IntentionalStop $true 'tray stop'
        if ($script:mode -eq 'strata') { Start-Handoff 'ToBasalt' -LeaveDown -baseConfig (Get-StrataBaseConfig); return }
        # Launcher FIRST (handoff.ps1's order): its crash-guard loop resurrects the serve tree with
        # backoff, so killing the tree alone never stays stopped (issue #1, 2026-12-09).
        Stop-Launchers | Out-Null
        Stop-ServeTree | Out-Null
        $script:op = 'stop'; $script:opT0 = Get-Date; $script:opPhase = 0; $script:opKills = 1
        Toast 'Basalt' 'Stopping the server and its launcher - it stays stopped; the chat pauses meanwhile.' 'Info'
    })
    $gServer.DropDownItems.Add($script:miStop) | Out-Null

    # 2026-12-29: the suspend/resume memory switch - the SAME op as the
    # dashboard's MEMORY panel (Start-Suspend/Resume-Suspend in suspend.ps1):
    # stop the engine + the voice sidecar, reclaim their RAM/VRAM, record what
    # was running; resume restores the last state. The label projects the
    # state (Update-MenuLabels).
    $script:miSuspend = New-Object System.Windows.Forms.ToolStripMenuItem('Suspend memory')
    $script:miSuspend.Add_Click({
        try {
            if (Test-SuspendActive) { Resume-Suspend 'tray' } else { Start-Suspend 'tray' }
        }
        catch { Toast 'Companion' "Could not toggle suspend: $($_.Exception.Message)" 'Error' }
    })
    $gServer.DropDownItems.Add($script:miSuspend) | Out-Null

    # Quickwins W1 #7 phase 2 (2026-12-28): the one-shot scheduled start -
    # the dialog writes notifications.scheduledStart {date,time}; the poll
    # tick (timers.ps1) fires Invoke-StartServer once when the clock passes
    # (date-latched, op-guarded) and emits server.scheduled-start.
    $script:miSchedStart = New-Object System.Windows.Forms.ToolStripMenuItem('Schedule start...')
    $script:miSchedStart.Add_Click({
        try { Show-ScheduleStartDialog }
        catch { Toast 'Companion' "Could not open the schedule dialog: $($_.Exception.Message)" 'Error' }
    })
    $gServer.DropDownItems.Add($script:miSchedStart) | Out-Null

    $script:miHandoff = New-Object System.Windows.Forms.ToolStripMenuItem('Handoff to Strata (port 8081)')
    $script:miHandoff.Add_Click({
        if ($script:mode -eq 'basalt') { Start-Handoff 'ToStrata' -baseConfig (Get-StrataBaseConfig) }
        else { Start-Handoff 'ToBasalt' -baseConfig (Get-StrataBaseConfig) }
    })
    $gServer.DropDownItems.Add($script:miHandoff) | Out-Null

    # Models: the full-stack selector (Basalt entries + Strata base profiles, current marked).
    # NB: a ToolStripMenuItem with an EMPTY dropdown is a leaf (HasDropDownItems=False): no arrow,
    # no DropdownOpened - the submenu must exist at build time, and is rebuilt on every open.
    $script:miModels = New-Object System.Windows.Forms.ToolStripMenuItem('Models')
    try { Build-ModelsSubmenu $script:miModels } catch { CLog "models submenu (initial build): $($_.Exception.Message)" }
    $script:miModels.Add_DropdownOpened({ try { Build-ModelsSubmenu $script:miModels } catch { CLog "models submenu: $($_.Exception.Message)" } })
    $gServer.DropDownItems.Add($script:miModels) | Out-Null

    # KV cache: presets + the fine-tune window (current values, cost per 1k tokens). Same leaf trap.
    $script:miKv = New-Object System.Windows.Forms.ToolStripMenuItem('KV cache')
    try { Build-KvSubmenu $script:miKv } catch { CLog "kv submenu (initial build): $($_.Exception.Message)" }
    $script:miKv.Add_DropdownOpened({ try { Build-KvSubmenu $script:miKv } catch { CLog "kv submenu: $($_.Exception.Message)" } })
    $gServer.DropDownItems.Add($script:miKv) | Out-Null

    # Explicit classic entry (2026-12-13): 'Open dashboard' prefers the WebView2 window;
    # this one always opens the GDI+ window (also the automatic fallback target).
    $miDashCl = New-Object System.Windows.Forms.ToolStripMenuItem('Open classic dashboard')
    $miDashCl.Add_Click({ Show-ClassicDashboard })
    $gServer.DropDownItems.Add($miDashCl) | Out-Null

    # Basalt serves a full web dashboard at the port root (issue #4, 2026-12-09: the menu had no
    # entry for it). Port 8081 in both modes - Strata aliases it during a handoff.
    $miWeb = New-Object System.Windows.Forms.ToolStripMenuItem('Open website (web UI)')
    $miWeb.Add_Click({
        try { Start-Process 'http://127.0.0.1:8081/' } catch { Toast 'Companion' "Could not open the browser: $($_.Exception.Message)" 'Error' }
    })
    $gServer.DropDownItems.Add($miWeb) | Out-Null

    # ---- Voice: everything around the overlay + the sidecar ----
    $gVoice = Add-MenuGroup 'Voice' 'Overlay, sidecar state, push-to-talk key, quick prompts'

    $miVoiceHide = New-Object System.Windows.Forms.ToolStripMenuItem('Hide voice overlay')
    $miVoiceHide.Add_Click({
        try { if ($script:voiceOvWin -and -not $script:voiceOvWin.IsDisposed) { $script:voiceOvWin.Hide() } } catch { }
    })
    $gVoice.DropDownItems.Add($miVoiceHide) | Out-Null

    # Voice service health (projected by Update-VoiceServiceState on the poll
    # tick; 'off' until the first overlay open - the sidecar is lazy by design).
    $script:miVoiceSvc = New-Object System.Windows.Forms.ToolStripMenuItem('Voice service: off')
    $script:miVoiceSvc.Enabled = $false
    $gVoice.DropDownItems.Add($script:miVoiceSvc) | Out-Null

    # Quickwins W4 #18 (2026-12-29): the push-to-talk key setting - the dialog
    # captures the next key + the held modifiers and writes voice.hotkey
    # (schema v5); the label projects the current knob (Update-MenuLabels).
    # The global hotkey itself: Register-VoicePttHotkey (hidden owner form +
    # the WM_HOTKEY message filter; the entry script initializes it).
    $script:miVoicePtt = New-Object System.Windows.Forms.ToolStripMenuItem('Voice: set push-to-talk key...')
    $script:miVoicePtt.Add_Click({
        try { Show-PttKeyDialog }
        catch { Toast 'Companion' "Could not open the push-to-talk settings: $($_.Exception.Message)" 'Error' }
    })
    $gVoice.DropDownItems.Add($script:miVoicePtt) | Out-Null

    # Quickwins W4 #19 (2026-12-29): the quick-prompt macros - PAGE-SIDE only
    # (localStorage basalt.voice.macros; web\voice\index.html). The item
    # focuses the overlay and posts {type:"cmd",cmd:"showMacros"} (the pending
    # queue carries it when the page is not ready yet - the cold-start race).
    $script:miVoiceMacros = New-Object System.Windows.Forms.ToolStripMenuItem('Voice quick prompts...')
    $script:miVoiceMacros.Add_Click({
        try {
            Show-VoiceOverlay 'tray-macros'
            Post-VoiceOvHostMsg ((@{ type = 'cmd'; cmd = 'showMacros' } | ConvertTo-Json -Compress))
        }
        catch { Toast 'Companion' "Could not open the quick prompts: $($_.Exception.Message)" 'Error' }
    })
    $gVoice.DropDownItems.Add($script:miVoiceMacros) | Out-Null

    # Audit P4a (2026-12-29): confirm-before-act for the voice desktop tools -
    # the checkable voice.confirmActions toggle (schema v7). The sidecar reads
    # the knob live from state.json (60 s cache): ON = open_app / activate_window
    # show an Approve/Deny card on the overlay before they run. OFF by default.
    $script:miVoiceConfirm = New-Object System.Windows.Forms.ToolStripMenuItem('Confirm before desktop actions')
    $script:miVoiceConfirm.Add_Click({
        try {
            $on = -not (Get-VoiceConfirmKnob)
            if (-not $script:state.PSObject.Properties['voice']) {
                Set-StateField $script:state 'voice' ([PSCustomObject]@{ confirmActions = $on })
            } else {
                Set-StateField $script:state.voice 'confirmActions' $on
            }
            Save-State
            Write-Event 'ui' 'voice.confirm' @{ enabled = $on; trigger = 'tray' } ''
            if ($script:miVoiceConfirm) { $script:miVoiceConfirm.Checked = $on }
            Toast 'Companion' $(if ($on) {
                'Desktop actions (open app / bring a window to front) will ask for your confirmation on the voice overlay before they run.'
            } else {
                'Desktop actions run without confirmation again.'
            }) 'Info'
        } catch { Toast 'Companion' "Could not toggle the confirm knob: $($_.Exception.Message)" 'Error' }
    })
    $gVoice.DropDownItems.Add($script:miVoiceConfirm) | Out-Null

    # ---- Remote access: everything gateway (Wave A + Wave B) ----
    $gRemote = Add-MenuGroup 'Remote access' 'Gateway verdict, restart, on/off, token rotation'

    # Wave A (G2): the composite remote-access verdict (caddy + tailscale + token +
    # backend), projected to $script:gatewayState by status.ps1 from the worker's
    # slow-cadence probe. $null until the first probe -> 'pending' (Rebuild-Menu runs at
    # load, before any snapshot exists); Update-MenuLabels keeps verdict + detail fresh.
    $script:miGateway = New-Object System.Windows.Forms.ToolStripMenuItem('Gateway: pending')
    $script:miGateway.Enabled = $false
    $gRemote.DropDownItems.Add($script:miGateway) | Out-Null

    # Wave A (G4): the restart action - validate -> kill -> autostart.vbs -> verify, in a
    # hidden runner (fire-and-forget; the result watch lives in timers.ps1). Deliberately
    # NOT op-gated: a gateway restart never touches the backend (different failure
    # domain), so it stays clickable during a handoff/restart op.
    $script:miGwRestart = New-Object System.Windows.Forms.ToolStripMenuItem('Restart gateway')
    $script:miGwRestart.Add_Click({
        try { Start-GatewayRestart 'tray' } catch { Toast 'Gateway' "Could not start the gateway restart: $($_.Exception.Message)" 'Error' }
    })
    $gRemote.DropDownItems.Add($script:miGwRestart) | Out-Null

    # Wave B (S4): remote access on/off. The toggle sets $script:GatewayWanted (the
    # worker's Get-GatewayStatus reads it for the 'off' verdict), mirrors it to the
    # worker's Ctl + a marker file outside the repo, and stops/starts caddy (the only
    # supported start path stays autostart.vbs). 'off' is a FIRST-CLASS displayed
    # state (verdict OFF on every surface), never a mystery outage. Deliberately NOT
    # op-gated: like the gateway restart, it never touches the backend.
    $script:miGwRemote = New-Object System.Windows.Forms.ToolStripMenuItem('Remote access: on')
    $script:miGwRemote.Add_Click({
        try {
            $cur = if ($null -ne $script:GatewayWanted) { [bool]$script:GatewayWanted } else { $true }
            Set-GatewayWanted (-not $cur) 'tray'
        } catch { Toast 'Gateway' "Could not toggle remote access: $($_.Exception.Message)" 'Error' }
    })
    $gRemote.DropDownItems.Add($script:miGwRemote) | Out-Null

    # Wave B (S3): token rotation - the repo's scripts\rotate-token.ps1 is the ONLY
    # supported path (it writes the token, re-grants the user+SYSTEM ACL, restarts the
    # gateway via autostart.vbs and verifies). Hidden runner + result file (the
    # restart pattern); on success the new token is copied to the clipboard and shown
    # with the client-apiKey reminder. events.jsonl carries token.rotate ->
    # token.rotated/.failed under ONE corr GUID (fingerprint only, never the value).
    $script:miGwRotate = New-Object System.Windows.Forms.ToolStripMenuItem('Rotate token')
    $script:miGwRotate.Add_Click({
        try { Start-GatewayRotate 'tray' } catch { Toast 'Gateway' "Could not start the token rotation: $($_.Exception.Message)" 'Error' }
    })
    $gRemote.DropDownItems.Add($script:miGwRotate) | Out-Null

    # ---- Notifications: the quiet-hours window + the one-shot mute ----
    $gNotify = Add-MenuGroup 'Notifications' 'Quiet hours + the one-shot mute'

    # Quickwins W1 #11 (2026-12-28): quiet hours - the state item (label
    # projected by Update-MenuLabels; the click opens the settings form:
    # enable + two time selectors) + the one-shot mute (a dated marker the
    # policy test honours; the marker lives OUTSIDE the repo, the
    # GwOffMarker precedent).
    $script:miQuiet = New-Object System.Windows.Forms.ToolStripMenuItem('Quiet hours: off')
    $script:miQuiet.Add_Click({
        try { Show-QuietHoursSettings }
        catch { Toast 'Companion' "Could not open the quiet-hours settings: $($_.Exception.Message)" 'Error' }
    })
    $gNotify.DropDownItems.Add($script:miQuiet) | Out-Null

    $script:miMute = New-Object System.Windows.Forms.ToolStripMenuItem('Mute for 1 hour')
    $script:miMute.Add_Click({
        try {
            if (Set-NotifyMute 60) {
                $until = (Get-Date).AddMinutes(60)
                Write-Event 'ui' 'notify.mute' @{ minutes = 60; until = $until.ToString('yyyy-MM-dd HH:mm:ss'); trigger = 'tray' } ''
                Toast 'Companion' "Muted for 1 hour - local toasts + the gate-window auto-open wait until $($until.ToString('HH:mm')). ntfy keeps firing." 'Info'
                try { Update-MenuLabels } catch {}
            } else { Toast 'Companion' 'Could not write the mute marker.' 'Warning' }
        } catch { Toast 'Companion' "Mute failed: $($_.Exception.Message)" 'Error' }
    })
    $gNotify.DropDownItems.Add($script:miMute) | Out-Null

    # ---- Files & logs: everything to OPEN ----
    $gFiles = Add-MenuGroup 'Files & logs' 'Event log, run/engine logs, config, analytics, runbook'

    # Quickwins W2 #16 (2026-12-28): the unified log & event viewer - ONE
    # read-only window over events.jsonl (filters + search + corr-episode
    # grouping; the detail pane pretty-prints the selected event).
    $miEvtLog = New-Object System.Windows.Forms.ToolStripMenuItem('View event log...')
    $miEvtLog.Add_Click({
        try { Show-EventViewer }
        catch { Toast 'Companion' "Could not open the event viewer: $($_.Exception.Message)" 'Error' }
    })
    $gFiles.DropDownItems.Add($miEvtLog) | Out-Null

    $miLog = New-Object System.Windows.Forms.ToolStripMenuItem("Open today's run-log")
    $miLog.Add_Click({
        $p = Join-Path $RunLogDir ("run-$(Get-Date -Format yyyyMMdd).log")
        if (Test-Path $p) { Start-Process notepad.exe $p } else { Toast 'Basalt' 'No run-log for today yet.' 'Warning' }
    })
    $gFiles.DropDownItems.Add($miLog) | Out-Null

    $miEl = New-Object System.Windows.Forms.ToolStripMenuItem('Open engine log')
    $miEl.Add_Click({
        $p = if ($script:mode -eq 'strata') { $HoEngineLog } else { $script:engineLog }
        if ($p -and (Test-Path $p)) { Start-Process notepad.exe $p }
        else { Toast 'Companion' 'Engine log not found.' 'Warning' }
    })
    $gFiles.DropDownItems.Add($miEl) | Out-Null

    $miCfg = New-Object System.Windows.Forms.ToolStripMenuItem('Open basalt_config.json')
    $miCfg.Add_Click({ Start-Process notepad.exe "$BasaltDir\basalt_config.json" })
    $gFiles.DropDownItems.Add($miCfg) | Out-Null

    $miAn = New-Object System.Windows.Forms.ToolStripMenuItem('Open analytics folder')
    $miAn.Add_Click({
        try {
            if (-not (Test-Path $AnalyticsDir)) { New-Item -ItemType Directory -Path $AnalyticsDir -Force | Out-Null }
            Invoke-Item $AnalyticsDir
        } catch { Toast 'Companion' "Could not open the analytics folder: $($_.Exception.Message)" 'Error' }
    })
    $gFiles.DropDownItems.Add($miAn) | Out-Null

    $miRb = New-Object System.Windows.Forms.ToolStripMenuItem('Open RUNBOOK.md')
    $miRb.Add_Click({ Invoke-Item "$BasaltDir\RUNBOOK.md" })
    $gFiles.DropDownItems.Add($miRb) | Out-Null

    # ---- Health & repair: diagnostics + updates + the project links ----
    $gHealth = Add-MenuGroup 'Health & repair' 'Diagnostics, doctor, crash bundle, config history, updates, GitHub'

    # Companion health (fidelity pass): read-only panel - uptime, pid, engine/model,
    # last status error, watchdog task state and the key file paths.
    $script:miHealth = New-Object System.Windows.Forms.ToolStripMenuItem('Companion health')
    $script:miHealth.Add_Click({ Show-CompanionHealth })
    $gHealth.DropDownItems.Add($script:miHealth) | Out-Null

    # M9 (wave 6): doctor.ps1 - the read-only self-diagnostic. -NoExit keeps the
    # report window open until the user closes it.
    $miDoc = New-Object System.Windows.Forms.ToolStripMenuItem('Run doctor (self-diagnostic)')
    $miDoc.Add_Click({
        try { Start-Process -FilePath $PwshExe -ArgumentList '-NoProfile', '-STA', '-NoExit', '-File', "$Dir\doctor.ps1" }
        catch { Toast 'Companion' "Could not start doctor: $($_.Exception.Message)" 'Error' }
    })
    $gHealth.DropDownItems.Add($miDoc) | Out-Null

    # Quickwins W2 #9 (2026-12-28): the crash-snapshot bundle - the RUNBOOK's
    # "If it's slow again" ritual in one click: log tails + config copies + a
    # read-only doctor run zipped into C:\Basalt\crash-reports (hidden runner,
    # fire-and-forget; the completion toast carries the zip path).
    $miCrash = New-Object System.Windows.Forms.ToolStripMenuItem('Create crash report bundle')
    $miCrash.Add_Click({
        try { New-CrashBundle 'tray' }
        catch { Toast 'Companion' "Could not start the crash bundle: $($_.Exception.Message)" 'Error' }
    })
    $gHealth.DropDownItems.Add($miCrash) | Out-Null

    # Quickwins W2 #24 (2026-12-28): the config history - every config write
    # snapshots basalt_config.json first (config-history\); this window lists
    # the snapshots, diffs them against the live config and restores a version
    # through the normal validated path.
    $miCfgHist = New-Object System.Windows.Forms.ToolStripMenuItem('Config history...')
    $miCfgHist.Add_Click({
        try { Show-ConfigHistoryWindow }
        catch { Toast 'Companion' "Could not open the config history: $($_.Exception.Message)" 'Error' }
    })
    $gHealth.DropDownItems.Add($miCfgHist) | Out-Null

    $miUpd = New-Object System.Windows.Forms.ToolStripMenuItem('Check for updates now')
    $miUpd.Add_Click({ Check-Updates })
    $gHealth.DropDownItems.Add($miUpd) | Out-Null

    # 2026-12-21: permanent GitHub entry. The dynamic "Release notes" item only
    # exists while an update is pending, which left no way to reach Basalt's
    # GitHub page when everything is up to date (the 2026-12-21 report).
    $miGit = New-Object System.Windows.Forms.ToolStripMenuItem('Basalt on GitHub')
    $miGit.Add_Click({ Start-Process 'https://github.com/jesdga95/basalt' })
    $gHealth.DropDownItems.Add($miGit) | Out-Null

    $script:cms.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null

    $script:miGaps = New-Object System.Windows.Forms.ToolStripMenuItem('gap warnings today: 0')
    $script:miGaps.Enabled = $false
    $script:cms.Items.Add($script:miGaps) | Out-Null

    $script:cms.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null
    $miExit = New-Object System.Windows.Forms.ToolStripMenuItem('Exit companion')
    $miExit.Add_Click({
        $script:reallyExit = $true
        if ($script:dashboard) { $script:dashboard.Close() }
        try { Close-Wv2Dashboard } catch {}
        try { Close-VoiceOverlay } catch {}
        try { Stop-VoiceService 'exit' } catch {}
        try { Stop-Worker } catch {}
        try { $script:tray.Visible = $false; $script:tray.Dispose() } catch {}
        [System.Windows.Forms.Application]::Exit()
    })
    $script:cms.Items.Add($miExit) | Out-Null
    Update-MenuDynamic
}
function Update-MenuLabels {
    # Cheap label/enabled pass for the poll tick (not the full rebuild with release notes)
    if ($script:miStart) {
        $script:miStart.Text  = if ($script:mode -eq 'strata') { 'Start Strata (handoff)' } else { 'Start server' }
        $script:miRestart.Text = if ($script:mode -eq 'strata') { 'Restart Strata (drain + reload)' } else { 'Restart server' }
        $script:miStop.Text   = if ($script:mode -eq 'strata') { 'Stop Strata (leave down)' } else { 'Stop server' }
    }
    if ($script:miHandoff) {
        $script:miHandoff.Text = if ($script:mode -eq 'basalt') { 'Handoff to Strata (port 8081)' } else { 'Hand back to Basalt (port 8081)' }
        $script:miHandoff.Enabled = -not $script:op
    }
    if ($script:miKv) {
        # Null-tolerant like every other projection: a harness tree without
        # kv.ps1 (the window probe dot-sources tray.ps1) degrades to the built
        # label via the catch, never throws the tick.
        try {
            $kv = Get-KvInfo
            if ($kv) { $script:miKv.Text = "KV cache: $($kv.kv) @ $($kv.ctx) ($($kv.backend))" }
            else { $script:miKv.Text = 'KV cache' }
        } catch { Log-Throttled 'kv menu item' $_.Exception.Message }
    }
    # Wave A (G2): the gateway verdict item - tooltip carries the worker's detail line.
    # $script:gatewayState is $null until the first probe: 'pending', never throws.
    if ($script:miGateway) {
        try {
            $g = $script:gatewayState
            if ($g -and $g.verdict) {
                $script:miGateway.Text = "Gateway: $($g.verdict)"
                $script:miGateway.ToolTipText = [string]$g.detail
            } else {
                $script:miGateway.Text = 'Gateway: pending'
                $script:miGateway.ToolTipText = 'waiting for the first gateway probe (worker slow cadence)'
            }
        } catch { Log-Throttled 'gateway menu item' $_.Exception.Message }
    }
    # Wave B (S4): the remote-access toggle reflects the intent flag (gateway.ps1
    # initialises it $true; the marker file outside the repo survives a companion
    # restart). Never throws when the variable is absent (harnesses).
    if ($script:miGwRemote) {
        try {
            $wanted = if ($null -ne $script:GatewayWanted) { [bool]$script:GatewayWanted } else { $true }
            if ($wanted) {
                $script:miGwRemote.Text = 'Remote access: on'
                $script:miGwRemote.ToolTipText = 'Turn remote access OFF (stops caddy on purpose - the probe then reports OFF)'
            } else {
                $script:miGwRemote.Text = 'Remote access: off'
                $script:miGwRemote.ToolTipText = 'Turn remote access back ON (starts caddy via autostart.vbs)'
            }
        } catch { Log-Throttled 'remote toggle item' $_.Exception.Message }
    }
    # Quickwins W1 #11 (2026-12-28): the quiet-hours state item + the mute
    # item's expiry label. Null-tolerant like every other projection (an
    # absent policy - e.g. a harness tree without notify.ps1 - degrades to
    # the built label via the catch; the state item never throws the tick).
    if ($script:miQuiet) {
        try {
            $pol = Get-NotifyPolicy $script:state
            if ($pol.quietEnabled) {
                $script:miQuiet.Text = "Quiet hours: on ($($pol.quietStart)-$($pol.quietEnd))"
                $script:miQuiet.ToolTipText = 'Click to change. Local toasts + the gate-window auto-open wait until the window ends; ntfy keeps firing.'
            } else {
                $script:miQuiet.Text = 'Quiet hours: off'
                $script:miQuiet.ToolTipText = 'Click to set a quiet window (e.g. 22:00-08:00, midnight wrap included).'
            }
        } catch { Log-Throttled 'quiet menu item' $_.Exception.Message }
    }
    if ($script:miMute) {
        try {
            $muteUntil = Get-NotifyMuteUntil (Get-Date)
            if ($muteUntil) {
                $script:miMute.Text = "Muted until $($muteUntil.ToString('HH:mm'))"
                $script:miMute.ToolTipText = 'The one-shot mute is active - local toasts wait. Click to mute for another hour.'
            } else {
                $script:miMute.Text = 'Mute for 1 hour'
                $script:miMute.ToolTipText = 'One-shot: local toasts + the gate-window auto-open wait for an hour. ntfy keeps firing.'
            }
        } catch { Log-Throttled 'mute menu item' $_.Exception.Message }
    }
    # Quickwins W1 #7 phase 2: the schedule item reflects a pending
    # one-shot (null-tolerant; the marker clears when it fires).
    if ($script:miSchedStart) {
        try {
            $sched = $null
            if ($script:state -and $script:state.PSObject.Properties['notifications'] -and
                $script:state.notifications -and $script:state.notifications.PSObject.Properties['scheduledStart']) {
                $sched = $script:state.notifications.scheduledStart
            }
            if ($sched -and $sched.date -and $sched.time) {
                $script:miSchedStart.Text = "Scheduled start: $([string]$sched.date) $([string]$sched.time)"
                $script:miSchedStart.ToolTipText = 'Fires once when the clock passes. Click to change (or let it fire - it clears itself).'
            } else {
                $script:miSchedStart.Text = 'Schedule start...'
                $script:miSchedStart.ToolTipText = 'One-shot: starts the server at a date+time you pick.'
            }
        } catch { Log-Throttled 'schedule menu item' $_.Exception.Message }
    }
    # Quickwins W4 #18 (2026-12-29): the PTT key item projects the knob
    # (null-tolerant like every other projection - a harness tree without the
    # voice block degrades to the built label via the catch).
    if ($script:miVoicePtt) {
        try {
            $knob = Get-VoicePttKnob
            if (-not $knob.enabled) {
                $script:miVoicePtt.Text = 'Voice: set push-to-talk key (off)'
                $script:miVoicePtt.ToolTipText = 'Push-to-talk is disabled. Click to enable + set the hold-to-talk key.'
            } elseif ($script:voicePttRegistered) {
                $script:miVoicePtt.Text = "Voice: set push-to-talk key ($($knob.label))"
                $script:miVoicePtt.ToolTipText = 'Hold the key to talk, release to send. Click to change.'
            } else {
                $script:miVoicePtt.Text = "Voice: set push-to-talk key ($($knob.label) - not active)"
                $script:miVoicePtt.ToolTipText = "$($script:voicePttRegFailed) Click to change."
            }
        } catch { Log-Throttled 'ptt menu item' $_.Exception.Message }
    }
    # 2026-12-29: the suspend/resume item projects the suspend state (the
    # label names the ACTION, the remote-access toggle pattern). Null-tolerant
    # like every other projection: a harness tree without suspend.ps1 degrades
    # to the built label via the catch, never throws the tick.
    if ($script:miSuspend) {
        try {
            if (Test-SuspendActive) {
                $script:miSuspend.Text = 'Resume - restore last state'
                $script:miSuspend.ToolTipText = 'Restart what was running when you suspended (the recorded backend + voice). Click to resume.'
            } else {
                $script:miSuspend.Text = 'Suspend memory'
                $script:miSuspend.ToolTipText = 'Stop the engine + the voice sidecar and reclaim their RAM/VRAM. The companion keeps running; resume restores the last state.'
            }
        } catch { Log-Throttled 'suspend menu item' $_.Exception.Message }
    }
    # Audit P4a (2026-12-29): the confirm-before-act toggle projects the knob
    # (checked state + tooltip). Null-tolerant like every other projection: a
    # harness tree without the knob degrades to unchecked, never throws.
    if ($script:miVoiceConfirm) {
        try {
            $cfOn = Get-VoiceConfirmKnob
            $script:miVoiceConfirm.Checked = $cfOn
            $script:miVoiceConfirm.ToolTipText = $(if ($cfOn) {
                'ON - open_app / activate_window wait for your Approve/Deny on the voice overlay (state: voice.confirmActions). Click to turn off.'
            } else {
                'OFF - desktop actions run immediately. Click to require confirmation on the overlay first.'
            })
        } catch { Log-Throttled 'confirm menu item' $_.Exception.Message }
    }
    foreach ($it in @($script:miStart, $script:miRestart, $script:miStop, $script:miSuspend)) { if ($it) { $it.Enabled = -not $script:op } }
}
function Update-MenuDynamic {
    Update-MenuLabels
    if ($script:miGaps) { $script:miGaps.Text = "gap warnings today: $($script:gapToday)  -  RAM alerts: $($script:ramToday)" }
    foreach ($key in @($script:menuUpdates.Keys)) { $script:cms.Items.Remove($script:menuUpdates[$key]) | Out-Null }
    $script:menuUpdates = @{}
    $e = $script:state.engine
    if ($e.notified) {
        # 2026-12-19 (user decision): fixed stable link - /releases/latest always
        # resolves to the newest release; the detected version stays in the label.
        # (Was: $e.url, the version-pinned tag captured at detection time.)
        $updUrl = if ($script:ReleaseLatestUrl) { $script:ReleaseLatestUrl } else { $e.url }
        $mi = New-Object System.Windows.Forms.ToolStripMenuItem(([string][char]0x2B06) + " Update available - Release notes: Basalt $($e.notified)")
        $mi.Tag = $updUrl
        $mi.Add_Click({ param($s) Start-Process $s.Tag })
        $script:cms.Items.Add($mi) | Out-Null
        $script:menuUpdates['engine'] = $mi
    }
    foreach ($pname in $script:state.packs.PSObject.Properties.Name) {
        $p = $script:state.packs.$pname
        if ($p.notified) {
            $mi = New-Object System.Windows.Forms.ToolStripMenuItem("HF page: $pname")
            $mi.Tag = "https://huggingface.co/$($p.repo)/tree/main"
            $mi.Add_Click({ param($s) Start-Process $s.Tag })
            $script:cms.Items.Add($mi) | Out-Null
            $script:menuUpdates[$pname] = $mi
        }
    }
}

$script:tray = New-Object System.Windows.Forms.NotifyIcon
$script:tray.Text = 'Basalt companion'
$script:tray.ContextMenuStrip = $script:cms
$script:tray.Icon = $script:icons.red
$script:tray.Add_MouseClick({ param($sender, $e) if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) { Show-Dashboard } })
$script:tray.Visible = $true

Rebuild-Menu