# basalt-companion module: tray icon, toast, context menu, menu rebuild (entry: basalt-companion.ps1)
# Moved verbatim from the monolith (original lines 261-291 + 1296-1297 + 1330-1502) in the module-split refactor.
# Dot-sourced by the entry script - never run standalone.
# Visual-fidelity pass (2026-12-12): crafted multi-size tray icon, WinRT native toasts
# (with the legacy balloon as fallback), 'Companion health' menu item. Signatures kept:
# Toast(title, text, kind), Set-TrayText, Rebuild-Menu, Update-MenuLabels,
# Update-MenuDynamic; $script:icons stays @{green/yellow/red}.
function Set-TrayText([string]$t) {
    # NotifyIcon.Text has a hard 127-char cap - exceeding it threw the poll tick
    # while a handoff progress line was showing.
    try {
        if ($t -and $t.Length -gt 127) { $t = $t.Substring(0, 124) + '...' }
        $script:tray.Text = $t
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
        $f.ClientSize = New-Object System.Drawing.Size(420, 300)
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
        $btn.Location = New-Object System.Drawing.Point(322, 260)
        $btn.Add_Click({ $f.Close() })
        $f.Controls.Add($btn)
        [void]$f.ShowDialog()
        $f.Dispose()
    } catch { CLog "health panel failed: $($_.Exception.Message)" }
}

# ---------- tray + menu ----------
$script:cms = New-Object System.Windows.Forms.ContextMenuStrip

