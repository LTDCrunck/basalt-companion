# tray-voice.ps1 - the voice PTT + quick-prompts + confirm tray surfaces (audit P8d
# split, 2026-12-29). Extracted verbatim from tray.ps1 (the quickwins W4 + audit
# P4 section): the hold-to-talk hotkey (RegisterHotKey on a hidden owner form +
# WM_HOTKEY message filter), the quick-prompt macros, the PTT-key dialog and the
# confirm-knob readers. DOT-SOURCED BY THE ENTRY SCRIPT before tray.ps1 (the
# menu construction + the label projections read $script:voicePtt* state and the
# knob readers at load time). Every other reference resolves in the shared
# dot-source scope exactly as it did inside tray.ps1.
# ---------- voice push-to-talk + quick-prompts tray surfaces (quickwins W4
# #18/#19, 2026-12-29) ----------
# #18: a GLOBAL hold-to-talk hotkey (state.json voice.hotkey - schema v5 ships
# the knob; this is its first consumer). RegisterHotKey on a HIDDEN owner
# form's handle + Application.AddMessageFilter: WM_HOTKEY (0x0312) arrives on
# the UI thread's queue and the filter dispatches it - NOT a visible-form
# subclass (the micro-recipe facts, AGENTS.md). PROBE-VERIFIED 2026-12-29:
# WM_HOTKEY fires on the key DOWN only (never on key up) - the release is
# therefore detected by a 30 ms GetAsyncKeyState poll while the key is held.
# Down -> show/restore the overlay (+ the lazy sidecar start via
# Show-VoiceOverlay) + {type:"cmd",cmd:"ptt",on:true} to the page; up ->
# {type:"cmd",cmd:"ptt",on:false}. The page routes both into its EXISTING mic
# handlers (web\voice\CONTRACT.md). A disabled knob registers NOTHING.
# #19: the "Voice quick prompts..." item focuses the overlay and posts
# {type:"cmd",cmd:"showMacros"} - the macros panel is PAGE-SIDE only
# (localStorage basalt.voice.macros; web\voice\index.html).
# Host->page messages that cannot be delivered yet (the page not ready - the
# cold-start race when the overlay has never been opened) ride a small pending
# queue drained by a 250 ms timer (Post-VoiceOvHostMsg).
$script:voicePttOn = $false             # the key is held (authoritative host-side state)
$script:voicePttOwnerForm = $null       # the hidden owner window (RegisterHotKey needs a real HWND)
$script:voicePttFilter = $null
$script:voicePttFilterAdded = $false
$script:voicePttPollTimer = $null       # the 30 ms release detector
$script:voicePttRegistered = $false     # the last RegisterHotKey outcome
$script:voicePttRegFailed = ''          # the failure reason (the tray label)
$script:voiceOvPendingMsgs = $null      # undelivered host->page messages (List[string])
$script:voiceOvPendingTimer = $null

if (-not ('BasaltPttHotkey' -as [type])) {
    # NB: pwsh 7.6/.NET 10 - Add-Type's default references do NOT include
    # System.Windows.Forms, and Message is TYPE-FORWARDED to
    # System.Windows.Forms.Primitives: both references are mandatory (the
    # probe-verified 2026-12-29 failure modes). -ReferencedAssemblies REPLACES
    # the default set - keep the C# below to the WinForms/core surface.
    Add-Type -ReferencedAssemblies @('System.Windows.Forms', 'System.Windows.Forms.Primitives', 'System.Runtime') @'
using System;
using System.Runtime.InteropServices;
using System.Windows.Forms;
public static class BasaltPttHotkey {
  public const int WM_HOTKEY = 0x0312;
  public static int Id = 0x9177;
  public static Func<int, bool> Pressed;        // (hotkey id) -> consumed
  public class Filter : IMessageFilter {
    public bool PreFilterMessage(ref Message m) {
      try {
        if (m.Msg == WM_HOTKEY && m.WParam.ToInt32() == Id) {
          try { if (Pressed != null) return Pressed(Id); } catch { }
          return true;
        }
      } catch { }
      return false;
    }
  }
  [DllImport("user32.dll")] public static extern bool RegisterHotKey(IntPtr hWnd, int id, uint fsModifiers, uint vk);
  [DllImport("user32.dll")] public static extern bool UnregisterHotKey(IntPtr hWnd, int id);
  [DllImport("user32.dll")] public static extern short GetAsyncKeyState(int vKey);
}
'@
    # The filter's dispatch hook (assigned ONCE per process; the script block
    # keeps its origin scope when C# invokes it - the function lookup resolves
    # through the dot-sourced chain). The handler is $script:-safe by design.
    if ($null -eq [BasaltPttHotkey]::Pressed) {
        [BasaltPttHotkey]::Pressed = [Func[int,bool]]{
            param($id)
            try { return [bool](Invoke-VoicePttHotkey $id) } catch { return $true }
        }
    }
}

