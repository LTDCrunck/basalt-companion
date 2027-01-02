# basalt-companion module: classic dashboard window, charts, timeline (entry: basalt-companion.ps1)
# Visual-fidelity pass (2026-12-12): Segoe UI Variable font helper, smooth Catmull-Rom
# spline charts with gradient fills + hover crosshair, rounded panel regions, status chip.
# Performance pass (2026-12-13): every panel renders its content EXACTLY ONCE into a
# cached off-screen Bitmap (re-rendered only when the data window, panel size or the
# 5-minute timeline clock actually change); Paint blits the cache and adds the cheap
# hover overlay. Fonts/pens/brushes are cached in the palette caches below (a fixed
# handful of GDI objects for the process lifetime - no per-paint allocation, no leaks).
# Repaints are event-driven: snapshot apply (status.ps1), hover, resize, show. The
# timeline moved from a sliding 12 h smear to TODAY in 15-minute density bins with a
# per-bin hover count - readable at hundreds of events (the 2026-12-13 incident: 284
# events rendered as one red block).
# Signatures kept: New-Dashboard, Update-DashboardHead, Update-StatusChip, Fix-Visibility,
# Layout-Dashboard, Add-CatmullRomSpline (the harness calls it directly). The classic
# window is opened via Show-ClassicDashboard; the tray calls Show-Dashboard (the
# dispatcher in dashboard-wv2.ps1, which prefers the WebView2 window and falls back here).
# ---------- dashboard drawing ----------
function Set-DoubleBuffered($ctrl) {
    $pi = [System.Windows.Forms.Control].GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'NonPublic,Instance')
    $pi.SetValue($ctrl, $true)
}

# ---------- fonts (fidelity pass) ----------
# One family for every label/chart: 'Segoe UI Variable Text' when installed, else
# 'Segoe UI Variable', else plain 'Segoe UI' (the crisp PerMonitorV2 rendering the
# entry script sets up depends on that family being present). New-UiFont centralises
# size+style so labels and charts can never drift apart.
# Performance pass (2026-12-13): the Font objects are CACHED - callers must never
# Dispose what New-UiFont returns (the caches own them for the process lifetime).
$script:uiFontFamily = 'Segoe UI'
try {
    $uiFontNames = @((New-Object System.Drawing.Text.InstalledFontCollection).Families | ForEach-Object { $_.Name })
    if ($uiFontNames -contains 'Segoe UI Variable Text') { $script:uiFontFamily = 'Segoe UI Variable Text' }
    elseif ($uiFontNames -contains 'Segoe UI Variable')  { $script:uiFontFamily = 'Segoe UI Variable' }
} catch { }
$script:gdiFontCache = @{}
function New-UiFont([float]$size, [System.Drawing.FontStyle]$style = [System.Drawing.FontStyle]::Regular) {
    $key = "$([int]($size * 10))|$style"
    if (-not $script:gdiFontCache.ContainsKey($key)) {
        $script:gdiFontCache[$key] = New-Object System.Drawing.Font($script:uiFontFamily, $size, $style)
    }
    return $script:gdiFontCache[$key]
}
# palette caches for brushes/pens (same idea: a bounded fixed set, never disposed per paint)
$script:gdiBrushCache = @{}
function Get-GdiBrush([System.Drawing.Color]$c) {
    $key = "b$($c.ToArgb())"
    if (-not $script:gdiBrushCache.ContainsKey($key)) { $script:gdiBrushCache[$key] = New-Object System.Drawing.SolidBrush($c) }
    return $script:gdiBrushCache[$key]
}
$script:gdiPenCache = @{}
function Get-GdiPen([System.Drawing.Color]$c, [float]$w) {
    $key = "p$($c.ToArgb())|$w"
    if (-not $script:gdiPenCache.ContainsKey($key)) {
        $pen = New-Object System.Drawing.Pen($c, $w)
        $pen.LineJoin = [System.Drawing.Drawing2D.LineJoin]::Round
        $script:gdiPenCache[$key] = $pen
    }
    return $script:gdiPenCache[$key]
}

# ---------- rounded geometry (fidelity pass) ----------
function New-RoundedRectPath([float]$x, [float]$y, [float]$rw, [float]$rh, [int]$radius) {
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = [single]([math]::Max([double](2 * $radius), 2.0))
    $path.AddArc([single]$x, [single]$y, $d, $d, 180, 90)
    $path.AddArc([single]($x + $rw - $d), [single]$y, $d, $d, 270, 90)
    $path.AddArc([single]($x + $rw - $d), [single]$y + $rh - $d, $d, $d, 0, 90)
    $path.AddArc([single]$x, [single]($y + $rh - $d), $d, $d, 90, 90)
    $path.CloseFigure()
    return $path
}
# Rounded-rectangle Region for a control. Regions clip double-buffered painting fine;
# the form's bg shows through the corners. Regions are size-dependent, so callers
# re-apply after every resize (Layout-Dashboard does).
function Set-RoundedRegion($ctrl, [int]$radius) {
    try {
        $cw = [int]$ctrl.Width; $chh = [int]$ctrl.Height
        if ($cw -lt 8 -or $chh -lt 8) { return }
        $r = [math]::Min($radius, [math]::Floor([math]::Min($cw, $chh) / 2))
        $path = New-RoundedRectPath 0 0 $cw $chh $r
        $old = $ctrl.Region
        $ctrl.Region = New-Object System.Drawing.Region($path)
        if ($old) { $old.Dispose() }
        $path.Dispose()
    } catch { Log-Throttled 'rounded region' $_.Exception.Message }
}

# Catmull-Rom spline -> cubic Beziers appended to an existing GraphicsPath. Endpoints
# clamp to the first/last sample, so the curve starts and ends exactly on the data.
# $pts is a System.Drawing.PointF[].
function Add-CatmullRomSpline($path, [System.Drawing.PointF[]]$pts) {
    $n = $pts.Count
    if ($n -lt 1) { return }
    $path.AddLine([single]$pts[0].X, [single]$pts[0].Y, [single]$pts[0].X, [single]$pts[0].Y)
    if ($n -eq 1) { return }
    for ($i = 0; $i -lt $n - 1; $i++) {
        $p0 = $pts[[math]::Max($i - 1, 0)]
        $p1 = $pts[$i]
        $p2 = $pts[$i + 1]
        $p3 = $pts[[math]::Min($i + 2, $n - 1)]
        # NB: AddBezier has NO 6-argument overload (the live log caught that), and
        # pwsh 7's System.Drawing.Common has NO array overloads either (only the
        # 4-point and 8-coordinate forms exist - verified 2026-12-13). The 8-single
        # overload takes start + control1 + control2 + end explicitly.
        $path.AddBezier([single]$p1.X, [single]$p1.Y,
            [single]($p1.X + ($p2.X - $p0.X) / 6.0), [single]($p1.Y + ($p2.Y - $p0.Y) / 6.0),
            [single]($p2.X - ($p3.X - $p1.X) / 6.0), [single]($p2.Y - ($p3.Y - $p1.Y) / 6.0),
            [single]$p2.X, [single]$p2.Y)
    }
}

