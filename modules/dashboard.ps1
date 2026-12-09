# basalt-companion module: dashboard window, charts, timeline, visibility watchdog (entry: basalt-companion.ps1)
# Moved verbatim from the monolith (original lines 540-820) in the module-split refactor.
# Dot-sourced by the entry script - never run standalone.
# ---------- dashboard drawing ----------
function Set-DoubleBuffered($ctrl) {
    $pi = [System.Windows.Forms.Control].GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'NonPublic,Instance')
    $pi.SetValue($ctrl, $true)
}
function New-Chart([string]$title, [string]$field, [System.Drawing.Color]$color, [double]$fixedMax, [string]$unit) {
    $p = New-Object System.Windows.Forms.Panel
    Set-DoubleBuffered $p
    $p.BackColor = $Col.panel
    $p.Tag = @{ Title = $title; Field = $field; Color = $color; Max = $fixedMax; Unit = $unit }
    $p.Add_Paint({ param($sender, $e) Draw-Chart $sender $e })
    return $p
}
function Draw-Chart($panel, $e) {
    $t = $panel.Tag
    $g = $e.Graphics
    $w = $panel.Width; $h = $panel.Height
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.Clear($Col.panel)
    $fontT = New-Object System.Drawing.Font('Segoe UI', 9.5, [System.Drawing.FontStyle]::Bold)
    $fontV = New-Object System.Drawing.Font('Segoe UI', 11, [System.Drawing.FontStyle]::Bold)
    $fontM = New-Object System.Drawing.Font('Segoe UI', 7.5)
    try {
        $g.DrawString($t.Title, $fontT, (New-Object System.Drawing.SolidBrush($Col.muted)), 10, 6)
        $cut = (Get-Date).AddMinutes(-60)
        $pts = @($script:samples | Where-Object { $_.ts -gt $cut -and ($null -ne $_.($t.Field)) })
        if ($pts.Count -gt 0) {
            $cur = [double]$pts[$pts.Count - 1].($t.Field)
            $valTxt = ('{0:0.##} {1}' -f $cur, $t.Unit)
        } else { $valTxt = 'no data' }
        $fmt = New-Object System.Drawing.StringFormat
        $fmt.Alignment = [System.Drawing.StringAlignment]::Far
        $g.DrawString($valTxt, $fontV, (New-Object System.Drawing.SolidBrush($t.Color)), (New-Object System.Drawing.RectangleF([single]($w - 250), 4, 240, 24)), $fmt)
        $x0 = 10.0; $x1 = $w - 10.0; $y0 = 26.0; $y1 = $h - 16.0
        $penGrid = New-Object System.Drawing.Pen($Col.grid, 1)
        $g.DrawLine($penGrid, [single]$x0, [single]$y1, [single]$x1, [single]$y1); $penGrid.Dispose()
        if ($pts.Count -lt 2) {
            $g.DrawString('waiting for traffic...', $fontM, (New-Object System.Drawing.SolidBrush($Col.muted)), [single]($x0 + 6), [single](($y0 + $y1) / 2 - 8))
            return
        }
        $maxV = 0.0
        foreach ($pt in $pts) { $v = [double]$pt.($t.Field); if ($v -gt $maxV) { $maxV = $v } }
        $ymax = if ($t.Max -gt 0) { $t.Max } else { [math]::Max($maxV * 1.15, 1.0) }
        $t0 = $pts[0].ts; $t1 = $pts[$pts.Count - 1].ts
        $span = [math]::Max(($t1 - $t0).TotalSeconds, 1)
        $path = New-Object System.Drawing.Drawing2D.GraphicsPath
        $fill = New-Object System.Drawing.Drawing2D.GraphicsPath
        $prevX = 0.0; $prevY = 0.0; $first = $true
        foreach ($pt in $pts) {
            $x = $x0 + ($w - 20) * (($pt.ts - $t0).TotalSeconds / $span)
            $y = $y1 - ($y1 - $y0) * ([math]::Min([double]$pt.($t.Field) / $ymax, 1.0))
            if ($first) {
                $path.AddLine([single]$x, [single]$y, [single]$x, [single]$y)
                $fill.AddLine([single]$x, [single]$y, [single]$x, [single]$y)
                $first = $false
            } else {
                $path.AddLine([single]$prevX, [single]$prevY, [single]$x, [single]$y)
                $fill.AddLine([single]$prevX, [single]$prevY, [single]$x, [single]$y)
            }
            $prevX = $x; $prevY = $y
        }
        $fill.AddLine([single]$prevX, [single]$y1, [single]$prevX, [single]$y1)
        $fill.AddLine([single]$x0, [single]$y1, [single]$x0, [single]$y1)
        $fill.CloseFigure()
        $brushFill = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(46, $t.Color.R, $t.Color.G, $t.Color.B))
        $penLine = New-Object System.Drawing.Pen($t.Color, 2)
        $g.FillPath($brushFill, $fill)
        $g.DrawPath($penLine, $path)
        $brushFill.Dispose(); $penLine.Dispose(); $path.Dispose(); $fill.Dispose()
        $g.DrawString(('{0:0.##}' -f $ymax), $fontM, (New-Object System.Drawing.SolidBrush($Col.muted)), 2, ($y0 - 2))
        $g.DrawString('0', $fontM, (New-Object System.Drawing.SolidBrush($Col.muted)), 2, ($y1 - 12))
        $g.DrawString('-60m', $fontM, (New-Object System.Drawing.SolidBrush($Col.muted)), [single]$x0, [single]($y1 + 3))
        $g.DrawString('now', $fontM, (New-Object System.Drawing.SolidBrush($Col.muted)), [single]($x1 - 24), [single]($y1 + 3))
    } catch { Log-Throttled 'chart paint' $_.Exception.Message }
    finally { $fontT.Dispose(); $fontV.Dispose(); $fontM.Dispose() }
}
function New-Timeline {
    $p = New-Object System.Windows.Forms.Panel
    Set-DoubleBuffered $p
    $p.BackColor = $Col.panel
    $p.Add_Paint({ param($sender, $e) Draw-Timeline $sender $e })
    return $p
}
function Draw-Timeline($panel, $e) {
    $g = $e.Graphics; $w = $panel.Width; $h = $panel.Height
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.Clear($Col.panel)
    $fontT = New-Object System.Drawing.Font('Segoe UI', 9.5, [System.Drawing.FontStyle]::Bold)
    $fontM = New-Object System.Drawing.Font('Segoe UI', 8)
    try {
        $g.DrawString("decode-gap warnings today: $($script:gapToday)   RAM alerts today: $($script:ramToday)", $fontT, (New-Object System.Drawing.SolidBrush($Col.text)), 10, 6)
        $g.DrawString('red = gap > 50 ms (engine log)    dark = RAM low/critical or conversation dropped', $fontM, (New-Object System.Drawing.SolidBrush($Col.muted)), 10, 26)
        $x0 = 10.0; $x1 = $w - 10.0; $yT = 44.0; $yB = $h - 14.0
        $penGrid = New-Object System.Drawing.Pen($Col.grid, 1)
        $g.DrawLine($penGrid, [single]$x0, [single]$yB, [single]$x1, [single]$yB); $penGrid.Dispose()
        $cut = (Get-Date).AddHours(-12)
        foreach ($ev in $script:gapEvents) {
            if ($ev -lt $cut) { continue }
            $x = $x0 + ($x1 - $x0) * (($ev - $cut).TotalHours / 12)
            $pen = New-Object System.Drawing.Pen($Col.red, 2)
            $g.DrawLine($pen, [single]$x, [single]$yT, [single]$x, [single]$yB); $pen.Dispose()
        }
        foreach ($ev in $script:ramEvents) {
            if ($ev -lt $cut) { continue }
            $x = $x0 + ($x1 - $x0) * (($ev - $cut).TotalHours / 12)
            $pen = New-Object System.Drawing.Pen($Col.darkred, 3)
            $g.DrawLine($pen, [single]$x, [single]$yT, [single]$x, [single]$yB); $pen.Dispose()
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
    $script:lblHead1.Font = New-Object System.Drawing.Font('Segoe UI', 12, [System.Drawing.FontStyle]::Bold)
    $script:lblHead1.ForeColor = $Col.text
    $script:lblHead1.AutoSize = $true
    $script:lblHead1.Location = New-Object System.Drawing.Point(12, 10)
    $f.Controls.Add($script:lblHead1)
    $script:lblHead2 = New-Object System.Windows.Forms.Label
    $script:lblHead2.Font = New-Object System.Drawing.Font('Segoe UI', 9.5)
    $script:lblHead2.ForeColor = $Col.muted
    $script:lblHead2.AutoSize = $true
    $script:lblHead2.Location = New-Object System.Drawing.Point(12, 38)
    $f.Controls.Add($script:lblHead2)
    $script:lblHead3 = New-Object System.Windows.Forms.Label
    $script:lblHead3.Font = New-Object System.Drawing.Font('Segoe UI', 8.5)
    $script:lblHead3.ForeColor = $Col.muted
    $script:lblHead3.AutoSize = $true
    $script:lblHead3.Location = New-Object System.Drawing.Point(12, 60)
    $f.Controls.Add($script:lblHead3)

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
function Update-DashboardHead {
    if (-not $script:dashboard -or -not $script:dashboard.Visible) { return }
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
