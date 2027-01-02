# basalt-companion module: config history + diff + restore (quickwins W2 #24, 2026-12-28)
# Every config writer snapshots the CURRENT basalt_config.json BEFORE it writes:
# Copy-ConfigSnapshot copies it to config-history\basalt_config.<yyyyMMdd-HHmmss>.json
# (+ a .trigger sidecar carrying the note - e.g. 'kv-apply nvfp4', 'model-switch',
# 'alias-swap', 'restore'), keeps the newest $script:ConfigHistoryKeep (20) and
# prunes the rest. The RUNBOOK pain this kills: a hand-edited basalt_config.json
# with no recovery point ("anchor edits on entry content, never line numbers").
# state.json is deliberately NOT duplicated here - the daily snapshots
# (state.json.daily-*, 7 kept, modules\state.ps1) already cover it.
#
# The snapshot sits as a SIBLING LINE in each writer, right after its M12
# validators pass and BEFORE the atomic write - a REJECTED write (Test-KvPresetInputs
# / Assert-BasaltConfigShape / Assert-StrataConfigShape throw) therefore produces
# NO snapshot, and every accepted write produces EXACTLY ONE (the hook lives
# inside the writers, never at their call sites - the restart/handoff paths that
# call Set-BasaltDefaultOrder inherit the hook; they pass -Via context only).
#
# The "Config history..." window (tray): the snapshot list (timestamp + trigger +
# size, newest first), a diff view of the selected snapshot vs the LIVE config
# (Compare-Object rendered as a monospace +/- box), "Restore this version"
# (guarded confirm; the restored text goes through the NORMAL validated path -
# Assert-BasaltConfigShape still applies - and is written BYTE-IDENTICAL) and
# "Open folder". Window-owned I/O only (the 2 s poll tick stays I/O-free); the
# gate-window.ps1 pattern: FixedDialog + re-entrancy guard + 4 s refresh ONLY
# while open (list rebuilds only when the snapshot set actually changes - the
# selection survives).
# Events: config.backup (path + trigger) per snapshot; config.restore on restore.
# Zero load-time side effects beyond the one mirrored constant; functions only.
# Dot-sourced by the entry script (after events.ps1, before tray.ps1). Never run
# standalone.
$script:ConfigHistoryKeep = 20   # mirrored constant (the gate-window precedent);
                                 # newest N basalt_config.<stamp>.json snapshots kept

function Get-ConfigHistoryDir {
    # The history directory - lazily resolved so harnesses can pre-set
    # $script:ConfigHistoryDir (the production default is house-local:
    # <companion>\config-history). Never throws.
    if ($script:ConfigHistoryDir) { return [string]$script:ConfigHistoryDir }
    try { $script:ConfigHistoryDir = Join-Path $Dir 'config-history' } catch { $script:ConfigHistoryDir = '.\config-history' }
    return [string]$script:ConfigHistoryDir
}

