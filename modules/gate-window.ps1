# basalt-companion module: the resource gate window (2026-12-19)
# The window the gate announcement auto-opens (status.ps1, on the worker's edge)
# AND the tray's permanent 'Memory and resource usage...' item opens any time:
# what is consuming the blocked resource + the End buttons to free it. It ADAPTS
# to the blocking gate: the worker's gate states ride $script:gateState (projected
# by status.ps1 from the snapshot's 'gates' field) - the holding gate's panel goes
# amber and the header names it; all three panels stay live (the user may free a
# different resource than the one holding).
# Data sources are measured HERE on the window's own 4 s refresh timer (the
# Show-CompanionHealth / Show-KvWindow precedent for UI-thread I/O in a window of
# its own - the 2 s poll tick stays I/O-free):
#   memory: Get-Process working-set top 10 + CIM free/total RAM
#   GPU:    per-process dedicated VRAM from Windows' "GPU Process Memory"
#           performance counters (Task Manager's own source - NVML reports no
#           per-process amounts under WDDM, verified 2026-12-19); nvidia-smi
#           compute-app PIDs are the fallback when the counters are unavailable
#   disk:   modules\disk.ps1's Get-FreeDiskGiB + $script:DiskGuardMinGiB
# Basalt's own serve/launcher processes are marked (Get-BasaltProcMap: the
# process-tree.ps1 command-line filters over ALL chain members + a parent-walk -
# the engine basalt.exe carries no 'serve' in its cmdline - plus the voice
# sidecar) and confirmed before ending: taskkill /T takes the whole subtree, so
# ending a middle process must never surprise you.
# Zero load-time side effects beyond the one mirrored constant; functions only.
# Dot-sourced by the entry script (before tray.ps1). Never run standalone.
$script:GateVramFloorMiB = 6144   # mirrors the worker's $script:VramGateFloorMiB (the
                                  # free-VRAM floor below which no Basalt model load
                                  # can start on this 16 GiB card; the server's own
                                  # min-free-vram-mib - when set - rides the gate state)

function Get-BasaltProcMap {
    # The pid->tag map of Basalt's own processes (the window marks them and
    # confirms before ending them). The serve chain uses process-tree.ps1's
    # command-line filters (Get-ServeRoots), but ALL chain members (the window
    # lists every process, not just tree roots), plus a parent-walk for the
    # engine basalt.exe the router spawns (no 'serve' in its cmdline - it is
    # marked by its parent). The launchers (run-basalt.ps1 loops) + the voice
    # sidecar ride the same map. Never throws (an empty map just marks nothing).
    $map = @{}
    try {
        $procs = @(Get-CimInstance Win32_Process -Filter "Name='basalt.exe' OR Name='python.exe' OR Name='pythonw.exe' OR Name='pwsh.exe' OR Name='powershell.exe'" -ErrorAction SilentlyContinue)
        foreach ($p in $procs) {
            if (-not $p) { continue }
            $cl = [string]$p.CommandLine
            $procId = [int]$p.ProcessId
            if ($p.Name -eq 'basalt.exe' -and ($cl -match '\sserve(\s|$)' -or $cl -match '--serve')) { $map[$procId] = 'serve' }
            elseif ($p.Name -match '^pythonw?\.exe$' -and $cl -match 'serve\.server' -and $cl -notmatch '--engine\s+strata') { $map[$procId] = 'serve' }
            elseif ($cl -match 'run-basalt\.ps1') { $map[$procId] = 'launcher' }
            elseif ($cl -match 'voice[\\/]server\.py') { $map[$procId] = 'voice' }
        }
        # the parent-walk: children of marked processes inherit the tag (3 passes
        # cover the whole chain: serve root -> python layers -> engine)
        for ($pass = 0; $pass -lt 3; $pass++) {
            foreach ($p in $procs) {
                if (-not $p) { continue }
                $procId = [int]$p.ProcessId
                if ($map.ContainsKey($procId)) { continue }
                $ppid = [int]$p.ParentProcessId
                if ($ppid -and $map.ContainsKey($ppid)) {
                    $map[$procId] = $(if ($map[$ppid] -eq 'launcher') { 'engine' } else { $map[$ppid] })
                }
            }
        }
    } catch { }
    return $map
}

