# basalt-companion module: About window (entry: basalt-companion.ps1)
# A quiet, read-only overview of the application, the live local stack, help,
# privacy/data handling, and licenses. Dot-sourced before tray.ps1.
#
# The state formatting functions are deliberately pure: the fidelity harness
# exercises them without opening a window. UI actions reuse the existing
# companion functions; About stays open as a launchpad and is never TopMost,
# so each requested window comes to the front and remains interactive.
# No token, API key, conversation, or session content is read here.

function Get-AboutReleaseVersion([string]$ChangelogPath) {
    try {
        foreach ($line in @(Get-Content -LiteralPath $ChangelogPath -ErrorAction Stop)) {
            if ($line -match '^## \[([^\]]+)\]') {
                $candidate = $Matches[1]
                if ($candidate -ne 'Unreleased') { return $candidate }
            }
        }
    } catch { }
    return 'Unavailable'
}

function Get-AboutBuildDescription([string]$Directory) {
    try {
        $git = Get-Command git -ErrorAction Stop
        $description = & $git.Path -C $Directory describe --tags --dirty --always 2>$null
        if ($LASTEXITCODE -eq 0 -and $description) { return [string]$description }
    } catch { }
    return 'Unavailable'
}

function Get-AboutBuildLabel([string]$Build) {
    if ($Build -match '-g([0-9a-fA-F]{7,})(-dirty)?$') {
        return "$($Matches[1])$($Matches[2])"
    }
    return $Build
}

function Get-AboutOverview {
    param([object]$State = $script:state)
    $mode = [string]$script:mode
    if (-not $mode -and $State) { $mode = [string]$State.mode }
    if (-not $mode) { $mode = 'unavailable' }

    $engineVersion = 'Unavailable'
    if ($State -and $State.PSObject.Properties['engine']) {
        $installed = [string]$State.engine.installed
        $latest = [string]$State.engine.latest
        if ($installed) {
            $engineVersion = $installed
            if ($latest -and $latest -ne $installed) { $engineVersion += " (latest $latest)" }
        }
    }

    $model = ''
    if ($script:statusOk -and $script:status -and $script:status.model) {
        $model = [string]$script:status.model
    } elseif ($State -and $State.PSObject.Properties['lastActiveModel'] -and $State.lastActiveModel) {
        $model = [string]$State.lastActiveModel
        $model = $model.Substring($model.LastIndexOf('/') + 1)
        if ($model.EndsWith('.basalt', [System.StringComparison]::OrdinalIgnoreCase)) {
            $model = $model.Substring(0, $model.Length - 7)
        }
    }
    if (-not $model) { $model = 'Unavailable' }

    $voice = 'Unavailable'
    if ($script:voiceSvcState -and $script:voiceSvcState.up) {
        $voice = 'Running'
        if ($script:voiceSvcState.engineModel) { $voice += " - $($script:voiceSvcState.engineModel)" }
    } elseif ($null -eq $script:voiceSvcState) {
        $voice = 'Not started'
    }

    $dashboard = 'Classic fallback'
    if ($script:wv2Ready) { $dashboard = 'WebView2' }
    elseif (-not $script:wv2Disabled) { $dashboard = 'Starting' }

    $gateway = 'Unavailable'
    if ($script:gatewayState -and $script:gatewayState.verdict) {
        $gateway = [string]$script:gatewayState.verdict
    }

    $notifications = 'Unavailable'
    try {
        $policy = Get-NotifyPolicy $State
        $quiet = if ($policy.quietEnabled) { "on ($($policy.quietStart)-$($policy.quietEnd))" } else { 'off' }
        $notifications = "Quiet hours $quiet"
        if (Get-Command Test-NotifyMuteActive -ErrorAction SilentlyContinue) {
            $notifications += if (Test-NotifyMuteActive (Get-Date)) { '; muted' } else { '; not muted' }
        }
    } catch { }

    $uptime = 'Unavailable'
    $process = [string]$PID
    try {
        $started = (Get-Process -Id $PID -ErrorAction Stop).StartTime
        $age = (Get-Date) - $started
        $uptime = "$([math]::Floor($age.TotalDays))d $($age.Hours)h $($age.Minutes)m"
    } catch { }

    $release = Get-AboutReleaseVersion (Join-Path $PSScriptRoot '..\CHANGELOG.md')
    $build = Get-AboutBuildDescription (Join-Path $PSScriptRoot '..')
    $configPath = if ($BasaltDir) { Join-Path $BasaltDir 'basalt_config.json' } else { 'Unavailable' }
    $statePath = if ($StateFile) { $StateFile } else { 'Unavailable' }

    $healthDisplay = switch ([string]$script:health) {
        'green'  { 'HEALTHY' }
        'yellow' { 'DEGRADED' }
        'red'    { 'DOWN' }
        default  { 'Unavailable' }
    }

    return [pscustomobject]@{
        Health          = $healthDisplay
        Backend         = $mode
        Engine          = $engineVersion
        Model           = $model
        Voice           = $voice
        Dashboard       = $dashboard
        Gateway         = $gateway
        Notifications   = $notifications
        Version         = $release
        Build           = $build
        Uptime           = $uptime
        Process         = $process
        OperatingSystem = [System.Runtime.InteropServices.RuntimeInformation]::OSDescription
        PowerShell      = [string]$PSVersionTable.PSVersion
        CompanionPath   = (Split-Path $PSScriptRoot -Parent)
        EnginePath      = if ($BasaltDir) { $BasaltDir } else { 'Unavailable' }
        StatePath       = $statePath
        ConfigPath      = $configPath
    }
}