function Copy-ConfigSnapshot([string]$TriggerNote) {
    # Snapshot the CURRENT basalt_config.json into the history dir BEFORE a write.
    # Returns the snapshot path ($null when there was nothing to snapshot - the
    # config file missing/unreadable degrades to a throttled log line, never a
    # throw: a broken snapshot must never block the write it guards). The .trigger
    # sidecar mirrors the snapshot file name + '.trigger'. Same-second collisions
    # (two writers inside one second) get a '-2'/'-3' suffix. Readers sort by
    # (stamp, suffix number) DESC - NOT by raw name: '.'(0x2E) > '-'(0x2D) makes
    # a plain name-descending tiebreak order a same-second pair BACKWARDS.
    $note = [string]$TriggerNote
    if ([string]::IsNullOrWhiteSpace($note)) { $note = 'unnoted' }
    try {
        $src = "$BasaltDir\basalt_config.json"
        if (-not (Test-Path $src)) {
            Log-Throttled 'config-history' "basalt_config.json missing ($src) - no snapshot taken"
            return $null
        }
        # NB: the local is $histDir, NOT $dir - PowerShell names are
        # CASE-INSENSITIVE, so a $dir here would SHADOW the entry script's $Dir
        # (the repo root) for every function called from this scope - the
        # config.backup event would have landed in config-history\events.jsonl
        # (found by test-visibility.ps1 on the first run).
        $histDir = Get-ConfigHistoryDir
        if (-not (Test-Path $histDir)) { New-Item -ItemType Directory -Path $histDir -Force | Out-Null }
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $stem = "basalt_config.$stamp"
        $dest = Join-Path $histDir "$stem.json"
        $n = 1
        while (Test-Path $dest) {
            $n++
            $dest = Join-Path $histDir ("$stem-$n.json")
        }
        [System.IO.File]::Copy($src, $dest, $true)   # byte copy - the round-trip guarantee
        try { [System.IO.File]::WriteAllText("$dest.trigger", $note, (New-Object System.Text.UTF8Encoding($false))) } catch { }
        # prune: newest N snapshots kept (LastWriteTime desc; the suffix files of
        # one second share a timestamp to sub-second resolution on NTFS) + the
        # sidecars of the pruned snapshots go with them.
        try {
            $all = @(Get-ChildItem $histDir -Filter 'basalt_config.*.json' -ErrorAction Stop |
                Sort-Object @{ Expression = { if ($_.Name -match '^basalt_config\.(\d{8}-\d{6})(?:-\d+)?\.json$') { $Matches[1] } else { $_.Name } }; Descending = $true },
                            @{ Expression = { if ($_.Name -match '^basalt_config\.\d{8}-\d{6}-(\d+)\.json$') { [int]$Matches[1] } else { 0 } }; Descending = $true },
                            @{ Expression = 'LastWriteTime'; Descending = $true })
            if ($all.Count -gt $script:ConfigHistoryKeep) {
                foreach ($old in @($all | Select-Object -Skip $script:ConfigHistoryKeep)) {
                    try { Remove-Item $old.FullName -Force -ErrorAction SilentlyContinue } catch { }
                    try { Remove-Item "$($old.FullName).trigger" -Force -ErrorAction SilentlyContinue } catch { }
                }
            }
        } catch { }
        try {
            Write-Event 'ui' 'config.backup' @{ path = $dest; trigger = $note; bytes = (Get-Item $dest).Length } ''   # M5
        } catch { }
        return $dest
    } catch {
        try { Log-Throttled 'config-history' "snapshot failed: $($_.Exception.Message)" } catch { }
        return $null
    }
}

function Get-ConfigHistory {
    # The snapshot list, NEWEST FIRST: @( @{ name; path; stamp; trigger; bytes; time } ).
    # The trigger rides the .trigger sidecar (absent -> '(no trigger)'). Never throws.
    $out = @()
    try {
        $histDir = Get-ConfigHistoryDir   # $histDir, NOT $dir (the case-insensitive $Dir shadow)
        if (-not (Test-Path $histDir)) { return $out }
        foreach ($f in @(Get-ChildItem $histDir -Filter 'basalt_config.*.json' -ErrorAction Stop |
                Sort-Object @{ Expression = { if ($_.Name -match '^basalt_config\.(\d{8}-\d{6})(?:-\d+)?\.json$') { $Matches[1] } else { $_.Name } }; Descending = $true },
                            @{ Expression = { if ($_.Name -match '^basalt_config\.\d{8}-\d{6}-(\d+)\.json$') { [int]$Matches[1] } else { 0 } }; Descending = $true },
                            @{ Expression = 'LastWriteTime'; Descending = $true })) {
            $trigger = '(no trigger)'
            try {
                $tf = "$($f.FullName).trigger"
                if (Test-Path $tf) { $t = ([string](Get-Content $tf -Raw -ErrorAction Stop)).Trim(); if ($t) { $trigger = $t } }
            } catch { }
            $stamp = $f.Name -replace '^basalt_config\.', '' -replace '\.json$', ''
            $out += [PSCustomObject]@{
                name    = $f.Name
                path    = $f.FullName
                stamp   = $stamp
                trigger = $trigger
                bytes   = [long]$f.Length
                time    = $f.LastWriteTime
            }
        }
    } catch { try { Log-Throttled 'config-history' "list failed: $($_.Exception.Message)" } catch { } }
    return $out   # plain return: consumers wrap with @() (a 0/1-element result
                  # stays well-defined - the AGENTS.md bare-object re-wrap note)
}