# ---------- charts (cached-bitmap rendering) ----------
# A chart's bitmap key is (sample count | newest sample ts | panel size): data only ever
# changes via a snapshot apply (which bumps both count and newest ts), size changes with
# layout. Anything else - hover, repaint, DrawToBitmap - costs a blit only.
function New-Chart([string]$title, [string]$field, [System.Drawing.Color]$color, [double]$fixedMax, [string]$unit) {
    $p = New-Object System.Windows.Forms.Panel
    Set-DoubleBuffered $p
    $p.BackColor = $Col.panel
    # Tag keeps its original keys; the cache/hover keys below are additive.
    $p.Tag = @{ Title = $title; Field = $field; Color = $color; Max = $fixedMax; Unit = $unit; HoverX = -1.0; HoverY = -1.0; HoverT0 = [datetime]::MinValue; Bmp = $null; BmpKey = ''; Xs = $null; Ys = $null; Pts = $null }
    $p.Add_Paint({ param($sender, $e) Draw-Chart $sender $e })
    # Hover tracking: store the cursor position in Tag (throttled ~10/s) and repaint -
    # the paint is a blit plus a cheap overlay, the bitmap itself does NOT re-render.
    $p.Add_MouseMove({
        param($s, $e)
        try {
            $t = $s.Tag
            $now = Get-Date
            if (($now - $t.HoverT0).TotalMilliseconds -lt 100) { return }
            $t.HoverT0 = $now
            $t.HoverX = [single]$e.X; $t.HoverY = [single]$e.Y
            $s.Invalidate()
        } catch { }
    })
    $p.Add_MouseLeave({
        param($s, $e)
        try { $s.Tag.HoverX = -1.0; $s.Tag.HoverY = -1.0; $s.Invalidate() } catch { }
    })
    $p.Add_Disposed({
        param($s, $e)
        try { if ($s.Tag -and $s.Tag.Bmp) { $s.Tag.Bmp.Dispose(); $s.Tag.Bmp = $null } } catch {}
    })
    Set-RoundedRegion $p 10
    return $p
}
function Get-ChartRenderKey($panel) {
    $w = [int]$panel.Width; $h = [int]$panel.Height
    $lastT = 0
    if ($script:samples.Count -gt 0) { $lastT = $script:samples[$script:samples.Count - 1].ts.Ticks }
    return "$($script:samples.Count)|$lastT|${w}x${h}"
}
function Render-ChartBmp($panel) {
    $w = [int]$panel.Width; $h = [int]$panel.Height
    if ($w -lt 8 -or $h -lt 8) { return }
    $t = $panel.Tag
    $bmp = New-Object System.Drawing.Bitmap($w, $h)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    try {
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.Clear($Col.panel)
        $fontT = New-UiFont 9.5 ([System.Drawing.FontStyle]::Bold)
        $fontV = New-UiFont 11 ([System.Drawing.FontStyle]::Bold)
        $fontM = New-UiFont 7.5
        $g.DrawString($t.Title, $fontT, (Get-GdiBrush $Col.muted), 10, 6)
        $cut = (Get-Date).AddMinutes(-60)
        $pts = @($script:samples | Where-Object { $_.ts -gt $cut -and ($null -ne $_.($t.Field)) })
        # Current-value readout as a chip: rounded background, value in the series
        # colour, unit in muted. Plain right-aligned text when too narrow for both.
        $valStr = if ($pts.Count -gt 0) { ('{0:0.##}' -f [double]$pts[$pts.Count - 1].($t.Field)) } else { 'no data' }
        $unitStr = if ($pts.Count -gt 0) { $t.Unit } else { '' }
        $fmt = New-Object System.Drawing.StringFormat
        $fmt.Alignment = [System.Drawing.StringAlignment]::Far
        $fmt.LineAlignment = [System.Drawing.StringAlignment]::Center
        $chipPad = 9.0
        $valW = [double]$g.MeasureString($valStr, $fontV).Width + 4
        $unitW = if ($unitStr) { [double]$g.MeasureString($unitStr, $fontM).Width } else { 0.0 }
        $chipW = $valW + $unitW + $chipPad * 2
        $chipX = $w - 12 - $chipW
        if ($chipX -gt 150) {
            $chipPath = New-RoundedRectPath ([single]$chipX) 6.0 ([single]$chipW) 24.0 7
            $brushChip = Get-GdiBrush $Col.hoverBg
            $penChip = Get-GdiPen $Col.panelBorder 1.0
            $g.FillPath($brushChip, $chipPath); $g.DrawPath($penChip, $chipPath)
            $rVal = New-Object System.Drawing.RectangleF([single]($chipX + $chipPad), 6.0, [single]([math]::Max($valW - 4, 4)), 24.0)
            $g.DrawString($valStr, $fontV, (Get-GdiBrush $t.Color), $rVal, $fmt)
            if ($unitStr) {
                $rUnit = New-Object System.Drawing.RectangleF([single]($chipX + $chipPad + $valW), 6.0, [single]([math]::Max($unitW + 2, 4)), 24.0)
                $g.DrawString($unitStr, $fontM, (Get-GdiBrush $Col.muted), $rUnit, $fmt)
            }
            # NB: only the path is disposed here - brushChip/penChip are PALETTE-CACHED
            # objects (fidelity harness caught the bug where they were disposed after the
            # first panel's paint and poisoned every later chart with "Parameter is not valid")
            $chipPath.Dispose()
        } else {
            $g.DrawString((("{0} {1}" -f $valStr, $unitStr).Trim()), $fontV, (Get-GdiBrush $t.Color), (New-Object System.Drawing.RectangleF([single]($w - 250), 4, 240, 24)), $fmt)
        }
        $fmt.Dispose()
        # Left margin 40 so auto-scaled right-aligned y labels (e.g. "417.88") always fit
        $x0 = 40.0; $x1 = $w - 10.0; $y0 = 26.0; $y1 = $h - 16.0
        $g.DrawLine((Get-GdiPen $Col.grid 1.0), [single]$x0, [single]$y1, [single]$x1, [single]$y1)
        if ($pts.Count -lt 2) {
            $g.DrawString('waiting for traffic...', $fontM, (Get-GdiBrush $Col.muted), [single]($x0 + 6), [single](($y0 + $y1) / 2 - 8))
            $t.Xs = $null; $t.Ys = $null; $t.Pts = $null
            return
        }
        $maxV = 0.0
        foreach ($pt in $pts) { $v = [double]$pt.($t.Field); if ($v -gt $maxV) { $maxV = $v } }
        # RAM/VRAM maxima come from the machine's real totals (a RAM upgrade or a GPU
        # swap re-scales the chart - no hardcoded 64/16 any more); everything else:
        # the configured fixed max (percent charts) or data max + 15 % headroom.
        $ymax = 0.0
        if ($t.Max -gt 0) {
            $ymax = $t.Max
        } else {
            $totField = $null
            if ($t.Field -eq 'ram') { $totField = 'ramTotal' }
            if ($t.Field -eq 'vram') { $totField = 'vramTotal' }
            $mTot = 0.0
            if ($totField) { foreach ($pt in $pts) { $tv = $pt.($totField); if ($null -ne $tv -and [double]$tv -gt $mTot) { $mTot = [double]$tv } } }
            if ($mTot -gt 0) { $ymax = [math]::Max($mTot * 1.03, $maxV * 1.15) } else { $ymax = [math]::Max($maxV * 1.15, 1.0) }
        }
        foreach ($frac in @(0.25, 0.5, 0.75)) {
            $gy = $y1 - ($y1 - $y0) * $frac
            $g.DrawLine((Get-GdiPen $Col.grid 1.0), [single]$x0, [single]$gy, [single]$x1, [single]$gy)
            $lbl = ('{0:0.##}' -f ($ymax * $frac))
            $sz = $g.MeasureString($lbl, $fontM)
            $g.DrawString($lbl, $fontM, (Get-GdiBrush $Col.muted), [single]($x0 - 4 - [double]$sz.Width), [single]($gy - [double]$sz.Height / 2))
        }
        $t0 = $pts[0].ts; $t1 = $pts[$pts.Count - 1].ts
        $span = [math]::Max(($t1 - $t0).TotalSeconds, 1)
        $xs = New-Object System.Collections.Generic.List[double]
        $ys = New-Object System.Collections.Generic.List[double]
        foreach ($pt in $pts) {
            $xs.Add($x0 + ($x1 - $x0) * (($pt.ts - $t0).TotalSeconds / $span))
            $ys.Add($y1 - ($y1 - $y0) * ([math]::Min([double]$pt.($t.Field) / $ymax, 1.0)))
        }
        $curvePts = [System.Drawing.PointF[]]::new($pts.Count)
        for ($i = 0; $i -lt $pts.Count; $i++) { $curvePts[$i] = New-Object System.Drawing.PointF([single]$xs[$i], [single]$ys[$i]) }
        $path = New-Object System.Drawing.Drawing2D.GraphicsPath
        Add-CatmullRomSpline $path $curvePts
        $fill = New-Object System.Drawing.Drawing2D.GraphicsPath
        Add-CatmullRomSpline $fill $curvePts
        $fill.AddLine([single]$xs[$pts.Count - 1], [single]$y1, [single]$xs[$pts.Count - 1], [single]$y1)
        $fill.AddLine([single]$x0, [single]$y1, [single]$x0, [single]$y1)
        $fill.CloseFigure()
        $rectGrad = New-Object System.Drawing.RectangleF([single]$x0, [single]$y0, [single]($x1 - $x0), [single]($y1 - $y0))
        $cTop = [System.Drawing.Color]::FromArgb(56, $t.Color.R, $t.Color.G, $t.Color.B)
        $cBot = [System.Drawing.Color]::FromArgb(5, $t.Color.R, $t.Color.G, $t.Color.B)
        $brushFill = New-Object System.Drawing.Drawing2D.LinearGradientBrush($rectGrad, $cTop, $cBot, [System.Drawing.Drawing2D.LinearGradientMode]::Vertical)
        $penLine = New-Object System.Drawing.Pen($t.Color, 2)
        $g.FillPath($brushFill, $fill)
        $g.DrawPath($penLine, $path)
        $brushFill.Dispose(); $penLine.Dispose(); $path.Dispose(); $fill.Dispose()
        $g.DrawString('-60m', $fontM, (Get-GdiBrush $Col.muted), [single]$x0, [single]($y1 + 3))
        $g.DrawString('now', $fontM, (Get-GdiBrush $Col.muted), [single]($x1 - 24), [single]($y1 + 3))
        # hover mapping data for the paint-time overlay
        $t.Xs = $xs.ToArray(); $t.Ys = $ys.ToArray(); $t.Pts = $pts
    } catch { Log-Throttled 'chart render' $_.Exception.Message }
    finally {
        # Commit the cache even on the early 'waiting for traffic' return - otherwise
        # the panel would re-render forever and Paint would blit nothing.
        $g.Dispose()
        $old = $t.Bmp; $t.Bmp = $bmp
        if ($old) { $old.Dispose() }
        $t.BmpKey = Get-ChartRenderKey $panel
    }
}
function Draw-Chart($panel, $e) {
    $t = $panel.Tag
    try {
        $key = Get-ChartRenderKey $panel
        if (-not $t.Bmp -or $t.BmpKey -ne $key) { Render-ChartBmp $panel }
        if (-not $t.Bmp) { return }
        $g = $e.Graphics
        $g.DrawImage($t.Bmp, 0, 0, [int]$panel.Width, [int]$panel.Height)
        if (-not $t.Xs -or $t.Xs.Count -eq 0) { return }
        # hover crosshair + value box: nearest sample to the cursor, vertical line +
        # dot on the curve, rounded time+value callout that flips sides near the edge.
        $hoverX = if ($t.ContainsKey('HoverX')) { [double]$t['HoverX'] } else { -1.0 }
        $w = [int]$panel.Width
        # geometry MUST mirror Render-ChartBmp (x0 = 40) or the crosshair maps to the wrong x
        $x0 = 40.0; $x1 = $w - 10.0
        if ($hoverX -lt $x0 -or $hoverX -gt $x1) { return }
        $bestD = [double]::MaxValue; $bestI = 0; $bestX = $hoverX
        for ($i = 0; $i -lt $t.Xs.Count; $i++) {
            $d = [math]::Abs($t.Xs[$i] - $hoverX)
            if ($d -lt $bestD) { $bestD = $d; $bestI = $i; $bestX = $t.Xs[$i] }
        }
        $y0 = 26.0; $y1 = [int]$panel.Height - 16.0
        $hoverY = if ($t.ContainsKey('HoverY')) { [double]$t['HoverY'] } else { -1.0 }
        if ($hoverY -lt 0) { $hoverY = ($y0 + $y1) / 2 }
        $penCross = Get-GdiPen ([System.Drawing.Color]::FromArgb(110, $Col.muted.R, $Col.muted.G, $Col.muted.B)) 1.0
        $g.DrawLine($penCross, [single]$bestX, [single]$y0, [single]$bestX, [single]$y1)
        $g.FillEllipse((Get-GdiBrush $t.Color), [single]($bestX - 3), [single]($t.Ys[$bestI] - 3), 6, 6)
        $fontB = New-UiFont 8 ([System.Drawing.FontStyle]::Bold)
        $timeTxt = $t.Pts[$bestI].ts.ToString('HH:mm')
        $valHov = ('{0:0.##} {1}' -f [double]$t.Pts[$bestI].($t.Field), $t.Unit)
        $boxW = [math]::Max([double]$g.MeasureString($timeTxt, $fontB).Width, [double]$g.MeasureString($valHov, $fontB).Width) + 20
        $boxH = 40.0
        $bx = $hoverX + 14
        if ($bx + $boxW -gt $x1) { $bx = $hoverX - $boxW - 14 }
        if ($bx -lt $x0) { $bx = $x0 }
        $by = [math]::Max($y0, [math]::Min($hoverY - $boxH / 2, $y1 - $boxH))
        $boxPath = New-RoundedRectPath ([single]$bx) ([single]$by) ([single]$boxW) ([single]$boxH) 6
        $brushBox = Get-GdiBrush $Col.hoverBg
        $penBox = Get-GdiPen $Col.panelBorder 1.0
        $g.FillPath($brushBox, $boxPath); $g.DrawPath($penBox, $boxPath)
        $g.DrawString($timeTxt, $fontB, (Get-GdiBrush $Col.muted), [single]($bx + 10), [single]($by + 5))
        $g.DrawString($valHov, $fontB, (Get-GdiBrush $t.Color), [single]($bx + 10), [single]($by + 21))
        $boxPath.Dispose()
    } catch { Log-Throttled 'chart paint' $_.Exception.Message }
}