function Rebuild-Menu {
    $script:cms.Items.Clear()
    $script:miHeader = New-Object System.Windows.Forms.ToolStripMenuItem('(status)')
    $script:miHeader.Enabled = $false
    $script:cms.Items.Add($script:miHeader) | Out-Null
    $script:cms.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null

    $miDash = New-Object System.Windows.Forms.ToolStripMenuItem('Open dashboard')
    $miDash.Add_Click({ Show-Dashboard })
    $script:cms.Items.Add($miDash) | Out-Null

    # Explicit classic entry (2026-12-13): 'Open dashboard' prefers the WebView2 window;
    # this one always opens the GDI+ window (also the automatic fallback target).
    $miDashCl = New-Object System.Windows.Forms.ToolStripMenuItem('Open classic dashboard')
    $miDashCl.Add_Click({ Show-ClassicDashboard })
    $script:cms.Items.Add($miDashCl) | Out-Null

    # Basalt serves a full web dashboard at the port root (issue #4, 2026-12-09: the menu had no
    # entry for it). Port 8081 in both modes - Strata aliases it during a handoff.
    $miWeb = New-Object System.Windows.Forms.ToolStripMenuItem('Open website (web UI)')
    $miWeb.Add_Click({
        try { Start-Process 'http://127.0.0.1:8081/' } catch { Toast 'Companion' "Could not open the browser: $($_.Exception.Message)" 'Error' }
    })
    $script:cms.Items.Add($miWeb) | Out-Null

    # Start/Restart/Stop are mode-aware: in Strata mode they route through handoff.ps1
    # (the engine-aware tree filters never touch the other backend).
    $script:miStart = New-Object System.Windows.Forms.ToolStripMenuItem('Start server')
    $script:miStart.Add_Click({
        if ($script:mode -eq 'strata') {
            if ($script:statusOk) { Toast 'Strata' 'The server is already running.' 'Info'; return }
            Start-Handoff 'ToStrata' -baseConfig (Get-StrataBaseConfig); return
        }
        if (((Get-ServeRoots).Count -gt 0) -or $script:statusOk) { Toast 'Basalt' 'The server is already running.' 'Info'; return }
        if (-not (Confirm-DiskSpace 'the server start')) { return }   # M7 disk guard (wave 3)
        $def = Get-BasaltDefaultEntry
        $defLbl = if ($def -and $script:modelPretty.ContainsKey($def.name)) { $script:modelPretty[$def.name] } elseif ($def) { $def.name } else { '' }
        Start-Launcher
        $script:op = 'restart'; $script:opT0 = Get-Date; $script:opPhase = 0
        Toast 'Basalt' $(if ($defLbl) { "Starting the server - $defLbl preloads first (the default model); load takes a few minutes." } else { 'Starting the server (run-basalt.ps1)... model load takes a few minutes.' }) 'Info'
    })
    $script:cms.Items.Add($script:miStart) | Out-Null

    $script:miRestart = New-Object System.Windows.Forms.ToolStripMenuItem('Restart server')
    $script:miRestart.Add_Click({
        if ($script:mode -eq 'strata') { Start-Handoff 'RestartStrata' -baseConfig (Get-StrataBaseConfig); return }
        if (-not (Confirm-DiskSpace 'the server restart')) { return }   # M7 disk guard (wave 3)
        Set-BasaltDefaultOrder   # the resurrection re-reads the config: default model preloads, not FN
        Stop-ServeTree | Out-Null
        $script:op = 'restart'; $script:opT0 = Get-Date; $script:opPhase = 0
        Toast 'Basalt' 'Restarting... if your launcher terminal is open it comes back by itself (~1-4 min).' 'Info'
    })
    $script:cms.Items.Add($script:miRestart) | Out-Null

    $script:miStop = New-Object System.Windows.Forms.ToolStripMenuItem('Stop server')
    $script:miStop.Add_Click({
        if ($script:mode -eq 'strata') { Start-Handoff 'ToBasalt' -LeaveDown -baseConfig (Get-StrataBaseConfig); return }
        # Launcher FIRST (handoff.ps1's order): its crash-guard loop resurrects the serve tree with
        # backoff, so killing the tree alone never stays stopped (issue #1, 2026-12-09).
        Stop-Launchers | Out-Null
        Stop-ServeTree | Out-Null
        $script:op = 'stop'; $script:opT0 = Get-Date; $script:opPhase = 0; $script:opKills = 1
        Toast 'Basalt' 'Stopping the server and its launcher - it stays stopped; the chat pauses meanwhile.' 'Info'
    })
    $script:cms.Items.Add($script:miStop) | Out-Null

    $script:miHandoff = New-Object System.Windows.Forms.ToolStripMenuItem('Handoff to Strata (port 8081)')
    $script:miHandoff.Add_Click({
        if ($script:mode -eq 'basalt') { Start-Handoff 'ToStrata' -baseConfig (Get-StrataBaseConfig) }
        else { Start-Handoff 'ToBasalt' -baseConfig (Get-StrataBaseConfig) }
    })
    $script:cms.Items.Add($script:miHandoff) | Out-Null

    # Models: the full-stack selector (Basalt entries + Strata base profiles, current marked).
    # NB: a ToolStripMenuItem with an EMPTY dropdown is a leaf (HasDropDownItems=False): no arrow,
    # no DropdownOpened - the submenu must exist at build time, and is rebuilt on every open.
    $script:miModels = New-Object System.Windows.Forms.ToolStripMenuItem('Models')
    try { Build-ModelsSubmenu $script:miModels } catch { CLog "models submenu (initial build): $($_.Exception.Message)" }
    $script:miModels.Add_DropdownOpened({ try { Build-ModelsSubmenu $script:miModels } catch { CLog "models submenu: $($_.Exception.Message)" } })
    $script:cms.Items.Add($script:miModels) | Out-Null

    # KV cache: presets + the fine-tune window (current values, cost per 1k tokens). Same leaf trap.
    $script:miKv = New-Object System.Windows.Forms.ToolStripMenuItem('KV cache')
    try { Build-KvSubmenu $script:miKv } catch { CLog "kv submenu (initial build): $($_.Exception.Message)" }
    $script:miKv.Add_DropdownOpened({ try { Build-KvSubmenu $script:miKv } catch { CLog "kv submenu: $($_.Exception.Message)" } })
    $script:cms.Items.Add($script:miKv) | Out-Null

    $script:cms.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null

    $miUpd = New-Object System.Windows.Forms.ToolStripMenuItem('Check for updates now')
    $miUpd.Add_Click({ Check-Updates })
    $script:cms.Items.Add($miUpd) | Out-Null

    $script:miGaps = New-Object System.Windows.Forms.ToolStripMenuItem('gap warnings today: 0')
    $script:miGaps.Enabled = $false
    $script:cms.Items.Add($script:miGaps) | Out-Null

    $script:cms.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null

    $miRb = New-Object System.Windows.Forms.ToolStripMenuItem('Open RUNBOOK.md')
    $miRb.Add_Click({ Invoke-Item "$BasaltDir\RUNBOOK.md" })
    $script:cms.Items.Add($miRb) | Out-Null
    $miLog = New-Object System.Windows.Forms.ToolStripMenuItem("Open today's run-log")
    $miLog.Add_Click({
        $p = Join-Path $RunLogDir ("run-$(Get-Date -Format yyyyMMdd).log")
        if (Test-Path $p) { Start-Process notepad.exe $p } else { Toast 'Basalt' 'No run-log for today yet.' 'Warning' }
    })
    $script:cms.Items.Add($miLog) | Out-Null
    $miEl = New-Object System.Windows.Forms.ToolStripMenuItem('Open engine log')
    $miEl.Add_Click({
        $p = if ($script:mode -eq 'strata') { $HoEngineLog } else { $script:engineLog }
        if ($p -and (Test-Path $p)) { Start-Process notepad.exe $p }
        else { Toast 'Companion' 'Engine log not found.' 'Warning' }
    })
    $script:cms.Items.Add($miEl) | Out-Null
    $miCfg = New-Object System.Windows.Forms.ToolStripMenuItem('Open basalt_config.json')
    $miCfg.Add_Click({ Start-Process notepad.exe "$BasaltDir\basalt_config.json" })
    $script:cms.Items.Add($miCfg) | Out-Null

    $miAn = New-Object System.Windows.Forms.ToolStripMenuItem('Open analytics folder')
    $miAn.Add_Click({
        try {
            if (-not (Test-Path $AnalyticsDir)) { New-Item -ItemType Directory -Path $AnalyticsDir -Force | Out-Null }
            Invoke-Item $AnalyticsDir
        } catch { Toast 'Companion' "Could not open the analytics folder: $($_.Exception.Message)" 'Error' }
    })
    $script:cms.Items.Add($miAn) | Out-Null

    # M9 (wave 6): doctor.ps1 - the read-only self-diagnostic. -NoExit keeps the
    # report window open until the user closes it.
    $miDoc = New-Object System.Windows.Forms.ToolStripMenuItem('Run doctor (self-diagnostic)')
    $miDoc.Add_Click({
        try { Start-Process -FilePath $PwshExe -ArgumentList '-NoProfile', '-STA', '-NoExit', '-File', "$Dir\doctor.ps1" }
        catch { Toast 'Companion' "Could not start doctor: $($_.Exception.Message)" 'Error' }
    })
    $script:cms.Items.Add($miDoc) | Out-Null

    # Companion health (fidelity pass): read-only panel - uptime, pid, engine/model,
    # last status error, watchdog task state and the key file paths.
    $script:miHealth = New-Object System.Windows.Forms.ToolStripMenuItem('Companion health')
    $script:miHealth.Add_Click({ Show-CompanionHealth })
    $script:cms.Items.Add($script:miHealth) | Out-Null

    $script:cms.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null
    $miExit = New-Object System.Windows.Forms.ToolStripMenuItem('Exit companion')
    $miExit.Add_Click({
        $script:reallyExit = $true
        if ($script:dashboard) { $script:dashboard.Close() }
        try { Close-Wv2Dashboard } catch {}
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
        $kv = Get-KvInfo
        if ($kv) { $script:miKv.Text = "KV cache: $($kv.kv) @ $($kv.ctx) ($($kv.backend))" }
        else { $script:miKv.Text = 'KV cache' }
    }
    foreach ($it in @($script:miStart, $script:miRestart, $script:miStop)) { if ($it) { $it.Enabled = -not $script:op } }
}
function Update-MenuDynamic {
    Update-MenuLabels
    if ($script:miGaps) { $script:miGaps.Text = "gap warnings today: $($script:gapToday)  -  RAM alerts: $($script:ramToday)" }
    foreach ($key in @($script:menuUpdates.Keys)) { $script:cms.Items.Remove($script:menuUpdates[$key]) | Out-Null }
    $script:menuUpdates = @{}
    $e = $script:state.engine
    if ($e.notified -and $e.url) {
        $mi = New-Object System.Windows.Forms.ToolStripMenuItem("Release notes: Basalt $($e.notified)")
        $mi.Tag = $e.url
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