function Get-ConfigDiffText([string]$snapshotPath) {
    # The selected snapshot vs the LIVE basalt_config.json, rendered as a
    # monospace +/- box: '-' = only in the snapshot (the write would remove it),
    # '+' = only in the live file. Compare-Object over the line arrays; capped
    # at 200 diff lines ('... N more'). Never throws.
    $sb = New-Object System.Text.StringBuilder
    $live = "$BasaltDir\basalt_config.json"
    $name = if ($snapshotPath) { [System.IO.Path]::GetFileName($snapshotPath) } else { '?' }
    [void]$sb.AppendLine("--- snapshot $name")
    [void]$sb.AppendLine("+++ live   basalt_config.json")
    try {
        if (-not $snapshotPath -or -not (Test-Path $snapshotPath)) { [void]$sb.AppendLine('(snapshot missing)'); return $sb.ToString() }
        if (-not (Test-Path $live)) { [void]$sb.AppendLine('(live config missing)'); return $sb.ToString() }
        $a = @(Get-Content $snapshotPath -ErrorAction Stop)
        $b = @(Get-Content $live -ErrorAction Stop)
        $diff = @(Compare-Object $a $b)
        if ($diff.Count -eq 0) { [void]$sb.AppendLine('identical to the live config'); return $sb.ToString() }
        $shown = 0
        foreach ($d in $diff) {
            if ($shown -ge 200) { [void]$sb.AppendLine("... $(($diff.Count - $shown)) more changed lines"); break }
            $mark = if ([string]$d.SideIndicator -eq '<=') { '-' } else { '+' }
            [void]$sb.AppendLine("$mark $($d.InputObject)")
            $shown++
        }
    } catch { [void]$sb.AppendLine("(diff failed: $($_.Exception.Message))") }
    return $sb.ToString()
}