function Invoke-AboutAction([System.Windows.Forms.Control]$Control, [scriptblock]$Action) {
    try {
        if ($null -eq $Control) { throw 'About action has no source control.' }
        if ($null -eq $Action) { throw 'About action has no registered callback.' }
        & $Action
    } catch {
        try { Toast 'Companion' "About action failed: $($_.Exception.Message)" 'Error' } catch { }
    }
}

function Invoke-AboutTarget([System.Windows.Forms.Control]$Control, [string]$Target) {
    Invoke-AboutAction $Control {
        if ($Target -match '^https?://') {
            Start-Process $Target
        } elseif (Test-Path -LiteralPath $Target) {
            Start-Process notepad.exe $Target
        } else {
            Toast 'Companion' "File not found: $Target" 'Warning'
        }
    }
}

function New-AboutFont {
    param([float]$Size, [bool]$Bold = $false)
    $style = if ($Bold) { [System.Drawing.FontStyle]::Bold } else { [System.Drawing.FontStyle]::Regular }
    return (New-UiFont $Size $style)
}

function New-AboutLabel {
    param([string]$Text, [float]$Size = 10.5, [bool]$Bold = $false, [bool]$Muted = $false)
    $label = New-Object System.Windows.Forms.Label
    $label.Text = $Text
    $label.Font = New-AboutFont $Size $Bold
    $label.ForeColor = if ($Muted) { $Col.muted } else { $Col.text }
    $label.AutoSize = $true
    $label.UseMnemonic = $false
    $label.MaximumSize = New-Object System.Drawing.Size(690, 0)
    return $label
}

function New-AboutFlow {
    param([System.Windows.Forms.DockStyle]$Dock = [System.Windows.Forms.DockStyle]::Fill)
    $flow = New-Object System.Windows.Forms.FlowLayoutPanel
    $flow.Dock = $Dock
    $flow.AutoSize = $false
    $flow.FlowDirection = [System.Windows.Forms.FlowDirection]::TopDown
    $flow.WrapContents = $false
    $flow.AutoScroll = $true
    $flow.Padding = New-Object System.Windows.Forms.Padding(24)
    return $flow
}

function New-AboutCard() {
    $card = New-Object System.Windows.Forms.Panel
    $card.BackColor = $Col.panel
    $card.AutoSize = $false
    $card.Margin = New-Object System.Windows.Forms.Padding(0, 0, 12, 0)
    $card.Add_Paint({
        param($sender, $e)
        $pen = New-Object System.Drawing.Pen($Col.panelBorder, 1)
        $e.Graphics.DrawRectangle($pen, 0, 0, $sender.Width - 1, $sender.Height - 1)
        $pen.Dispose()
    })
    return $card
}

function Add-AboutHeading {
    param([System.Windows.Forms.Control]$Parent, [string]$Text, [int]$TopGap = 0)
    $label = New-AboutLabel $Text 12 $true
    $label.Margin = New-Object System.Windows.Forms.Padding(0, $TopGap, 0, 8)
    [void]$Parent.Controls.Add($label)
}