function Get-VkName([int]$vk) {
    # A human name for the tray label (the dialog's capture writes the numeric
    # vk; the label only needs to be readable). Unknown codes fall back to hex.
    if ($vk -ge 0x70 -and $vk -le 0x87) { return "F$($vk - 0x6F)" }          # F1-F24
    if ($vk -ge 0x30 -and $vk -le 0x39) { return [string][char]$vk }         # 0-9
    if ($vk -ge 0x41 -and $vk -le 0x5A) { return [string][char]$vk }         # A-Z
    if ($vk -ge 0x60 -and $vk -le 0x69) { return "Num$($vk - 0x60)" }        # numpad 0-9
    switch ($vk) {
        0x09 { 'Tab' } 0x1B { 'Esc' } 0x20 { 'Space' }
        0x21 { 'PageUp' } 0x22 { 'PageDown' } 0x23 { 'End' } 0x24 { 'Home' }
        0x25 { 'Left' } 0x26 { 'Up' } 0x27 { 'Right' } 0x28 { 'Down' }
        0x2D { 'Insert' } 0x2E { 'Del' }
        0x6B { 'Num+' } 0x6D { 'Num-' } 0x6F { 'Num/' } 0x6E { 'Num*' }
        0xBB { '+' } 0xBC { ',' } 0xBD { '-' } 0xBE { '.' }
        default { "0x$($vk.ToString('X2'))" }
    }
}

function Get-VoicePttKnob {
    # state.json voice.hotkey normalized (the settings-normalization pattern -
    # garbage degrades to the v5 defaults: enabled, F1, Ctrl). Returns
    # @{enabled; vk; modifiers; modFlags; label}. modFlags are the
    # RegisterHotKey MOD_* bits (Alt 0x1, Ctrl 0x2, Shift 0x4, Win 0x8).
    $hk = $null
    try {
        if ($script:state -and $script:state.PSObject.Properties['voice'] -and $script:state.voice -and
            $script:state.voice.PSObject.Properties['hotkey'] -and $script:state.voice.hotkey) {
            $hk = $script:state.voice.hotkey
        }
    } catch { }
    $enabled = $true; $vk = 112; $mods = 'Ctrl'
    if ($hk) {
        try {
            if ($null -ne $hk.PSObject.Properties['enabled'] -and $null -ne $hk.enabled) { $enabled = [bool]$hk.enabled }
            if ($null -ne $hk.PSObject.Properties['vk'] -and $null -ne $hk.vk) { $vk = [int]$hk.vk }
            if ($null -ne $hk.PSObject.Properties['modifiers'] -and $null -ne $hk.modifiers) { $mods = [string]$hk.modifiers }
        } catch { }
    }
    if ($vk -lt 1 -or $vk -gt 254) { $vk = 112 }
    $modFlags = 0
    foreach ($part in (@($mods -split '[+,; ]') | Where-Object { $_.Trim() })) {
        switch ($part.Trim().ToLowerInvariant()) {
            { $_ -in @('ctrl', 'control') } { $modFlags = $modFlags -bor 0x0002 }
            'alt'   { $modFlags = $modFlags -bor 0x0001 }
            'shift' { $modFlags = $modFlags -bor 0x0004 }
            { $_ -in @('win', 'meta', 'super') } { $modFlags = $modFlags -bor 0x0008 }
        }
    }
    $modLabels = @()
    if ($modFlags -band 0x1) { $modLabels += 'Alt' }
    if ($modFlags -band 0x2) { $modLabels += 'Ctrl' }
    if ($modFlags -band 0x4) { $modLabels += 'Shift' }
    if ($modFlags -band 0x8) { $modLabels += 'Win' }
    $label = (@($modLabels) + (Get-VkName $vk)) -join '+'
    return @{ enabled = $enabled; vk = $vk; modifiers = ($modLabels -join '+'); modFlags = $modFlags; label = $label }
}

