# basalt-companion module: the floating voice companion overlay window
# (entry: basalt-companion.ps1). A compact frameless topmost WebView2 window
# (~400x600) showing web\voice\index.html - served by the voice sidecar on
# http://127.0.0.1:8378/ - the "small assistant on the desktop": conversation
# transcript, VU meter while listening, the pulsing cyberpunk globe while the
# assistant speaks. Opened from the tray menu ('Voice companion'), the startup
# -ShowVoiceOverlay switch, or the voice-service lifecycle.
# Mechanics (the dashboard-wv2.ps1 pattern, adapted):
#   - Ensure-Wv2Assemblies is SHARED with the dashboard (loaded after it).
#   - Init is a 200 ms Forms-timer state machine (env -> ensure -> wire ->
#     health-gated navigate); nothing is .Wait()-ed on the STA thread. The
#     navigate waits for the sidecar's first healthy probe (the health
#     pipeline's dictionary), with a 20 s bound - navigating into a dead port
#     would show WebView2's own error page.
#   - Geometry: the dashboard-geom module is generic over $which - the overlay
#     persists under dashboardGeom.voice (position preserved like the
#     dashboards; size is fixed by design). While MINIFIED the record keeps
#     the EXPANDED size + the live position (Attach-VoiceOvGeomGuard -
#     Get-DashboardGeom rejects records with w<200, so persisting the 150x230
#     capsule would corrupt it).
#   - Drag (ov2): the PAGE drives it. The Chromium child HWND consumes every
#     mouse message over the client area, so the WinForms MouseDown/Move/Up
#     handlers below only ever fire over the (zero) non-WebView2 pixels -
#     that is why the window used to feel "stuck". The page sends
#     {type:"cmd",cmd:"moveBy",dx,dy} (device pixels, throttled to one per
#     animation frame) and this module moves the form, clamped to the virtual
#     screen; the debounced geometry save follows. The WinForms handlers stay
#     as a harmless fallback for the form's border pixels (resolved through
#     the event sender - the closure trap, AGENTS.md Pitfalls).
#   - Native drag (ov3): the ov2 path felt "jump-on-release" (measured ~590 ms
#     median lag: one IPC + one UI-thread queue entry + two file appends per
#     animation frame). The user-facing drag is now TACTILE: the page sends
#     {cmd:"startDrag"} after >6 px of drag intent (and {cmd:"setDragMask",
#     rects} as its interactive-surface declaration - device px); the host
#     captures the mouse on the FORM (SetCapture) and the EXISTING WinForms
#     drag handlers move it per-message with zero IPC. Empirical findings
#     pinned 2026-12-15 (micro-recipe harness): a FORM-level WM_NCHITTEST
#     subclass NEVER fires over the Dock=Fill Chromium child (0 hits on
#     hover/drag - the child claims every client-area message), the classic
#     synthetic WM_NCLBUTTONDOWN/HTCAPTION recipe does NOT start the modal
#     loop on this build, and child HTTRANSPARENT punch-through delivers hover
#     routing but not button messages - SetCapture is what works. The
#     hit-test subclass below therefore serves the form's own border/corner
#     pixels only (fail-safe default: top band draggable). Drag lifecycle:
#     startDrag -> {type:"drag",on:true} + move.start event; MouseUp (or a
#     lost-capture guard) -> clamp + forced geometry save + {type:"drag",
#     on:false} + move.end event. No modal loop exists, so
#     WM_ENTERSIZEMOVE/EXITSIZEMOVE are NOT the lifecycle here (documented
#     deviation - the task's fallback scheme).
#   - Circle (minified) mode (ov2): cmd minify resizes the form IN PLACE to
#     the 150x230 capsule and re-clips the region to a pill (r=40); cmd
#     restore puts 400x600 + the r=16 rounded rect back. Every resize goes
#     through Set-VoiceOvRegion (the old Region is disposed - GDI handles).
#     The host echoes {type:"mode",minified} after a minify/restore resize so
#     the page layout can sync.
#   - The page talks to the host over the same cmd channel shape as the
#     dashboard: hide / togglePin / moveBy / minify / restore (see
#     web\voice\CONTRACT.md).
#   - Close = HIDE (the WebView2 stays warm; re-show is instant). The sidecar
#     keeps running after the window hides (models stay resident - the
#     playroom's low-latency tradeoff); 'Exit companion' stops it.
# Loaded AFTER dashboard.ps1 + dashboard-wv2.ps1 (Fix-Visibility, the wv2
# assembly helpers) and BEFORE tray.ps1 (the menu binds Show-VoiceOverlay).

$script:voiceOvWin = $null; $script:voiceOvCtrl = $null
$script:voiceOvReady = $false; $script:voiceOvWired = $false
$script:voiceOvNavigated = $false
$script:voiceOvInitTimer = $null; $script:voiceOvInitStarted = [datetime]::MinValue
$script:voiceOvEnvTask = $null; $script:voiceOvEnsTask = $null
$script:voiceOvMinified = $false        # circle (minified) mode is live on the form
# ov3 native drag state (script-scoped: the C# delegate + the WinForms
# handlers resolve through $script: at call time - the closure trap, AGENTS.md)
$script:voiceOvNativeDrag = $false      # a startDrag-driven drag is in flight
$script:voiceOvDragStartTicks = [long]0 # for the move.end durationMs
$script:voiceOvMaskCount = 0            # last setDragMask rect count (diag)

