# basalt-companion module: dashboard window geometry preservation (final feature,
# user-requested 2026-12-13, after the MoSCoW Must tier). Remembers each dashboard
# window's size + place across restarts: state.json carries
#   dashboardGeom = { wv2: {x,y,w,h} | $null, classic: {x,y,w,h} | $null }
# (M4-migrated to $null on older files; both keys default $null). The MoveEnd-style
# save is Register-DashboardGeomSave: Control exposes NO MoveEnd event, so the
# LocationChanged/SizeChanged pair feeds a 400 ms Forms.Timer debounce - drag/resize
# bursts collapse into ONE Save-State after the user stops. New-Dashboard /
# Show-Wv2Dashboard restore via Restore-DashboardGeom. A record that is not sane
# (missing/non-numeric fields, out of bounds, or fully off every monitor - the
# virtual-screen intersection test) is ignored and the window centers as before, so
# a monitor change can never strand the dashboard off-screen. Dot-sourced by the
# entry script after state.ps1; never run standalone.
function Get-DashboardGeom([string]$which) {
    # Validated geometry record @{x;y;w;h} for $which ('wv2'|'classic'), or $null.
    try {
        $g = $script:state.dashboardGeom
        if ($null -eq $g) { return $null }
        if (-not ($g.PSObject.Properties.Name -contains $which)) { return $null }
        $v = $g.$which
        if ($null -eq $v) { return $null }
        foreach ($k in @('x', 'y', 'w', 'h')) {
            if (-not $v.PSObject.Properties[$k]) { return $null }
            $n = 0.0
            try { $n = [double]$v.$k } catch { return $null }
            if ([double]::IsNaN($n)) { return $null }
        }
        if ($v.w -lt 200 -or $v.h -lt 150 -or $v.w -gt 20000 -or $v.h -gt 20000) { return $null }
        return @{ x = [int]$v.x; y = [int]$v.y; w = [int]$v.w; h = [int]$v.h }
    } catch { return $null }
}
function Restore-DashboardGeom([string]$which, $form) {
    # Apply the saved geometry to $form. The caller keeps StartPosition=CenterScreen
    # as the fallback (a missing/insane record leaves it untouched). Never throws -
    # a geometry hiccup must not break window creation.
    try {
        $g = Get-DashboardGeom $which
        if (-not $g) { return }
        $vs = [System.Windows.Forms.SystemInformation]::VirtualScreen
        $rect = New-Object System.Drawing.Rectangle($g.x, $g.y, $g.w, $g.h)
        if (-not $rect.IntersectsWith($vs)) {
            CLog "dashboard-geom: saved rect ($($g.x),$($g.y) $($g.w)x$($g.h)) misses every monitor - centering $which"
            return
        }
        $form.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
        $form.Location = New-Object System.Drawing.Point($g.x, $g.y)
        $form.Size = New-Object System.Drawing.Size($g.w, $g.h)
    } catch { try { CLog "dashboard-geom restore: $($_.Exception.Message)" } catch { } }
}
function Set-DashboardGeom([string]$which, $form) {
    # Capture $form's bounds into state.json (the MoveEnd/ResizeEnd handlers).
    # Skipped while minimized (the minimized rect is not a useful place). Never
    # throws into the message loop.
    try {
        if ($null -eq $form -or $form.IsDisposed) { return }
        if ($form.WindowState -eq [System.Windows.Forms.FormWindowState]::Minimized) { return }
        $b = $form.Bounds
        $rec = [pscustomobject]@{ x = [int]$b.X; y = [int]$b.Y; w = [int]$b.Width; h = [int]$b.Height }
        $g = $script:state.dashboardGeom
        if ($null -eq $g) { $g = [pscustomobject]@{ wv2 = $null; classic = $null } }
        if (-not ($g.PSObject.Properties.Name -contains $which)) { $g | Add-Member -NotePropertyName $which -NotePropertyValue $null -Force }
        $g.$which = $rec
        $script:state.dashboardGeom = $g
        Save-State
    } catch { try { CLog "dashboard-geom save: $($_.Exception.Message)" } catch { } }
}
function Register-DashboardGeomSave([string]$which, $form) {
    # Wire the debounced save. Control has NO MoveEnd event (reflection-verified:
    # the events are Move/LocationChanged/ResizeBegin/ResizeEnd/SizeChanged), so
    # LocationChanged + SizeChanged restart a 400 ms Forms.Timer; the tick saves
    # once, after the user stops.
    # NB: the handlers resolve EVERYTHING through the event sender - a closure over
    # the function-local $timer resolves to $null once this function returns (the
    # harness caught that: "cannot call a method on a null-valued expression" from
    # UpdateBounds). So the timer carries its own context (GeomWhich/GeomForm) and
    # hangs off the form as GeomSaveTimer; both are rooted by the form's lifetime.
    try {
        $timer = New-Object System.Windows.Forms.Timer
        $timer.Interval = 400
        $timer | Add-Member -NotePropertyName GeomWhich -NotePropertyValue $which -Force
        $timer | Add-Member -NotePropertyName GeomForm  -NotePropertyValue $form  -Force
        $timer.Add_Tick({ param($snd, $e) try { $snd.Stop(); Set-DashboardGeom $snd.GeomWhich $snd.GeomForm } catch { } })
        $form | Add-Member -NotePropertyName GeomSaveTimer -NotePropertyValue $timer -Force
        $form.Add_LocationChanged({ param($s, $e) try { if ($s.GeomSaveTimer) { $s.GeomSaveTimer.Stop(); $s.GeomSaveTimer.Start() } } catch { } })
        $form.Add_SizeChanged({ param($s, $e) try { if ($s.GeomSaveTimer) { $s.GeomSaveTimer.Stop(); $s.GeomSaveTimer.Start() } } catch { } })
    } catch { try { CLog "dashboard-geom register: $($_.Exception.Message)" } catch { } }
}