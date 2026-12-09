# basalt-companion module: tray icon, toast, context menu, menu rebuild (entry: basalt-companion.ps1)
# Moved verbatim from the monolith (original lines 261-291 + 1296-1297 + 1330-1502) in the module-split refactor.
# Dot-sourced by the entry script - never run standalone.
function Set-TrayText([string]$t) {
    # NotifyIcon.Text has a hard 127-char cap - exceeding it threw the poll tick
    # while a handoff progress line was showing.
    try {
        if ($t -and $t.Length -gt 127) { $t = $t.Substring(0, 124) + '...' }
        $script:tray.Text = $t
    } catch { }
}

# ---------- tray icon ----------
function New-HIcon([System.Drawing.Color]$c) {
    $bmp = New-Object System.Drawing.Bitmap(32, 32)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.Clear([System.Drawing.Color]::Transparent)
    $g.FillEllipse((New-Object System.Drawing.SolidBrush($c)), 5, 5, 22, 22)
    $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(230, 24, 26, 36), 3)
    $g.DrawEllipse($pen, 5, 5, 22, 22); $pen.Dispose()
    $g.Dispose()
    $hicon = $bmp.GetHicon()
    $bmp.Dispose()
    return [System.Drawing.Icon]::FromHandle($hicon)
}
$script:icons = @{ green = New-HIcon $Col.green; yellow = New-HIcon $Col.amber; red = New-HIcon $Col.red }

# ---------- toast ----------
function Toast([string]$title, [string]$text, [string]$kind = 'Info') {
    CLog "TOAST [$kind] $title :: $text"
    $tip = switch ($kind) { 'Warning' { [System.Windows.Forms.ToolTipIcon]::Warning } 'Error' { [System.Windows.Forms.ToolTipIcon]::Error } default { [System.Windows.Forms.ToolTipIcon]::Info } }
    try { $script:tray.ShowBalloonTip(12000, $title, $text, $tip) } catch {}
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

    $script:cms.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null
    $miExit = New-Object System.Windows.Forms.ToolStripMenuItem('Exit companion')
    $miExit.Add_Click({
        $script:reallyExit = $true
        if ($script:dashboard) { $script:dashboard.Close() }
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
