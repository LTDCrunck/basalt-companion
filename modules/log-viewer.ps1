# basalt-companion module: the unified log & event viewer (quickwins W2 #16, 2026-12-28)
# Show-EventViewer - ONE read-only window over events.jsonl (the structured event
# log both the UI process and the worker write): rows 'ts | source | event |
# detail-oneline', newest first, cap $script:EventViewerMaxRows (~2000).
# Filters: source (ui/worker), class chips (health/gate/alert/handoff/model/
# voice/gateway/cost/config/digest/notify/other), free-text search over the RAW
# lines and the corr-GUID filter (click the corr id in the detail pane -> only
# that episode; the handoff episodes share ONE corr GUID across processes).
# Detail pane: the pretty-printed JSON of the selected event + Copy / Open
# events.jsonl / Open companion.log / Open handoff.log.
#
# Rotation-tolerant: events.jsonl rotates at >5 MB to .1/.2/.3 (modules\events.ps1);
# the tail reader spans the rotations oldest->newest so the viewer never loses
# history at a rotation boundary, and tolerates the two writers' interleaved
# appends + corrupt lines (skipped, never fatal).
#
# House pattern (gate-window.ps1): FixedDialog + re-entrancy guard + the 4 s
# refresh ONLY while open (window-owned I/O - the 2 s poll tick stays I/O-free).
# List rows update IN PLACE keyed by ts|seq|source (the Fill-GateRowList RowMap
# pattern - the wholesale rebuild reset the scroll every refresh; the source
# segment disambiguates the two writers' INDEPENDENT seq counters).
# Zero load-time side effects beyond the one mirrored constant; functions only.
# Dot-sourced by the entry script (after events.ps1, before tray.ps1). Never run
# standalone. Read-only: the viewer writes no events.
$script:EventViewerMaxRows = 2000   # mirrored constant (the gate-window precedent)

# ---------- data layer (pure - the harness pins these headless) ----------

function Get-EventClass([string]$event) {
    # Map an event name to its class chip. Prefix-based (the event taxonomy is
    # free-form JSONL - the map degrades to 'other' for anything unlisted).
    $e = [string]$event
    if ($e -match '^(health[.]|health$)') { return 'health' }
    if ($e -match '^gate[.]')   { return 'gate' }
    if ($e -match '^alert[.]')  { return 'alert' }
    if ($e -match '^handoff[.]') { return 'handoff' }
    if ($e -match '^model[.]')  { return 'model' }
    if ($e -match '^voice[.]')  { return 'voice' }
    if ($e -match '^(gateway[.]|token[.]|tailnet[.])') { return 'gateway' }
    if ($e -match '^cost[.]')   { return 'cost' }
    if ($e -match '^config[.]') { return 'config' }
    if ($e -match '^digest[.]') { return 'digest' }
    if ($e -match '^notify[.]') { return 'notify' }
    return 'other'
}

function Get-EventClasses {
    # The chip list (the window's class filter + the harness contract).
    return @('health', 'gate', 'alert', 'handoff', 'model', 'voice', 'gateway', 'cost', 'config', 'digest', 'notify', 'other')
}

function Get-EventDetailOneline($obj) {
    # The row's detail phrase: 'k=v' pairs joined, truncated (~90 chars).
    # $obj is the parsed event's detail (PSCustomObject or $null) - never throws.
    if (-not $obj) { return '' }
    try {
        $parts = New-Object System.Collections.Generic.List[string]
        foreach ($p in @($obj.PSObject.Properties)) {
            $v = $p.Value
            if ($null -eq $v) { $v = '' }
            elseif ($v -is [array]) { $v = $v -join ',' }
            $parts.Add("$($p.Name)=$v")
            if ($parts.Count -ge 8) { break }
        }
        $txt = $parts -join ' '
        if ($txt.Length -gt 90) { $txt = $txt.Substring(0, 87) + '...' }
        return $txt
    } catch { return '' }
}

function Get-EventRowText($row) {
    # The list row label: 'ts | source | event | detail-oneline'.
    if (-not $row) { return '' }
    $d = Get-EventDetailOneline $row.detailObj
    $txt = "$($row.ts) | $($row.source) | $($row.event)"
    if ($d) { $txt += " | $d" }
    if ($row.corr) { $txt += " | corr $($row.corr.Substring(0, [Math]::Min(8, $row.corr.Length)))" }
    return $txt
}

