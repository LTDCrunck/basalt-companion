# basalt-companion module: the unified log & event viewer (quickwins W2 #16, 2026-12-28;
# AAA UX rebuild 2026-12-29)
# Show-EventViewer - ONE read-only window over events.jsonl (the structured event
# log both the UI process and the worker write).
#
# The 2026-12-29 rebuild replaces the single-line label rows with a real ANALYSIS
# surface (user request: "triple A and better, all fields enough space"):
#   - owner-drawn ListView grid with COLUMNS: time | source | class | event |
#     corr | detail (the detail column fills the remaining width), column-header
#     click sorts (default time-descending, click toggles), severity edge-bars +
#     event-cell colour (crit red / warn amber / ok green), striped rows;
#   - a resizable window with a SPLITTER between the grid and a LARGE detail
#     pane: word-wrapped pretty-printed JSON of the selected event plus a
#     human-readable header line (ts / source / class / event / corr);
#   - keyboard: arrows/Home/End/PgUp/PgDn navigate, Ctrl+C or double-click
#     copies the selected event's JSON;
#   - filters: source, class, a "within" time window (15m/1h/24h/7d), free-text
#     search over the raw lines and the corr-episode link;
#   - live refresh stays IN PLACE keyed by ts|seq|source (the gate-window
#     RowMap lesson) and now also RESTORES the list order (the old in-place fill
#     appended new events to the BOTTOM of a newest-first list - a real wart);
#     scroll position and selection survive the refresh.
# Filters: source (ui/worker), class chips (health/gate/alert/handoff/model/
# voice/gateway/cost/config/digest/notify/other), free-text search over the RAW
# lines and the corr-GUID filter (click the corr id in the detail pane -> only
# that episode; the handoff episodes share ONE corr GUID across processes).
#
# Rotation-tolerant: events.jsonl rotates at >5 MB to .1/.2/.3 (modules\events.ps1);
# the tail reader spans the rotations oldest->newest so the viewer never loses
# history at a rotation boundary, and tolerates the two writers' interleaved
# appends + corrupt lines (skipped, never fatal).
#
# House pattern (gate-window.ps1): FixedDialog->Sizable + re-entrancy guard + the
# 4 s refresh ONLY while open (window-owned I/O - the 2 s poll tick stays I/O-free).
# Zero load-time side effects beyond the one mirrored constant; functions only.
# Dot-sourced by the entry script (after events.ps1, before tray.ps1). Never run
# standalone. Read-only: the viewer writes no events.
$script:EventViewerMaxRows = 2000   # mirrored constant (the gate-window precedent)

# ---------- data layer (pure - the harness pins these headless) ----------

function Get-EventClass([string]$event) {
    # Map an event name to its class chip. Prefix-based (the event taxonomy is
    # free-form JSONL - the map degrades to 'other' for anything unlisted).
    # Memoised: the regex ladder ran per row per refresh tick per paint.
    $e = [string]$event
    if (-not $script:EvClassCache) { $script:EvClassCache = @{} }
    $hit = $script:EvClassCache[$e]
    if ($null -ne $hit) { return $hit }
    $r = 'other'
    if ($e -match '^(health[.]|health$)') { $r = 'health' }
    elseif ($e -match '^gate[.]')   { $r = 'gate' }
    elseif ($e -match '^alert[.]')  { $r = 'alert' }
    elseif ($e -match '^handoff[.]') { $r = 'handoff' }
    elseif ($e -match '^model[.]')  { $r = 'model' }
    elseif ($e -match '^voice[.]')  { $r = 'voice' }
    elseif ($e -match '^(gateway[.]|token[.]|tailnet[.])') { $r = 'gateway' }
    elseif ($e -match '^cost[.]')   { $r = 'cost' }
    elseif ($e -match '^config[.]') { $r = 'config' }
    elseif ($e -match '^digest[.]') { $r = 'digest' }
    elseif ($e -match '^notify[.]') { $r = 'notify' }
    $script:EvClassCache[$e] = $r
    return $r
}

function Get-EventClasses {
    # The chip list (the window's class filter + the harness contract).
    return @('health', 'gate', 'alert', 'handoff', 'model', 'voice', 'gateway', 'cost', 'config', 'digest', 'notify', 'other')
}

function Get-EventDetailOneline($obj) {
    # The row's detail phrase: 'k=v' pairs joined, truncated (~90 chars).
    # $obj is the parsed event's detail (PSCustomObject or $null) - never throws.
    if (-not $obj) { return '' }
    # memoised on the detail object: the property-enumeration + join ran per
    # row per refresh tick per paint (the 2000-row stress probe: 729 ms/tick)
    try {
        if ($obj.PSObject.Properties['__oneline']) { return [string]$obj.__oneline }
    } catch { }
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
        try { $obj | Add-Member -NotePropertyName '__oneline' -NotePropertyValue $txt } catch { }
        return $txt
    } catch { return '' }
}

function Get-EventRowText($row) {
    # The legacy one-line label form ('ts | source | event | detail-oneline') -
    # kept as the harness-pinned summary shape; the window renders COLUMNS now.
    if (-not $row) { return '' }
    $d = Get-EventDetailOneline $row.detailObj
    $txt = "$($row.ts) | $($row.source) | $($row.event)"
    if ($d) { $txt += " | $d" }
    if ($row.corr) { $txt += " | corr $($row.corr.Substring(0, [Math]::Min(8, $row.corr.Length)))" }
    return $txt
}

function Get-EventRowCells($row) {
    # The grid cells in column order: time, source, class, event, corr, detail.
    # Pure - the harness pins it. Corr is shown truncated (the full GUID lives
    # in the detail pane); the detail column gets the oneline phrase.
    if (-not $row) { return @('', '', '', '', '', '') }
    try {
        if ($row.PSObject.Properties['__cells']) { return [string[]]$row.__cells }
    } catch { }
    $corr = [string]$row.corr
    if ($corr.Length -gt 8) { $corr = $corr.Substring(0, 8) + '...' }
    $cells = @([string]$row.ts, [string]$row.source, (Get-EventClass $row.event),
               [string]$row.event, $corr, (Get-EventDetailOneline $row.detailObj))
    try { $row | Add-Member -NotePropertyName '__cells' -NotePropertyValue ([string[]]$cells) } catch { }
    return $cells
}