function Get-VoiceConfirmKnob {
    # Audit P4 (2026-12-29): the state.json voice.confirmActions knob (schema
    # v7) - confirm-before-act for the voice desktop tools (open_app /
    # activate_window). The sidecar reads the SAME knob live from state.json
    # (60 s cache); this reader serves the tray projection/toggle. The
    # settings-normalization pattern (like Get-VoicePttKnob): absent/invalid
    # = $false - OFF by default, the owner opts in.
    try {
        if ($script:state -and $script:state.PSObject.Properties['voice'] -and $script:state.voice -and
            $script:state.voice.PSObject.Properties['confirmActions']) {
            return [bool]$script:state.voice.confirmActions
        }
    } catch { }
    return $false
}

function Register-VoicePttHotkey([string]$trigger) {
    # (Re-)register the global hotkey per the knob. A DISABLED knob unregisters
    # and registers nothing (the acceptance criterion). The owner: a HIDDEN
    # form's handle (RegisterHotKey needs a real HWND; the message filter sees
    # the thread's whole queue - WM_HOTKEY arrives regardless of which window
    # owns it). Idempotent: every call unregisters the old registration first.
    # Returns $true only on a live registration.
    try {
        if (-not $script:voicePttOwnerForm -or $script:voicePttOwnerForm.IsDisposed) {
            $of = New-Object System.Windows.Forms.Form
            $of.ShowInTaskbar = $false
            $null = $of.Handle                          # force the handle WITHOUT showing
            $script:voicePttOwnerForm = $of
        }
        if (-not $script:voicePttFilterAdded) {
            $script:voicePttFilter = New-Object BasaltPttHotkey+Filter
            [System.Windows.Forms.Application]::AddMessageFilter($script:voicePttFilter)
            $script:voicePttFilterAdded = $true
            CLog 'voice-ptt: message filter installed (WM_HOTKEY dispatch)'
        }
        try { [void][BasaltPttHotkey]::UnregisterHotKey($script:voicePttOwnerForm.Handle, [BasaltPttHotkey]::Id) } catch { }
        $knob = Get-VoicePttKnob
        $script:voicePttRegistered = $false
        $script:voicePttRegFailed = ''
        if (-not $knob.enabled) {
            CLog "voice-ptt: knob disabled - nothing registered (trigger $trigger)"
            try { Update-MenuLabels } catch { }
            return $false
        }
        $ok = [BasaltPttHotkey]::RegisterHotKey($script:voicePttOwnerForm.Handle, [BasaltPttHotkey]::Id, [uint32]$knob.modFlags, [uint32]$knob.vk)
        $script:voicePttRegistered = [bool]$ok
        if (-not $ok) {
            $err = 0
            try { $err = [System.Runtime.InteropServices.Marshal]::GetLastPInvokeError() } catch { }
            $script:voicePttRegFailed = "not registered (the combination is likely taken by another app - win32 err $err)"
            CLog "voice-ptt: RegisterHotKey($($knob.label)) FAILED $script:voicePttRegFailed (trigger $trigger)"
        } else {
            CLog "voice-ptt: registered $($knob.label) (id 0x$([BasaltPttHotkey]::Id.ToString('X4')), trigger $trigger)"
        }
        try { Update-MenuLabels } catch { }
        return [bool]$ok
    } catch {
        CLog "voice-ptt: registration failed: $($_.Exception.Message)"
        try { Update-MenuLabels } catch { }
        return $false
    }
}

function Unregister-VoicePttHotkey {
    # The exit-path cleanup (the process exit releases the registration anyway;
    # this keeps a deliberate restart clean). Never throws.
    try {
        if ($script:voicePttPollTimer) { $script:voicePttPollTimer.Stop() }
        if ($script:voicePttOwnerForm -and -not $script:voicePttOwnerForm.IsDisposed) {
            [void][BasaltPttHotkey]::UnregisterHotKey($script:voicePttOwnerForm.Handle, [BasaltPttHotkey]::Id)
        }
        $script:voicePttRegistered = $false
    } catch { }
}

function Initialize-VoicePttHotkey {
    # The entry script's run-section hook (BEFORE Application.Run - the filter
    # must be in the loop): install the message filter + register per the knob.
    # A failure never stops the companion (the tray item remaps; the label
    # projects the failure).
    try {
        CLog 'voice-ptt: initializing'
        [void](Register-VoicePttHotkey 'startup')
    } catch { CLog "voice-ptt: init failed: $($_.Exception.Message)" }
}