function Add-AboutBody {
    param([System.Windows.Forms.Control]$Parent, [string]$Text, [bool]$Muted = $false, [int]$BottomGap = 12)
    $label = New-AboutLabel $Text 10.5 $false $Muted
    $label.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, $BottomGap)
    [void]$Parent.Controls.Add($label)
}

function New-AboutKeyValueTable {
    param([System.Windows.Forms.Control]$Parent, [string[]]$Labels, [string[]]$Values)
    $rows = New-Object System.Windows.Forms.FlowLayoutPanel
    $rows.Dock = [System.Windows.Forms.DockStyle]::Top
    $rows.AutoSize = $false
    $rows.WrapContents = $false
    $rows.AutoScroll = $false
    $rows.Width = 302
    $rows.Height = $Labels.Count * 34
    for ($i = 0; $i -lt $Labels.Count; $i++) {
        $row = New-Object System.Windows.Forms.FlowLayoutPanel
        $row.Dock = [System.Windows.Forms.DockStyle]::None
        $row.Location = New-Object System.Drawing.Point(0, ($i * 34))
        $row.AutoSize = $false
        $row.WrapContents = $false
        $row.FlowDirection = [System.Windows.Forms.FlowDirection]::LeftToRight
        $row.Size = New-Object System.Drawing.Size(302, 34)

        $key = New-AboutLabel $Labels[$i] 10 $true $true
        $key.AutoSize = $false
        $key.Size = New-Object System.Drawing.Size(102, 28)
        $key.Location = New-Object System.Drawing.Point(0, 5)
        $key.Margin = New-Object System.Windows.Forms.Padding(0, 5, 10, 5)

        $value = New-AboutLabel $Values[$i] 9.5 $false $false
        $value.AutoSize = $true
        $value.Location = New-Object System.Drawing.Point(112, 5)
        $value.MaximumSize = New-Object System.Drawing.Size(190, 38)
        $value.Margin = New-Object System.Windows.Forms.Padding(0, 5, 0, 5)
        $value.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft

        [void]$row.Controls.Add($key)
        [void]$row.Controls.Add($value)
        [void]$Parent.Controls.Add($row)
    }
}

function New-AboutButton([string]$Text) {
    $button = New-Object System.Windows.Forms.Button
    $button.Text = $Text
    $button.Size = New-Object System.Drawing.Size(330, 42)
    $button.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $button.FlatAppearance.BorderColor = $Col.panelBorder
    $button.FlatAppearance.BorderSize = 1
    $button.BackColor = $Col.hoverBg
    $button.ForeColor = $Col.text
    $button.Font = New-AboutFont 10
    $button.Cursor = [System.Windows.Forms.Cursors]::Hand
    $button.UseVisualStyleBackColor = $false
    return $button
}

function Add-AboutButtonAction([System.Windows.Forms.Button]$Button, [scriptblock]$Action) {
    $Button.Tag = $Action
    $Button.Add_Click({ param($sender, $e) Invoke-AboutAction $sender $sender.Tag })
}

function New-AboutLink([string]$Text, [string]$Target) {
    if ([string]::IsNullOrWhiteSpace($Target)) { throw 'About link requires a target.' }
    $link = New-Object System.Windows.Forms.LinkLabel
    $link.Text = $Text
    $link.Font = New-AboutFont 10.5
    $link.AutoSize = $false
    $link.Size = New-Object System.Drawing.Size(330, 28)
    $link.Dock = [System.Windows.Forms.DockStyle]::Top
    $link.ActiveLinkColor = $Col.cyan
    $link.LinkColor = $Col.blue
    $link.VisitedLinkColor = $Col.violet
    $link.LinkBehavior = [System.Windows.Forms.LinkBehavior]::HoverUnderline
    $link.Cursor = [System.Windows.Forms.Cursors]::Hand
    $link.UseMnemonic = $false
    $link.Tag = $Target
    $link.Add_Click({ param($sender, $e) Invoke-AboutTarget $sender $sender.Tag })
    return $link
}

function New-AboutTableLayout([int]$Columns, [int]$Rows, [int]$Height) {
    $table = New-Object System.Windows.Forms.TableLayoutPanel
    $table.ColumnCount = $Columns
    $table.RowCount = $Rows
    $table.Dock = [System.Windows.Forms.DockStyle]::Top
    $table.AutoSize = $false
    $table.Height = $Height
    $table.Width = 700
    for ($i = 0; $i -lt $Columns; $i++) {
        $table.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, (100.0 / $Columns)))) | Out-Null
    }
    for ($i = 0; $i -lt $Rows; $i++) {
        $table.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, ($Height / $Rows)))) | Out-Null
    }
    return $table
}