function Confirm-ConfigRestore([string]$text) {
    # The guarded confirm as its OWN function so harnesses can stub it without
    # WinForms (the Confirm-ModelSwitch / Confirm-DiskPrompt pattern).
    $r = [System.Windows.Forms.MessageBox]::Show($text, 'Restore config version',
        [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
    return ($r -eq [System.Windows.Forms.DialogResult]::Yes)
}

function Restore-ConfigSnapshot([string]$snapshotPath) {
    # Restore a history snapshot over the live basalt_config.json. The restored
    # text goes through the NORMAL validated path (ConvertFrom-Json +
    # Assert-BasaltConfigShape - a bad snapshot throws and NOTHING is touched),
    # then the pre-restore state is snapshotted (trigger 'restore' - the undo
    # point; AFTER validation so a rejected restore produces no snapshot either)
    # and the snapshot's BYTES are written verbatim (tmp + Move-Item) - the
    # round-trip is byte-identical by construction. Throws on validation
    # failure; the window's handler catches + toasts.
    if (-not $snapshotPath -or -not (Test-Path $snapshotPath)) { throw "snapshot missing: $snapshotPath" }
    $live = "$BasaltDir\basalt_config.json"
    $text = [System.IO.File]::ReadAllText($snapshotPath)
    $j = $text | ConvertFrom-Json                       # throws on garbage
    Assert-BasaltConfigShape $j                         # M12 - throws on a bad shape
    [void](Copy-ConfigSnapshot -TriggerNote 'restore')          # the pre-restore recovery point
    $bytes = [System.IO.File]::ReadAllBytes($snapshotPath)
    [System.IO.File]::WriteAllBytes("$live.tmp", $bytes)
    Move-Item -Force "$live.tmp" $live
    $from = [System.IO.Path]::GetFileName($snapshotPath)
    Write-Event 'ui' 'config.restore' @{ from = $from; to = 'basalt_config.json'; bytes = $bytes.Length } ''   # M5
    try { CLog "config restore: $from -> $live ($($bytes.Length) bytes)" } catch { }
    return @{ from = $from; to = $live; bytes = $bytes.Length }
}

# ---------- the "Config history..." window (tray item) ----------

function Update-ConfigHistoryWindowLive($f) {
    # Refresh the snapshot list. The list is rebuilt ONLY when the snapshot set
    # actually changed (the joined names differ from the previous pass) - the
    # selection + the diff box survive a refresh that found nothing new (the
    # Fill-GateRowList scroll-jump lesson, list-box edition). The diff box
    # always re-renders for the current selection (the live file may have
    # changed under it).
    if (-not $f -or $f.IsDisposed) { return }
    $snapshots = @(Get-ConfigHistory)
    $f.ChHistorySnapshots = $snapshots
    $joined = ($snapshots | ForEach-Object { $_.name }) -join "`n"
    if ($joined -ne [string]$f.ChLastJoined) {
        $f.ChLastJoined = $joined
        $sel = $f.ChList.SelectedIndex
        $f.ChList.BeginUpdate()
        try {
            $f.ChList.Items.Clear()
            foreach ($s in $snapshots) {
                $kiB = [math]::Round($s.bytes / 1KB, 1)
                [void]$f.ChList.Items.Add(('{0}  [{1}]  {2} KiB' -f $s.time.ToString('yyyy-MM-dd HH:mm:ss'), $s.trigger, $kiB))
            }
            if ($sel -ge 0 -and $sel -lt $f.ChList.Items.Count) { $f.ChList.SelectedIndex = $sel }
            elseif ($f.ChList.Items.Count -gt 0) { $f.ChList.SelectedIndex = 0 }
        } finally { $f.ChList.EndUpdate() }
    }
    # the diff box for the current selection
    $idx = $f.ChList.SelectedIndex
    if ($idx -ge 0 -and $idx -lt $snapshots.Count) {
        $f.ChDiff.Text = Get-ConfigDiffText $snapshots[$idx].path
        $f.ChRestore.Enabled = $true
        $f.ChSelLabel.Text = "selected: $($snapshots[$idx].name)  -  $($snapshots[$idx].trigger)"
    } else {
        $f.ChDiff.Text = '(no snapshot selected)'
        $f.ChRestore.Enabled = $false
        $f.ChSelLabel.Text = "$($snapshots.Count) snapshot(s) in $(Get-ConfigHistoryDir)"
    }
}

function Select-ConfigHistoryRow($f) {
    # The list-selection handler: re-render the diff box (the closure trap -
    # everything resolves through the sender's FindForm()).
    try { Update-ConfigHistoryWindowLive $f.FindForm() } catch { }
}

function Invoke-ConfigHistoryRestore($f) {
    # The Restore button: guarded confirm -> Restore-ConfigSnapshot (the normal
    # validated path) -> toast + list refresh. All through $sender.FindForm().
    try {
        $idx = $f.ChList.SelectedIndex
        $snapshots = @($f.ChHistorySnapshots)
        if ($idx -lt 0 -or $idx -ge $snapshots.Count) { return }
        $s = $snapshots[$idx]
        $what = "Restore $($s.name) (trigger: $($s.trigger), $($s.time.ToString('yyyy-MM-dd HH:mm:ss')))?`r`n`r`nIt overwrites $BasaltDir\basalt_config.json (the pre-restore state is snapshotted as 'restore' first). The config still passes the M12 validation."
        if (-not (Confirm-ConfigRestore $what)) { return }
        try {
            $r = Restore-ConfigSnapshot $s.path
            try { Toast 'Config' "Restored $($r.from) ($($r.bytes) bytes) - the config is back to that version. A restart applies it." 'Info' } catch { }
        } catch {
            try { Toast 'Config' "Restore failed: $($_.Exception.Message)" 'Error' } catch { }
        }
        try { $f.ChLastJoined = $null; Update-ConfigHistoryWindowLive $f } catch { }
    } catch { try { CLog "config history restore: $($_.Exception.Message)" } catch { } }
}

function Show-ConfigHistoryWindow {
    # The tray's "Config history..." window. Re-entrancy guard like every other
    # companion dialog (gate-window pattern): re-activate, never stack.
    if ($script:configHistoryWin -and -not $script:configHistoryWin.IsDisposed -and $script:configHistoryWin.Visible) {
        try { $script:configHistoryWin.BringToFront(); $script:configHistoryWin.Activate() } catch { }
        return
    }
    $script:configHistoryWin = $null
    $f = $null
    try {
        $f = New-Object System.Windows.Forms.Form
        $f.Text = 'Config history - basalt_config.json'
        Set-BasaltFormIcon $f
        $f.BackColor = $Col.bg
        $f.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
        $f.MaximizeBox = $false; $f.MinimizeBox = $false
        $f.ShowInTaskbar = $false
        $f.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
        $f.ClientSize = New-Object System.Drawing.Size(860, 560)

        $tbl = New-Object System.Windows.Forms.TableLayoutPanel
        $tbl.Dock = [System.Windows.Forms.DockStyle]::Fill
        $tbl.ColumnCount = 1
        # NB: [void] - ColumnStyleCollection.Add returns an Int32 index on this build
        [void]$tbl.ColumnStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
        $tbl.Padding = New-Object System.Windows.Forms.Padding(12)

        $selLabel = New-Object System.Windows.Forms.Label
        $selLabel.AutoSize = $true; $selLabel.MaximumSize = New-Object System.Drawing.Size(810, 0)
        $selLabel.Font = New-Object System.Drawing.Font('Segoe UI', 9.75)
        $selLabel.ForeColor = $Col.muted
        $selLabel.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 6)

        $list = New-Object System.Windows.Forms.ListBox
        $list.Font = New-Object System.Drawing.Font('Consolas', 9)
        $list.BackColor = $Col.panel; $list.ForeColor = $Col.text
        $list.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
        $list.Height = 190
        $list.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 6)
        $list.Add_SelectedIndexChanged({ param($s) Select-ConfigHistoryRow $s.FindForm() })

        $diffTitle = New-Object System.Windows.Forms.Label
        $diffTitle.AutoSize = $true
        $diffTitle.Font = New-Object System.Drawing.Font('Segoe UI', 9.75)
        $diffTitle.ForeColor = $Col.muted
        $diffTitle.Text = 'DIFF vs the live config  (- only in the snapshot, + only in the live file)'
        $diffTitle.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 4)

        $diff = New-Object System.Windows.Forms.TextBox
        $diff.Multiline = $true; $diff.ReadOnly = $true
        $diff.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
        $diff.WordWrap = $false
        $diff.Font = New-Object System.Drawing.Font('Consolas', 9)
        $diff.BackColor = $Col.panel; $diff.ForeColor = $Col.text
        $diff.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
        $diff.Height = 180
        $diff.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 8)

        $btns = New-Object System.Windows.Forms.FlowLayoutPanel
        $btns.FlowDirection = [System.Windows.Forms.FlowDirection]::LeftToRight
        $btns.AutoSize = $true
        $bRestore = New-Object System.Windows.Forms.Button
        $bRestore.Text = 'Restore this version'
        $bRestore.Size = New-Object System.Drawing.Size(150, 28)
        $bRestore.ForeColor = $Col.text
        $bRestore.Add_Click({ param($s) Invoke-ConfigHistoryRestore $s.FindForm() })
        $bFolder = New-Object System.Windows.Forms.Button
        $bFolder.Text = 'Open folder'
        $bFolder.Size = New-Object System.Drawing.Size(110, 28)
        $bFolder.ForeColor = $Col.text
        $bFolder.Margin = New-Object System.Windows.Forms.Padding(8, 0, 0, 0)
        $bFolder.Add_Click({
            try {
                $d = Get-ConfigHistoryDir
                if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
                Invoke-Item $d
            } catch { try { Toast 'Config' "Could not open the folder: $($_.Exception.Message)" 'Error' } catch { } }
        })
        $bRefresh = New-Object System.Windows.Forms.Button
        $bRefresh.Text = 'Refresh'
        $bRefresh.Size = New-Object System.Drawing.Size(90, 28)
        $bRefresh.ForeColor = $Col.text
        $bRefresh.Margin = New-Object System.Windows.Forms.Padding(8, 0, 0, 0)
        $bRefresh.Add_Click({ param($s) try { $wf = $s.FindForm(); $wf.ChLastJoined = $null; Update-ConfigHistoryWindowLive $wf } catch { } })
        $bClose = New-Object System.Windows.Forms.Button
        $bClose.Text = 'Close'
        $bClose.Size = New-Object System.Drawing.Size(90, 28)
        $bClose.ForeColor = $Col.text
        $bClose.Margin = New-Object System.Windows.Forms.Padding(8, 0, 0, 0)
        $bClose.Add_Click({ param($s) $s.FindForm().Close() })
        [void]$btns.Controls.Add($bRestore)
        [void]$btns.Controls.Add($bFolder)
        [void]$btns.Controls.Add($bRefresh)
        [void]$btns.Controls.Add($bClose)

        for ($r = 0; $r -lt 5; $r++) {
            $style = if ($r -eq 1 -or $r -eq 3) { New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 0) }
                     else { New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize, 0) }
            $tbl.RowStyles.Add($style) | Out-Null
        }
        $tbl.RowStyles[1].Height = 190
        $tbl.RowStyles[3].Height = 180
        $tbl.Controls.Add($selLabel, 0, 0)
        $tbl.Controls.Add($list, 0, 1)
        $tbl.Controls.Add($diffTitle, 0, 2)
        $tbl.Controls.Add($diff, 0, 3)
        $tbl.Controls.Add($btns, 0, 4)
        $f.Controls.Add($tbl)

        # everything the timer / handlers need hangs off the form (the closure trap)
        foreach ($pair in @(
            @('ChList', $list), @('ChDiff', $diff), @('ChSelLabel', $selLabel),
            @('ChRestore', $bRestore), @('ChLastJoined', $null),
            @('ChHistorySnapshots', @()))) {
            $f | Add-Member -NotePropertyName $pair[0] -NotePropertyValue $pair[1]
        }

        # the live refresh: 4 s WHILE OPEN (the window's own timer - the poll
        # tick stays I/O-free); the handler resolves through the sender.
        $tmr = New-Object System.Windows.Forms.Timer
        $tmr.Interval = 4000
        $tmr.Tag = $f
        $tmr.Add_Tick({ param($snd) try { Update-ConfigHistoryWindowLive $snd.Tag } catch { } })
        $tmr.Start()
        $f | Add-Member -NotePropertyName ChTimer -NotePropertyValue $tmr
        $f.Add_FormClosed({ param($s)
            try { $s.ChTimer.Stop(); $s.ChTimer.Dispose() } catch { }
            $script:configHistoryWin = $null
        })

        Update-ConfigHistoryWindowLive $f
        $script:configHistoryWin = $f
        $f.Add_Shown({ $f.BringToFront(); $f.Activate() })
        if ($script:dashboard) { [void]$f.ShowDialog($script:dashboard) } else { [void]$f.ShowDialog() }
    } catch { try { CLog "config history window failed: $($_.Exception.Message)" } catch { } }
    finally {
        $script:configHistoryWin = $null
        try { if ($f) { $f.Dispose() } } catch { }
    }
}