function Invoke-VoicePttHotkey([int]$id) {
    # The WM_HOTKEY dispatch (the filter's Pressed callback - runs on the UI
    # thread inside the message loop). WM_HOTKEY fires on the key DOWN only
    # (probe-verified 2026-12-29): a second message while the key is held is
    # the auto-repeat (idempotent no-op). The key is re-checked here because a
    # sub-30 ms tap can land with the key already up - such a tap is ignored
    # (push-to-TALK, not a toggle; documented). Everything $script:-qualified
    # (the per-invocation child scope).
    try {
        if ($id -ne [BasaltPttHotkey]::Id) { return $false }
        $knob = Get-VoicePttKnob
        $kas = [int][BasaltPttHotkey]::GetAsyncKeyState($knob.vk)
        if ((($kas -band 0x8000) -eq 0)) { return $true }     # already up: a tap, ignored
        if ($script:voicePttOn) { return $true }              # auto-repeat: idempotent
        $script:voicePttOn = $true
        CLog 'voice-ptt: key down -> ptt on'
        # 1) show/restore the overlay + the lazy sidecar start (Show-VoiceOverlay
        #    is idempotent: it adopts a live window and adopts or spawns the
        #    sidecar - the same path the tray item takes).
        try { Show-VoiceOverlay 'ptt' } catch { CLog "voice-ptt: overlay show failed: $($_.Exception.Message)" }
        # 2) the page cmd (the pending queue carries it when the page is not
        #    ready yet - the cold-start race).
        Post-VoiceOvHostMsg ((@{ type = 'cmd'; cmd = 'ptt'; on = $true } | ConvertTo-Json -Compress))
        # 3) arm the release detector (WM_HOTKEY never fires on key up).
        Start-VoicePttPollTimer
        return $true
    } catch {
        Log-Throttled 'voice-ptt hotkey' $_.Exception.Message
        return $true
    }
}

function Invoke-VoicePttRelease {
    # The key came up (the poll timer's verdict). Send the page ptt off; the
    # page finishes the utterance (the full buffered audio) and restores the
    # mic state PTT found.
    if (-not $script:voicePttOn) { return }
    $script:voicePttOn = $false
    CLog 'voice-ptt: key up -> ptt off'
    Post-VoiceOvHostMsg ((@{ type = 'cmd'; cmd = 'ptt'; on = $false } | ConvertTo-Json -Compress))
    Stop-VoicePttPollTimer
}

function Start-VoicePttPollTimer {
    # The 30 ms release detector: GetAsyncKeyState on the UI thread is a cheap
    # P/Invoke (no I/O - the poll tick's rule holds). The tick handler resolves
    # everything through $script: (the per-invocation child scope).
    if ($script:voicePttPollTimer) { try { $script:voicePttPollTimer.Start() } catch { } ; return }
    $t = New-Object System.Windows.Forms.Timer
    $t.Interval = 30
    $t.Add_Tick({
        param($snd, $e)
        try {
            if (-not $script:voicePttOn) { $snd.Stop(); return }
            $knob = Get-VoicePttKnob
            $kas = [int][BasaltPttHotkey]::GetAsyncKeyState($knob.vk)
            if ((($kas -band 0x8000) -eq 0)) { Invoke-VoicePttRelease }
        } catch { }
    })
    $script:voicePttPollTimer = $t
    try { $t.Start() } catch { }
}
function Stop-VoicePttPollTimer {
    try { if ($script:voicePttPollTimer) { $script:voicePttPollTimer.Stop() } } catch { }
}