function Get-GateLiveNumbers {
    # Measures the three resources HERE (the window's own refresh - the
    # Show-CompanionHealth precedent for UI-thread I/O). Hashtable:
    #   ramFreeGiB/ramTotalGiB, vramFreeMiB/vramTotalMiB, diskFreeGiB
    # ($null cells degrade to '-' in the labels; nothing here throws).
    $out = @{ ramFreeGiB = $null; ramTotalGiB = $null; vramFreeMiB = $null; vramTotalMiB = $null; diskFreeGiB = $null }
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $out.ramFreeGiB  = [double]$os.FreePhysicalMemory / 1MB
        $out.ramTotalGiB = [double]$os.TotalVisibleMemorySize / 1MB
    } catch { }
    try {
        $row = (& nvidia-smi --query-gpu=memory.free,memory.total --format=csv,noheader,nounits | Select-Object -First 1)
        $f = ($row -split ',')
        $out.vramFreeMiB  = [double]$f[0].Trim()
        $out.vramTotalMiB = [double]$f[1].Trim()
    } catch { }
    $out.diskFreeGiB = Get-FreeDiskGiB $Dir
    return $out
}

function Get-GateTopRamRows([int]$count) {
    # The memory panel's list: the top processes by working set, Basalt-marked.
    # @(...)-wrapped PSCustomObjects { name; pid; gib; basaltTag }.
    $rows = @()
    try {
        $basalt = Get-BasaltProcMap
        foreach ($p in @(Get-Process -ErrorAction SilentlyContinue | Sort-Object WorkingSet64 -Descending | Select-Object -First $count)) {
            if (-not $p) { continue }
            $procId = [int]$p.Id
            $tag = $null
            if ($basalt.ContainsKey($procId)) { $tag = [string]$basalt[$procId] }
            $rows += [PSCustomObject]@{ name = [string]$p.ProcessName; pid = $procId; gib = [math]::Round($p.WorkingSet64 / 1GB, 2); basaltTag = $tag }
        }
    } catch { }
    return $rows
}

# GPU per-process memory cache (2026-12-21): Get-Counter instantiation costs a
# second or two; the window's 4 s refresh reuses the measurement for 15 s.
$script:GateGpuMemCacheAt = $null
$script:GateGpuMemCache = @{}

function Get-GateGpuMemMap {
    # Per-process DEDICATED GPU memory (bytes) from Windows' own "GPU Process
    # Memory" performance counters - the source Task Manager's "Dedicated GPU
    # memory" column reads. NVML cannot report per-process amounts under WDDM
    # (every nvidia-smi compute-app row is [N/A] - verified 2026-12-19), so
    # this is the only scriptable per-process source on this box. Instance
    # names look like pid_<PID>_luid_0x..._phys_...; several instances per
    # pid (adapter/luid variants) are summed. Never throws (an empty map makes
    # the caller fall back to the NVML pid list).
    $now = Get-Date
    if ($script:GateGpuMemCacheAt -and ($now - $script:GateGpuMemCacheAt).TotalSeconds -lt 15) {
        return $script:GateGpuMemCache
    }
    $map = @{}
    try {
        foreach ($sample in @(Get-Counter '\GPU Process Memory(*)\Dedicated Usage' -ErrorAction Stop).CounterSamples) {
            $procId = 0
            if ($sample.InstanceName -match '^pid_(\d+)_') { $procId = [int]$Matches[1] }
            if ($procId -gt 0) {
                $bytes = 0.0
                try { $bytes = [double]$sample.RawValue } catch { try { $bytes = [double]$sample.CookedValue } catch { $bytes = 0.0 } }
                if ($map.ContainsKey($procId)) { $map[$procId] += $bytes } else { $map[$procId] = $bytes }
            }
        }
    } catch { try { CLog "gate window: GPU Process Memory counter failed: $($_.Exception.Message)" } catch { } }
    $script:GateGpuMemCache = $map
    $script:GateGpuMemCacheAt = $now
    return $map
}