function Show-AboutWindow {
    try {
        $info = Get-AboutOverview
        $form = New-Object System.Windows.Forms.Form
        $form.Text = 'About Basalt Companion'
        $form.Font = New-AboutFont 10
        $form.BackColor = $Col.bg
        $form.ForeColor = $Col.text
        $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
        $form.MaximizeBox = $false
        $form.MinimizeBox = $false
        $form.ShowInTaskbar = $false
        $form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
        $form.ClientSize = New-Object System.Drawing.Size(780, 740)
        $form.TopMost = $false
        Set-BasaltFormIcon $form

        $header = New-Object System.Windows.Forms.Panel
        $header.Dock = [System.Windows.Forms.DockStyle]::Top
        $header.Height = 82
        $header.BackColor = $Col.panel
        $header.Add_Paint({
            param($sender, $e)
            $pen = New-Object System.Drawing.Pen($Col.panelBorder, 1)
            $e.Graphics.DrawLine($pen, 0, $sender.Height - 1, $sender.Width, $sender.Height - 1)
            $pen.Dispose()
        })

        $iconBox = New-Object System.Windows.Forms.PictureBox
        $iconBox.Size = New-Object System.Drawing.Size(40, 40)
        $iconBox.Location = New-Object System.Drawing.Point(22, 21)
        $iconBox.SizeMode = [System.Windows.Forms.PictureBoxSizeMode]::Zoom
        try { $iconBox.Image = (Get-BasaltAppIcon).ToBitmap() } catch { $iconBox.Visible = $false }
        $header.Controls.Add($iconBox)

        $title = New-AboutLabel 'Basalt Companion' 20 $true
        $title.Location = New-Object System.Drawing.Point(78, 15)
        $title.MaximumSize = New-Object System.Drawing.Size(360, 34)
        $header.Controls.Add($title)
        $subtitle = New-AboutLabel 'Local-first control for your inference stack' 10.5 $false $true
        $subtitle.Location = New-Object System.Drawing.Point(80, 46)
        $header.Controls.Add($subtitle)

        $buildLabel = Get-AboutBuildLabel $info.Build
        $releaseLabel = if ($info.Version -match '^\d') { "v$($info.Version)" } else { [string]$info.Version }
        $version = New-AboutLabel "$releaseLabel  |  build $buildLabel" 10 $false $true
        $version.Location = New-Object System.Drawing.Point(500, 31)
        $version.MaximumSize = New-Object System.Drawing.Size(255, 40)
        $header.Controls.Add($version)

        $footer = New-Object System.Windows.Forms.Panel
        $footer.Dock = [System.Windows.Forms.DockStyle]::Bottom
        $footer.Height = 66
        $footer.BackColor = $Col.panel
        $footer.Add_Paint({
            param($sender, $e)
            $pen = New-Object System.Drawing.Pen($Col.panelBorder, 1)
            $e.Graphics.DrawLine($pen, 0, 0, $sender.Width, 0)
            $pen.Dispose()
        })

        $updates = New-Object System.Windows.Forms.Button
        $updates.Text = 'Check for updates'
        $updates.Size = New-Object System.Drawing.Size(170, 38)
        $updates.Location = New-Object System.Drawing.Point(20, 14)
        $updates.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
        $updates.FlatAppearance.BorderColor = $Col.chipOk
        $updates.BackColor = $Col.chipOk
        $updates.ForeColor = $Col.chipOkFg
        $updates.Font = New-AboutFont 10 $true
        $updates.Cursor = [System.Windows.Forms.Cursors]::Hand
        $updates.UseVisualStyleBackColor = $false
        Add-AboutButtonAction $updates { Check-Updates }
        $footer.Controls.Add($updates)

        $footerNote = New-AboutLabel 'Local-first  |  no account required' 9.5 $false $true
        $footerNote.Location = New-Object System.Drawing.Point(212, 25)
        $footer.Controls.Add($footerNote)

        $close = New-Object System.Windows.Forms.Button
        $close.Text = 'Close'
        $close.Size = New-Object System.Drawing.Size(100, 38)
        $close.Location = New-Object System.Drawing.Point(660, 14)
        $close.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Right
        $close.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
        $close.FlatAppearance.BorderColor = $Col.panelBorder
        $close.BackColor = $Col.hoverBg
        $close.ForeColor = $Col.text
        $close.Font = New-AboutFont 10
        $close.Cursor = [System.Windows.Forms.Cursors]::Hand
        $close.UseVisualStyleBackColor = $false
        $close.Add_Click({ param($sender, $e) $sender.FindForm().Close() })
        $footer.Controls.Add($close)

        $tabs = New-Object System.Windows.Forms.TabControl
        $tabs.Dock = [System.Windows.Forms.DockStyle]::Fill
        $tabs.Padding = New-Object System.Drawing.Point(16, 12)
        $tabs.Font = New-AboutFont 10.5

        # Overview: two balanced cards, with paths given room to wrap below.
        $overview = New-Object System.Windows.Forms.TabPage
        $overview.Text = '  Overview  '
        $overview.BackColor = $Col.bg
        $overviewTable = New-Object System.Windows.Forms.TableLayoutPanel
        $overviewTable.Dock = [System.Windows.Forms.DockStyle]::Fill
        $overviewTable.Padding = New-Object System.Windows.Forms.Padding(22)
        $overviewTable.ColumnCount = 2
        $overviewTable.RowCount = 2
        $overviewTable.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 50)))
        $overviewTable.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 50)))
        $overviewTable.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 290)))
        $overviewTable.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))

        $statusCard = New-AboutCard
        $statusCard.Dock = [System.Windows.Forms.DockStyle]::Fill
        $statusCard.Margin = New-Object System.Windows.Forms.Padding(0, 0, 10, 0)
        $statusFlow = New-AboutFlow
        $statusFlow.Padding = New-Object System.Windows.Forms.Padding(18, 10, 18, 10)
        Add-AboutHeading $statusFlow 'Current status'
        New-AboutKeyValueTable $statusFlow `
            ([string[]]@('Health', 'Backend', 'Engine', 'Active model', 'Voice', 'Dashboard')) `
            ([string[]]@($info.Health, $info.Backend, $info.Engine, $info.Model, $info.Voice, $info.Dashboard))
        $statusCard.Controls.Add($statusFlow)

        $appCard = New-AboutCard
        $appCard.Dock = [System.Windows.Forms.DockStyle]::Fill
        $appCard.Margin = New-Object System.Windows.Forms.Padding(10, 0, 0, 0)
        $appFlow = New-AboutFlow
        $appFlow.Padding = New-Object System.Windows.Forms.Padding(18, 10, 18, 10)
        Add-AboutHeading $appFlow 'Application'
        New-AboutKeyValueTable $appFlow `
            ([string[]]@('Version', 'Build', 'Uptime', 'Process', 'OS', 'PowerShell')) `
            ([string[]]@($releaseLabel, $buildLabel, $info.Uptime, $info.Process, $info.OperatingSystem, $info.PowerShell))
        $appCard.Controls.Add($appFlow)

        $locationCard = New-AboutCard
        $locationCard.Dock = [System.Windows.Forms.DockStyle]::Fill
        $locationCard.Margin = New-Object System.Windows.Forms.Padding(0, 14, 0, 0)
        $locationFlow = New-AboutFlow
        $locationFlow.Padding = New-Object System.Windows.Forms.Padding(18)
        Add-AboutHeading $locationFlow 'Location'
        Add-AboutBody $locationFlow ("Companion:  $($info.CompanionPath)") $true 7
        Add-AboutBody $locationFlow ("Engine:  $($info.EnginePath)") $true 7
        Add-AboutBody $locationFlow ("State:  $($info.StatePath)") $true 7
        Add-AboutBody $locationFlow ("Config:  $($info.ConfigPath)") $true 7
        Add-AboutBody $locationFlow 'Data locations and retention are summarized under Privacy & data.' $true 0
        $locationCard.Controls.Add($locationFlow)

        $overviewTable.Controls.Add($statusCard, 0, 0)
        $overviewTable.Controls.Add($appCard, 1, 0)
        $overviewTable.SetColumnSpan($locationCard, 2)
        $overviewTable.Controls.Add($locationCard, 0, 1)
        $overview.Controls.Add($overviewTable)

        # Support: eight quick actions and six documentation links, two per row.
        $support = New-Object System.Windows.Forms.TabPage
        $support.Text = '  Support  '
        $support.BackColor = $Col.bg
        $supportFlow = New-AboutFlow
        Add-AboutHeading $supportFlow 'Quick actions'
        $actions = New-AboutTableLayout 2 4 184
        $actionButtons = @(
            @{ Text = 'Run doctor'; Action = { Start-Process -FilePath $PwshExe -ArgumentList '-NoProfile', '-STA', '-NoExit', '-File', "$Dir\doctor.ps1" } },
            @{ Text = 'Companion health'; Action = { Show-CompanionHealth } },
            @{ Text = 'View event log'; Action = { Show-EventViewer } },
            @{ Text = 'Memory & resources'; Action = { Show-GateWindow } },
            @{ Text = 'Voice companion'; Action = { Show-VoiceOverlay 'about' } },
            @{ Text = 'Open configuration'; Action = { Start-Process notepad.exe "$BasaltDir\basalt_config.json" } },
            @{ Text = 'Configuration history'; Action = { Show-ConfigHistoryWindow } },
            @{ Text = 'Create crash report'; Action = { New-CrashBundle 'about' } }
        )
        for ($i = 0; $i -lt $actionButtons.Count; $i++) {
            $button = New-AboutButton $actionButtons[$i].Text
            Add-AboutButtonAction $button $actionButtons[$i].Action
            $actions.Controls.Add($button, ($i % 2), [math]::Floor($i / 2))
        }
        $supportFlow.Controls.Add($actions)

        Add-AboutHeading $supportFlow 'Documentation & community' 14
        $links = New-AboutTableLayout 2 3 102
        $linkSpecs = @(
            @('Project wiki', 'https://github.com/LTDCrunck/basalt-companion/wiki'),
            @('Getting started', 'https://github.com/LTDCrunck/basalt-companion/wiki/Getting-Started'),
            @('Release changelog', 'https://github.com/LTDCrunck/basalt-companion/blob/master/CHANGELOG.md'),
            @('Local RUNBOOK', (Join-Path $BasaltDir 'RUNBOOK.md')),
            @('Report a bug', 'https://github.com/LTDCrunck/basalt-companion/issues/new?template=bug_report.yml'),
            @('Request a feature', 'https://github.com/LTDCrunck/basalt-companion/issues/new?template=feature_request.yml')
        )
        for ($i = 0; $i -lt $linkSpecs.Count; $i++) {
            $link = New-AboutLink $linkSpecs[$i][0] $linkSpecs[$i][1]
            $link.Margin = New-Object System.Windows.Forms.Padding(0, 8, 12, 4)
            $links.Controls.Add($link, ($i % 2), [math]::Floor($i / 2))
        }
        $supportFlow.Controls.Add($links)
        Add-AboutBody $supportFlow 'Voice shortcut: hold Ctrl+F1 to speak; release to send. Change it in Voice > Voice: set push-to-talk key.' $true 4
        $supportFlow.Controls.Add((New-AboutLabel 'Local RUNBOOK is available in Files & logs > Open RUNBOOK.md.' 9.5 $false $true))
        $support.Controls.Add($supportFlow)

        # Privacy & data: short, scannable statements rather than a dense policy dump.
        $privacy = New-Object System.Windows.Forms.TabPage
        $privacy.Text = '  Privacy & data  '
        $privacy.BackColor = $Col.bg
        $privacyFlow = New-AboutFlow
        Add-AboutHeading $privacyFlow 'Network activity'
        Add-AboutBody $privacyFlow 'Update checks contact GitHub and Hugging Face for engine/model-pack releases every 6 hours and 20 seconds after startup.'
        Add-AboutBody $privacyFlow 'If alertNtfyTopic is configured, health alerts may be sent to that ntfy topic. With no topic, alerts stay local.'
        Add-AboutBody $privacyFlow 'Remote access uses only your configured Tailscale/Caddy gateway. The companion does not create or manage that gateway from About.'
        Add-AboutBody $privacyFlow 'The companion does not upload conversations, screenshots, logs, configuration, or session history. STT, TTS, memory, and inference are local.'
        Add-AboutHeading $privacyFlow 'Your data' 8
        Add-AboutBody $privacyFlow "State and configuration: $($info.StatePath) and $($info.ConfigPath)." $true
        Add-AboutBody $privacyFlow "Logs: $($info.CompanionPath)\logs; analytics: $($info.CompanionPath)\analytics." $true
        Add-AboutBody $privacyFlow 'Analytics keeps 14 daily files. Companion/event logs rotate at 5 MB; state keeps seven daily snapshots.' $true
        Add-AboutBody $privacyFlow 'Crash bundles contain log tails, configuration copies, and a read-only doctor report. Configuration history keeps the last 20 snapshots.' $true
        Add-AboutHeading $privacyFlow 'Before sharing' 8
        Add-AboutBody $privacyFlow 'Review bundles and configuration copies for personal paths or conversation content. About never displays tokens, API keys, or full conversations.' $true
        $privacy.Controls.Add($privacyFlow)

        # Legal: license, notices, and credits, with links instead of paragraphs of legal text.
        $legal = New-Object System.Windows.Forms.TabPage
        $legal.Text = '  Legal & credits  '
        $legal.BackColor = $Col.bg
        $legalFlow = New-AboutFlow
        Add-AboutHeading $legalFlow 'License'
        Add-AboutBody $legalFlow 'Basalt Companion is MIT licensed. You may use, modify, and redistribute it under the MIT terms; no warranty is provided.'
        $licenseLink = New-AboutLink 'Read LICENSE' (Join-Path $PSScriptRoot '..\LICENSE')
        $licenseLink.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 16)
        $legalFlow.Controls.Add($licenseLink)
        Add-AboutHeading $legalFlow 'Third-party notices'
        Add-AboutBody $legalFlow 'Bundled and embedded third-party components retain their original licenses. The full notice file covers Strata, ggml/llama.cpp, ExLlamaV3, and related components.'
        $noticeLink = New-AboutLink 'Read THIRD_PARTY_LICENSES' (Join-Path $PSScriptRoot '..\THIRD_PARTY_LICENSES')
        $noticeLink.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 16)
        $legalFlow.Controls.Add($noticeLink)
        Add-AboutHeading $legalFlow 'Built on'
        Add-AboutBody $legalFlow 'Basalt engine - jesdga95/basalt; optional Strata backend - Niko1221/Strata.' $true 7
        Add-AboutBody $legalFlow 'Voice: sherpa-onnx and KokoroSapi. Desktop: Microsoft WebView2. Session memory: OpenChamber.' $true 7
        Add-AboutHeading $legalFlow 'Project' 8
        $legalLinks = New-AboutTableLayout 2 2 72
        $legalLinks.Controls.Add((New-AboutLink 'Source repository' 'https://github.com/LTDCrunck/basalt-companion'), 0, 0)
        $legalLinks.Controls.Add((New-AboutLink 'Project wiki' 'https://github.com/LTDCrunck/basalt-companion/wiki'), 1, 0)
        $legalLinks.Controls.Add((New-AboutLink 'Changelog' 'https://github.com/LTDCrunck/basalt-companion/blob/master/CHANGELOG.md'), 0, 1)
        $legalLinks.Controls.Add((New-AboutLink 'License in repository' 'https://github.com/LTDCrunck/basalt-companion/blob/master/LICENSE'), 1, 1)
        $legalFlow.Controls.Add($legalLinks)
        $legal.Controls.Add($legalFlow)

        $tabs.TabPages.Add($overview)
        $tabs.TabPages.Add($support)
        $tabs.TabPages.Add($privacy)
        $tabs.TabPages.Add($legal)

        $form.Controls.Add($tabs)
        $form.Controls.Add($footer)
        $form.Controls.Add($header)
        $form.AcceptButton = $null
        $form.CancelButton = $close
        $form.Add_Shown({ $form.BringToFront(); $form.Activate() })
        $form.Add_FormClosed({ param($sender, $e) $script:aboutWindow = $null })

        $script:aboutWindow = $form
        if ($script:dashboard) { [void]$form.ShowDialog($script:dashboard) }
        else { [void]$form.ShowDialog() }
        $form.Dispose()
    } catch {
        try { if ($form -and -not $form.IsDisposed) { $form.Dispose() } } catch { }
        try { $script:aboutWindow = $null } catch { }
        try { CLog "about window: $($_.Exception.Message) | $($_.Exception.ScriptStackTrace)" } catch { }
        try { Toast 'Companion' "Could not open About: $($_.Exception.Message)" 'Error' } catch { }
    }
}