function Post-VoiceOvHostMsg([string]$json) {
    # Deliver a host->page message: immediately when the page is ready
    # ($script:voiceOvReady - NavigationCompleted succeeded, so the page's
    # message listener is registered), otherwise QUEUE it - a 250 ms timer
    # drains the queue when the page becomes ready. The cold-start race: a PTT
    # press or a quick-prompts click while the overlay has never been opened
    # (the window + the sidecar + the page take a few seconds to exist) must
    # not lose the message.
    try {
        if ($script:voiceOvReady -and $script:voiceOvCtrl) {
            $core = $null
            try { $core = $script:voiceOvCtrl.CoreWebView2 } catch { }
            if ($core) {
                $core.PostWebMessageAsJson($json)
                return
            }
        }
    } catch { Log-Throttled 'voice-ptt post' $_.Exception.Message }
    if (-not $script:voiceOvPendingMsgs) {
        $script:voiceOvPendingMsgs = New-Object 'System.Collections.Generic.List[string]'
    }
    $script:voiceOvPendingMsgs.Add($json)
    if (-not $script:voiceOvPendingTimer) {
        $t = New-Object System.Windows.Forms.Timer
        $t.Interval = 250
        $t.Add_Tick({
            param($snd, $e)
            try {
                if (-not $script:voiceOvReady) { return }
                $list = $script:voiceOvPendingMsgs
                if (-not $list -or $list.Count -eq 0) { $snd.Stop(); return }
                $core = $null
                try { $core = $script:voiceOvCtrl.CoreWebView2 } catch { }
                if (-not $core) { return }
                foreach ($m in $list.ToArray()) { $core.PostWebMessageAsJson($m) }   # .ToArray(): the binder trap
                $list.Clear()
                $snd.Stop()
                CLog 'voice-ptt: pending host->page queue drained (the page is ready)'
            } catch { }
        })
        $script:voiceOvPendingTimer = $t
    }
    try { $script:voiceOvPendingTimer.Start() } catch { }
}

