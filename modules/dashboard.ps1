# basalt-companion module: dashboard window, charts, timeline, visibility watchdog (entry: basalt-companion.ps1)
# Moved verbatim from the monolith (original lines 540-820) in the module-split refactor.
# Dot-sourced by the entry script - never run standalone.
# Visual-fidelity pass (2026-12-12): Segoe UI Variable font helper, smooth Catmull-Rom
# spline charts with gradient fills + hover crosshair, rounded panel regions, status
# chip. Behaviour, coordinate semantics and every cross-module function signature
# (New-Dashboard, Update-DashboardHead, Show-Dashboard, Fix-Visibility, Layout-Dashboard)
# are unchanged; the load-bearing visibility hack in Fix-Visibility is untouched.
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
$script:uiFontFamily = 'Segoe UI'
try {
    $uiFontNames = @((New-Object System.Drawing.Text.InstalledFontCollection).Families | ForEach-Object { $_.Name })
    if ($uiFontNames -contains 'Segoe UI Variable Text') { $script:uiFontFamily = 'Segoe UI Variable Text' }
    elseif ($uiFontNames -contains 'Segoe UI Variable')  { $script:uiFontFamily = 'Segoe UI Variable' }
} catch { }
function New-UiFont([float]$size, [System.Drawing.FontStyle]$style = [System.Drawing.FontStyle]::Regular) {
    return New-Object System.Drawing.Font($script:uiFontFamily, $size, $style)
}

