# basalt-companion module: disk-space guard (M7, 2026-12-13 MoSCoW wave 3)
# The engine's working set lives on the system disk next to the packs: engine.log
# growth, conversation-cache dirs, KV spill, and (for Strata) the launch configs.
# A nearly-full disk turns a restart into a crash loop - the crash-guarded launcher
# retries into the same wall. This module measures free space on the volume holding
# $Dir and puts a confirm-gate (overrideable, loud) in front of the server-(re)start
# ENTRY points: Start-Handoff, Restart-BasaltForConfig and the tray Start/Restart
# handlers. The op-watch timer's follow-through Start-Launcher is deliberately NOT
# gated: its flow already passed the gate at entry (no double dialogs).
# Resource gates (2026-12-19): when the prompt FIRES, the guard marks the Ctl
# ('diskGate') so the worker's gate evaluation announces it exactly like the
# RAM/VRAM gates (toast + the resource window auto-open) - the prompt itself
# stays as it was. The worker also reads $script:DiskGuardMinGiB from THIS file
# (it dot-sources it for Get-FreeDiskGiB) - one threshold, both sides.
# Zero load-time side effects; functions only. Dot-sourced by the entry script.
$script:DiskGuardMinGiB = 10.0   # headroom the engine wants for logs, KV spill, caches

function Get-FreeDiskGiB([string]$path) {
    # Free GiB on the volume containing $path; $null when it cannot be measured
    # (the guard must never block an operation by breaking itself). NB: New-Object,
    # NOT ::new - this runs inside compiled tray/timer handlers too (binder pitfall).
    try {
        $qualifier = Split-Path -Qualifier $path -ErrorAction Stop   # 'C:\'
        $drv = New-Object -TypeName System.IO.DriveInfo -ArgumentList $qualifier
        return [double]$drv.AvailableFreeSpace / 1GB
    } catch { return $null }
}
function Confirm-DiskPrompt([string]$text) {
    # The Yes/No dialog as its OWN function so the test harness can stub it without
    # WinForms (same pattern as Confirm-ModelSwitch in models.ps1).
    $r = [System.Windows.Forms.MessageBox]::Show($text, 'Disk space low',
        [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning)
    return ($r -eq [System.Windows.Forms.DialogResult]::Yes)
}
function Confirm-DiskSpace([string]$what) {
    # $true = proceed (above the threshold, overridden, or the measurement itself
    # failed - the guard degrades to a pass, never to a block). $false = the user
    # cancelled at the low-space prompt; callers return without touching anything.
    $free = Get-FreeDiskGiB $Dir
    if ($null -eq $free) { Log-Throttled 'disk-guard' "free space near $Dir unreadable - proceeding without the guard"; return $true }
    if ($free -gt $script:DiskGuardMinGiB) { return $true }
    $qual  = Split-Path -Qualifier $Dir
    $freeR = [math]::Round($free, 1)
    CLog "disk guard: $freeR GiB free on $qual (threshold $($script:DiskGuardMinGiB) GiB) - $what"
    # Resource gates (2026-12-19): mark the prompt active in the worker's Ctl so
    # the gate evaluation announces it (toast + the resource window auto-open)
    # the same way it announces the RAM/VRAM gates. The marker clears when the
    # prompt resolves; a CANCELLED operation leaves the worker's own launcher/
    # start-up condition to keep the gate honest if a start follows. Guarded:
    # the harnesses call this without a workerCtl.
    $gateMarked = $false
    try {
        if ($script:workerCtl) {
            $script:workerCtl['diskGate'] = @{ freeGiB = $freeR; what = $what; at = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') }
            $gateMarked = $true
        }
    } catch { }
    $proceed = Confirm-DiskPrompt "Only $freeR GiB free on $qual - below the $($script:DiskGuardMinGiB) GiB headroom the engine wants for logs, KV spill and caches.`n`n$what may fail or crash-loop until space is freed.`n`nProceed anyway?"
    # NB: ConcurrentDictionary has no 1-argument Remove on this binder - TryRemove
    try { if ($gateMarked) { $gv = $null; $null = $script:workerCtl.TryRemove('diskGate', [ref]$gv) } } catch { }
    if ($proceed) {
        CLog "disk guard: override - proceeding with $what at $freeR GiB free"
        Write-Event 'ui' 'disk.guard' @{ what = $what; freeGiB = $freeR; decision = 'override' } ''   # M5
        return $true
    }
    CLog "disk guard: $what cancelled at the disk prompt ($freeR GiB free)"
    Write-Event 'ui' 'disk.guard' @{ what = $what; freeGiB = $freeR; decision = 'cancel' } ''   # M5
    try { Toast 'Disk' "Cancelled - $what needs more than $([math]::Round($script:DiskGuardMinGiB)) GiB free (currently $freeR GiB)." 'Warning' } catch { }
    return $false
}