# ---------- ov3: the form-level window-proc layer (pure P/Invoke - the
# Add-Type default references do NOT include System.Windows.Forms here; the
# probe's own VoiceProbeCapture Add-Type fails the same way, silently).
# The mask hit-test serves the form's OWN border/corner pixels only (a
# form-level WM_NCHITTEST never fires over the Dock=Fill Chromium child -
# measured 2026-12-15); fail-safe default (no mask): the top ~40 px band is
# draggable, the rest client. The USER-facing drag is the startDrag +
# SetCapture path (see the module header) - the child HWND owns the client
# area and the page decides what is interactive. ----------
if (-not ('BasaltVoiceOvHit' -as [type])) {
    Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class BasaltVoiceOvHit {
  public const int WM_NCHITTEST = 0x84;
  public static int[] Mask = new int[0];          // flat [x,y,w,h] quads, device px, client origin
  public static int DefaultBandPx = 40;           // fail-safe top-band height (device px)
  public static IntPtr OrigProc = IntPtr.Zero;
  public static IntPtr Hwnd = IntPtr.Zero;
  public delegate int NativeMethodDelegate(IntPtr hWnd, int msg, IntPtr wp, IntPtr lp);
  public static NativeMethodDelegate KeepAlive;
  [DllImport("user32.dll")] static extern IntPtr CallWindowProc(IntPtr prev, IntPtr hWnd, int msg, IntPtr wp, IntPtr lp);
  [DllImport("user32.dll")] static extern IntPtr SetWindowLongPtr(IntPtr hWnd, int nIndex, IntPtr newProc);
  [DllImport("user32.dll")] static extern IntPtr GetWindowLongPtr(IntPtr hWnd, int nIndex);
  [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
  [DllImport("user32.dll")] public static extern bool SetCapture(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool ReleaseCapture();
  [DllImport("user32.dll")] public static extern IntPtr GetCapture();
  public static int Hook(IntPtr hWnd, int msg, IntPtr wp, IntPtr lp) {
    try {
      if (msg == WM_NCHITTEST) {
        int sx = unchecked((int)(short)(lp.ToInt64() & 0xFFFF));
        int sy = unchecked((int)(short)((lp.ToInt64() >> 16) & 0xFFFF));
        RECT r; GetWindowRect(hWnd, out r);
        int cx = sx - r.L;
        int cy = sy - r.T;
        int[] m = Mask;
        if (m != null && m.Length >= 4) {
          for (int i = 0; i + 3 < m.Length; i += 4) {
            if (cx >= m[i] && cy >= m[i + 1] && cx < m[i] + m[i + 2] && cy < m[i + 1] + m[i + 3])
              return 1;                            // HTCLIENT inside a masked interactive rect
          }
          return 2;                                // HTCAPTION outside the mask
        }
        return (cy >= 0 && cy < DefaultBandPx) ? 2 : 1;   // fail-safe default
      }
    } catch { }
    return (int)CallWindowProc(OrigProc, hWnd, msg, wp, lp).ToInt64();
  }
  public static void Attach(IntPtr hWnd) {
    Hwnd = hWnd;
    OrigProc = GetWindowLongPtr(hWnd, -4);          // GWLP_WNDPROC
    KeepAlive = new NativeMethodDelegate(Hook);
    SetWindowLongPtr(hWnd, -4, Marshal.GetFunctionPointerForDelegate(KeepAlive));
  }
  public static void SetMaskRects(int[] rects) { Mask = rects ?? new int[0]; }
}
'@
}

function Start-VoiceOvNativeDrag($form) {
    # The startDrag cmd's effect: mirror the WinForms MouseDown drag state
    # (VoiceDragStart/VoiceDragLoc/VoiceDragging - the SAME members
    # Attach-VoiceOvDrag's MouseMove handler reads, so the captured
    # WM_MOUSEMOVE stream drives the window) + capture the mouse on the form
    # + tell the page. Everything hangs off $script:/the form (closure trap).
    try {
        if ($null -eq $form -or $form.IsDisposed) { return }
        $mp = [System.Windows.Forms.Control]::MousePosition
        $form | Add-Member -NotePropertyName VoiceDragStart -NotePropertyValue $mp -Force
        $form | Add-Member -NotePropertyName VoiceDragLoc -NotePropertyValue $form.Location -Force
        $form | Add-Member -NotePropertyName VoiceDragging -NotePropertyValue $true -Force
        $script:voiceOvNativeDrag = $true
        $script:voiceOvDragStartTicks = [System.Diagnostics.Stopwatch]::GetTimestamp()
        [void][BasaltVoiceOvHit]::SetCapture($form.Handle)
        Post-VoiceOvDrag $true
        Write-Event 'ui' 'voice.overlay' @{ trigger = 'page'; action = 'move.start' } ''
        CLog "voice-overlay: native drag started (SetCapture; tactile path)"
    } catch { Log-Throttled 'voice-overlay native-drag start' $_.Exception.Message }
}

function End-VoiceOvNativeDrag($form) {
    # The drag-end lifecycle: release the capture, clamp to the virtual screen
    # (the drag itself does NOT clamp - the moveBy path's clamp is mirrored
    # here), force the debounced geometry save IMMEDIATELY (the record must
    # survive a quick app exit after the drag), tell the page, and emit ONE
    # move.end event (the per-frame action='move' spam belongs to the ov2
    # fallback path only).
    try {
        $script:voiceOvNativeDrag = $false
        try { [void][BasaltVoiceOvHit]::ReleaseCapture() } catch { }
        if ($null -ne $form -and -not $form.IsDisposed) {
            $vs = [System.Windows.Forms.SystemInformation]::VirtualScreen
            $b = $form.Bounds
            $nx = [Math]::Max($vs.X, [Math]::Min($vs.Right - $b.Width, $b.X))
            $ny = [Math]::Max($vs.Y, [Math]::Min($vs.Bottom - $b.Height, $b.Y))
            if ($nx -ne $b.X -or $ny -ne $b.Y) {
                $form.Location = New-Object System.Drawing.Point($nx, $ny)
                CLog "voice-overlay: native drag clamped to ($nx,$ny)"
            }
            # force the save NOW (Set-DashboardGeom honours the minified
            # guard via Set-VoiceOvGeomExpanded while the capsule is live)
            if ($script:voiceOvMinified) { Set-VoiceOvGeomExpanded $form }
            else { Set-DashboardGeom 'voice' $form }
        }
        Post-VoiceOvDrag $false
        $durMs = 0
        try {
            $durMs = [int](([System.Diagnostics.Stopwatch]::GetTimestamp() - $script:voiceOvDragStartTicks) * 1000.0 / [System.Diagnostics.Stopwatch]::Frequency)
        } catch { }
        Write-Event 'ui' 'voice.overlay' @{ trigger = 'native'; action = 'move.end'; durationMs = $durMs } ''
        CLog "voice-overlay: native drag ended (${durMs} ms)"
    } catch { Log-Throttled 'voice-overlay native-drag end' $_.Exception.Message }
}

function Post-VoiceOvDrag([bool]$on) {
    # {type:"drag", on} to the page: show the grabbing cursor + suppress the
    # page's own moveBy path during the native drag (and clear it after).
    try {
        $core = $null
        try { $core = $script:voiceOvCtrl.CoreWebView2 } catch { }
        if ($core) {
            $core.PostWebMessageAsJson((@{ type = 'drag'; on = [bool]$on } | ConvertTo-Json -Compress))
        }
    } catch { Log-Throttled 'voice-overlay drag post' $_.Exception.Message }
}

function Show-VoiceOverlay([string]$trigger) {
    # The sidecar first (idempotent), then create or activate the window.
    Start-VoiceService -trigger ("overlay-" + $trigger)
    if ($script:voiceOvWin -and $script:voiceOvWin -is [System.Windows.Forms.Form]) {
        if ($script:voiceOvWin.IsDisposed) {
            $script:voiceOvWin = $null; $script:voiceOvCtrl = $null
            $script:voiceOvReady = $false; $script:voiceOvWired = $false; $script:voiceOvNavigated = $false
            $script:voiceOvMinified = $false
        } else {
            if (-not $script:voiceOvWin.Visible) { $script:voiceOvWin.Show(); Fix-Visibility $script:voiceOvWin }
            $script:voiceOvWin.BringToFront()
            $script:voiceOvWin.Activate()
            Write-Event 'ui' 'voice.overlay' @{ trigger = [string]$trigger; action = 'show' } ''
            CLog "voice-overlay: re-shown (trigger $trigger)"
            return
        }
    }
    if (-not (Ensure-Wv2Assemblies)) {
        Toast 'Voice companion' 'The WebView2 SDK assemblies are missing - the voice overlay needs them (lib\webview2).' 'Error'
        return
    }
    if (-not $script:wv2Runtime) { $script:wv2Runtime = Test-Wv2Runtime }
    if (-not $script:wv2Runtime) {
        Toast 'Voice companion' 'No Edge WebView2 runtime found - the voice overlay cannot start (test-webview2-probe.ps1 diagnoses).' 'Error'
        return
    }
    try {
        $f = New-Object System.Windows.Forms.Form
        $f.Text = 'Basalt voice companion'
        Set-BasaltFormIcon $f
        $f.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
        $f.BackColor = $Col.bg
        $f.ClientSize = New-Object System.Drawing.Size(400, 600)
        $f.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
        $f.TopMost = $true
        $f.ShowInTaskbar = $false
        $f.MinimumSize = New-Object System.Drawing.Size(320, 420)
        # position preservation (dashboard-geom is generic over $which); with no
        # saved record the default is the BOTTOM-RIGHT of the primary work area
        # (a floating assistant belongs where it stays out of the way - never
        # the (0,0) corner a Manual StartPosition would otherwise give).
        $savedGeom = Get-DashboardGeom 'voice'
        if ($savedGeom) {
            Restore-DashboardGeom 'voice' $f
        } else {
            # Default: BOTTOM-RIGHT of the primary screen (a floating assistant
            # belongs where it stays out of the way). Deliberately NOT
            # Screen.PrimaryScreen.WorkArea: on this machine's pwsh/.NET build
            # it returns null even after the form is shown (verified
            # 2026-12-15 - the first live run fell through to the (40,40)
            # fallback; same class of local quirk as the AGENTS.md binder
            # regression). GetSystemMetrics is deterministic.
            $placed = $false
            try {
                if (-not ('W32VoiceScreen' -as [type])) {
                    Add-Type @'
using System;
using System.Runtime.InteropServices;
public class W32VoiceScreen {
    [DllImport("user32.dll")] public static extern int GetSystemMetrics(int index);
}
'@
                }
                $cx = [W32VoiceScreen]::GetSystemMetrics(0)   # SM_CXSCREEN
                $cy = [W32VoiceScreen]::GetSystemMetrics(1)   # SM_CYSCREEN
                if ($cx -gt 800 -and $cy -gt 600) {
                    $f.Location = New-Object System.Drawing.Point(($cx - 420), ($cy - 640))
                    $placed = $true
                }
                CLog "voice-overlay: default place metrics cx=$cx cy=$cy placed=$placed"
            } catch { CLog "voice-overlay: default place failed: $($_.Exception.Message)" }
            if (-not $placed) { $f.Location = New-Object System.Drawing.Point(40, 40) }
        }
        Register-DashboardGeomSave 'voice' $f
        # the minified-mode geometry guard (keeps the persisted record at the
        # EXPANDED size while the capsule is live - see Attach-VoiceOvGeomGuard)
        Attach-VoiceOvGeomGuard $f
        $f.Add_FormClosing({ param($s, $e) if (-not $script:reallyExit) { $e.Cancel = $true; $s.Hide() } })
        $wv = [Microsoft.Web.WebView2.WinForms.WebView2]::new()
        $wv.Dock = [System.Windows.Forms.DockStyle]::Fill
        $f.Controls.Add($wv)
        $script:voiceOvWin = $f; $script:voiceOvCtrl = $wv
        $script:voiceOvReady = $false; $script:voiceOvWired = $false; $script:voiceOvNavigated = $false
        $script:voiceOvMinified = $false
        # drag wiring (resolve everything through the event sender - closures
        # over function locals die when this function returns, AGENTS.md).
        # NB (ov2): these only ever see the non-WebView2 pixels - the real
        # drag is page-driven (cmd moveBy); they stay as a border fallback.
        Attach-VoiceOvDrag $wv
        Attach-VoiceOvDrag $f
        $f.Show(); $f.BringToFront(); $f.Activate()
        Fix-Visibility $f
        # rounded corners: clip the frameless window to a rounded rect (the page
        # draws its own 14px border inside; the 16px clip keeps the silhouette)
        Set-VoiceOvRegion $f 16
        # ov3 native drag (tactile path): the form-level hit-test subclass
        # (its mask serves the form's OWN border/corner pixels - a form-level
        # WM_NCHITTEST never fires over the Dock=Fill Chromium child, measured
        # 2026-12-15; the client-area drag is the page's startDrag cmd +
        # SetCapture above) + the drag-end lifecycle on MouseUp + a
        # lost-capture guard on MouseMove (a same-thread SetCapture handoff
        # does not reliably raise WM_CAPTURECHANGED - measured - so the guard
        # checks the button state instead).
        [BasaltVoiceOvHit]::Attach($f.Handle)
        $f.Add_MouseMove({
            param($s, $e)
            try {
                if ($script:voiceOvNativeDrag -and
                    (($e.Button -band [System.Windows.Forms.MouseButtons]::Left) -eq 0)) {
                    End-VoiceOvNativeDrag $s     # capture lost without a MouseUp
                }
            } catch { }
        })
        $f.Add_MouseUp({
            param($s, $e)
            try {
                if ($script:voiceOvNativeDrag) { End-VoiceOvNativeDrag $s }
            } catch { }
        })
        Kick-VoiceOvInit
        Write-Event 'ui' 'voice.overlay' @{ trigger = [string]$trigger; action = 'open' } ''
        CLog "voice-overlay: window shown ($($f.Width)x$($f.Height) at $($f.Location), trigger $trigger)"
    } catch {
        $script:voiceOvWin = $null; $script:voiceOvCtrl = $null
        $script:voiceOvMinified = $false
        throw
    }
}

function Attach-VoiceOvDrag($ctrl) {
    # Frameless drag: Left-button down records the screen cursor + form location;
    # moves translate the form; up releases. All state hangs off the FORM
    # (Add-Member) so the handlers never close over function locals.
    try {
        $ctrl.Add_MouseDown({
            param($s, $e)
            try {
                if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
                $frm = $s.FindForm(); if (-not $frm) { return }
                $frm | Add-Member -NotePropertyName VoiceDragStart -NotePropertyValue ([System.Windows.Forms.Control]::MousePosition) -Force
                $frm | Add-Member -NotePropertyName VoiceDragLoc -NotePropertyValue $frm.Location -Force
                $frm | Add-Member -NotePropertyName VoiceDragging -NotePropertyValue $true -Force
            } catch { }
        })
        $ctrl.Add_MouseMove({
            param($s, $e)
            try {
                $frm = $s.FindForm(); if (-not $frm) { return }
                if (-not $frm.VoiceDragging) { return }
                $mp = [System.Windows.Forms.Control]::MousePosition
                $frm.Location = New-Object System.Drawing.Point(
                    ($frm.VoiceDragLoc.X + $mp.X - $frm.VoiceDragStart.X),
                    ($frm.VoiceDragLoc.Y + $mp.Y - $frm.VoiceDragStart.Y))
            } catch { }
        })
        $ctrl.Add_MouseUp({
            param($s, $e)
            try { $frm = $s.FindForm(); if ($frm) { $frm.VoiceDragging = $false } } catch { }
        })
    } catch { Log-Throttled 'voice-overlay drag' $_.Exception.Message }
}

function Set-VoiceOvRegion($form, [double]$radius) {
    # Clip the frameless window to a rounded rectangle with the given corner
    # radius (expanded mode: r=16 at 400x600; circle/minified mode: the
    # 150x230 capsule with r=40 - a smooth pill silhouette). Call after EVERY
    # size change (the Region lives in form coordinates and would otherwise
    # keep the old silhouette). The previous Region is DISPOSED - each Region
    # holds a GDI handle (the old inline code leaked one per clip).
    try {
        $path = New-Object System.Drawing.Drawing2D.GraphicsPath
        $rect = New-Object System.Drawing.Rectangle(0, 0, $form.Width, $form.Height)
        $d = [int][Math]::Round($radius * 2)
        $path.AddArc($rect.X, $rect.Y, $d, $d, 180, 90)
        $path.AddArc($rect.Right - $d, $rect.Y, $d, $d, 270, 90)
        $path.AddArc($rect.Right - $d, $rect.Bottom - $d, $d, $d, 0, 90)
        $path.AddArc($rect.X, $rect.Bottom - $d, $d, $d, 90, 90)
        $path.CloseFigure()
        $old = $form.Region
        $form.Region = New-Object System.Drawing.Region($path)
        $path.Dispose()
        if ($null -ne $old) { try { $old.Dispose() } catch { } }
    } catch { Log-Throttled 'voice-overlay region' $_.Exception.Message }
}

function Set-VoiceOvGeomExpanded($form) {
    # Write the dashboardGeom.voice record with the EXPANDED size (400x600) +
    # the form's LIVE position - used while the capsule is minified (the
    # generic Set-DashboardGeom would persist 150x230, and Get-DashboardGeom
    # rejects records with w<200, which would silently lose the place on the
    # next start). Mirrors Set-DashboardGeom; never throws into the message loop.
    try {
        if ($null -eq $form -or $form.IsDisposed) { return }
        $b = $form.Bounds
        $rec = [pscustomobject]@{ x = [int]$b.X; y = [int]$b.Y; w = 400; h = 600 }
        $g = $script:state.dashboardGeom
        if ($null -eq $g) { $g = [pscustomobject]@{ wv2 = $null; classic = $null } }
        if (-not ($g.PSObject.Properties.Name -contains 'voice')) {
            $g | Add-Member -NotePropertyName voice -NotePropertyValue $null -Force
        }
        $g.voice = $rec
        $script:state.dashboardGeom = $g
        Save-State
    } catch { try { CLog "voice-overlay geom guard save: $($_.Exception.Message)" } catch { } }
}

function Attach-VoiceOvGeomGuard($form) {
    # While the overlay is MINIFIED, supersede the generic debounced geometry
    # save (Register-DashboardGeomSave): a SizeChanged/LocationChanged while
    # $script:voiceOvMinified is true stops the generic timer and runs our own
    # 400 ms debounce, which writes the record at the EXPANDED size + the live
    # position (Set-VoiceOvGeomExpanded). A restore resizes back to 400x600 and
    # the generic save takes the correct record from there. All state hangs off
    # the form/timer (the closure trap, AGENTS.md Pitfalls): the handler
    # resolves $script:voiceOvMinified + the sender's own members only.
    try {
        $t = New-Object System.Windows.Forms.Timer
        $t.Interval = 400
        $t | Add-Member -NotePropertyName GeomWhich -NotePropertyValue 'voice' -Force
        $t | Add-Member -NotePropertyName GeomForm -NotePropertyValue $form -Force
        $t.Add_Tick({ param($snd, $e) try { $snd.Stop(); Set-VoiceOvGeomExpanded $snd.GeomForm } catch { } })
        $form | Add-Member -NotePropertyName VoiceMinSaveTimer -NotePropertyValue $t -Force
        $guard = {
            param($s, $e)
            try {
                if (-not $script:voiceOvMinified) { return }
                if ($s.GeomSaveTimer) { $s.GeomSaveTimer.Stop() }
                if ($s.VoiceMinSaveTimer) { $s.VoiceMinSaveTimer.Stop(); $s.VoiceMinSaveTimer.Start() }
            } catch { }
        }
        $form.Add_SizeChanged($guard)
        $form.Add_LocationChanged($guard)
    } catch { Log-Throttled 'voice-overlay geom guard' $_.Exception.Message }
}

function Post-VoiceOvMode([bool]$minified) {
    # Echo the mode to the page after a minify/restore resize so the page
    # layout can sync (host->page; the page's own user-initiated paths already
    # applied the layout - the echo is idempotent and covers host/test-driven
    # resizes).
    try {
        $core = $null
        try { $core = $script:voiceOvCtrl.CoreWebView2 } catch { }
        if ($core) {
            $core.PostWebMessageAsJson((@{ type = 'mode'; minified = [bool]$minified } | ConvertTo-Json -Compress))
        }
    } catch { Log-Throttled 'voice-overlay mode post' $_.Exception.Message }
}

function Kick-VoiceOvInit {
    if ($script:voiceOvInitTimer) { return }
    $script:voiceOvInitStarted = Get-Date
    $script:voiceOvInitTimer = New-Object System.Windows.Forms.Timer
    $script:voiceOvInitTimer.Interval = 200
    $script:voiceOvInitTimer.Add_Tick({ try { Init-VoiceOvStep } catch { CLog "voice-overlay init step: $($_.Exception.Message)"; Close-VoiceOverlay } })
    $script:voiceOvInitTimer.Start()
}
function Stop-VoiceOvInitTimer {
    try { if ($script:voiceOvInitTimer) { $script:voiceOvInitTimer.Stop(); $script:voiceOvInitTimer.Dispose(); $script:voiceOvInitTimer = $null } } catch {}
}
function Init-VoiceOvStep {
    # 200 ms state machine on the STA message loop - nothing blocks.
    if ((Get-Date) - $script:voiceOvInitStarted -gt [timespan]::FromSeconds(30)) {
        CLog 'voice-overlay: init timed out after 30 s'
        try { Toast 'Voice companion' 'The voice overlay could not start - check voice\voice-service.log.' 'Error' } catch {}
        Close-VoiceOverlay
        return
    }
    if (-not $script:voiceOvEnvTask) {
        # 2026-12-28: per-process UDF override. The live companion's overlay holds
        # the shared 'webview2' UDF; a second concurrent CreateAsync on the same
        # UDF can fail (0x8007139F) - which is what made the window probe flake.
        # The probe sets BASALT_VOICE_UDF to a throwaway directory; production
        # (no env var) keeps the shared, localStorage-persisting UDF.
        $udf = if ($env:BASALT_VOICE_UDF) { $env:BASALT_VOICE_UDF } else { Join-Path $env:LOCALAPPDATA 'BasaltCompanion\webview2' }
        $script:voiceOvEnvTask = [Microsoft.Web.WebView2.Core.CoreWebView2Environment]::CreateAsync($null, $udf, $null)
        return
    }
    if ($script:voiceOvEnvTask.IsFaulted -or $script:voiceOvEnvTask.IsCanceled) { throw ('env task failed: ' + $script:voiceOvEnvTask.Exception) }
    if (-not $script:voiceOvEnvTask.IsCompleted) { return }
    if (-not $script:voiceOvEnsTask) {
        $script:voiceOvEnsTask = $script:voiceOvCtrl.EnsureCoreWebView2Async($script:voiceOvEnvTask.Result)
        return
    }
    if ($script:voiceOvEnsTask.IsFaulted -or $script:voiceOvEnsTask.IsCanceled) { throw ('ensure task failed: ' + $script:voiceOvEnsTask.Exception) }
    if (-not $script:voiceOvEnsTask.IsCompleted) { return }
    $core = $script:voiceOvCtrl.CoreWebView2
    if (-not $core) { return }
    if (-not $script:voiceOvWired) {
        $script:voiceOvWired = $true
        $core.add_WebMessageReceived({ param($snd, $ev) try { Handle-VoiceOverlayMessage $ev } catch { Log-Throttled 'voice-overlay msg' $_.Exception.Message } })
        $core.add_NavigationCompleted({
            param($snd, $ev)
            try {
                if ($ev.IsSuccess) { $script:voiceOvReady = $true; CLog 'voice-overlay: page loaded' }
                else { CLog "voice-overlay: navigation failed ($($ev.WebErrorStatus)) - the sidecar may be down; it retries on the next open" }
            } catch { Log-Throttled 'voice-overlay nav' $_.Exception.Message }
        })
        $core.add_NewWindowRequested({ param($snd, $ev) $ev.Handled = $true })
        # getUserMedia needs the permission request ALLOWED (probe-verified:
        # without a handler the mic request can hang/deny; data: URLs are not
        # even a secure context - the overlay is served from http://127.0.0.1,
        # which IS potentially-trustworthy).
        $core.add_PermissionRequested({
            param($snd, $ev)
            try {
                if ($ev.PermissionKind -in @('Microphone', 'AudioCapture', 'Camera', 'PersistentCamera')) {
                    $ev.State = [Microsoft.Web.WebView2.Core.CoreWebView2PermissionState]::Allow
                }
            } catch { }
        })
        return
    }
    # health-gated navigate: wait for the sidecar's first healthy probe (the
    # health pipeline publishes it), bounded at 20 s (navigate anyway - the page
    # renders its own 'service not answering' state and retries every 5 s).
    if (-not $script:voiceOvNavigated) {
        $up = $false
        try { if ($script:voiceSvcDict -and $script:voiceSvcDict['up']) { $up = [bool]$script:voiceSvcDict['up'] } } catch {}
        $elapsed = ((Get-Date) - $script:voiceOvInitStarted).TotalSeconds
        if ($up -or $elapsed -gt 20) {
            $script:voiceOvNavigated = $true
            $port = 8378
            try { if ($script:VoiceSvcPort) { $port = [int]$script:VoiceSvcPort } } catch {}
            $core.Navigate("http://127.0.0.1:$port/") | Out-Null
            if (-not $up) { CLog 'voice-overlay: sidecar not healthy after 20 s - navigating anyway' }
            Stop-VoiceOvInitTimer
        }
    }
}

# ---------- page -> host ----------
function Handle-VoiceOverlayMessage($ev) {
    $msg = $null
    try { $msg = $ev.WebMessageAsJson | ConvertFrom-Json } catch { return }
    if (-not $msg -or [string]$msg.type -ne 'cmd') { return }
    switch ([string]$msg.cmd) {
        'hide' {
            try {
                if ($script:voiceOvWin -and -not $script:voiceOvWin.IsDisposed) {
                    $script:voiceOvWin.Hide()
                    CLog 'voice-overlay: hidden by page'
                }
            } catch { Log-Throttled 'voice-overlay hide' $_.Exception.Message }
        }
        'togglePin' {
            try {
                $f = $script:voiceOvWin
                if ($f -and -not $f.IsDisposed) {
                    $f.TopMost = -not $f.TopMost
                    $core = $null
                    try { $core = $script:voiceOvCtrl.CoreWebView2 } catch {}
                    if ($core) {
                        $core.PostWebMessageAsJson((@{ type = 'pin'; on = [bool]$f.TopMost } | ConvertTo-Json -Compress))
                    }
                    CLog "voice-overlay: topmost -> $($f.TopMost)"
                }
            } catch { Log-Throttled 'voice-overlay pin' $_.Exception.Message }
        }
        'moveBy' {
            # Page-driven drag (ov2): move the form by (dx,dy) DEVICE pixels,
            # clamped to the virtual screen. The page throttles to one message
            # per animation frame; the debounced geometry save (Register-
            # DashboardGeomSave, LocationChanged-hooked) persists the new place.
            try {
                $f = $script:voiceOvWin
                if ($f -and -not $f.IsDisposed) {
                    $dx = 0; $dy = 0
                    try { $dx = [int]$msg.dx } catch { }
                    try { $dy = [int]$msg.dy } catch { }
                    if ($dx -ne 0 -or $dy -ne 0) {
                        $vs = [System.Windows.Forms.SystemInformation]::VirtualScreen
                        $nx = [Math]::Max($vs.X, [Math]::Min($vs.Right - $f.Width, $f.Left + $dx))
                        $ny = [Math]::Max($vs.Y, [Math]::Min($vs.Bottom - $f.Height, $f.Top + $dy))
                        Write-Event 'ui' 'voice.overlay' @{ trigger = 'page'; action = 'move' } ''
                        if ($nx -ne $f.Left -or $ny -ne $f.Top) {
                            $f.Location = New-Object System.Drawing.Point($nx, $ny)
                            CLog "voice-overlay: moveBy ($dx,$dy) -> ($nx,$ny)"
                        }
                    }
                }
            } catch { Log-Throttled 'voice-overlay moveBy' $_.Exception.Message }
        }
        'minify' {
            # Circle (minified) mode (ov2): resize IN PLACE to the 150x230
            # capsule + re-clip the region to a pill (r=40). The position is
            # preserved (a form resizes around its top-left); while minified
            # the geometry record keeps the EXPANDED size (the Attach-
            # VoiceOvGeomGuard path), so the place survives the next start.
            try {
                $f = $script:voiceOvWin
                if ($f -and -not $f.IsDisposed) {
                    Write-Event 'ui' 'voice.overlay' @{ trigger = 'page'; action = 'minify' } ''
                    if (-not $script:voiceOvMinified) {
                        # flag FIRST: the SizeChanged guard must already be live
                        $script:voiceOvMinified = $true
                        # MinimumSize clamps a SHOWN form's programmatic resize
                        # (verified 2026-12-15: 150x230 came back as 320x420) -
                        # lower it around the shrink, restore it on restore.
                        $f.MinimumSize = New-Object System.Drawing.Size(120, 200)
                        $f.ClientSize = New-Object System.Drawing.Size(150, 230)
                        Set-VoiceOvRegion $f 40
                        CLog 'voice-overlay: minified to the 150x230 circle capsule (region r=40)'
                    }
                    Post-VoiceOvMode $true
                }
            } catch { Log-Throttled 'voice-overlay minify' $_.Exception.Message }
        }
        'restore' {
            # Back to the expanded 400x600 + the original r=16 rounded rect.
            try {
                $f = $script:voiceOvWin
                if ($f -and -not $f.IsDisposed) {
                    Write-Event 'ui' 'voice.overlay' @{ trigger = 'page'; action = 'restore' } ''
                    if ($script:voiceOvMinified) {
                        $script:voiceOvMinified = $false
                        $f.ClientSize = New-Object System.Drawing.Size(400, 600)
                        $f.MinimumSize = New-Object System.Drawing.Size(320, 420)
                        Set-VoiceOvRegion $f 16
                        CLog 'voice-overlay: restored to 400x600 (region r=16)'
                    }
                    Post-VoiceOvMode $false
                }
            } catch { Log-Throttled 'voice-overlay restore' $_.Exception.Message }
        }
        'startDrag' {
            # ov3 native drag: the page signals real drag intent (>6 px on a
            # non-interactive surface). Capture the mouse on the form and let
            # the EXISTING WinForms drag handlers move it per-message - zero
            # IPC per frame (the ov2 moveBy-per-frame path measured ~590 ms
            # median lag; this is the tactile path). The page's own moveBy
            # accumulation stays as the fallback until {type:"drag",on:true}
            # lands (it resets the accumulation then).
            # SELF-HEAL: if a previous drag left voiceOvNativeDrag=$true but
            # the capture is no longer on the form (lost without a MouseUp -
            # e.g. the user Alt+Tabbed mid-drag, or another window grabbed
            # it), End it first so the event pair stays balanced, then start
            # fresh. GetCapture returns the HWND holding the thread's capture
            # (IntPtr.Zero when none).
            try {
                $f = $script:voiceOvWin
                if ($f -and -not $f.IsDisposed) {
                    if ($script:voiceOvNativeDrag) {
                        $cap = [BasaltVoiceOvHit]::GetCapture()
                        if ($cap -ne $f.Handle) {
                            CLog "voice-overlay: stale native drag (capture=$cap) - ending before restart"
                            End-VoiceOvNativeDrag $f
                        }
                    }
                    if (-not $script:voiceOvNativeDrag) { Start-VoiceOvNativeDrag $f }
                }
            } catch { Log-Throttled 'voice-overlay startDrag' $_.Exception.Message }
        }
        'setDragMask' {
            # ov3: the page's declaration of INTERACTIVE rects (device px
            # relative to the client origin - CSS px * devicePixelRatio, the
            # host does NO DPI math). Stored in the hit-test layer; it serves
            # the form's own border/corner pixels (the client area is owned by
            # the Chromium child + the page's startDrag trigger - see the
            # module header). Debounced on the page side (<= 10/s).
            try {
                $rects = @()
                foreach ($r in @($msg.rects)) {
                    if ($r -is [array] -and $r.Count -ge 4) {
                        try {
                            $rects += [int]$r[0], [int]$r[1], [int]$r[2], [int]$r[3]
                        } catch { }
                    }
                }
                [BasaltVoiceOvHit]::SetMaskRects([int[]]$rects)
                $script:voiceOvMaskCount = [int]($rects.Count / 4)
            } catch { Log-Throttled 'voice-overlay setDragMask' $_.Exception.Message }
        }
        # reserved for future hooks (screen-context prompt, conversation clear)
        default { }
    }
}

function Close-VoiceOverlay {
    # Tears the WINDOW down (the sidecar keeps running - see module header).
    # DISposal order matters (2026-12-15 capture run): the WebView2 control's
    # HWND must not die while its CoreWebView2 controller is still live - the
    # control's window proc then raises an 'invalid COM object'-class exception
    # that can fire during the host's own exit pump (when even a registered
    # ThreadException handler is too late: its runspace context is cleared).
    # So: stop the init timer, dispose the CONTROL first, then close/dispose
    # the form. Same pattern protects the entry script's exit path.
    try { Stop-VoiceOvInitTimer } catch {}
    try {
        $ctrl = $script:voiceOvCtrl
        $win = $script:voiceOvWin
        if ($ctrl -and -not $ctrl.IsDisposed) { try { $ctrl.Dispose() } catch {} }
        if ($win -and -not $win.IsDisposed) { try { $win.Close() } catch {} }
        if ($win -and -not $win.IsDisposed) { try { $win.Dispose() } catch {} }
    } catch {}
    $script:voiceOvWin = $null; $script:voiceOvCtrl = $null
    $script:voiceOvReady = $false; $script:voiceOvWired = $false; $script:voiceOvNavigated = $false
    $script:voiceOvMinified = $false
    $script:voiceOvNativeDrag = $false
}