function Get-GateGpuRows([int]$fetch) {
    # The GPU panel's list. PRIMARY source (2026-12-21): the GPU Process
    # Memory counters - per-process dedicated VRAM in MiB (Get-GateGpuMemMap),
    # sub-MiB allocations skipped as noise. FALLBACK (counters missing or
    # failing): nvidia-smi's compute-app PIDs with $null amounts (WDDM: NVML
    # reports PIDs but no amounts). Basalt's own processes are marked; the
    # caller sorts them first. @(...)-wrapped { name; pid; mib; basaltTag }.
    $rows = @()
    try {
        $basalt = Get-BasaltProcMap
        $names = @{}
        foreach ($p in @(Get-Process -ErrorAction SilentlyContinue)) { try { $names[[int]$p.Id] = [string]$p.ProcessName } catch { } }
        $mem = Get-GateGpuMemMap
        if ($mem.Count -gt 0) {
            foreach ($kv in @($mem.GetEnumerator())) {
                $mib = [math]::Round($kv.Value / 1MB)
                if ($mib -lt 1) { continue }
                $procId = [int]$kv.Key
                $nm = if ($names.ContainsKey($procId)) { $names[$procId] } else { '?' }
                $tag = $null
                if ($basalt.ContainsKey($procId)) { $tag = [string]$basalt[$procId] }
                $rows += [PSCustomObject]@{ name = $nm; pid = $procId; mib = [double]$mib; basaltTag = $tag }
            }
        } else {
            $out = @(& nvidia-smi --query-compute-apps=pid,used_memory --format=csv,noheader,nounits 2>$null)
            foreach ($line in $out) {
                if (-not $line) { continue }
                $c = ([string]$line) -split ','
                $procId = 0
                if ($c.Count -lt 1 -or -not [int]::TryParse($c[0].Trim(), [ref]$procId)) { continue }
                $mib = $null
                if ($c.Count -ge 2 -and $c[1].Trim() -match '^\d+$') { $mib = [double]$c[1].Trim() }
                $nm = if ($names.ContainsKey($procId)) { $names[$procId] } else { '?' }
                $tag = $null
                if ($basalt.ContainsKey($procId)) { $tag = [string]$basalt[$procId] }
                $rows += [PSCustomObject]@{ name = $nm; pid = $procId; mib = $mib; basaltTag = $tag }
                if ($rows.Count -ge $fetch) { break }
            }
        }
    } catch { }
    return $rows
}

function Get-GateRowAmountText($row) {
    # The row's amount phrase (shared by the row builder and the in-place
    # refresh - one definition, no drift). $null amount = the process's VRAM
    # is not readable (the NVML fallback path).
    if ($null -ne $row.psobject.Properties['gib']) { return ('{0:0.##} GiB' -f [double]$row.gib) }
    if ($null -ne $row.mib) { return ('{0:0} MiB' -f [double]$row.mib) }
    return 'amount n/a (WDDM)'
}