# ---------- timeline: TODAY in 15-minute density bins ----------
function New-Timeline {
    $p = New-Object System.Windows.Forms.Panel
    Set-DoubleBuffered $p
    $p.BackColor = $Col.panel
    $p.Tag = @{ HoverX = -1.0; HoverY = -1.0; HoverT0 = [datetime]::MinValue; Bmp = $null; BmpKey = ''; Bins = $null }
    $p.Add_Paint({ param($sender, $e) Draw-Timeline $sender $e })
    $p.Add_MouseMove({
        param($s, $e)
        try {
            $t = $s.Tag
            $now = Get-Date
            if (($now - $t.HoverT0).TotalMilliseconds -lt 100) { return }
            $t.HoverT0 = $now
            $t.HoverX = [single]$e.X; $t.HoverY = [single]$e.Y
            $s.Invalidate()
        } catch { }
    })
    $p.Add_MouseLeave({
        param($s, $e)
        try { $s.Tag.HoverX = -1.0; $s.Tag.HoverY = -1.0; $s.Invalidate() } catch { }
    })
    $p.Add_Disposed({
        param($s, $e)
        try { if ($s.Tag -and $s.Tag.Bmp) { $s.Tag.Bmp.Dispose(); $s.Tag.Bmp = $null } } catch {}
    })
    Set-RoundedRegion $p 10
    return $p
}
function Get-TimelineRenderKey($panel) {
    $w = [int]$panel.Width; $h = [int]$panel.Height
    $lastG = 0; if ($script:gapEvents.Count -gt 0) { $lastG = $script:gapEvents[$script:gapEvents.Count - 1].Ticks }
    $lastR = 0; if ($script:ramEvents.Count -gt 0) { $lastR = $script:ramEvents[$script:ramEvents.Count - 1].Ticks }
    $q5 = [int](((Get-Date) - (Get-Date).Date).TotalMinutes / 5)   # "now" moves -> bars rescale
    return "$($script:gapEvents.Count)|$($script:ramEvents.Count)|$lastG|$lastR|${w}x${h}|$q5"
}
function Render-TimelineBmp($panel) {
    $w = [int]$panel.Width; $h = [int]$panel.Height
    if ($w -lt 8 -or $h -lt 8) { return }
    $t = $panel.Tag
    $bmp = New-Object System.Drawing.Bitmap($w, $h)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    try {
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.Clear($Col.panel)
        $fontT = New-UiFont 9.5 ([System.Drawing.FontStyle]::Bold)
        $fontM = New-UiFont 8
        $g.DrawString("decode-gap warnings today: $($script:gapToday)   RAM alerts today: $($script:ramToday)", $fontT, (Get-GdiBrush $Col.text), 10, 6)
        $legend1 = 'decode gap > 50 ms (engine log)'
        $legend2 = 'RAM low/critical or conversation dropped'
        $sz1 = $g.MeasureString($legend1, $fontM); $sz2 = $g.MeasureString($legend2, $fontM)
        $lx = 10.0
        foreach ($pair in @(@($Col.red, $legend1, [double]$sz1.Width), @($Col.darkred, $legend2, [double]$sz2.Width))) {
            $swatch = New-RoundedRectPath ([single]$lx) 27.0 10.0 10.0 3
            $g.FillPath((Get-GdiBrush $pair[0]), $swatch); $swatch.Dispose()
            $g.DrawString($pair[1], $fontM, (Get-GdiBrush $Col.muted), [single]($lx + 16), 24.5)
            $lx += 16 + [double]$pair[2] + 26
        }
        $x0 = 10.0; $x1 = $w - 10.0
        $yTop = 44.0; $yBot = $h - 14.0
        # two stacked mini-lanes: gaps on top (60 %), RAM below
        $laneSpan = $yBot - $yTop - 14
        $gapTop = $yTop; $gapBot = $yTop + [math]::Max($laneSpan * 0.6, 10)
        $ramTop = $gapBot + 14; $ramBot = $yBot
        $penGrid = Get-GdiPen $Col.grid 1.0
        $g.DrawLine($penGrid, [single]$x0, [single]$gapBot, [single]$x1, [single]$gapBot)
        $g.DrawLine($penGrid, [single]$x0, [single]$ramBot, [single]$x1, [single]$ramBot)
        $g.DrawString('gaps', $fontM, (Get-GdiBrush $Col.muted), [single]$x0, [single]($gapTop - 1))
        $g.DrawString('RAM', $fontM, (Get-GdiBrush $Col.muted), [single]$x0, [single]($ramTop - 13))
        $mid = (Get-Date).Date
        $nowM = ((Get-Date) - $mid).TotalMinutes
        $binMin = 15.0
        $nb = [int][math]::Max([math]::Ceiling($nowM / $binMin), 1)
        $bw = ($x1 - $x0) / $nb
        # hour gridlines every 3 h with labels
        for ($hm = 180; $hm -lt $nowM; $hm += 180) {
            $gx = $x0 + ($x1 - $x0) * ($hm / $nowM)
            $g.DrawLine($penGrid, [single]$gx, [single]$gapTop, [single]$gx, [single]$ramBot)
            $lbl = $mid.AddMinutes($hm).ToString('HH:00')
            $g.DrawString($lbl, $fontM, (Get-GdiBrush $Col.muted), [single]($gx + 2), [single]($ramBot + 1))
        }
        # bucket the events
        $gBins = New-Object System.Collections.Generic.List[object]
        $rBins = New-Object System.Collections.Generic.List[object]
        $gMax = 1; $rMax = 1
        foreach ($ev in $script:gapEvents) {
            if ($ev -lt $mid) { continue }
            $bi = [math]::Min([int][math]::Floor((( $ev - $mid).TotalMinutes / $binMin)), ($nb - 1))
            $b = $null
            foreach ($cand in $gBins) { if ($cand.i -eq $bi) { $b = $cand; break } }
            if (-not $b) { $b = @{ i = $bi; n = 0; first = $ev; last = $ev }; $gBins.Add($b) }
            $b.n++; if ($ev -lt $b.first) { $b.first = $ev }; if ($ev -gt $b.last) { $b.last = $ev }
            if ($b.n -gt $gMax) { $gMax = $b.n }
        }
        foreach ($ev in $script:ramEvents) {
            if ($ev -lt $mid) { continue }
            $bi = [math]::Min([int][math]::Floor((( $ev - $mid).TotalMinutes / $binMin)), ($nb - 1))
            $b = $null
            foreach ($cand in $rBins) { if ($cand.i -eq $bi) { $b = $cand; break } }
            if (-not $b) { $b = @{ i = $bi; n = 0; first = $ev; last = $ev }; $rBins.Add($b) }
            $b.n++; if ($ev -lt $b.first) { $b.first = $ev }; if ($ev -gt $b.last) { $b.last = $ev }
            if ($b.n -gt $rMax) { $rMax = $b.n }
        }
        # draw bars (vertical gradient: stronger at the bar top, fading down)
        foreach ($lane in @(@{ bins = $gBins; max = $gMax; top = $gapTop; bot = $gapBot; c = $Col.red }, @{ bins = $rBins; max = $rMax; top = $ramTop; bot = $ramBot; c = $Col.darkred })) {
            foreach ($b in $lane.bins) {
                $bx = $x0 + $b.i * $bw
                $bh = [math]::Max(($b.n / $lane.max) * ($lane.bot - $lane.top), 2.0)
                $rect = New-Object System.Drawing.RectangleF([single]($bx + 1), [single]($lane.bot - $bh), [single]([math]::Max($bw - 2, 1.5)), [single]$bh)
                $c = $lane.c
                $cTop = [System.Drawing.Color]::FromArgb(235, $c.R, $c.G, $c.B)
                $cBot = [System.Drawing.Color]::FromArgb(110, $c.R, $c.G, $c.B)
                $brushBar = New-Object System.Drawing.Drawing2D.LinearGradientBrush($rect, $cTop, $cBot, [System.Drawing.Drawing2D.LinearGradientMode]::Vertical)
                $g.FillRectangle($brushBar, $rect)
                $brushBar.Dispose()
            }
        }
        $g.DrawString('00:00', $fontM, (Get-GdiBrush $Col.muted), [single]$x0, [single]($ramBot + 1))
        $g.DrawString('now', $fontM, (Get-GdiBrush $Col.muted), [single]($x1 - 24), [single]($ramBot + 1))
        # hover hit map
        $hit = New-Object System.Collections.Generic.List[object]
        foreach ($b in $gBins) { $hit.Add(@{ i = $b.i; x0 = ($x0 + $b.i * $bw); x1 = ($x0 + ($b.i + 1) * $bw); n = $b.n; kind = 'gap'; first = $b.first; last = $b.last }) }
        foreach ($b in $rBins) { $hit.Add(@{ i = $b.i; x0 = ($x0 + $b.i * $bw); x1 = ($x0 + ($b.i + 1) * $bw); n = $b.n; kind = 'ram'; first = $b.first; last = $b.last }) }
        $t.Bins = $hit.ToArray()
    } catch { Log-Throttled 'timeline render' $_.Exception.Message }
    finally { $g.Dispose() }
    $old = $t.Bmp; $t.Bmp = $bmp
    if ($old) { $old.Dispose() }
    $t.BmpKey = Get-TimelineRenderKey $panel
}
function Draw-Timeline($panel, $e) {
    $t = $panel.Tag
    try {
        $key = Get-TimelineRenderKey $panel
        if (-not $t.Bmp -or $t.BmpKey -ne $key) { Render-TimelineBmp $panel }
        if (-not $t.Bmp) { return }
        $g = $e.Graphics
        $g.DrawImage($t.Bmp, 0, 0, [int]$panel.Width, [int]$panel.Height)
        if (-not $t.Bins -or -not $t.ContainsKey('HoverX')) { return }
        $hoverX = [double]$t['HoverX']
        if ($hoverX -lt 0) { return }
        $hitBin = $null
        foreach ($b in $t.Bins) { if ($hoverX -ge $b.x0 -and $hoverX -lt $b.x1) { $hitBin = $b; break } }
        if (-not $hitBin) { return }
        # hover box: bin span + count + first/last event time
        $fontB = New-UiFont 8 ([System.Drawing.FontStyle]::Bold)
        $spanTxt = '{0}-{1}' -f $hitBin.first.ToString('HH:mm'), $hitBin.first.AddMinutes(14.99).ToString('HH:mm')
        $what = if ($hitBin.kind -eq 'gap') { 'gap warnings' } else { 'RAM alerts' }
        $cntTxt = '{0} {1} (last {2})' -f $hitBin.n, $what, $hitBin.last.ToString('HH:mm:ss')
        $boxW = [math]::Max([double]$g.MeasureString($spanTxt, $fontB).Width, [double]$g.MeasureString($cntTxt, $fontB).Width) + 20
        $boxH = 40.0
        $bx = $hoverX + 14
        if ($bx + $boxW -gt ([double]$panel.Width - 12)) { $bx = $hoverX - $boxW - 14 }
        if ($bx -lt 10) { $bx = 10 }
        $hoverY = if ($t.ContainsKey('HoverY')) { [double]$t['HoverY'] } else { 60.0 }
        $by = [math]::Max(6.0, [math]::Min($hoverY - $boxH - 8, [double]$panel.Height - $boxH - 6))
        $penCross = Get-GdiPen ([System.Drawing.Color]::FromArgb(110, $Col.muted.R, $Col.muted.G, $Col.muted.B)) 1.0
        $g.DrawLine($penCross, [single]($hitBin.x0 + $hitBin.x1) / 2.0, 6.0, [single]($hitBin.x0 + $hitBin.x1) / 2.0, [single]([int]$panel.Height - 14))
        $boxPath = New-RoundedRectPath ([single]$bx) ([single]$by) ([single]$boxW) ([single]$boxH) 6
        $g.FillPath((Get-GdiBrush $Col.hoverBg), $boxPath)
        $g.DrawPath((Get-GdiPen $Col.panelBorder 1.0), $boxPath)
        $g.DrawString($spanTxt, $fontB, (Get-GdiBrush $Col.muted), [single]($bx + 10), [single]($by + 5))
        $cTxt = if ($hitBin.kind -eq 'gap') { $Col.red } else { $Col.darkred }
        $g.DrawString($cntTxt, $fontB, (Get-GdiBrush $cTxt), [single]($bx + 10), [single]($by + 21))
        $boxPath.Dispose()
    } catch { Log-Throttled 'timeline paint' $_.Exception.Message }
}