function Get-EventSeverity($row) {
    # 'crit' | 'warn' | 'ok' | '' - the row's edge-bar / event-colour signal.
    # Pure and intentionally small: only events whose outcome a user should SEE
    # at a glance are mapped; everything else stays neutral.
    if (-not $row) { return '' }
    try {
        if ($row.PSObject.Properties['__sev']) { return [string]$row.__sev }
    } catch { }
    $e = [string]$row.event
    $to = ''; $ok = $null; $hasOk = $false
    $d = $row.detailObj
    if ($d) {
        try {
            if ($d.PSObject.Properties['to']) { $to = [string]$d.to }
            if ($d.PSObject.Properties['ok']) { $hasOk = $true; $ok = $d.ok }
        } catch { }
    }
    $r = ''
    if ($e -match '^alert[.]')        { $r = 'crit' }
    elseif ($e -match '^gateway[.]down$') { $r = 'crit' }
    elseif ($e -match '^health[.]transition$') {
        if ($to -eq 'red') { $r = 'crit' }
        elseif ($to -eq 'yellow') { $r = 'warn' }
        elseif ($to -eq 'green') { $r = 'ok' }
    }
    elseif ($e -match '^handoff[.]result$') {
        if ($hasOk) { if ($ok -eq $true) { $r = 'ok' } elseif ($ok -eq $false) { $r = 'crit' } }
    }
    elseif ($e -match '^gate[.]hold$')     { $r = 'warn' }
    elseif ($e -match '^health[.]burst$')  { $r = 'warn' }
    elseif ($e -match '^config[.]reject$') { $r = 'warn' }
    elseif ($e -match '^voice[.]down$')    { $r = 'warn' }
    elseif ($e -match '^voice[.]up$')      { $r = 'ok' }
    try { $row | Add-Member -NotePropertyName '__sev' -NotePropertyValue $r } catch { }
    return $r
}

function Get-EventSortKey($row, [string]$col) {
    # The sort key for one column (pure; the harness pins it).
    switch ([string]$col) {
        'source' { return [string]$row.source }
        'class'  { return (Get-EventClass $row.event) }
        'event'  { return [string]$row.event }
        'detail' { return (Get-EventDetailOneline $row.detailObj) }
        'corr'   { return [string]$row.corr }
        default  { return [string]$row.ts }
    }
}

function Sort-EventRows($rows, [string]$col, [bool]$descending) {
    # Deterministic sort: primary key + the ts string as the tie-breaker (the
    # reversed list keeps both directions stable). Returns an ARRAY (comma
    # operator - the 1-element unroll trap, AGENTS.md Pitfalls).
    $arr = @($rows)
    if ($arr.Count -lt 2) { return $arr }
    $dec = New-Object System.Collections.Generic.List[object]
    foreach ($r in $arr) {
        $dec.Add([PSCustomObject]@{ r = $r; k = (Get-EventSortKey $r $col); t = [string]$r.ts })
    }
    $sorted = @($dec | Sort-Object -Property @{ Expression = 'k' }, @{ Expression = 't' })
    if ($descending) {
        $rev = New-Object System.Collections.Generic.List[object]
        for ($i = $sorted.Count - 1; $i -ge 0; $i--) { $rev.Add($sorted[$i]) }
        $sorted = $rev.ToArray()
    }
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($x in $sorted) { $out.Add($x.r) }
    # NO comma operator: the pipeline unrolls and the consumers re-wrap with @()
    # (the house array contract - the comma here double-wrapped and made every
    # caller see ONE element: the inner array)
    return $out.ToArray()
}

function Test-EventRowSince($row, $now, [double]$hours) {
    # The "within" time-window filter (pure; $now injected for the harness).
    # An unparseable ts row is KEPT (a window filter never hides unreadable rows).
    if (-not $hours -or $hours -le 0) { return $true }
    $dt = [datetime]::MinValue
    $ok = [datetime]::TryParseExact([string]$row.ts, 'yyyy-MM-dd HH:mm:ss',
        [System.Globalization.CultureInfo]::InvariantCulture,
        [System.Globalization.DateTimeStyles]::NoCurrentDateDefault, [ref]$dt)
    if (-not $ok) { return $true }
    return ($dt -ge $now.AddHours(-$hours))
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
    # newest-first, DEDUPED and capped at $maxLines rows. The live file carries
    # a few double-appended lines (same ts|seq|source twice - two writers in the
    # same second), and duplicate keys made the reorder index math run ahead of
    # the list ('Insert index (n) must be <= n-1', the 2026-12-29 live error).
    # Scanning newest-first keeps the NEWEST copy of a duplicated key.
    $seen = New-Object System.Collections.Generic.HashSet[string]
    $out = New-Object System.Collections.Generic.List[object]
    for ($i = $rows.Count - 1; $i -ge 0; $i--) {
        $k = [string]$rows[$i].key
        if (-not $seen.Add($k)) { continue }
        $out.Add($rows[$i])
        if ($out.Count -ge $maxLines) { break }
    }
    return $out.ToArray()
}