function Get-EventLogTail([string]$path, [int]$maxLines) {
    # Read events.jsonl (spanning its rotations .1/.2/.3 - oldest to newest) and
    # return the parsed rows NEWEST FIRST, capped at $maxLines. Corrupt lines
    # are skipped (a rotation mid-write or a crashed append can leave a partial
    # line); a missing file yields @(). Row shape:
    #   @{ ts; seq; pid; source; event; corr; detailObj; raw; key }
    # key = 'ts|seq|source' - the in-place list identity (the two writers keep
    # INDEPENDENT seq counters, so ts+seq alone can collide across processes).
    $rows = New-Object System.Collections.Generic.List[object]
    if (-not $path) { return $rows.ToArray() }
    $files = @()
    for ($i = 3; $i -ge 1; $i--) { $r = "$path.$i"; if (Test-Path $r) { $files += $r } }   # oldest first
    if (Test-Path $path) { $files += $path }
    if ($files.Count -eq 0) { return $rows.ToArray() }
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($fp in $files) {
        try { foreach ($ln in @(Get-Content $fp -ErrorAction Stop)) { if ($ln.Trim()) { $lines.Add($ln) } } } catch { }
    }
    # parse oldest->newest (a corrupt line is skipped HERE, before the cap - the
    # cap counts PARSED rows, so a rotation mid-write never shortens the result)
    foreach ($ln in $lines) {
        try {
            $obj = $ln | ConvertFrom-Json -ErrorAction Stop
            if (-not $obj -or -not $obj.PSObject.Properties['ts']) { continue }
            $corr = ''; try { if ($obj.PSObject.Properties['corr']) { $corr = [string]$obj.corr } } catch { }
            $detailObj = $null
            try { if ($obj.PSObject.Properties['detail']) { $detailObj = $obj.detail } } catch { }
            $ts = [string]$obj.ts
            $seq = [string]$obj.seq
            $src = [string]$obj.source
            $ev = [string]$obj.event
            $rows.Add([PSCustomObject]@{
                ts = $ts; seq = $seq; pid = [string]$obj.pid; source = $src; event = $ev
                corr = $corr; detailObj = $detailObj; raw = $ln
                key = "$ts|$seq|$src"
            })
        } catch { continue }   # a corrupt line never kills the viewer
    }
    # newest-first, capped at $maxLines PARSED rows
    $out = New-Object System.Collections.Generic.List[object]
    for ($i = $rows.Count - 1; $i -ge 0; $i--) {
        $out.Add($rows[$i])
        if ($out.Count -ge $maxLines) { break }
    }
    return $out.ToArray()
}