function Layout-Dashboard($f) {
    try {
        # Be strict about what we receive: the resize handler passes the sender form,
        # but if anything ever hands us an array, unwrap + say so instead of throwing.
        if ($f -is [System.Array]) {
            CLog "layout: received an array of $($f.Count) items - unwrapping to the first form"
            $f = @($f | Where-Object { $_ -is [System.Windows.Forms.Form] } | Select-Object -First 1)
        }
        if (-not ($f -is [System.Windows.Forms.Form])) {
            CLog "layout: skipped, sender is $(if ($null -eq $f) { 'null' } else { $f.GetType().Name })"
            return
        }
        if (-not ($script:chDecode -is [System.Windows.Forms.Control])) { return }
        # Every coordinate is computed here as a plain [int] - no inline arithmetic
        # inside New-Object argument lists. (An operand arriving as an array used to
        # throw op_Addition from inside the resize event and take the app down.)
        $W = [int]$f.ClientSize.Width
        $H = [int]$f.ClientSize.Height
        $cw   = [int][math]::Floor(($W - 30) / 2)    # column width
        if ($cw -lt 120) { $cw = 120 }
        # rows scale down on short windows so the timeline never falls off-screen
        $rowsH = $H - 84 - 10 - 60                   # top offset, bottom margin, min timeline
        $rowH = [int][math]::Floor($rowsH / 3)
        if ($rowH -lt 60) { $rowH = 60 }
        if ($rowH -gt 120) { $rowH = 120 }
        $ch = $rowH - 8
        if ($ch -lt 40) { $ch = 40 }
        $xL   = 10
        $xR   = $xL + $cw + 10
        $y1   = 84
        $y2   = $y1 + $rowH
        $y3   = $y1 + 2 * $rowH
        # NOTE: every Point/Size below gets plain variables - in New-Object argument
        # mode a comma binds tighter than '+', so "Point($a, $b + $c)" parses as
        # "Point(($a, $b) + $c)" and explodes. Never inline arithmetic there.
        $script:chDecode.Location  = New-Object System.Drawing.Point($xL, $y1)
        $script:chDecode.Size      = New-Object System.Drawing.Size($cw, $ch)
        $script:chPrefill.Location = New-Object System.Drawing.Point($xR, $y1)
        $script:chPrefill.Size     = New-Object System.Drawing.Size($cw, $ch)
        $script:chAcc.Location     = New-Object System.Drawing.Point($xL, $y2)
        $script:chAcc.Size         = New-Object System.Drawing.Size($cw, $ch)
        $script:chHit.Location     = New-Object System.Drawing.Point($xR, $y2)
        $script:chHit.Size         = New-Object System.Drawing.Size($cw, $ch)
        $script:chRam.Location     = New-Object System.Drawing.Point($xL, $y3)
        $script:chRam.Size         = New-Object System.Drawing.Size($cw, $ch)
        $script:chVram.Location    = New-Object System.Drawing.Point($xR, $y3)
        $script:chVram.Size        = New-Object System.Drawing.Size($cw, $ch)
        $tlY = $y1 + 3 * $rowH
        $tlW = [math]::Max($W - 20, 100)
        $tlH = [int][math]::Max($H - $tlY - 10, 60)
        $script:tl.Location = New-Object System.Drawing.Point($xL, $tlY)
        $script:tl.Size     = New-Object System.Drawing.Size($tlW, $tlH)
        # Rounded corners (fidelity pass): Regions are size-dependent, so regenerate
        # them here - the panel sizes just changed above. (Bitmap caches re-render by
        # themselves: the panel size is part of every render key.)
        foreach ($c in @($script:chDecode, $script:chPrefill, $script:chAcc, $script:chHit, $script:chRam, $script:chVram, $script:tl)) {
            if ($c -is [System.Windows.Forms.Control]) { Set-RoundedRegion $c 10 }
        }
    } catch {
        CLog "layout error: $($_.Exception.Message) | sender: $(if ($null -eq $f) { 'null' } else { $f.GetType().Name })"
    }
}
function New-Dashboard {
    $f = New-Object System.Windows.Forms.Form
    $f.Text = 'Basalt companion - live'
    Set-BasaltFormIcon $f
    $f.BackColor = $Col.bg
    $f.ClientSize = New-Object System.Drawing.Size(980, 590)
    $f.StartPosition = 'CenterScreen'
    $f.MinimumSize = New-Object System.Drawing.Size(430, 400)
    # final feature: remember size+place across restarts (state.json dashboardGeom)
    Restore-DashboardGeom 'classic' $f
    Register-DashboardGeomSave 'classic' $f
    $f.Add_Shown({ $script:dashboard.Activate() })
    $f.Add_FormClosing({ param($s, $e) if (-not $script:reallyExit) { $e.Cancel = $true; $s.Hide() } })

    $script:lblHead1 = New-Object System.Windows.Forms.Label
    $script:lblHead1.Font = New-UiFont 12 ([System.Drawing.FontStyle]::Bold)
    $script:lblHead1.ForeColor = $Col.text
    $script:lblHead1.AutoSize = $true
    $script:lblHead1.Location = New-Object System.Drawing.Point(12, 10)
    $f.Controls.Add($script:lblHead1)
    $script:lblHead2 = New-Object System.Windows.Forms.Label
    $script:lblHead2.Font = New-UiFont 9.5
    $script:lblHead2.ForeColor = $Col.muted
    $script:lblHead2.AutoSize = $true
    $script:lblHead2.Location = New-Object System.Drawing.Point(12, 38)
    $f.Controls.Add($script:lblHead2)
    $script:lblHead3 = New-Object System.Windows.Forms.Label
    $script:lblHead3.Font = New-UiFont 8.5
    $script:lblHead3.ForeColor = $Col.muted
    $script:lblHead3.AutoSize = $true
    $script:lblHead3.Location = New-Object System.Drawing.Point(12, 60)
    $f.Controls.Add($script:lblHead3)

    # Subtle accent underline beneath the title (fidelity pass): a clean 2px bar in a
    # static accent colour so it never fights the per-branch header colours.
    $script:headAccent = New-Object System.Windows.Forms.Panel
    $script:headAccent.BackColor = $Col.blue
    $script:headAccent.Size = New-Object System.Drawing.Size(64, 2)
    $script:headAccent.Location = New-Object System.Drawing.Point(12, 33)
    $f.Controls.Add($script:headAccent)

    # Status chip (fidelity pass): rounded health-coloured pill next to the title.
    # Fill/text/tooltip come from Update-StatusChip ($script:health + $script:healthWhy),
    # which runs on every Update-DashboardHead call - it can never go stale.
    $script:chipTip = New-Object System.Windows.Forms.ToolTip
    if ($script:chipTip) { try { $script:chipTip.InitialDelay = 250 } catch {} }
    $script:statusChip = New-Object System.Windows.Forms.Label
    $script:statusChip.AutoSize = $false
    $script:statusChip.Size = New-Object System.Drawing.Size(88, 22)
    $script:statusChip.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $script:statusChip.Font = New-UiFont 8 ([System.Drawing.FontStyle]::Bold)
    $script:statusChip.Anchor = [System.Windows.Forms.AnchorStyles]'Top, Right'
    $script:statusChip.Location = New-Object System.Drawing.Point(880, 12)
    Set-RoundedRegion $script:statusChip 6
    $f.Controls.Add($script:statusChip)
    Update-StatusChip

    # 0 maxima = auto (data-driven; RAM/VRAM scale with the machine's reported totals)
    $script:chDecode  = New-Chart 'decode tok/s'             'decode'  $Col.green  0   't/s'
    $script:chPrefill = New-Chart 'prefill tok/s'            'prefill' $Col.blue   0   't/s'
    $script:chAcc     = New-Chart 'draft acceptance'         'acc'     $Col.amber  100 '%'
    $script:chHit     = New-Chart 'conversation cache hit'   'hit'     $Col.violet 100 '%'
    $script:chRam     = New-Chart 'RAM used'                 'ram'     $Col.pink   0   'GiB'
    $script:chVram    = New-Chart 'VRAM used'                'vram'    $Col.cyan   0   'GiB'
    $script:tl        = New-Timeline
    foreach ($c in @($script:chDecode, $script:chPrefill, $script:chAcc, $script:chHit, $script:chRam, $script:chVram, $script:tl)) { $f.Controls.Add($c) }
    Layout-Dashboard $f
    # use the event sender (always the form itself) - not a $script: variable that
    # could be anything by the time the event fires; and never let a layout hiccup
    # escape into the message loop
    $f.Add_Resize({ param($s, $e) try { Layout-Dashboard $s } catch { CLog "resize handler: $($_.Exception.Message)" } })
    CLog "New-Dashboard built: handle=$($f.Handle) visible=$($f.Visible)"
    return $f
}
function Fix-Visibility($form) {
    try {
        if (-not $form -or -not $form.IsHandleCreated) { return }
        $h = $form.Handle
        if ([W32Show]::IsWindowVisible($h)) { return }
        CLog "visibility watchdog: WinForms says visible but Win32 says hidden - nudging ShowWindow/SetWindowPos"
        [W32Show]::ShowWindow($h, 5) | Out-Null    # SW_SHOW
        # SWP_NOSIZE(1) | SWP_NOMOVE(2) | SWP_SHOWWINDOW(0x40)
        [W32Show]::SetWindowPos($h, [IntPtr]::Zero, 0, 0, 0, 0, 0x0043) | Out-Null
    } catch { CLog "visibility nudge failed: $($_.Exception.Message)" }
}
function Show-ClassicDashboard {
    if (-not ($script:dashboard -is [System.Windows.Forms.Form])) {
        try { $script:dashboard = New-Dashboard }
        catch { CLog "New-Dashboard failed: $($_.Exception.Message) | stack: $($_.ScriptStackTrace)"; return }
    }
    CLog "Show-ClassicDashboard: dashboard type=$($script:dashboard.GetType().Name) before-show Visible=$($script:dashboard.Visible)"
    try {
        $script:dashboard.Show(); $script:dashboard.Activate()
        Fix-Visibility $script:dashboard
        $script:dashboard.Invalidate()   # full client repaint (bitmap caches re-blit)
        CLog "Show-ClassicDashboard: after-show Visible=$($script:dashboard.Visible) handle=$($script:dashboard.Handle)"
    } catch { CLog "show/activate failed: $($_.Exception.Message) | type: $($script:dashboard.GetType().Name) | stack: $($_.ScriptStackTrace)" }
}
function Update-StatusChip {
    # Keeps the header status chip in sync with $script:health ('green'/'yellow'/'red'),
    # with the worker's reason string as its tooltip (the "why degraded" answer).
    try {
        $chip = $script:statusChip
        if (-not $chip) { return }
        switch ($script:health) {
            'green'  { $chip.BackColor = $Col.chipOk;   $chip.ForeColor = $Col.chipOkFg;   $chip.Text = 'HEALTHY' }
            'yellow' { $chip.BackColor = $Col.chipWarn; $chip.ForeColor = $Col.chipWarnFg; $chip.Text = 'DEGRADED' }
            default  { $chip.BackColor = $Col.chipDown; $chip.ForeColor = $Col.chipDownFg; $chip.Text = 'DOWN' }
        }
        $why = [string]$script:healthWhy
        if (-not $why) { $why = 'all checks green' }
        if ($script:chipTip) { try { $script:chipTip.SetToolTip($chip, $why) } catch { try { $chip.SetToolTip($why) } catch {} } }
        else { try { $chip.SetToolTip($why) } catch {} }
    } catch { Log-Throttled 'status chip' $_.Exception.Message }
}
function Get-GatewayHeadTxt {
    # Wave A (G2): one 'remote: <verdict>' phrase for the dashboard head. The composite
    # verdict is projected by status.ps1 from the worker's probe ($script:gatewayState);
    # $null until the first probe -> 'pending', never throws (the head runs from load).
    # Wave B (S1+S2): append today's remote-access analytics (remoteToday/localToday/
    # unauth401/lastRemoteAgo) and the tailnet peer line - $script:gatewayAccess /
    # $script:gatewayPeers are $null until the worker's first probe (omit, never throw).
    # Get-SnapField/Get-OptInt (handoff-ui.ps1) are the one tolerant field pattern.
    $g = $script:gatewayState
    $txt = if (-not $g -or -not $g.verdict) { 'remote: pending' } else { "remote: $($g.verdict)" }
    $ga = $script:gatewayAccess
    if ($ga) {
        $rt = Get-OptInt (Get-SnapField $ga 'remoteToday')
        $lt = Get-OptInt (Get-SnapField $ga 'localToday')
        $u4 = Get-OptInt (Get-SnapField $ga 'unauth401')
        $txt += "  -  remote today $(if ($null -ne $rt) { $rt } else { '-' }), local today $(if ($null -ne $lt) { $lt } else { '-' }), 401s $(if ($null -ne $u4) { $u4 } else { '-' })"
        $lra = Get-SnapField $ga 'lastRemoteAgo'
        if ($lra) { $txt += "  -  last remote $lra" }
    }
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
        if ($pn.Count -gt 0) {
            # NB: ToArray, NOT @() - the MaybeDebase binder regression (AGENTS.md
            # Pitfalls) bites @($list) inside compiled handlers, and the head runs
            # from the poll-tick handler.
            $arr = $pn.ToArray()
            $take = [math]::Min(3, $arr.Count)
            $shown = New-Object System.Collections.Generic.List[string]
            for ($i = 0; $i -lt $take; $i++) { $shown.Add($arr[$i]) }
            $moreTxt = if ($arr.Count -gt 3) { ", +$($arr.Count - 3) more" } else { '' }
            $txt += "  -  peers: $($shown -join ', ')$moreTxt"
        }
    }
    return $txt
}
function Update-DashboardHead {
    if (-not $script:dashboard -or -not $script:dashboard.Visible) { return }
    # Status chip rides the same guard: refresh before the branch logic so it always
    # reflects the current $script:health + $script:healthWhy, whichever branch runs.
    Update-StatusChip
    if ($script:op -eq 'handoff' -and -not $script:statusOk) {
        $script:lblHead1.Text = "Handoff in progress ($script:hoDirection) - the server is switching; this can take several minutes"
        $script:lblHead1.ForeColor = $Col.amber
        $script:lblHead2.Text = (Get-HoLastLine)
        # Wave B S6: the remote/local in-flight split rides the head ('' until the
        # gateway probe lands - the label never changes shape before the data exists).
        $hoSplit = Get-HoRemoteSplitTxt
        $script:lblHead3.Text = "Charts keep sampling; they resume when the new backend answers on port 8081.  -  $(Get-GatewayHeadTxt)$(if ($hoSplit) { "  -  $hoSplit" } else { '' })"
        return
    }
    if (-not $script:statusOk) {
        $script:lblHead1.Text = "Server is NOT RESPONDING (127.0.0.1:8081, last mode: $($script:mode))"
        $script:lblHead1.ForeColor = $Col.red
        $script:lblHead2.Text = 'Use the tray menu to start it, or check the launcher terminal.'
        $rem = Get-GatewayHeadTxt
        $script:lblHead3.Text = $(if ($script:healthWhy) { "$($script:healthWhy)  -  $rem" } else { $rem })
        return
    }
    $s = $script:status
    if ($script:mode -eq 'strata') {
        $script:lblHead1.ForeColor = $Col.text
        $loadTxt = if ($s.loaded) { 'decode ' + (FmtNum $s.last_timings.predicted_per_second) + ' t/s' } else { 'decode -' }
        $ppTxt = if ($s.last_timings.prompt_per_second) { 'prefill ' + (FmtNum $s.last_timings.prompt_per_second) + ' t/s' } else { 'prefill -' }
        $accTxt = if ($s.last_timings.draft_n -gt 0) { 'acc ' + (FmtNum (100.0 * [double]$s.last_timings.draft_n_accepted / [double]$s.last_timings.draft_n)) + '%' } else { 'acc -' }
        $expertTxt = if ($null -ne $script:expertHit) { 'expert cache ' + (FmtNum $script:expertHit) + '%' } else { '' }
        $script:lblHead1.Text = "Strata $($s.model)  -  handoff on port 8081  -  $(if ($s.loaded) { 'loaded' } else { 'not loaded' })"
        # Cost comparison (2026-12-16): the compact cloud-vs-local phrase (the web
        # panel carries the full comparison + the model selector). '' until composable
        # (the try/catch also covers a harness/tree where cost.ps1 was not sourced).
        $costTxt = ''
        try { $costTxt = Get-CostHeadTxt } catch { $costTxt = '' }
        $script:lblHead2.Text = "$loadTxt  -  $ppTxt  -  $accTxt  -  $(Get-MemTxt)  $expertTxt$(if ($costTxt) { "  -  $costTxt" } else { '' })"
        $inFlight = 0
        if ($s.activity -and $s.activity.PSObject.Properties['in_flight']) { $inFlight = [int]$s.activity.in_flight }
        $serving = 0
        if ($s.concurrency -and $s.concurrency.PSObject.Properties['serving']) { $serving = [int]$s.concurrency.serving }
        $lastAt = if ($s.activity -and $s.activity.PSObject.Properties['last_request_at'] -and $s.activity.last_request_at) { Format-Ago $s.activity.last_request_at } else { 'n/a' }
        $why = if ($script:healthWhy) { "  -  $($script:healthWhy)" } else { '' }
        $script:lblHead3.Text = "requests $($s.activity.requests)  -  last request $lastAt  -  serving $serving, in flight $inFlight  -  gaps today $($script:gapToday) (Basalt-era)  -  RAM alerts $($script:ramToday) (Basalt-era)  -  $(Get-GatewayHeadTxt)$why"
        return
    }
    $script:lblHead1.ForeColor = $Col.text
    $loadTxt = if ($s.loaded) { 'decode ' + (FmtNum $(if ($script:liveRate) { $script:liveRate } else { $s.last_timings.predicted_per_second })) + ' t/s' } else { 'decode -' }
    $ppTxt = if ($s.last_timings.prompt_per_second) { 'prefill ' + (FmtNum $s.last_timings.prompt_per_second) + ' t/s' } else { 'prefill -' }
    $accTxt = if ($s.last_timings.draft_n -gt 0) { 'acc ' + (FmtNum (100.0 * [double]$s.last_timings.draft_n_accepted / [double]$s.last_timings.draft_n)) + '%' } else { 'acc -' }
    $hitTxt = if ($script:lastDone -and $null -ne $script:lastDone.hit) { 'cache hit ' + (FmtNum $script:lastDone.hit) + '%' } else { 'cache hit -' }
    $expertTxt = if ($null -ne $script:expertHit) { 'expert cache ' + (FmtNum $script:expertHit) + '%' } else { '' }
    $script:lblHead1.Text = "Basalt $($s.engine)  -  $($s.model)  -  $(if ($s.loaded) { 'loaded' } else { 'not loaded' })"
    # Cost comparison (2026-12-16): same guarded compact phrase as the strata branch.
    $costTxt = ''
    try { $costTxt = Get-CostHeadTxt } catch { $costTxt = '' }
    $script:lblHead2.Text = "$loadTxt  -  $ppTxt  -  $accTxt  -  $hitTxt  -  $(Get-MemTxt)  $expertTxt$(if ($costTxt) { "  -  $costTxt" } else { '' })"
    $why = if ($script:healthWhy) { "  -  $($script:healthWhy)" } else { '' }
    # 2026-12-19: in-app update notice while an engine update is pending (tray tooltip
    # + menu item + Windows notification are the other surfaces).
    $updTxt = if ($script:state.engine -and $script:state.engine.notified) { "  -  UPDATE: Basalt $($script:state.engine.notified) available" } else { '' }
    $script:lblHead3.Text = "requests $($s.activity.requests)  -  last request $(Format-Ago $s.activity.last_request_at)  -  serving $($s.concurrency.serving), queued $($s.concurrency.queued)  -  gaps today $($script:gapToday)  -  RAM alerts $($script:ramToday)  -  $(Get-GatewayHeadTxt)$why$updTxt"
}