function New-GateProcessRow($row) {
    # One process row: the name/pid/amount label + the End button. Basalt's own
    # processes are marked amber. The End button's Tag carries everything its
    # handler needs (the closure trap: handlers resolve through the sender, never
    # over function-locals - the button's FindForm() is the window). The label
    # and button are hung off the panel (RowLabel/RowButton) so Fill-GateRowList
    # can refresh a row IN PLACE without rebuilding it (the 2026-12-21 scroll
    # jump: wholesale rebuilds reset the list scroll every 4 s).
    $p = New-Object System.Windows.Forms.Panel
    $p.Height = 24
    $p.Width = 630
    $p.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 0)
    $isB = [bool]$row.basaltTag
    $amount = Get-GateRowAmountText $row
    $lbl = New-Object System.Windows.Forms.Label
    $lbl.AutoSize = $true
    $lbl.Font = New-Object System.Drawing.Font('Consolas', 9)
    $lbl.ForeColor = $(if ($isB) { $Col.amber } else { $Col.text })
    $lbl.Location = New-Object System.Drawing.Point(6, 4)
    $lbl.Text = "$($row.name) (pid $($row.pid)) - $amount$(if ($isB) { "  [Basalt: $($row.basaltTag)]" } else { '' })"
    $btn = New-Object System.Windows.Forms.Button
    $btn.Text = 'End'
    $btn.Size = New-Object System.Drawing.Size(52, 22)
    $btn.Location = New-Object System.Drawing.Point(570, 1)
    $btn.ForeColor = $Col.text   # visual-styled buttons on the dark form default to
                                # black text - invisible without this
    $btn.Font = New-Object System.Drawing.Font('Segoe UI', 8.25)
    $btn.Tag = @{ pid = [int]$row.pid; name = [string]$row.name; isBasalt = $isB; basaltTag = [string]$row.basaltTag }
    $btn.Add_Click({ param($s) try { Stop-GateProcess $s.Tag $s.FindForm() } catch { } })
    $p.Controls.Add($lbl)
    $p.Controls.Add($btn)
    $p | Add-Member -NotePropertyName RowLabel -NotePropertyValue $lbl
    $p | Add-Member -NotePropertyName RowButton -NotePropertyValue $btn
    return $p
}