# ---------- rounded geometry (fidelity pass) ----------
function New-RoundedRectPath([float]$x, [float]$y, [float]$rw, [float]$rh, [int]$radius) {
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = [single]([math]::Max([double](2 * $radius), 2.0))
    $path.AddArc([single]$x, [single]$y, $d, $d, 180, 90)
    $path.AddArc([single]($x + $rw - $d), [single]$y, $d, $d, 270, 90)
    $path.AddArc([single]($x + $rw - $d), [single]($y + $rh - $d), $d, $d, 0, 90)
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

function New-Chart([string]$title, [string]$field, [System.Drawing.Color]$color, [double]$fixedMax, [string]$unit) {
    $p = New-Object System.Windows.Forms.Panel
    Set-DoubleBuffered $p
    $p.BackColor = $Col.panel
    # Tag keeps its original keys; the hover keys below are additive (fidelity pass).
    $p.Tag = @{ Title = $title; Field = $field; Color = $color; Max = $fixedMax; Unit = $unit; HoverX = -1.0; HoverY = -1.0; HoverT0 = [datetime]::MinValue }
    $p.Add_Paint({ param($sender, $e) Draw-Chart $sender $e })
    # Hover tracking (fidelity pass): store the nearest-sample hover point in Tag,
    # throttled to ~10/s; MouseLeave clears it. Painted on the next paint cycle.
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
    Set-RoundedRegion $p 10
    return $p
}
function Draw-Chart($panel, $e) {
    $t = $panel.Tag
    $g = $e.Graphics
    $w = $panel.Width; $h = $panel.Height
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.Clear($Col.panel)
    $fontT = New-UiFont 9.5 ([System.Drawing.FontStyle]::Bold)
    $fontV = New-UiFont 11 ([System.Drawing.FontStyle]::Bold)
    $fontM = New-UiFont 7.5
    try {
        $g.DrawString($t.Title, $fontT, (New-Object System.Drawing.SolidBrush($Col.muted)), 10, 6)
        $cut = (Get-Date).AddMinutes(-60)
        $pts = @($script:samples | Where-Object { $_.ts -gt $cut -and ($null -ne $_.($t.Field)) })
        # Current-value readout as a chip (fidelity pass): rounded background, value in
        # the series colour, unit in muted. Falls back to the plain right-aligned text
        # when the panel is too narrow for chip + title to coexist.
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
            $brushChip = New-Object System.Drawing.SolidBrush($Col.hoverBg)
            $penChip = New-Object System.Drawing.Pen($Col.panelBorder, 1)
            $g.FillPath($brushChip, $chipPath); $g.DrawPath($penChip, $chipPath)
            $rVal = New-Object System.Drawing.RectangleF([single]($chipX + $chipPad), 6.0, [single]([math]::Max($valW - 4, 4)), 24.0)
            $g.DrawString($valStr, $fontV, (New-Object System.Drawing.SolidBrush($t.Color)), $rVal, $fmt)
            if ($unitStr) {
                $rUnit = New-Object System.Drawing.RectangleF([single]($chipX + $chipPad + $valW), 6.0, [single]([math]::Max($unitW + 2, 4)), 24.0)
                $g.DrawString($unitStr, $fontM, (New-Object System.Drawing.SolidBrush($Col.muted)), $rUnit, $fmt)
            }
            $brushChip.Dispose(); $penChip.Dispose(); $chipPath.Dispose()
        } else {
            $g.DrawString((("{0} {1}" -f $valStr, $unitStr).Trim()), $fontV, (New-Object System.Drawing.SolidBrush($t.Color)), (New-Object System.Drawing.RectangleF([single]($w - 250), 4, 240, 24)), $fmt)
        }
        # Left margin widened (was 10) so the right-aligned y-axis labels fit cleanly.
        $x0 = 26.0; $x1 = $w - 10.0; $y0 = 26.0; $y1 = $h - 16.0
        $penGrid = New-Object System.Drawing.Pen($Col.grid, 1)
        $g.DrawLine($penGrid, [single]$x0, [single]$y1, [single]$x1, [single]$y1); $penGrid.Dispose()
        if ($pts.Count -lt 2) {
            $g.DrawString('waiting for traffic...', $fontM, (New-Object System.Drawing.SolidBrush($Col.muted)), [single]($x0 + 6), [single](($y0 + $y1) / 2 - 8))
            return
        }
        $maxV = 0.0
        foreach ($pt in $pts) { $v = [double]$pt.($t.Field); if ($v -gt $maxV) { $maxV = $v } }
        $ymax = if ($t.Max -gt 0) { $t.Max } else { [math]::Max($maxV * 1.15, 1.0) }
        # Horizontal gridlines at 25/50/75% of ymax with small right-aligned y labels.
        foreach ($frac in @(0.25, 0.5, 0.75)) {
            $gy = $y1 - ($y1 - $y0) * $frac
            $penG = New-Object System.Drawing.Pen($Col.grid, 1)
            $g.DrawLine($penG, [single]$x0, [single]$gy, [single]$x1, [single]$gy); $penG.Dispose()
            $lbl = ('{0:0.##}' -f ($ymax * $frac))
            $sz = $g.MeasureString($lbl, $fontM)
            $g.DrawString($lbl, $fontM, (New-Object System.Drawing.SolidBrush($Col.muted)), [single]($x0 - 4 - [double]$sz.Width), [single]($gy - [double]$sz.Height / 2))
        }
        $t0 = $pts[0].ts; $t1 = $pts[$pts.Count - 1].ts
        $span = [math]::Max(($t1 - $t0).TotalSeconds, 1)
        # Sample positions (same mapping as before; kept so the hover crosshair can
        # snap to the same x the curve uses).
        $xs = New-Object System.Collections.Generic.List[double]
        $ys = New-Object System.Collections.Generic.List[double]
        foreach ($pt in $pts) {
            $xs.Add($x0 + ($x1 - $x0) * (($pt.ts - $t0).TotalSeconds / $span))
            $ys.Add($y1 - ($y1 - $y0) * ([math]::Min([double]$pt.($t.Field) / $ymax, 1.0)))
        }
        $curvePts = [System.Drawing.PointF[]]::new($pts.Count)
        for ($i = 0; $i -lt $pts.Count; $i++) { $curvePts[$i] = New-Object System.Drawing.PointF([single]$xs[$i], [single]$ys[$i]) }
        # Smooth Catmull-Rom curve; the fill path follows the very same curve.
        # NB: pwsh 7's System.Drawing.Common has NO GraphicsPath(GraphicsPath) copy
        # constructor (the live log caught it) - rebuild the spline into the fill
        # path instead of copying.
        $path = New-Object System.Drawing.Drawing2D.GraphicsPath
        Add-CatmullRomSpline $path $curvePts
        $fill = New-Object System.Drawing.Drawing2D.GraphicsPath
        Add-CatmullRomSpline $fill $curvePts
        $fill.AddLine([single]$xs[$pts.Count - 1], [single]$y1, [single]$xs[$pts.Count - 1], [single]$y1)
        $fill.AddLine([single]$x0, [single]$y1, [single]$x0, [single]$y1)
        $fill.CloseFigure()
        # Gradient area fill: ~22% alpha at the curve down to ~2% at the baseline.
        $rectGrad = New-Object System.Drawing.RectangleF([single]$x0, [single]$y0, [single]($x1 - $x0), [single]($y1 - $y0))
        $cTop = [System.Drawing.Color]::FromArgb(56, $t.Color.R, $t.Color.G, $t.Color.B)
        $cBot = [System.Drawing.Color]::FromArgb(5, $t.Color.R, $t.Color.G, $t.Color.B)
        $brushFill = New-Object System.Drawing.Drawing2D.LinearGradientBrush($rectGrad, $cTop, $cBot, [System.Drawing.Drawing2D.LinearGradientMode]::Vertical)
        $penLine = New-Object System.Drawing.Pen($t.Color, 2)
        $g.FillPath($brushFill, $fill)
        $g.DrawPath($penLine, $path)
        $brushFill.Dispose(); $penLine.Dispose(); $path.Dispose(); $fill.Dispose()
        $g.DrawString('-60m', $fontM, (New-Object System.Drawing.SolidBrush($Col.muted)), [single]$x0, [single]($y1 + 3))
        $g.DrawString('now', $fontM, (New-Object System.Drawing.SolidBrush($Col.muted)), [single]($x1 - 24), [single]($y1 + 3))
        # Hover crosshair + value box (fidelity pass): nearest sample to the cursor,
        # subtle vertical line + dot on the curve, and a rounded time+value callout
        # that flips sides near the right edge. MouseLeave clears Tag.HoverX.
        $hoverX = if ($t.ContainsKey('HoverX')) { [double]$t['HoverX'] } else { -1.0 }
        if ($hoverX -ge $x0 -and $hoverX -le $x1) {
            $bestD = [double]::MaxValue; $bestI = 0; $bestX = $hoverX
            for ($i = 0; $i -lt $xs.Count; $i++) {
                $d = [math]::Abs($xs[$i] - $hoverX)
                if ($d -lt $bestD) { $bestD = $d; $bestI = $i; $bestX = $xs[$i] }
            }
            $hoverY = if ($t.ContainsKey('HoverY')) { [double]$t['HoverY'] } else { -1.0 }
            if ($hoverY -lt 0) { $hoverY = ($y0 + $y1) / 2 }
            $penCross = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(110, $Col.muted.R, $Col.muted.G, $Col.muted.B), 1)
            $g.DrawLine($penCross, [single]$bestX, [single]$y0, [single]$bestX, [single]$y1)
            $penCross.Dispose()
            $brushDot = New-Object System.Drawing.SolidBrush($t.Color)
            $g.FillEllipse($brushDot, [single]($bestX - 3), [single]($ys[$bestI] - 3), 6, 6)
            $brushDot.Dispose()
            $fontB = New-UiFont 8 ([System.Drawing.FontStyle]::Bold)
            $timeTxt = $pts[$bestI].ts.ToString('HH:mm')
            $valHov = ('{0:0.##} {1}' -f [double]$pts[$bestI].($t.Field), $t.Unit)
            $boxW = [math]::Max([double]$g.MeasureString($timeTxt, $fontB).Width, [double]$g.MeasureString($valHov, $fontB).Width) + 20
            $boxH = 40.0
            $bx = $hoverX + 14
            if ($bx + $boxW -gt $x1) { $bx = $hoverX - $boxW - 14 }
            if ($bx -lt $x0) { $bx = $x0 }
            $by = [math]::Max($y0, [math]::Min($hoverY - $boxH / 2, $y1 - $boxH))
            $boxPath = New-RoundedRectPath ([single]$bx) ([single]$by) ([single]$boxW) ([single]$boxH) 6
            $brushBox = New-Object System.Drawing.SolidBrush($Col.hoverBg)
            $penBox = New-Object System.Drawing.Pen($Col.panelBorder, 1)
            $g.FillPath($brushBox, $boxPath); $g.DrawPath($penBox, $boxPath)
            $g.DrawString($timeTxt, $fontB, (New-Object System.Drawing.SolidBrush($Col.muted)), [single]($bx + 10), [single]($by + 5))
            $g.DrawString($valHov, $fontB, (New-Object System.Drawing.SolidBrush($t.Color)), [single]($bx + 10), [single]($by + 21))
            $brushBox.Dispose(); $penBox.Dispose(); $boxPath.Dispose(); $fontB.Dispose()
        }
    } catch { Log-Throttled 'chart paint' $_.Exception.Message }
    finally { $fontT.Dispose(); $fontV.Dispose(); $fontM.Dispose() }
}
function New-Timeline {
    $p = New-Object System.Windows.Forms.Panel
    Set-DoubleBuffered $p
    $p.BackColor = $Col.panel
    $p.Add_Paint({ param($sender, $e) Draw-Timeline $sender $e })
    Set-RoundedRegion $p 10
    return $p
}
# One timeline event marker: a soft wide halo + a crisp core, each a vertical gradient
# whose alpha fades to 0 at the top and bottom edges (glow look instead of flat pens).
function Draw-TimelineMarker($g, [double]$x, [double]$yT, [double]$yB, [System.Drawing.Color]$c, [double]$coreW, [int]$coreAlpha) {
    $mkH = [single]($yB - $yT)
    $cEdge = [System.Drawing.Color]::FromArgb(0, $c.R, $c.G, $c.B)
    foreach ($pass in @(@{ w = $coreW + 6.0; a = [int]($coreAlpha * 0.22) }, @{ w = $coreW; a = $coreAlpha })) {
        $rect = New-Object System.Drawing.RectangleF([single]($x - $pass.w / 2), [single]$yT, [single]$pass.w, $mkH)
        $cMid = [System.Drawing.Color]::FromArgb($pass.a, $c.R, $c.G, $c.B)
        $brush = New-Object System.Drawing.Drawing2D.LinearGradientBrush($rect, $cEdge, $cMid, [System.Drawing.Drawing2D.LinearGradientMode]::Vertical)
        $blend = New-Object System.Drawing.Drawing2D.ColorBlend
        $blend.Colors = @($cEdge, $cMid, $cEdge)
        $blend.Positions = @(0.0, 0.5, 1.0)
        $brush.InterpolationColors = $blend
        $g.FillRectangle($brush, $rect)
        $brush.Dispose()
    }
}
function Draw-Timeline($panel, $e) {
    $g = $e.Graphics; $w = $panel.Width; $h = $panel.Height
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.Clear($Col.panel)
    $fontT = New-UiFont 9.5 ([System.Drawing.FontStyle]::Bold)
    $fontM = New-UiFont 8
    try {
        $g.DrawString("decode-gap warnings today: $($script:gapToday)   RAM alerts today: $($script:ramToday)", $fontT, (New-Object System.Drawing.SolidBrush($Col.text)), 10, 6)
        # Legend chips (fidelity pass): small rounded colour swatches instead of plain text.
        $legend1 = 'decode gap > 50 ms (engine log)'
        $legend2 = 'RAM low/critical or conversation dropped'
        $brushMuted = New-Object System.Drawing.SolidBrush($Col.muted)
        $sz1 = $g.MeasureString($legend1, $fontM); $sz2 = $g.MeasureString($legend2, $fontM)
        $lx = 10.0
        foreach ($pair in @(@($Col.red, $legend1, [double]$sz1.Width), @($Col.darkred, $legend2, [double]$sz2.Width))) {
            $swatch = New-RoundedRectPath ([single]$lx) 27.0 10.0 10.0 3
            $brushSw = New-Object System.Drawing.SolidBrush($pair[0])
            $g.FillPath($brushSw, $swatch); $swatch.Dispose(); $brushSw.Dispose()
            $g.DrawString($pair[1], $fontM, $brushMuted, [single]($lx + 16), 24.5)
            $lx += 16 + [double]$pair[2] + 26
        }
        $brushMuted.Dispose()
        $x0 = 10.0; $x1 = $w - 10.0; $yT = 44.0; $yB = $h - 14.0
        $penGrid = New-Object System.Drawing.Pen($Col.grid, 1)
        $g.DrawLine($penGrid, [single]$x0, [single]$yB, [single]$x1, [single]$yB)
        # Faint vertical gridlines across the 12-hour window (same language as the charts).
        foreach ($frac in @(0.25, 0.5, 0.75)) {
            $gx = $x0 + ($x1 - $x0) * $frac
            $g.DrawLine($penGrid, [single]$gx, [single]$yT, [single]$gx, [single]$yB)
        }
        $penGrid.Dispose()
        $cut = (Get-Date).AddHours(-12)
        foreach ($ev in $script:gapEvents) {
            if ($ev -lt $cut) { continue }
            $x = $x0 + ($x1 - $x0) * (($ev - $cut).TotalHours / 12)
            Draw-TimelineMarker $g $x $yT $yB $Col.red 2.0 210
        }
        foreach ($ev in $script:ramEvents) {
            if ($ev -lt $cut) { continue }
            $x = $x0 + ($x1 - $x0) * (($ev - $cut).TotalHours / 12)
            Draw-TimelineMarker $g $x $yT $yB $Col.darkred 3.0 235
        }
        $g.DrawString('-12h', $fontM, (New-Object System.Drawing.SolidBrush($Col.muted)), [single]$x0, [single]($yB + 1))
        $g.DrawString('now', $fontM, (New-Object System.Drawing.SolidBrush($Col.muted)), [single]($x1 - 24), [single]($yB + 1))
    } catch { Log-Throttled 'timeline paint' $_.Exception.Message }
    finally { $fontT.Dispose(); $fontM.Dispose() }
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
        # them here - the panel sizes just changed above.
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
    $f.BackColor = $Col.bg
    $f.ClientSize = New-Object System.Drawing.Size(980, 590)
    $f.StartPosition = 'CenterScreen'
    $f.MinimumSize = New-Object System.Drawing.Size(430, 400)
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
    # Fill/text come from Update-StatusChip ($script:health), which runs on every
    # Update-DashboardHead call - it can never go stale.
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

    $script:chDecode  = New-Chart 'decode tok/s'             'decode'  $Col.green  500   't/s'
    $script:chPrefill = New-Chart 'prefill tok/s'            'prefill' $Col.blue   15000 't/s'
    $script:chAcc     = New-Chart 'draft acceptance'         'acc'     $Col.amber  100   '%'
    $script:chHit     = New-Chart 'conversation cache hit'   'hit'     $Col.violet 100   '%'
    $script:chRam     = New-Chart 'RAM used'                 'ram'     $Col.pink   64     'GiB'
    $script:chVram    = New-Chart 'VRAM used'                'vram'    $Col.cyan   16     'GiB'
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
function Show-Dashboard {
    if (-not ($script:dashboard -is [System.Windows.Forms.Form])) {
        try { $script:dashboard = New-Dashboard }
        catch { CLog "New-Dashboard failed: $($_.Exception.Message) | stack: $($_.ScriptStackTrace)"; return }
    }
    CLog "Show-Dashboard: dashboard type=$($script:dashboard.GetType().Name) before-show Visible=$($script:dashboard.Visible)"
    try {
        $script:dashboard.Show(); $script:dashboard.Activate()
        Fix-Visibility $script:dashboard
        CLog "Show-Dashboard: after-show Visible=$($script:dashboard.Visible) handle=$($script:dashboard.Handle)"
    } catch { CLog "show/activate failed: $($_.Exception.Message) | type: $($script:dashboard.GetType().Name) | stack: $($_.ScriptStackTrace)" }
}
function Update-StatusChip {
    # Keeps the header status chip in sync with $script:health ('green'/'yellow'/'red').
    try {
        $chip = $script:statusChip
        if (-not $chip) { return }
        switch ($script:health) {
            'green'  { $chip.BackColor = $Col.chipOk;   $chip.ForeColor = $Col.chipOkFg;   $chip.Text = 'HEALTHY' }
            'yellow' { $chip.BackColor = $Col.chipWarn; $chip.ForeColor = $Col.chipWarnFg; $chip.Text = 'DEGRADED' }
            default  { $chip.BackColor = $Col.chipDown; $chip.ForeColor = $Col.chipDownFg; $chip.Text = 'DOWN' }
        }
    } catch { Log-Throttled 'status chip' $_.Exception.Message }
}
function Update-DashboardHead {
    if (-not $script:dashboard -or -not $script:dashboard.Visible) { return }
    # Status chip rides the same guard (fidelity pass): refresh before the branch
    # logic so it always reflects the current $script:health, whichever branch runs.
    Update-StatusChip
    if ($script:op -eq 'handoff' -and -not $script:statusOk) {
        $script:lblHead1.Text = "Handoff in progress ($script:hoDirection) - the server is switching; this can take several minutes"
        $script:lblHead1.ForeColor = $Col.amber
        $script:lblHead2.Text = (Get-HoLastLine)
        $script:lblHead3.Text = 'Charts keep sampling; they resume when the new backend answers on port 8081.'
        return
    }
    if (-not $script:statusOk) {
        $script:lblHead1.Text = "Server is NOT RESPONDING (127.0.0.1:8081, last mode: $($script:mode))"
        $script:lblHead1.ForeColor = $Col.red
        $script:lblHead2.Text = 'Use the tray menu to start it, or check the launcher terminal.'
        $script:lblHead3.Text = ''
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
        $script:lblHead2.Text = "$loadTxt  -  $ppTxt  -  $accTxt  -  $(Get-MemTxt)  $expertTxt"
        $inFlight = 0
        if ($s.activity -and $s.activity.PSObject.Properties['in_flight']) { $inFlight = [int]$s.activity.in_flight }
        $serving = 0
        if ($s.concurrency -and $s.concurrency.PSObject.Properties['serving']) { $serving = [int]$s.concurrency.serving }
        $lastAt = if ($s.activity -and $s.activity.PSObject.Properties['last_request_at'] -and $s.activity.last_request_at) { Format-Ago $s.activity.last_request_at } else { 'n/a' }
        $script:lblHead3.Text = "requests $($s.activity.requests)  -  last request $lastAt  -  serving $serving, in flight $inFlight  -  gaps today $($script:gapToday) (Basalt-era)  -  RAM alerts $($script:ramToday) (Basalt-era)"
        return
    }
    $script:lblHead1.ForeColor = $Col.text
    $loadTxt = if ($s.loaded) { 'decode ' + (FmtNum $(if ($script:liveRate) { $script:liveRate } else { $s.last_timings.predicted_per_second })) + ' t/s' } else { 'decode -' }
    $ppTxt = if ($s.last_timings.prompt_per_second) { 'prefill ' + (FmtNum $s.last_timings.prompt_per_second) + ' t/s' } else { 'prefill -' }
    $accTxt = if ($s.last_timings.draft_n -gt 0) { 'acc ' + (FmtNum (100.0 * [double]$s.last_timings.draft_n_accepted / [double]$s.last_timings.draft_n)) + '%' } else { 'acc -' }
    $hitTxt = if ($null -ne $script:lastDone.hit) { 'cache hit ' + (FmtNum $script:lastDone.hit) + '%' } else { 'cache hit -' }
    $expertTxt = if ($null -ne $script:expertHit) { 'expert cache ' + (FmtNum $script:expertHit) + '%' } else { '' }
    $script:lblHead1.Text = "Basalt $($s.engine)  -  $($s.model)  -  $(if ($s.loaded) { 'loaded' } else { 'not loaded' })"
    $script:lblHead2.Text = "$loadTxt  -  $ppTxt  -  $accTxt  -  $hitTxt  -  $(Get-MemTxt)  $expertTxt"
    $script:lblHead3.Text = "requests $($s.activity.requests)  -  last request $(Format-Ago $s.activity.last_request_at)  -  serving $($s.concurrency.serving), queued $($s.concurrency.queued)  -  gaps today $($script:gapToday)  -  RAM alerts $($script:ramToday)"
}