function Test-EventRowMatch($row, [string]$source, [string]$class, [string]$search, [string]$corr) {
    # The pure filter test: empty filter values pass everything. The free-text
    # search matches the RAW line (case-insensitive). The corr filter is an exact
    # match (rows without a corr never match an active corr filter).
    if ($source -and $row.source -ne $source) { return $false }
    if ($class -and (Get-EventClass $row.event) -ne $class) { return $false }
    if ($corr) {
        if (-not $row.corr) { return $false }
        if ($row.corr -ne $corr) { return $false }
    }
    if ($search) {
        # IndexOf (NOT -like: a search text carrying * / ? / [ would act as
        # wildcards); ordinal-ignore-case over the RAW line.
        if ([string]$row.raw.IndexOf($search, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) { return $false }
    }
    return $true
}

function Get-EventPrettyJson($row) {
    # The detail pane: the pretty-printed JSON of the selected event (the whole
    # line object). Never throws (a re-serialize failure degrades to the raw line).
    if (-not $row) { return '' }
    try {
        $obj = $null
        try { $obj = $row.raw | ConvertFrom-Json -ErrorAction Stop } catch { }
        if (-not $obj) { return [string]$row.raw }
        return ($obj | ConvertTo-Json -Depth 10)
    } catch { return [string]$row.raw }
}

# ---------- window layer ----------

function Fill-EventRowList($flow, $rows) {
    # Update one row container IN PLACE, keyed by ts|seq|source (the
    # Fill-GateRowList pattern - the 2026-12-21 scroll-jump lesson: existing
    # rows keep their panel instance, new keys append, dead keys are removed;
    # the scroll position survives the 4 s refresh). The row map hangs off the
    # flow panel. Removal uses ControlCollection.Remove (the @($flow.Controls)
    # trap family, AGENTS.md Pitfalls).
    $flow.SuspendLayout()
    if (-not $flow.PSObject.Properties['RowMap']) {
        $flow | Add-Member -NotePropertyName RowMap -NotePropertyValue @{}
    }
    $map = $flow.RowMap
    $keep = @{}
    foreach ($r in @($rows)) {
        $key = [string]$r.key
        $keep[$key] = $true
        $txt = Get-EventRowText $r
        if ($map.ContainsKey($key)) {
            try {
                $lbl = $map[$key].Label
                if ($lbl.Text -ne $txt) { $lbl.Text = $txt }
                $lbl.Tag = $r
            } catch { }
        } else {
            try {
                $p = New-Object System.Windows.Forms.Panel
                $p.Height = 22
                $p.Width = 940
                $p.Margin = New-Object System.Windows.Forms.Padding(0)
                $lbl = New-Object System.Windows.Forms.Label
                $lbl.AutoSize = $false
                $lbl.Width = 934
                $lbl.Height = 20
                $lbl.Font = New-Object System.Drawing.Font('Consolas', 8.25)
                $lbl.ForeColor = $Col.text
                $lbl.Text = $txt
                $lbl.Tag = $r
                $lbl.Cursor = [System.Windows.Forms.Cursors]::Hand
                $lbl.Add_Click({ param($s) try { Select-EventRow $s.FindForm() $s.Tag } catch { } })
                $p.Controls.Add($lbl)
                $p | Add-Member -NotePropertyName RowLabel -NotePropertyValue $lbl
                [void]$flow.Controls.Add($p)
                $map[$key] = @{ Panel = $p; Label = $lbl }
            } catch { }
        }
    }
    foreach ($key in @($map.Keys)) {
        if (-not $keep.ContainsKey($key)) {
            try {
                [void]$flow.Controls.Remove($map[$key].Panel)
                $map[$key].Panel.Dispose()
            } catch { }
            $map.Remove($key)
        }
    }
    $flow.ResumeLayout()
}

function Select-EventRow($f, $row) {
    # Row selection: repaint the row labels (the selection goes amber) + fill
    # the detail pane. $row is the row object hung off the label (the closure
    # trap: the handler resolves through the sender's Tag, never a local).
    if (-not $f -or $f.IsDisposed -or -not $row) { return }
    $f.EvSelected = $row
    try {
        foreach ($kv in @($f.EvRows.RowMap.GetEnumerator())) {
            $lbl = $kv.Value.Label
            $want = $(if ([string]$kv.Value.Label.Tag.key -eq [string]$row.key) { $Col.amber } else { $Col.text })
            if ($lbl.ForeColor -ne $want) { $lbl.ForeColor = $want }
        }
    } catch { }
    try {
        $txt = Get-EventPrettyJson $row
        $f.EvDetail.Text = $txt
        $f.EvCopy.Enabled = ($txt.Length -gt 0)
        # the corr link: only for events that carry a corr GUID
        if ($row.corr) {
            $f.EvCorrLink.Visible = $true
            $f.EvCorrLink.Text = "corr $($row.corr) - click to show only this episode"
            $f.EvCorrLink.Tag = $row.corr
        } else {
            $f.EvCorrLink.Visible = $false
        }
        $f.EvCorrClear.Visible = [bool]$f.EvCorr
    } catch { }
}

function Update-EventViewerLive($f) {
    # The window's refresh: re-read the tail (window-owned I/O), apply the
    # filters, fill the rows IN PLACE, update the count + the detail pane.
    # Runs from the window's own 4 s timer and on every filter change.
    if (-not $f -or $f.IsDisposed) { return }
    try {
        # the combo value 'all' means NO filter (Test-EventRowMatch treats '' as
        # pass-everything); the class list likewise.
        $source = ''; try { $source = [string]$f.EvSource.SelectedItem } catch { }
        if ($source -eq 'all') { $source = '' }
        $class = ''; try { $class = [string]$f.EvClass.SelectedItem } catch { }
        if ($class -eq 'all') { $class = '' }
        $search = ''; try { $search = ([string]$f.EvSearch.Text).Trim() } catch { }
        $corr = [string]$f.EvCorr
        $all = @(Get-EventLogTail (Join-Path $Dir 'events.jsonl') $script:EventViewerMaxRows)
        $kept = @()
        foreach ($r in $all) { if (Test-EventRowMatch $r $source $class $search $corr) { $kept += $r } }
        Fill-EventRowList $f.EvRows $kept
        $f.EvCount.Text = "$($kept.Count) of $($all.Count) events$(if ($corr) { " (corr episode)" })"
        # keep the selection alive across the refresh (the row object is rebuilt
        # each read; match by key)
        $sel = $f.EvSelected
        if ($sel) {
            $match = $null
            foreach ($r in $kept) { if ([string]$r.key -eq [string]$sel.key) { $match = $r; break } }
            if ($match) { Select-EventRow $f $match }
            else {
                $f.EvSelected = $null
                $f.EvDetail.Text = '(the selected event left the current filter - select another row)'
                $f.EvCorrLink.Visible = $false
            }
        }
        $f.EvCorrClear.Visible = [bool]$corr
    } catch { try { $f.EvCount.Text = "refresh failed: $($_.Exception.Message)" } catch { } }
}

function Show-EventViewer {
    # The tray's "View event log..." window. Re-entrancy guard (the gate-window
    # pattern): re-activate, never stack a second modal.
    if ($script:eventViewerWin -and -not $script:eventViewerWin.IsDisposed -and $script:eventViewerWin.Visible) {
        try { $script:eventViewerWin.Activate() } catch { }
        return
    }
    $script:eventViewerWin = $null
    $f = $null
    try {
        $f = New-Object System.Windows.Forms.Form
        $f.Text = 'Event log - events.jsonl (read-only)'
        $f.BackColor = $Col.bg
        $f.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
        $f.MaximizeBox = $false; $f.MinimizeBox = $false
        $f.ShowInTaskbar = $false
        $f.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
        $f.ClientSize = New-Object System.Drawing.Size(980, 680)

        $tbl = New-Object System.Windows.Forms.TableLayoutPanel
        $tbl.Dock = [System.Windows.Forms.DockStyle]::Fill
        $tbl.ColumnCount = 1
        # NB: [void] - ColumnStyleCollection.Add returns an Int32 index on this build
        [void]$tbl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
        $tbl.Padding = New-Object System.Windows.Forms.Padding(12)

        # --- filter bar ---
        $bar = New-Object System.Windows.Forms.FlowLayoutPanel
        $bar.FlowDirection = [System.Windows.Forms.FlowDirection]::LeftToRight
        $bar.AutoSize = $true
        $bar.WrapContents = $false

        $lblSrc = New-Object System.Windows.Forms.Label
        $lblSrc.AutoSize = $true; $lblSrc.Text = 'source:'
        $lblSrc.ForeColor = $Col.muted
        $lblSrc.Margin = New-Object System.Windows.Forms.Padding(0, 6, 4, 0)
        $cbSrc = New-Object System.Windows.Forms.ComboBox
        $cbSrc.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
        $cbSrc.Width = 110
        foreach ($s in @('all', 'ui', 'worker')) { [void]$cbSrc.Items.Add($s) }
        $cbSrc.SelectedIndex = 0
        $cbSrc.Add_SelectedIndexChanged({ param($s) try { Update-EventViewerLive $s.FindForm() } catch { } })

        $lblCls = New-Object System.Windows.Forms.Label
        $lblCls.AutoSize = $true; $lblCls.Text = 'class:'
        $lblCls.ForeColor = $Col.muted
        $lblCls.Margin = New-Object System.Windows.Forms.Padding(10, 6, 4, 0)
        $cbCls = New-Object System.Windows.Forms.ComboBox
        $cbCls.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
        $cbCls.Width = 120
        [void]$cbCls.Items.Add('all')
        foreach ($c in @(Get-EventClasses)) { [void]$cbCls.Items.Add($c) }
        $cbCls.SelectedIndex = 0
        $cbCls.Add_SelectedIndexChanged({ param($s) try { Update-EventViewerLive $s.FindForm() } catch { } })

        $lblSearch = New-Object System.Windows.Forms.Label
        $lblSearch.AutoSize = $true; $lblSearch.Text = 'search:'
        $lblSearch.ForeColor = $Col.muted
        $lblSearch.Margin = New-Object System.Windows.Forms.Padding(10, 6, 4, 0)
        $txtSearch = New-Object System.Windows.Forms.TextBox
        $txtSearch.Width = 220
        $txtSearch.Add_TextChanged({ param($s) try { Update-EventViewerLive $s.FindForm() } catch { } })

        $count = New-Object System.Windows.Forms.Label
        $count.AutoSize = $true
        $count.ForeColor = $Col.muted
        $count.Margin = New-Object System.Windows.Forms.Padding(12, 6, 0, 0)

        $corrClear = New-Object System.Windows.Forms.Button
        $corrClear.Text = 'Clear corr filter'
        $corrClear.Size = New-Object System.Drawing.Size(120, 24)
        $corrClear.ForeColor = $Col.text
        $corrClear.Visible = $false
        $corrClear.Margin = New-Object System.Windows.Forms.Padding(10, 2, 0, 0)
        $corrClear.Add_Click({
            param($s)
            try {
                $wf = $s.FindForm()
                $wf.EvCorr = ''
                Update-EventViewerLive $wf
            } catch { }
        })
        [void]$bar.Controls.Add($lblSrc);  [void]$bar.Controls.Add($cbSrc)
        [void]$bar.Controls.Add($lblCls);  [void]$bar.Controls.Add($cbCls)
        [void]$bar.Controls.Add($lblSearch); [void]$bar.Controls.Add($txtSearch)
        [void]$bar.Controls.Add($count)
        [void]$bar.Controls.Add($corrClear)

        # --- the event list (in-place rows, the gate-window pattern) ---
        $rows = New-Object System.Windows.Forms.FlowLayoutPanel
        $rows.FlowDirection = [System.Windows.Forms.FlowDirection]::TopDown
        $rows.WrapContents = $false
        $rows.AutoScroll = $true
        # AutoSize MUST be false (the 2026-12-19 gate-window lesson: the default
        # collapses the flow panel inside the table layout)
        $rows.AutoSize = $false
        $rows.Height = 300
        $rows.Width = 956
        $rows.Margin = New-Object System.Windows.Forms.Padding(0, 8, 0, 8)

        # --- the detail pane ---
        $corrLink = New-Object System.Windows.Forms.LinkLabel
        $corrLink.AutoSize = $true
        $corrLink.Visible = $false
        $corrLink.Font = New-Object System.Drawing.Font('Segoe UI', 9)
        $corrLink.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 4)
        $corrLink.Add_Click({
            param($s)
            try {
                $wf = $s.FindForm()
                $wf.EvCorr = [string]$s.Tag
                Update-EventViewerLive $wf
            } catch { }
        })
        $detail = New-Object System.Windows.Forms.TextBox
        $detail.Multiline = $true; $detail.ReadOnly = $true
        $detail.ScrollBars = [System.Windows.Forms.ScrollBars]::Both
        $detail.WordWrap = $false
        $detail.Font = New-Object System.Drawing.Font('Consolas', 9)
        $detail.BackColor = $Col.panel; $detail.ForeColor = $Col.text
        $detail.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
        $detail.Height = 190
        $detail.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 8)
        $detail.Text = '(select an event row)'

        # --- buttons ---
        $btns = New-Object System.Windows.Forms.FlowLayoutPanel
        $btns.FlowDirection = [System.Windows.Forms.FlowDirection]::LeftToRight
        $btns.AutoSize = $true
        $bCopy = New-Object System.Windows.Forms.Button
        $bCopy.Text = 'Copy'
        $bCopy.Size = New-Object System.Drawing.Size(80, 28)
        $bCopy.ForeColor = $Col.text
        $bCopy.Add_Click({
            param($s)
            try {
                $wf = $s.FindForm()
                [System.Windows.Forms.Clipboard]::SetText([string]$wf.EvDetail.Text)
                try { Toast 'Viewer' 'The selected event was copied to the clipboard.' 'Info' } catch { }
            } catch { }
        })
        $bEv = New-Object System.Windows.Forms.Button
        $bEv.Text = 'Open events.jsonl'
        $bEv.Size = New-Object System.Drawing.Size(140, 28)
        $bEv.ForeColor = $Col.text
        $bEv.Margin = New-Object System.Windows.Forms.Padding(8, 0, 0, 0)
        $bEv.Add_Click({
            param($s)
            try {
                $p = Join-Path $Dir 'events.jsonl'
                if (Test-Path $p) { Start-Process notepad.exe $p }
                else { try { Toast 'Viewer' 'events.jsonl not found yet.' 'Warning' } catch { } }
            } catch { }
        })
        $bLog = New-Object System.Windows.Forms.Button
        $bLog.Text = 'Open companion.log'
        $bLog.Size = New-Object System.Drawing.Size(150, 28)
        $bLog.ForeColor = $Col.text
        $bLog.Margin = New-Object System.Windows.Forms.Padding(8, 0, 0, 0)
        $bLog.Add_Click({
            param($s)
            try { if (Test-Path $LogFile) { Start-Process notepad.exe $LogFile } else { try { Toast 'Viewer' 'companion.log not found.' 'Warning' } catch { } } } catch { }
        })
        $bHo = New-Object System.Windows.Forms.Button
        $bHo.Text = 'Open handoff.log'
        $bHo.Size = New-Object System.Drawing.Size(140, 28)
        $bHo.ForeColor = $Col.text
        $bHo.Margin = New-Object System.Windows.Forms.Padding(8, 0, 0, 0)
        $bHo.Add_Click({
            param($s)
            try { if (Test-Path $HoLogFile) { Start-Process notepad.exe $HoLogFile } else { try { Toast 'Viewer' 'handoff.log not found.' 'Warning' } catch { } } } catch { }
        })
        $bClose = New-Object System.Windows.Forms.Button
        $bClose.Text = 'Close'
        $bClose.Size = New-Object System.Drawing.Size(90, 28)
        $bClose.ForeColor = $Col.text
        $bClose.Margin = New-Object System.Windows.Forms.Padding(8, 0, 0, 0)
        $bClose.Add_Click({ param($s) $s.FindForm().Close() })
        [void]$btns.Controls.Add($bCopy);  [void]$btns.Controls.Add($bEv)
        [void]$btns.Controls.Add($bLog);   [void]$btns.Controls.Add($bHo)
        [void]$btns.Controls.Add($bClose)

        for ($r = 0; $r -lt 5; $r++) {
            $style = if ($r -eq 1) { New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 300) }
                     elseif ($r -eq 3) { New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 190) }
                     else { New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize, 0) }
            $tbl.RowStyles.Add($style) | Out-Null
        }
        $tbl.Controls.Add($bar, 0, 0)
        $tbl.Controls.Add($rows, 0, 1)
        $tbl.Controls.Add($corrLink, 0, 2)
        $tbl.Controls.Add($detail, 0, 3)
        $tbl.Controls.Add($btns, 0, 4)
        $f.Controls.Add($tbl)

        # everything the refresh timer / handlers need hangs off the form
        foreach ($pair in @(
            @('EvSource', $cbSrc), @('EvClass', $cbCls), @('EvSearch', $txtSearch),
            @('EvCount', $count), @('EvRows', $rows), @('EvDetail', $detail),
            @('EvCopy', $bCopy), @('EvCorrLink', $corrLink), @('EvCorrClear', $corrClear),
            @('EvCorr', ''), @('EvSelected', $null))) {
            $f | Add-Member -NotePropertyName $pair[0] -NotePropertyValue $pair[1]
        }

        # the live refresh: 4 s WHILE OPEN (the window's own timer - the poll
        # tick stays I/O-free); the handler resolves through the sender.
        $tmr = New-Object System.Windows.Forms.Timer
        $tmr.Interval = 4000
        $tmr.Tag = $f
        $tmr.Add_Tick({ param($snd) try { Update-EventViewerLive $snd.Tag } catch { } })
        $tmr.Start()
        $f | Add-Member -NotePropertyName EvTimer -NotePropertyValue $tmr
        $f.Add_FormClosed({ param($s)
            try { $s.EvTimer.Stop(); $s.EvTimer.Dispose() } catch { }
            $script:eventViewerWin = $null
        })

        Update-EventViewerLive $f
        $script:eventViewerWin = $f
        $f.Add_Shown({ $f.Activate() })
        if ($script:dashboard) { [void]$f.ShowDialog($script:dashboard) } else { [void]$f.ShowDialog() }
    } catch { try { CLog "event viewer failed: $($_.Exception.Message)" } catch { } }
    finally {
        $script:eventViewerWin = $null
        try { if ($f) { $f.Dispose() } } catch { }
    }
}