function Get-EventTailCached([string]$path, [int]$maxLines) {
    # The refresh-tick cache. A full re-read + ConvertFrom-Json per line every
    # 4 s cost ~1.2 s on a 2000-row file (the 2026-12-29 stress probe) and the
    # UI thread eats it, so:
    #   - unchanged file (path + length + mtime + cap) -> cached rows for free;
    #   - same file GREW on a clean line boundary -> parse ONLY the appended
    #     bytes, prepend them (newest-first) and re-cap (incremental tail);
    #   - anything else (truncation, rotation, a dirty line boundary) -> full
    #     re-read. The incremental path never advances past the last complete
    #     line, so a partial line mid-write is re-read next tick, never lost.
    $len = -1; $mt = [datetime]::MinValue
    try {
        $fi = Get-Item $path -ErrorAction Stop
        $len = $fi.Length; $mt = $fi.LastWriteTimeUtc
    } catch { }
    $c = $script:EvTailCache
    if ($c -and ($c.path -eq $path) -and ($c.len -eq $len) -and ($c.mtime -eq $mt) -and ($c.max -eq $maxLines)) {
        return $c.rows.ToArray()
    }
    if ($c -and ($c.path -eq $path) -and ($c.max -eq $maxLines) -and ($len -gt $c.len) -and ($c.len -gt 0)) {
        try {
            $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::Open,
                [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            try {
                [void]$fs.Seek($c.len, [System.IO.SeekOrigin]::Begin)
                $segLen = [int]($len - $c.len)
                $buf = New-Object byte[] $segLen
                $read = 0
                while ($read -lt $segLen) {
                    $n = $fs.Read($buf, $read, $segLen - $read)
                    if ($n -le 0) { break }
                    $read += $n
                }
            } finally { $fs.Dispose() }
            $seg = [System.Text.Encoding]::UTF8.GetString($buf, 0, $read)
            # NO seg[0] check: the cache.len invariant is "sits at the start of
            # a line" (set by the full-read branch below), so the segment ALWAYS
            # begins at a line boundary. The old 'seg[0] -ne newline' test was
            # backwards and made every append fall back to a full re-parse.
            $lastNl = $seg.LastIndexOf("`n")
            $keepBytes = if ($lastNl -ge 0) { $lastNl + 1 } else { 0 }
            $segKeep = $seg.Substring(0, $keepBytes)
            # O(new rows), not O(all rows): the cache keeps a LIVE newest-first
            # list + the key set, so an append prepends its parsed rows and
            # trims the tail - no combined rebuild, no full dedupe pass, no
            # Select-Object (those cost ~130 ms on 2000 rows per tick).
            $rowsList = $c.rows
            $keyset = $c.keyset
            $newLines = $segKeep -split "`n"
            for ($i = $newLines.Count - 1; $i -ge 0; $i--) {
                $ln = $newLines[$i]
                if (-not $ln.Trim()) { continue }
                try {
                    $obj = $ln | ConvertFrom-Json -ErrorAction Stop
                    if (-not $obj -or -not $obj.PSObject.Properties['ts']) { continue }
                    $corr = ''; try { if ($obj.PSObject.Properties['corr']) { $corr = [string]$obj.corr } } catch { }
                    $detailObj = $null; try { if ($obj.PSObject.Properties['detail']) { $detailObj = $obj.detail } } catch { }
                    $ts = [string]$obj.ts; $seq = [string]$obj.seq
                    $src = [string]$obj.source; $ev = [string]$obj.event
                    $key = "$ts|$seq|$src"
                    if (-not $keyset.Add($key)) { continue }   # double-appended line
                    $rowsList.Insert(0, [PSCustomObject]@{
                        ts = $ts; seq = $seq; pid = [string]$obj.pid; source = $src; event = $ev
                        corr = $corr; detailObj = $detailObj; raw = $ln; key = $key
                    })
                    $added++
                } catch { }
            }
            while ($rowsList.Count -gt $maxLines) {
                $tail = $rowsList[$rowsList.Count - 1]
                $rowsList.RemoveAt($rowsList.Count - 1)
                [void]$keyset.Remove([string]$tail.key)
            }
            $script:EvTailCache = @{
                path = $path; len = ($c.len + $keepBytes); mtime = $mt
                max = $maxLines; rows = $rowsList; keyset = $keyset
            }
            return $rowsList.ToArray()
        } catch { }   # any incremental surprise degrades to the full re-read
    }
    $rows = @(Get-EventLogTail $path $maxLines)
    # The line-start invariant: cache.len may only point at a line boundary, so
    # the next incremental read never starts mid-line. A file that currently
    # ends mid-line gets the -1 sentinel (incremental declines; full re-reads
    # continue until the writer completes the line).
    $cacheLen = $len
    try {
        if ($len -gt 0) {
            $fs2 = [System.IO.File]::Open($path, [System.IO.FileMode]::Open,
                [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            try {
                [void]$fs2.Seek(-1, [System.IO.SeekOrigin]::End)
                $cacheLen = $(if ($fs2.ReadByte() -eq 10) { $len } else { -1 })
            } finally { $fs2.Dispose() }
        }
    } catch { $cacheLen = $len }
    # The cache holds a LIVE newest-first list + the key set so appends are
    # O(new rows) (see the incremental branch above).
    $rowsList = New-Object System.Collections.Generic.List[object]
    $keyset = New-Object System.Collections.Generic.HashSet[string]
    foreach ($r in $rows) { $rowsList.Add($r); [void]$keyset.Add([string]$r.key) }
    $script:EvTailCache = @{
        path = $path; len = $cacheLen; mtime = $mt; max = $maxLines
        rows = $rowsList; keyset = $keyset
    }
    return $rows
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

# ---------- draw cache (lazy: zero load-time side effects) ----------

function Init-EventDrawCache {
    # The owner-draw resources, created ONCE per process and NEVER disposed at
    # the call sites (the palette-cached brush lesson, AGENTS.md Pitfalls).
    if ($script:EvDraw) { return $script:EvDraw }
    $script:EvDraw = @{
        Font     = New-Object System.Drawing.Font('Consolas', 9)
        Fmt      = New-Object System.Drawing.StringFormat
        Bg       = New-Object System.Drawing.SolidBrush($Col.panel)
        BgAlt    = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(36, 39, 54))
        BgSel    = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(78, 66, 40))
        BgHead   = New-Object System.Drawing.SolidBrush($Col.bg)
        PenHead  = New-Object System.Drawing.Pen($Col.panelBorder)
        FgText   = New-Object System.Drawing.SolidBrush($Col.text)
        FgMuted  = New-Object System.Drawing.SolidBrush($Col.muted)
        FgRed    = New-Object System.Drawing.SolidBrush($Col.red)
        FgAmber  = New-Object System.Drawing.SolidBrush($Col.amber)
        FgGreen  = New-Object System.Drawing.SolidBrush($Col.green)
        FgHead   = New-Object System.Drawing.SolidBrush($Col.muted)
        BRed     = New-Object System.Drawing.SolidBrush($Col.red)
        BAmber   = New-Object System.Drawing.SolidBrush($Col.amber)
        BGreen   = New-Object System.Drawing.SolidBrush($Col.green)
    }
    $script:EvDraw.Fmt.Trimming = [System.Drawing.StringTrimming]::None
    $script:EvDraw.Fmt.FormatFlags = [System.Drawing.StringFormatFlags]::NoWrap
    $script:EvDraw.Fmt.Alignment = [System.Drawing.StringAlignment]::Near
    return $script:EvDraw
}

function Get-EventSeverityBrush([string]$sev) {
    $d = Init-EventDrawCache
    switch ($sev) {
        'crit' { return $d.BRed }
        'warn' { return $d.BAmber }
        'ok'   { return $d.BGreen }
        default { return $null }
    }
}

function Get-EventSeverityFore([string]$sev) {
    $d = Init-EventDrawCache
    switch ($sev) {
        'crit' { return $d.FgRed }
        'warn' { return $d.FgAmber }
        'ok'   { return $d.FgGreen }
        default { return $d.FgText }
    }
}

# ---------- window layer ----------

function Send-EventLvmScroll($lv, [int]$dy) {
    # Lazy W32: relative LVM_SCROLL - the scroll-restore primitive, because
    # ListView.TopItemIndex is GET-ONLY on this .NET build (the 2026-12-29
    # probe) and setting it throws 'cannot be found ... can be set'.
    if (-not $script:EvW32Ready) {
        Add-Type -Namespace BasaltCompanion -Name EvW32 -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("user32.dll")]
public static extern IntPtr SendMessage(IntPtr hWnd, int msg, IntPtr wParam, IntPtr lParam);
'@
        $script:EvW32Ready = $true
    }
    return [BasaltCompanion.EvW32]::SendMessage($lv.Handle, 0x1019, [IntPtr]::Zero, [IntPtr]$dy)
}

function Fill-EventRowList($lv, $rows) {
    # Update the grid IN PLACE, keyed by ts|seq|source (the Fill-GateRowList
    # pattern - the 2026-12-21 scroll-jump lesson: surviving rows keep their
    # ListViewItem instance, new keys append, dead keys are removed). The 2026-12-29
    # rebuild additionally RESTORES the newest-first order after the fact by
    # moving items with the Index property (the old flow-panel fill appended new
    # events to the BOTTOM of a newest-first list - a real ordering wart), and
    # preserves the scroll position by key.
    $lv.SuspendLayout()
    if (-not $lv.PSObject.Properties['RowMap']) {
        $lv | Add-Member -NotePropertyName RowMap -NotePropertyValue @{}
    }
    $map = $lv.RowMap
    $keep = @{}
    $wantOrder = New-Object System.Collections.Generic.List[string]
    $lv.BeginUpdate()
    try {
        foreach ($r in @($rows)) {
            $key = [string]$r.key
            $keep[$key] = $true
            $wantOrder.Add($key)
            $cells = @(Get-EventRowCells $r)
            if ($map.ContainsKey($key)) {
                $item = $map[$key].Item
                # REFERENCE-EQUALITY SKIP: the tail cache hands back the SAME
                # row objects on unchanged ticks, and the cells memo hangs off
                # the row - so an identical instance needs zero cell work (the
                # 2000-row stress probe: the comparison loop was ~800 ms/tick).
                if (-not ($item.Tag -eq $r)) {
                    for ($i = 0; $i -lt 6; $i++) {
                        if ($item.SubItems[$i].Text -cne $cells[$i]) { $item.SubItems[$i].Text = $cells[$i] }
                    }
                    $item.Tag = $r
                }
            } else {
                # NB: a fresh ListViewItem ALWAYS carries one subitem (the text
                # column) - the first cell goes into it and the other five are
                # added, else every column shifts by one (2026-12-29 probe)
                $item = New-Object System.Windows.Forms.ListViewItem
                $item.SubItems[0].Text = $cells[0]
                for ($i = 1; $i -lt 6; $i++) { [void]$item.SubItems.Add($cells[$i]) }
                $item.Tag = $r
                [void]$lv.Items.Add($item)
                $map[$key] = @{ Item = $item }
            }
        }
        foreach ($key in @($map.Keys)) {
            if (-not $keep.ContainsKey($key)) {
                try { $map[$key].Item.Remove() } catch { }
                $map.Remove($key)
            }
        }
        # order restore: only when the sequence actually differs (the steady
        # state must not churn 2000 Index assignments every 4 s)
        $cur = New-Object System.Collections.Generic.List[string]
        foreach ($it in @($lv.Items)) { $cur.Add([string]$it.Tag.key) }
        $same = ($cur.Count -eq $wantOrder.Count)
        if ($same) { for ($i = 0; $i -lt $cur.Count; $i++) { if ($cur[$i] -cne $wantOrder[$i]) { $same = $false; break } } }
        if (-not $same) {
            # MOVE THE MISPLACED ITEMS ONLY: the common case (a new event
            # lands on top of a newest-first list) needs ONE move, not a
            # rebuild - the 2000-row stress probe showed a full detach/re-add
            # tick costing ~1.6 s. Guarded against every state the probes
            # exposed on this build: an item that is not in the list yet is
            # added ONLY while unparented ('more than one place' trap), and a
            # move removes before inserting so the index math can never run
            # out of range. Same ListViewItem instances throughout (the
            # in-place identity lesson); the scroll is restored by key in
            # Update-EventViewerLive right after.
            $idx = 0
            foreach ($key in $wantOrder) {
                $ent = $null
                if ($map.ContainsKey($key)) { $ent = $map[$key] }
                if (-not $ent -or -not $ent.Item) { continue }
                $it = $ent.Item
                if ($it.Index -lt 0) {
                    # not in the list yet (created this tick or re-attached):
                    # append it, then the move below seats it at $idx
                    if (-not $it.Parent) { [void]$lv.Items.Add($it) }
                }
                if ($it.Index -ne $idx) {
                    $lv.Items.RemoveAt($it.Index)
                    # belt-and-braces: after the remove the list can be one
                    # shorter than $idx (any duplicate key left in the feed) -
                    # append instead of inserting out of range
                    if ($idx -le $lv.Items.Count) { $lv.Items.Insert($idx, $it) } else { [void]$lv.Items.Add($it) }
                }
                $idx++
            }
            # keys the list still carries but the filter dropped
            foreach ($it in @($lv.Items)) {
                if (-not $keep.ContainsKey([string]$it.Tag.key)) {
                    try { $it.Remove() } catch { }
                }
            }
        }
    } finally {
        $lv.EndUpdate()
        $lv.ResumeLayout()
    }
}

function Fill-EventDetailPane($f, $row) {
    # Fill the detail pane (header line + pretty JSON + the corr link) for the
    # selected row. Shared by the user-selection path and the refresh path so
    # both render identically. Never throws.
    if (-not $f -or $f.IsDisposed -or -not $row) { return }
    try {
        $txt = Get-EventPrettyJson $row
        $f.EvDetail.Text = $txt
        $f.EvCopy.Enabled = ($txt.Length -gt 0)
        $hdr = "$($row.ts)  ·  $($row.source)  ·  $(Get-EventClass $row.event)  ·  $($row.event)"
        if ($row.corr) { $hdr += "  ·  corr $($row.corr)" }
        $f.EvDetailHeader.Text = $hdr
        $f.EvDetailHeader.ForeColor = $Col.text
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

function Select-EventRow($f, $row) {
    # Row selection: mark the ListViewItem selected (the grid repaints the
    # selection itself) + fill the detail pane. $row is the row object hung off
    # the item's Tag (the closure trap: resolve through the sender's Tag, never
    # a local). NO scroll forcing here - the refresh path restores the scroll
    # position after re-selecting, so the view never jumps under the user.
    if (-not $f -or $f.IsDisposed -or -not $row) { return }
    $f.EvSelected = $row
    $lv = $f.EvRows
    try {
        $key = [string]$row.key
        if ($lv.RowMap.ContainsKey($key)) {
            $item = $lv.RowMap[$key].Item
            if (-not $item.Selected) {
                $lv.EvSuppress = $true
                try { $item.Selected = $true } finally { $lv.EvSuppress = $false }
            }
        }
    } catch { }
    Fill-EventDetailPane $f $row
}

function Sync-EventDetailSelection($f) {
    # The SelectedIndexChanged bridge: while Fill/refresh suppresses it, do
    # nothing; otherwise the user's click/keyboard selection drives the pane.
    if (-not $f -or $f.IsDisposed) { return }
    try {
        $lv = $f.EvRows
        if ($lv.EvSuppress) { return }
        $sel = $null
        foreach ($it in @($lv.SelectedItems)) { $sel = $it.Tag; break }
        if ($sel) { Select-EventRow $f $sel }
    } catch { }
}

function Update-EventViewerLive($f) {
    # The window's refresh: re-read the tail (window-owned I/O), apply the
    # filters, fill the grid IN PLACE, update the count + the detail pane.
    # Runs from the window's own 4 s timer and on every filter change.
    if (-not $f -or $f.IsDisposed) { return }
    try {
        # the combo value 'all' means NO filter (Test-EventRowMatch treats '' as
        # pass-everything); the class list likewise; 'within' maps to hours.
        $source = ''; try { $source = [string]$f.EvSource.SelectedItem } catch { }
        if ($source -eq 'all') { $source = '' }
        $class = ''; try { $class = [string]$f.EvClass.SelectedItem } catch { }
        if ($class -eq 'all') { $class = '' }
        $sinceLabel = ''; try { $sinceLabel = [string]$f.EvSince.SelectedItem } catch { }
        $sinceHours = 0.0
        switch ($sinceLabel) {
            '15 minutes' { $sinceHours = 0.25 }
            '1 hour'     { $sinceHours = 1 }
            '24 hours'   { $sinceHours = 24 }
            '7 days'     { $sinceHours = 168 }
        }
        $search = ''; try { $search = ([string]$f.EvSearch.Text).Trim() } catch { }
        $corr = [string]$f.EvCorr
        $path = Join-Path $Dir 'events.jsonl'
        $sig = "$source|$class|$sinceLabel|$search|$corr|$($f.EvSortCol)|$($f.EvSortDesc)"
        # EARLY SKIP: an unchanged file AND unchanged filters/sort AND a grid
        # that already reflects them make the whole tick cost nothing - the idle
        # case (no new event) must not re-walk 2000 rows every 4 s.
        $fileUnchanged = $false
        try {
            $fi2 = Get-Item $path -ErrorAction Stop
            $fileUnchanged = ($script:EvTailCache -and ($script:EvTailCache.path -eq $path) -and
                ($script:EvTailCache.len -eq $fi2.Length) -and ($script:EvTailCache.mtime -eq $fi2.LastWriteTimeUtc) -and
                ($script:EvTailCache.max -eq $script:EventViewerMaxRows))
        } catch { }
        if ($fileUnchanged -and ($f.EvSig -eq $sig) -and ($f.EvRows.Items.Count -gt 0)) { return }
        $all = @(Get-EventTailCached $path $script:EventViewerMaxRows)
        $now = Get-Date
        $kept = New-Object System.Collections.Generic.List[object]
        foreach ($r in $all) {
            if (-not (Test-EventRowMatch $r $source $class $search $corr)) { continue }
            if (-not (Test-EventRowSince $r $now $sinceHours)) { continue }
            $kept.Add($r)
        }
        # sort: the default view (time descending) IS the read order already -
        # Get-EventLogTail and the incremental path return newest-first - so the
        # ~90 ms Sort-Object pass is skipped for it (2026-12-29 perf probe)
        if ([string]$f.EvSortCol -eq 'time' -and [bool]$f.EvSortDesc) {
            # NB: .ToArray(), NOT @($kept) - a bare List<T> through @() is the
            # documented binder trap (AGENTS.md Pitfalls: 'Argument types do
            # not match' on pwsh 7.6/.NET 10)
            $keptArr = $kept.ToArray()
        } else {
            $keptArr = @(Sort-EventRows $kept.ToArray() ([string]$f.EvSortCol) ([bool]$f.EvSortDesc))
        }
        # preserve scroll + selection across the in-place refresh: re-select
        # FIRST, then restore the saved scroll position last (Select-EventRow
        # no longer forces a scroll, so the view never jumps under the user)
        $lv = $f.EvRows
        $topKey = ''
        try { if ($lv.TopItemIndex -ge 0 -and $lv.TopItemIndex -lt $lv.Items.Count) { $topKey = [string]$lv.Items[$lv.TopItemIndex].Tag.key } } catch { }
        $lv.EvSuppress = $true
        try {
            Fill-EventRowList $lv $keptArr
            $sel = $f.EvSelected
            if ($sel) {
                $match = $null
                foreach ($r in $keptArr) { if ([string]$r.key -eq [string]$sel.key) { $match = $r; break } }
                if ($match -and $lv.RowMap.ContainsKey([string]$match.key)) {
                    $lv.RowMap[[string]$match.key].Item.Selected = $true
                    Fill-EventDetailPane $f $match
                } else {
                    $f.EvSelected = $null
                    $f.EvDetail.Text = ''
                    $f.EvDetailHeader.Text = '(the selected event left the current filter - select another row)'
                    $f.EvDetailHeader.ForeColor = $Col.muted
                    $f.EvCorrLink.Visible = $false
                }
            } else {
                $f.EvDetailHeader.Text = '(select an event row to inspect its full record)'
                $f.EvDetailHeader.ForeColor = $Col.muted
                $f.EvDetail.Text = ''
            }
            if ($topKey -and $lv.RowMap.ContainsKey($topKey)) {
                try {
                    # restore the scroll by key with a relative LVM_SCROLL
                    # (dy = wanted top index minus the current one); its own
                    # try/catch so a scroll quirk never spoils the refresh
                    $wantIdx = $lv.RowMap[$topKey].Item.Index
                    $curTop = 0
                    try { if ($lv.TopItem) { $curTop = $lv.Items.IndexOf($lv.TopItem) } } catch { }
                    if ($curTop -lt 0) { $curTop = 0 }
                    $dy = $wantIdx - $curTop
                    if ($dy -ne 0) { [void](Send-EventLvmScroll $lv $dy) }
                } catch { }
            }
        } finally { $lv.EvSuppress = $false }
        $f.EvCount.Text = "$($keptArr.Count) of $($all.Count) events$(if ($corr) { " (corr episode)" })$(if ($sinceHours -gt 0) { " (within $sinceLabel)" })"
        $f.EvCorrClear.Visible = [bool]$corr
        $f.EvSig = $sig
    } catch { try { $f.EvCount.Text = "refresh failed: $($_.Exception.Message)" } catch { } }
}

function Copy-EventTextToClipboard($f, [string]$text, [string]$what) {
    try {
        [System.Windows.Forms.Clipboard]::SetText($text)
        try { Toast 'Viewer' "$what copied to the clipboard." 'Info' } catch { }
    } catch { }
}

function Show-EventViewer {
    # The tray's "View event log..." window. Re-entrancy guard (the gate-window
    # pattern): re-activate, never stack a second modal.
    if ($script:eventViewerWin -and -not $script:eventViewerWin.IsDisposed -and $script:eventViewerWin.Visible) {
        try { $script:eventViewerWin.BringToFront(); $script:eventViewerWin.Activate() } catch { }
        return
    }
    $script:eventViewerWin = $null
    $f = $null
    try {
        [void](Init-EventDrawCache)
        $f = New-Object System.Windows.Forms.Form
        $f.Text = 'Event log - events.jsonl (read-only)'
        Set-BasaltFormIcon $f
        $f.BackColor = $Col.bg
        $f.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::Sizable
        $f.MaximizeBox = $true; $f.MinimizeBox = $true
        $f.ShowInTaskbar = $false
        $f.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
        $f.MinimumSize = New-Object System.Drawing.Size(940, 620)
        $f.ClientSize = New-Object System.Drawing.Size(1280, 860)
        $f.Font = New-Object System.Drawing.Font('Segoe UI', 9)

        $tbl = New-Object System.Windows.Forms.TableLayoutPanel
        $tbl.Dock = [System.Windows.Forms.DockStyle]::Fill
        $tbl.ColumnCount = 1
        # NB: [void] - ColumnStyleCollection.Add returns an Int32 index on this build
        [void]$tbl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))

        # --- filter bar ---
        $bar = New-Object System.Windows.Forms.FlowLayoutPanel
        $bar.FlowDirection = [System.Windows.Forms.FlowDirection]::LeftToRight
        $bar.AutoSize = $true
        $bar.WrapContents = $false
        $bar.Padding = New-Object System.Windows.Forms.Padding(0, 8, 0, 6)

        $lblSrc = New-Object System.Windows.Forms.Label
        $lblSrc.AutoSize = $true; $lblSrc.Text = 'source:'
        $lblSrc.ForeColor = $Col.muted
        $lblSrc.Margin = New-Object System.Windows.Forms.Padding(0, 6, 4, 0)
        $cbSrc = New-Object System.Windows.Forms.ComboBox
        $cbSrc.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
        $cbSrc.Width = 96
        foreach ($s in @('all', 'ui', 'worker')) { [void]$cbSrc.Items.Add($s) }
        $cbSrc.SelectedIndex = 0
        $cbSrc.Add_SelectedIndexChanged({ param($s) try { Update-EventViewerLive $s.FindForm() } catch { } })

        $lblCls = New-Object System.Windows.Forms.Label
        $lblCls.AutoSize = $true; $lblCls.Text = 'class:'
        $lblCls.ForeColor = $Col.muted
        $lblCls.Margin = New-Object System.Windows.Forms.Padding(10, 6, 4, 0)
        $cbCls = New-Object System.Windows.Forms.ComboBox
        $cbCls.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
        $cbCls.Width = 108
        [void]$cbCls.Items.Add('all')
        foreach ($c in @(Get-EventClasses)) { [void]$cbCls.Items.Add($c) }
        $cbCls.SelectedIndex = 0
        $cbCls.Add_SelectedIndexChanged({ param($s) try { Update-EventViewerLive $s.FindForm() } catch { } })

        $lblSince = New-Object System.Windows.Forms.Label
        $lblSince.AutoSize = $true; $lblSince.Text = 'within:'
        $lblSince.ForeColor = $Col.muted
        $lblSince.Margin = New-Object System.Windows.Forms.Padding(10, 6, 4, 0)
        $cbSince = New-Object System.Windows.Forms.ComboBox
        $cbSince.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
        $cbSince.Width = 108
        foreach ($s in @('all', '15 minutes', '1 hour', '24 hours', '7 days')) { [void]$cbSince.Items.Add($s) }
        $cbSince.SelectedIndex = 0
        $cbSince.Add_SelectedIndexChanged({ param($s) try { Update-EventViewerLive $s.FindForm() } catch { } })

        $lblSearch = New-Object System.Windows.Forms.Label
        $lblSearch.AutoSize = $true; $lblSearch.Text = 'search:'
        $lblSearch.ForeColor = $Col.muted
        $lblSearch.Margin = New-Object System.Windows.Forms.Padding(10, 6, 4, 0)
        $txtSearch = New-Object System.Windows.Forms.TextBox
        $txtSearch.Width = 240
        $txtSearch.BackColor = $Col.panel; $txtSearch.ForeColor = $Col.text
        $txtSearch.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
        $txtSearch.Add_TextChanged({ param($s) try { Update-EventViewerLive $s.FindForm() } catch { } })

        $count = New-Object System.Windows.Forms.Label
        $count.AutoSize = $true
        $count.ForeColor = $Col.muted
        $count.Margin = New-Object System.Windows.Forms.Padding(12, 6, 0, 0)

        $corrClear = New-Object System.Windows.Forms.Button
        $corrClear.Text = 'Clear corr filter'
        $corrClear.Size = New-Object System.Drawing.Size(118, 24)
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
        [void]$bar.Controls.Add($lblSince); [void]$bar.Controls.Add($cbSince)
        [void]$bar.Controls.Add($lblSearch); [void]$bar.Controls.Add($txtSearch)
        [void]$bar.Controls.Add($count)
        [void]$bar.Controls.Add($corrClear)

        # --- the split: grid on top, a LARGE detail pane below ---
        $split = New-Object System.Windows.Forms.SplitContainer
        $split.Dock = [System.Windows.Forms.DockStyle]::Fill
        $split.Orientation = [System.Windows.Forms.Orientation]::Horizontal
        $split.Panel1MinSize = 180
        $split.Panel2MinSize = 140
        $split.BackColor = $Col.bg
        $split.SplitterWidth = 6

        $lv = New-Object System.Windows.Forms.ListView
        $lv.Dock = [System.Windows.Forms.DockStyle]::Fill
        $lv.View = [System.Windows.Forms.View]::Details
        # OwnerDraw MUST be on for DrawItem/DrawColumnHeader to fire at all (the
        # 2026-12-29 capture showed the system painting over the handlers): the
        # dark palette, the severity edge-bars and the amber selection tint are
        # all drawn by the handlers below.
        $lv.OwnerDraw = $true
        $lv.FullRowSelect = $true
        $lv.MultiSelect = $false
        $lv.HideSelection = $false
        $lv.BackColor = $Col.panel
        $lv.ForeColor = $Col.text
        $lv.Font = (Init-EventDrawCache).Font
        $lv.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
        foreach ($pair in @(
            @('Time', 148), @('Source', 68), @('Class', 66),
            @('Event', 148), @('Corr', 82), @('Detail', 420))) {
            $ch = New-Object System.Windows.Forms.ColumnHeader
            $ch.Text = $pair[0]; $ch.Width = [int]$pair[1]
            [void]$lv.Columns.Add($ch)
        }
        $lv | Add-Member -NotePropertyName RowMap -NotePropertyValue @{}
        $lv | Add-Member -NotePropertyName EvSuppress -NotePropertyValue $false
        $lv.Add_SelectedIndexChanged({ param($s) try { Sync-EventDetailSelection $s.FindForm() } catch { } })
        # NB: on this .NET build the ListView owner-draw events carry
        # DrawListViewItemEventArgs / DrawListViewColumnHeaderEventArgs - the
        # members are .Item/.ItemIndex and .Header/.ColumnIndex, NOT the classic
        # .Index/.Column of DrawItemEventArgs (the 2026-12-29 probe caught it:
        # the old members came back $null and every paint silently threw).
        $lv.Add_DrawItem({ param($s, $e)
            $script:EvDrawIdx = $e.ItemIndex
            try {
                $d = Init-EventDrawCache
                $item = $e.Item
                if (-not $item) { return }
                $bounds = $e.Bounds
                $rowIx = $e.ItemIndex
                $bgBrush = if ($item.Selected) { $d.BgSel } elseif (($rowIx % 2) -eq 1) { $d.BgAlt } else { $d.Bg }
                $e.Graphics.FillRectangle($bgBrush, $bounds)
                $row = $item.Tag
                $sev = if ($row) { Get-EventSeverity $row } else { '' }
                $sevBrush = Get-EventSeverityBrush $sev
                if ($sevBrush) { $e.Graphics.FillRectangle($sevBrush, $bounds.X, $bounds.Y, 3, $bounds.Height) }
                $cells = @($item.SubItems | ForEach-Object { $_.Text })
                $x = $bounds.X + 8
                for ($i = 0; $i -lt 6; $i++) {
                    if ($i -lt $s.Columns.Count) {
                        $w = $s.Columns[$i].Width
                        # RectangleF: the DrawString(+StringFormat) overload on
                        # this build resolves to PointF for a plain Rectangle
                        $rect = New-Object System.Drawing.RectangleF([float]$x, [float]$bounds.Y, [float]([Math]::Max(8, $w - 10)), [float]$bounds.Height)
                        # time/class/corr muted; source + detail text; event
                        # carries the severity colour
                        $brush = $d.FgMuted
                        if ($i -eq 1 -or $i -eq 5) { $brush = $d.FgText }
                        elseif ($i -eq 3) { $brush = (Get-EventSeverityFore $sev) }
                        [void]$e.Graphics.DrawString([string]$cells[$i], $d.Font, $brush, $rect, $d.Fmt)
                        $x += $w
                    }
                }
            } catch { $script:EvDrawErr = "draw: $($_.Exception.Message)" }
        })
        $lv.Add_DrawColumnHeader({ param($s, $e)
            try {
                $d = Init-EventDrawCache
                $e.Graphics.FillRectangle($d.BgHead, $e.Bounds)
                $col = $e.Header
                $txt = [string]$col.Text
                $brush = $d.FgHead
                if ([string]$f.EvSortCol -eq ([string]$col.Text).ToLowerInvariant()) {
                    $txt = "$txt $(if ([bool]$f.EvSortDesc) { 'v' } else { '^' })"
                    $brush = $d.FgAmber
                }
                $rect = New-Object System.Drawing.RectangleF([float]($e.Bounds.X + 8), [float]$e.Bounds.Y, [float]([Math]::Max(8, $col.Width - 10)), [float]$e.Bounds.Height)
                [void]$e.Graphics.DrawString($txt, $d.Font, $brush, $rect, $d.Fmt)
                [void]$e.Graphics.DrawRectangle($d.PenHead, $e.Bounds.X, $e.Bounds.Y, $e.Bounds.Width, $e.Bounds.Height - 1)
            } catch { $script:EvHdrErr = "hdr: $($_.Exception.Message)" }
        })
        $lv.Add_ColumnClick({ param($s, $e)
            try {
                $wf = $s.FindForm()
                $name = [string]$e.Column.Text
                $col = $name.ToLowerInvariant()
                if ([string]$wf.EvSortCol -eq $col) { $wf.EvSortDesc = -not [bool]$wf.EvSortDesc }
                else { $wf.EvSortCol = $col; $wf.EvSortDesc = ($col -ne 'time') }
                Update-EventViewerLive $wf
            } catch { }
        })
        $lv.Add_KeyDown({ param($s, $e)
            try {
                if (($e.Control) -and ($e.KeyCode -eq [System.Windows.Forms.Keys]::C)) {
                    $wf = $s.FindForm()
                    $sel = $null
                    foreach ($it in @($s.SelectedItems)) { $sel = $it; break }
                    if ($sel -and $sel.Tag) { Copy-EventTextToClipboard $wf (Get-EventPrettyJson $sel.Tag) 'The selected event' }
                    $e.SuppressKeyPress = $true
                }
            } catch { }
        })
        $lv.Add_MouseDoubleClick({ param($s)
            try {
                $wf = $s.FindForm()
                $sel = $null
                foreach ($it in @($s.SelectedItems)) { $sel = $it; break }
                if ($sel -and $sel.Tag) { Copy-EventTextToClipboard $wf (Get-EventPrettyJson $sel.Tag) 'The selected event' }
            } catch { }
        })
        $lv.Add_SizeChanged({ param($s)
            # the Detail column absorbs the remaining width (the "enough space"
            # contract): fixed columns + a sane minimum for the detail column
            try {
                $fixed = 0
                for ($i = 0; $i -lt 5; $i++) { $fixed += $s.Columns[$i].Width }
                $want = [Math]::Max(360, ($s.ClientSize.Width - $fixed - 28))
                if ($s.Columns[5].Width -ne $want) { $s.Columns[5].Width = $want }
            } catch { }
        })
        $split.Panel1.Controls.Add($lv)

        # --- the detail pane: a readable header line + a large wrapped JSON box ---
        $det = New-Object System.Windows.Forms.TableLayoutPanel
        $det.Dock = [System.Windows.Forms.DockStyle]::Fill
        $det.ColumnCount = 1
        [void]$det.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
        [void]$det.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize, 0)))
        [void]$det.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
        $det.BackColor = $Col.bg

        $hdrBar = New-Object System.Windows.Forms.FlowLayoutPanel
        $hdrBar.FlowDirection = [System.Windows.Forms.FlowDirection]::LeftToRight
        $hdrBar.AutoSize = $true
        $hdrBar.WrapContents = $false
        $detHdr = New-Object System.Windows.Forms.Label
        $detHdr.AutoSize = $true
        $detHdr.ForeColor = $Col.muted
        $detHdr.Margin = New-Object System.Windows.Forms.Padding(2, 4, 8, 2)
        $detHdr.Text = '(select an event row to inspect its full record)'
        $corrLink = New-Object System.Windows.Forms.LinkLabel
        $corrLink.AutoSize = $true
        $corrLink.Visible = $false
        $corrLink.Margin = New-Object System.Windows.Forms.Padding(0, 4, 0, 2)
        $corrLink.Add_Click({
            param($s)
            try {
                $wf = $s.FindForm()
                $wf.EvCorr = [string]$s.Tag
                Update-EventViewerLive $wf
            } catch { }
        })
        [void]$hdrBar.Controls.Add($detHdr); [void]$hdrBar.Controls.Add($corrLink)
        [void]$det.Controls.Add($hdrBar, 0, 0)

        $detail = New-Object System.Windows.Forms.TextBox
        $detail.Multiline = $true; $detail.ReadOnly = $true
        $detail.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
        $detail.WordWrap = $true
        $detail.Dock = [System.Windows.Forms.DockStyle]::Fill
        $detail.Font = New-Object System.Drawing.Font('Consolas', 9.5)
        $detail.BackColor = $Col.bg; $detail.ForeColor = $Col.text
        $detail.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
        $detail.Text = ''
        [void]$det.Controls.Add($detail, 0, 1)
        $split.Panel2.Controls.Add($det)

        # --- buttons ---
        $btns = New-Object System.Windows.Forms.FlowLayoutPanel
        $btns.FlowDirection = [System.Windows.Forms.FlowDirection]::LeftToRight
        $btns.AutoSize = $true
        $btns.WrapContents = $false
        $bCopy = New-Object System.Windows.Forms.Button
        $bCopy.Text = 'Copy selected event'
        $bCopy.Size = New-Object System.Drawing.Size(148, 28)
        $bCopy.ForeColor = $Col.text
        $bCopy.Margin = New-Object System.Windows.Forms.Padding(0, 6, 0, 0)
        $bCopy.Add_Click({
            param($s)
            try {
                $wf = $s.FindForm()
                Copy-EventTextToClipboard $wf ([string]$wf.EvDetail.Text) 'The selected event'
            } catch { }
        })
        $bCopyList = New-Object System.Windows.Forms.Button
        $bCopyList.Text = 'Copy filtered rows'
        $bCopyList.Size = New-Object System.Drawing.Size(132, 28)
        $bCopyList.ForeColor = $Col.text
        $bCopyList.Margin = New-Object System.Windows.Forms.Padding(8, 6, 0, 0)
        $bCopyList.Add_Click({
            param($s)
            try {
                $wf = $s.FindForm()
                $sb = New-Object System.Text.StringBuilder
                [void]$sb.AppendLine("ts`tsource`tclass`t(event`tcorr`tdetail")
                foreach ($it in @($wf.EvRows.Items)) {
                    $cells = @($it.SubItems | ForEach-Object { $_.Text })
                    [void]$sb.AppendLine(($cells -join "`t"))
                }
                Copy-EventTextToClipboard $wf $sb.ToString() 'The filtered rows'
            } catch { }
        })
        $bEv = New-Object System.Windows.Forms.Button
        $bEv.Text = 'Open events.jsonl'
        $bEv.Size = New-Object System.Drawing.Size(136, 28)
        $bEv.ForeColor = $Col.text
        $bEv.Margin = New-Object System.Windows.Forms.Padding(8, 6, 0, 0)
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
        $bLog.Size = New-Object System.Drawing.Size(148, 28)
        $bLog.ForeColor = $Col.text
        $bLog.Margin = New-Object System.Windows.Forms.Padding(8, 6, 0, 0)
        $bLog.Add_Click({
            param($s)
            try { if (Test-Path $LogFile) { Start-Process notepad.exe $LogFile } else { try { Toast 'Viewer' 'companion.log not found.' 'Warning' } catch { } } } catch { }
        })
        $bHo = New-Object System.Windows.Forms.Button
        $bHo.Text = 'Open handoff.log'
        $bHo.Size = New-Object System.Drawing.Size(136, 28)
        $bHo.ForeColor = $Col.text
        $bHo.Margin = New-Object System.Windows.Forms.Padding(8, 6, 0, 0)
        $bHo.Add_Click({
            param($s)
            try { if (Test-Path $HoLogFile) { Start-Process notepad.exe $HoLogFile } else { try { Toast 'Viewer' 'handoff.log not found.' 'Warning' } catch { } } } catch { }
        })
        $bClose = New-Object System.Windows.Forms.Button
        $bClose.Text = 'Close'
        $bClose.Size = New-Object System.Drawing.Size(88, 28)
        $bClose.ForeColor = $Col.text
        $bClose.Margin = New-Object System.Windows.Forms.Padding(8, 6, 0, 0)
        $bClose.Add_Click({ param($s) $s.FindForm().Close() })
        [void]$btns.Controls.Add($bCopy);  [void]$btns.Controls.Add($bCopyList)
        [void]$btns.Controls.Add($bEv);    [void]$btns.Controls.Add($bLog)
        [void]$btns.Controls.Add($bHo);    [void]$btns.Controls.Add($bClose)

        # --- layout: filter bar / split (grid + detail) / buttons ---
        [void]$tbl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize, 0)))
        [void]$tbl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
        [void]$tbl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize, 0)))
        $tbl.Padding = New-Object System.Windows.Forms.Padding(12, 0, 12, 10)
        $tbl.Controls.Add($bar, 0, 0)
        $tbl.Controls.Add($split, 0, 1)
        $tbl.Controls.Add($btns, 0, 2)
        $f.Controls.Add($tbl)

        # everything the refresh timer / handlers need hangs off the form
        foreach ($pair in @(
            @('EvSource', $cbSrc), @('EvClass', $cbCls), @('EvSince', $cbSince),
            @('EvSearch', $txtSearch), @('EvCount', $count), @('EvRows', $lv),
            @('EvDetail', $detail), @('EvDetailHeader', $detHdr),
            @('EvCopy', $bCopy), @('EvCopyList', $bCopyList),
            @('EvCorrLink', $corrLink), @('EvCorrClear', $corrClear),
            @('EvSortCol', 'time'), @('EvSortDesc', $true),
            @('EvSig', $null),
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

        $script:eventViewerWin = $f
        # The first fill rides SHOWN, not construction: the window appears
        # instantly and the (one-time) parse happens right after paint instead
        # of delaying the window by ~a second (the 2000-row stress probe).
        $f.Add_Shown({
            $f.BringToFront()
            $f.Activate()
            try {
                Update-EventViewerLive $f
                # Reserve ~220 px for the detail panel on normal windows; tiny
                # splitters keep the original 140 px fallback to stay valid.
                $targetPanel2 = $(if ($split.Height -ge 400) { 220 } else { $split.Panel2MinSize })
                if ($split.SplitterDistance -le 0 -or $split.SplitterDistance -gt ($split.Height - $targetPanel2)) {
                    $wanted = [Math]::Max(180, [int]($split.Height * 0.62))
                    $split.SplitterDistance = [Math]::Min($wanted, $split.Height - $targetPanel2)
                }
                $lv.Focus()
                # open on the newest event: the detail pane is never empty
                if ($lv.Items.Count -gt 0 -and -not $f.EvSelected) {
                    $lv.Items[0].Selected = $true
                }
            } catch { }
        })
        if ($script:dashboard) { [void]$f.ShowDialog($script:dashboard) } else { [void]$f.ShowDialog() }
    } catch { try { CLog "event viewer failed: $($_.Exception.Message)" } catch { } }
    finally {
        $script:eventViewerWin = $null
        try { if ($f) { $f.Dispose() } } catch { }
    }
}