function Show-PttKeyDialog {
    # The tray 'Voice: set push-to-talk key...' dialog: captures the NEXT key
    # + the held modifiers (KeyPreview), writes voice.hotkey, re-registers the
    # global hotkey, emits voice.hotkey + toasts. FixedDialog; the captured
    # state rides the FORM (Add-Member - the closure-over-locals trap); OK/
    # Cancel resolve through the sender. The global hotkey is unregistered
    # while the dialog is open (capturing Ctrl+F1 must not fire the OLD
    # registration behind the dialog) and re-registered on close.
    try {
        $knob = Get-VoicePttKnob
        Unregister-VoicePttHotkey      # capturing Ctrl+F1 must not fire the OLD registration behind the dialog
        $f = New-Object System.Windows.Forms.Form
        $f.Text = 'Push-to-talk key'
        Set-BasaltFormIcon $f
        $f.BackColor = $Col.bg
        $f.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
        $f.ClientSize = New-Object System.Drawing.Size(360, 230)
        $f.StartPosition = 'CenterScreen'
        $f.ShowInTaskbar = $false
        $f.KeyPreview = $true
        $hdr = New-Object System.Windows.Forms.Label
        $hdr.Text = 'Push-to-talk key'
        $hdr.AutoSize = $true
        $hdr.ForeColor = $Col.text
        $hdr.Font = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
        $hdr.Location = New-Object System.Drawing.Point(14, 12)
        $f.Controls.Add($hdr)
        $cur = New-Object System.Windows.Forms.Label
        $cur.Text = "Current: $(if ($knob.enabled) { $knob.label } else { 'off' })"
        $cur.AutoSize = $true
        $cur.ForeColor = $Col.muted
        $cur.Location = New-Object System.Drawing.Point(14, 38)
        $f.Controls.Add($cur)
        $cap = New-Object System.Windows.Forms.Label
        $cap.Text = 'Press a key combination (with Ctrl/Alt/Shift/Win held)...'
        $cap.AutoSize = $true
        $cap.MaximumSize = New-Object System.Drawing.Size(332, 0)
        $cap.ForeColor = $Col.muted
        $cap.Location = New-Object System.Drawing.Point(14, 62)
        $f.Controls.Add($cap)
        $capVal = New-Object System.Windows.Forms.Label
        $capVal.Text = '(nothing captured yet)'
        $capVal.AutoSize = $true
        $capVal.ForeColor = $Col.green
        $capVal.Location = New-Object System.Drawing.Point(14, 84)
        $f.Controls.Add($capVal)
        $chk = New-Object System.Windows.Forms.CheckBox
        $chk.Text = 'Push-to-talk enabled'
        $chk.Checked = [bool]$knob.enabled
        $chk.AutoSize = $true
        $chk.ForeColor = $Col.text
        $chk.Location = New-Object System.Drawing.Point(14, 116)
        $f.Controls.Add($chk)
        $note = New-Object System.Windows.Forms.Label
        $note.Text = 'Hold the key to talk; release to send. Esc cancels.'
        $note.AutoSize = $true
        $note.ForeColor = $Col.muted
        $note.Font = New-Object System.Drawing.Font('Segoe UI', 8)
        $note.Location = New-Object System.Drawing.Point(14, 142)
        $f.Controls.Add($note)
        # the captured state rides the FORM (the closure trap - the handler
        # resolves through the sender, never a function local)
        $f | Add-Member -NotePropertyName PttOk -NotePropertyValue $false -Force
        $f | Add-Member -NotePropertyName PttCapVk -NotePropertyValue 0 -Force
        $f | Add-Member -NotePropertyName PttCapMods -NotePropertyValue '' -Force
        $f | Add-Member -NotePropertyName PttCapLabel -NotePropertyValue '' -Force
        $f | Add-Member -NotePropertyName PttCapLabelControl -NotePropertyValue $capVal -Force
        $f.Add_KeyDown({
            param($s, $e)
            try {
                if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Escape) { $s.Close(); return }
                $kc = $e.KeyCode
                if ($kc -in @([System.Windows.Forms.Keys]::ControlKey, [System.Windows.Forms.Keys]::ShiftKey,
                              [System.Windows.Forms.Keys]::Menu, [System.Windows.Forms.Keys]::LWin,
                              [System.Windows.Forms.Keys]::RWin)) { return }     # a modifier alone: wait for the real key
                # KeyEventArgs.Modifiers carries VK codes (not bit flags) - the
                # boolean properties + a GetAsyncKeyState probe for Win are the
                # reliable reads. Canonical order: Alt, Ctrl, Shift, Win.
                $mods = @()
                if ($e.Alt) { $mods += 'Alt' }
                if ($e.Control) { $mods += 'Ctrl' }
                if ($e.Shift) { $mods += 'Shift' }
                $winDown = ((([int][BasaltPttHotkey]::GetAsyncKeyState(0x5B) -band 0x8000) -ne 0) -or
                            (([int][BasaltPttHotkey]::GetAsyncKeyState(0x5C) -band 0x8000) -ne 0))
                if ($winDown) { $mods += 'Win' }
                $s.PttCapVk = [int]$e.KeyValue
                $s.PttCapMods = ($mods -join '+')
                $s.PttCapLabel = ((@($mods) + (Get-VkName ([int]$e.KeyValue))) -join '+')
                $s.PttCapLabelControl.Text = "Captured: $($s.PttCapLabel)   (press OK to keep)"
            } catch { }
        })
        $btnOk = New-Object System.Windows.Forms.Button
        $btnOk.Text = 'OK'
        $btnOk.Size = New-Object System.Drawing.Size(84, 26)
        $btnOk.Location = New-Object System.Drawing.Point(168, 176)
        $btnOk.Add_Click({ param($s) $frm = $s.FindForm(); $frm.PttOk = $true; $frm.Close() })
        $f.Controls.Add($btnOk)
        $btnCancel = New-Object System.Windows.Forms.Button
        $btnCancel.Text = 'Cancel'
        $btnCancel.Size = New-Object System.Drawing.Size(84, 26)
        $btnCancel.Location = New-Object System.Drawing.Point(260, 176)
        $btnCancel.Add_Click({ param($s) $s.FindForm().Close() })
        $f.Controls.Add($btnCancel)
        $f.AcceptButton = $btnOk
        $f.CancelButton = $btnCancel
        [void]$f.ShowDialog()
        $ok = [bool]$f.PttOk
        $newOn = [bool]$chk.Checked
        $newVk = if ($f.PttCapVk -gt 0) { [int]$f.PttCapVk } else { $knob.vk }
        $newMods = if ($f.PttCapMods) { [string]$f.PttCapMods } else { $knob.modifiers }
        $f.Dispose()
        if ($ok) {
            Set-StateField $script:state.voice 'hotkey' ([PSCustomObject]@{ enabled = $newOn; vk = $newVk; modifiers = $newMods })
            Save-State
            $newLabel = ((@($newMods -split '\+' | Where-Object { $_ }) + (Get-VkName $newVk)) -join '+')
            Write-Event 'ui' 'voice.hotkey' @{ enabled = $newOn; vk = $newVk; modifiers = $newMods; label = $newLabel; trigger = 'tray-dialog' } ''
            [void](Register-VoicePttHotkey 'tray-dialog')
            Toast 'Companion' $(if ($newOn) { "Push-to-talk key: $newLabel (hold to talk, release to send)." } else { 'Push-to-talk disabled - the hotkey is unregistered.' }) 'Info'
        } else {
            [void](Register-VoicePttHotkey 'tray-dialog-cancel')
        }
    } catch {
        CLog "ptt key dialog failed: $($_.Exception.Message)"
        try { [void](Register-VoicePttHotkey 'tray-dialog-error') } catch { }
    }
}