function Fill-GateRowList($flow, $rows) {
    # Update one row container IN PLACE (2026-12-21): the lists refresh every
    # 4 s and the old wholesale rebuild (remove-all + re-add) reset the scroll
    # position to the top on every refresh - the reported "scroll list jumps
    # to top". Rows are keyed by pid: existing rows get their label text and
    # button tag refreshed, new pids are appended, dead pids are removed - the
    # scroll position survives. The row map hangs off the flow panel.
    # Removal uses ControlCollection.Remove (the @($flow.Controls) trap family,
    # AGENTS.md Pitfalls).
    $flow.SuspendLayout()
    if (-not $flow.PSObject.Properties['RowMap']) {
        $flow | Add-Member -NotePropertyName RowMap -NotePropertyValue @{}
    }
    $map = $flow.RowMap
    $keep = @{}
    foreach ($r in @($rows)) {
        $key = [string]$r.pid
        $keep[$key] = $true
        if ($map.ContainsKey($key)) {
            try {
                $p = $map[$key].Panel
                $lbl = $map[$key].Label
                $btn = $map[$key].Button
                $isB = [bool]$r.basaltTag
                $amount = Get-GateRowAmountText $r
                $txt = "$($r.name) (pid $($r.pid)) - $amount$(if ($isB) { "  [Basalt: $($r.basaltTag)]" } else { '' })"
                if ($lbl.Text -ne $txt) { $lbl.Text = $txt }
                $wantFore = $(if ($isB) { $Col.amber } else { $Col.text })
                if ($lbl.ForeColor -ne $wantFore) { $lbl.ForeColor = $wantFore }
                $btn.Tag = @{ pid = [int]$r.pid; name = [string]$r.name; isBasalt = $isB; basaltTag = [string]$r.basaltTag }
            } catch { }
        } else {
            try {
                $p = New-GateProcessRow $r
                [void]$flow.Controls.Add($p)
                $map[$key] = @{ Panel = $p; Label = $p.RowLabel; Button = $p.RowButton }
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

function New-GateSectionLabel([string]$text, [double]$top) {
    # One section title label (MEMORY / GPU / DISK) - muted by default; the
    # refresh recolors it amber while its gate holds the load.
    $l = New-Object System.Windows.Forms.Label
    $l.AutoSize = $true
    $l.Font = New-Object System.Drawing.Font('Segoe UI', 9.75)
    $l.ForeColor = $Col.muted
    $l.Margin = New-Object System.Windows.Forms.Padding(0, $top, 0, 2)
    $l.Text = $text
    return $l
}

function Stop-GateProcess($tag, $owner) {
    # The End button: taskkill the row's process. Basalt's own processes confirm
    # first (taskkill /T takes the whole subtree - never accidentally kill the
    # engine you are waiting on). A permissions failure suggests Task Manager.
    # $tag is hung off the button (the closure trap: resolve through the sender).
    if (-not $tag) { return }
    $procId = [int]$tag.pid
    if ($tag.isBasalt) {
        $r = [System.Windows.Forms.MessageBox]::Show($owner,
            "End $($tag.name) (pid $procId)?`r`n`r`nIt is one of Basalt's own processes ($($tag.basaltTag)) - the server/launcher you may be waiting on. Ending it takes that part of the tree down.",
            'End Basalt process',
            [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
        if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    }
    $tkArgs = @('/PID', "$procId", '/F')
    if ($tag.isBasalt) { $tkArgs = @('/T', '/PID', "$procId", '/F') }
    $out = ''
    try { $out = ((& taskkill.exe @tkArgs 2>&1 | Out-String) -join ' ').Trim() } catch { $out = [string]$_.Exception.Message }
    try { CLog "gate window: end pid $procId ($($tag.name), basalt=$($tag.isBasalt)) -> exit $LASTEXITCODE $out" } catch { }
    if ($LASTEXITCODE -ne 0 -and $out -notmatch 'not found') {
        # already-gone processes are not an error worth a dialog; everything else
        # (access denied especially) points at Task Manager
        [void][System.Windows.Forms.MessageBox]::Show($owner,
            "Could not end $($tag.name) (pid $procId):`r`n$out`r`n`r`nIt may need administrator rights - open Task Manager and end it there.",
            'End process',
            [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning)
    }
    # refresh now so the user sees the effect (the timer would, within 4 s)
    try { if ($owner -and -not $owner.IsDisposed) { Update-GateWindowLive $owner } } catch { }
}

function Update-GateWindowLive($f) {
    # The window's refresh: measures the three resources + rebuilds the process
    # lists + repaints the gate header. Runs from the window's own timer (4 s)
    # and once at open; every section degrades to '-' on measurement failure.
    # The gate states ($script:gateState, projected by status.ps1) decide which
    # panel goes amber and what the header names.
    if (-not $f -or $f.IsDisposed) { return }
    $nums = Get-GateLiveNumbers
    $gs = $script:gateState
    $ramG = $null; $vramG = $null; $diskG = $null
    if ($gs) { $ramG = $gs.ram; $vramG = $gs.vram; $diskG = $gs.disk }

    # --- header: which gate(s) are holding the load right now ---
    $head = New-Object System.Collections.Generic.List[string]
    if ($ramG)  { $head.Add("HOLDING: memory gate - $($ramG.detail)") }
    if ($vramG) { $head.Add("HOLDING: GPU gate - $($vramG.detail)") }
    if ($diskG) { $head.Add("HOLDING: disk gate - $($diskG.detail)") }
    if ($head.Count -gt 0) {
        $f.GateHeadLine.Text = [string]::Join("`r`n", $head.ToArray())
        $f.GateHeadLine.ForeColor = $Col.amber
    } elseif ($gs) {
        $f.GateHeadLine.Text = 'No gate is holding the load right now - the panels below are live.'
        $f.GateHeadLine.ForeColor = $Col.green
    } else {
        $f.GateHeadLine.Text = "No gate information yet (waiting for the worker's first snapshot) - the panels below are live."
        $f.GateHeadLine.ForeColor = $Col.muted
    }

    # --- memory ---
    $ramNeed = 35.0   # mirrors run-basalt.ps1's $RamGateGiB (the launcher's own gate)
    if ($ramG -and $null -ne $ramG.neededAmount) { $ramNeed = [double]$ramG.neededAmount }
    $f.GateRamTitle.ForeColor = $(if ($ramG) { $Col.amber } else { $Col.muted })
    $f.GateRamLine.Text = $(if ($null -ne $nums.ramFreeGiB -and $null -ne $nums.ramTotalGiB) {
        ('free RAM {0:N1} of {1:N1} GiB - the launcher starts the model at >= {2:N0} GiB free' -f $nums.ramFreeGiB, $nums.ramTotalGiB, $ramNeed)
    } else { 'free RAM: unreadable' })
    $f.GateRamLine.ForeColor = $(if ($ramG) { $Col.amber } else { $Col.text })
    Fill-GateRowList $f.GateRamRows (@(Get-GateTopRamRows 10))

    # --- GPU / VRAM ---
    $vramNeed = [double]$script:GateVramFloorMiB
    $vramNeedNote = ' (floor)'
    if ($vramG -and $null -ne $vramG.neededAmount) { $vramNeed = [double]$vramG.neededAmount; $vramNeedNote = '' }
    $f.GateGpuTitle.ForeColor = $(if ($vramG) { $Col.amber } else { $Col.muted })
    $f.GateGpuLine.Text = $(if ($null -ne $nums.vramFreeMiB -and $null -ne $nums.vramTotalMiB) {
        ('VRAM free {0:N0} of {1:N0} MiB - a model load needs {2:N0} MiB{3}' -f $nums.vramFreeMiB, $nums.vramTotalMiB, $vramNeed, $vramNeedNote)
    } else { 'VRAM: unreadable (no GPU?)' })
    $f.GateGpuLine.ForeColor = $(if ($vramG) { $Col.amber } else { $Col.text })
    # Basalt's own GPU holders first (the user most wants to see/kill their own),
    # then the rest by dedicated VRAM, largest first; the note rides only when
    # some amounts are unreadable (the NVML fallback path).
    $gpuRows = @(Get-GateGpuRows 40)
    $sorted = @($gpuRows | Where-Object { $_.basaltTag }) +
              @($gpuRows | Where-Object { -not $_.basaltTag } |
                Sort-Object @{ Expression = { if ($null -ne $_.mib) { $_.mib } else { 0 } } } -Descending)
    $sorted = @($sorted | Select-Object -First 10)
    $anyNa = $false
    foreach ($r in $sorted) { if ($null -eq $r.mib) { $anyNa = $true; break } }
    $f.GateGpuNote.Visible = $anyNa
    Fill-GateRowList $f.GateGpuRows $sorted

    # --- disk ---
    $f.GateDiskTitle.ForeColor = $(if ($diskG) { $Col.amber } else { $Col.muted })
    $f.GateDiskLine.Text = $(if ($null -ne $nums.diskFreeGiB) {
        ('{0:N1} GiB free - the engine wants {1:N0} GiB headroom for logs, KV spill and caches; a server (re)start asks to proceed below it' -f $nums.diskFreeGiB, $script:DiskGuardMinGiB)
    } else { 'free disk: unreadable' })
    $f.GateDiskLine.ForeColor = $(if ($diskG) { $Col.amber } else { $Col.text })
}

function Show-GateWindow {
    param([switch]$autoOpen)
    # Re-entrancy guard: the gate announcement can fire while the window is
    # already open (tray-opened, a second gate episode) - re-activate, never
    # stack a second modal. ($autoOpen is call-site documentation; the behaviour
    # is identical - the tray item and the announcement open the SAME window.)
    if ($script:gateWin -and -not $script:gateWin.IsDisposed -and $script:gateWin.Visible) {
        try { $script:gateWin.BringToFront(); $script:gateWin.Activate() } catch { }
        return
    }
    $script:gateWin = $null
    try {
        $f = New-Object System.Windows.Forms.Form
        $f.Text = 'Memory and resource usage'
        Set-BasaltFormIcon $f
        $f.BackColor = $Col.bg
        $f.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
        $f.MaximizeBox = $false; $f.MinimizeBox = $false
        $f.ShowInTaskbar = $false
        $f.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
        $f.ClientSize = New-Object System.Drawing.Size(680, 738)

        $tbl = New-Object System.Windows.Forms.TableLayoutPanel
        $tbl.Dock = [System.Windows.Forms.DockStyle]::Fill
        $tbl.ColumnCount = 1
        # NB: [void] - ColumnStyleCollection.Add returns an Int32 index (IList
        # semantics) on this build; a bare call would emit "0" into the pipeline
        [void]$tbl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
        $tbl.Padding = New-Object System.Windows.Forms.Padding(12)

        # every label/line is hung off the form (Add-Member) - the refresh timer
        # and the row handlers resolve through $sender, never over locals
        $head = New-Object System.Windows.Forms.Label
        $head.AutoSize = $true; $head.MaximumSize = New-Object System.Drawing.Size(630, 0)
        $head.Font = New-Object System.Drawing.Font('Segoe UI', 9.75)
        $head.ForeColor = $Col.muted
        $head.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 8)

        $ramTitle  = New-GateSectionLabel 'MEMORY - top 10 by working set' 10
        $ramLine   = New-Object System.Windows.Forms.Label
        $ramLine.AutoSize = $true; $ramLine.MaximumSize = New-Object System.Drawing.Size(630, 0)
        $ramLine.Font = New-Object System.Drawing.Font('Consolas', 9)
        $ramLine.ForeColor = $Col.text
        $ramLine.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 4)
        $ramRows = New-Object System.Windows.Forms.FlowLayoutPanel
        $ramRows.FlowDirection = [System.Windows.Forms.FlowDirection]::TopDown
        $ramRows.WrapContents = $false
        $ramRows.AutoScroll = $true
        # AutoSize MUST be false: the default (true) collapses the flow panel to
        # ~200 px wide inside the table layout and scrolls the row lists sideways
        # - labels off-screen, only the End buttons visible (2026-12-19 bug).
        $ramRows.AutoSize = $false
        $ramRows.Height = 264
        $ramRows.Width = 656   # the table layout does NOT stretch children here;
                              # without an explicit width the flow stays 200 px and
                              # scrolls the row lists sideways (2026-12-19 bug)
        $ramRows.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 8)

        $gpuTitle  = New-GateSectionLabel 'GPU / VRAM - processes holding the card' 6
        $gpuLine   = New-Object System.Windows.Forms.Label
        $gpuLine.AutoSize = $true; $gpuLine.MaximumSize = New-Object System.Drawing.Size(630, 0)
        $gpuLine.Font = New-Object System.Drawing.Font('Consolas', 9)
        $gpuLine.ForeColor = $Col.text
        $gpuLine.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 2)
        $gpuNote   = New-Object System.Windows.Forms.Label
        $gpuNote.AutoSize = $true; $gpuNote.MaximumSize = New-Object System.Drawing.Size(630, 0)
        $gpuNote.Font = New-Object System.Drawing.Font('Segoe UI', 8.25)
        $gpuNote.ForeColor = $Col.muted
        $gpuNote.Text = 'amounts = dedicated GPU memory per process (Windows GPU counters - the source Task Manager reads); a row marked "amount n/a" is a process the counters do not report. Basalt''s own processes are listed first.'
        $gpuNote.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 4)
        $gpuRows = New-Object System.Windows.Forms.FlowLayoutPanel
        $gpuRows.FlowDirection = [System.Windows.Forms.FlowDirection]::TopDown
        $gpuRows.WrapContents = $false
        $gpuRows.AutoScroll = $true
        $gpuRows.AutoSize = $false
        $gpuRows.Height = 140
        $gpuRows.Width = 656
        $gpuRows.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 8)

        $diskTitle = New-GateSectionLabel 'DISK' 6
        $diskLine  = New-Object System.Windows.Forms.Label
        $diskLine.AutoSize = $true; $diskLine.MaximumSize = New-Object System.Drawing.Size(630, 0)
        $diskLine.Font = New-Object System.Drawing.Font('Consolas', 9)
        $diskLine.ForeColor = $Col.text
        $diskLine.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 10)

        $btns = New-Object System.Windows.Forms.FlowLayoutPanel
        $btns.FlowDirection = [System.Windows.Forms.FlowDirection]::LeftToRight
        $btns.AutoSize = $true
        $bTm = New-Object System.Windows.Forms.Button
        $bTm.Text = 'Open Task Manager'
        $bTm.Size = New-Object System.Drawing.Size(150, 28)
        $bTm.ForeColor = $Col.text
        $bTm.Add_Click({ try { Start-Process taskmgr.exe } catch { } })
        $bClose = New-Object System.Windows.Forms.Button
        $bClose.Text = 'Close'
        $bClose.Size = New-Object System.Drawing.Size(90, 28)
        $bClose.ForeColor = $Col.text
        $bClose.Margin = New-Object System.Windows.Forms.Padding(8, 0, 0, 0)
        $bClose.Add_Click({ param($s) $s.FindForm().Close() })
        [void]$btns.Controls.Add($bTm)
        [void]$btns.Controls.Add($bClose)

        # row styles: AutoSize for labels, Absolute for the two row containers
        for ($r = 0; $r -lt 11; $r++) {
            $style = if ($r -eq 3) { New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 264) }
                     elseif ($r -eq 7) { New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 140) }
                     else { New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize, 0) }
            $tbl.RowStyles.Add($style) | Out-Null
        }
        $tbl.Controls.Add($head, 0, 0)
        $tbl.Controls.Add($ramTitle, 0, 1)
        $tbl.Controls.Add($ramLine, 0, 2)
        $tbl.Controls.Add($ramRows, 0, 3)
        $tbl.Controls.Add($gpuTitle, 0, 4)
        $tbl.Controls.Add($gpuLine, 0, 5)
        $tbl.Controls.Add($gpuNote, 0, 6)
        $tbl.Controls.Add($gpuRows, 0, 7)
        $tbl.Controls.Add($diskTitle, 0, 8)
        $tbl.Controls.Add($diskLine, 0, 9)
        $tbl.Controls.Add($btns, 0, 10)
        $f.Controls.Add($tbl)

        # hang everything the refresh timer / handlers need off the form
        foreach ($pair in @(
            @('GateHeadLine', $head), @('GateRamTitle', $ramTitle), @('GateRamLine', $ramLine), @('GateRamRows', $ramRows),
            @('GateGpuTitle', $gpuTitle), @('GateGpuLine', $gpuLine), @('GateGpuNote', $gpuNote), @('GateGpuRows', $gpuRows),
            @('GateDiskTitle', $diskTitle), @('GateDiskLine', $diskLine))) {
            $f | Add-Member -NotePropertyName $pair[0] -NotePropertyValue $pair[1]
        }

        # the live refresh: 4 s while open (the window's own timer - the poll tick
        # stays I/O-free). The form rides the timer's Tag; the handler resolves
        # through the sender (the closure trap).
        $tmr = New-Object System.Windows.Forms.Timer
        $tmr.Interval = 4000
        $tmr.Tag = $f
        $tmr.Add_Tick({ param($snd) try { Update-GateWindowLive $snd.Tag } catch { } })
        $tmr.Start()
        $f | Add-Member -NotePropertyName GateTimer -NotePropertyValue $tmr
        $f.Add_FormClosed({ param($s)
            try { $s.GateTimer.Stop(); $s.GateTimer.Dispose() } catch { }
            $script:gateWin = $null
        })

        Update-GateWindowLive $f
        $script:gateWin = $f
        $f.Add_Shown({ $f.BringToFront(); $f.Activate() })
        # modal, like every other companion dialog (Show-KvWindow / Show-CompanionHealth):
        # the modal loop keeps pumping the poll timer, so snapshots still apply
        if ($script:dashboard) { [void]$f.ShowDialog($script:dashboard) } else { [void]$f.ShowDialog() }
    } catch { CLog "gate window failed: $($_.Exception.Message)" }
    finally {
        $script:gateWin = $null
        try { if ($f) { $f.Dispose() } } catch { }
    }
}