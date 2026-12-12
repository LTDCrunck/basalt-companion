# basalt-companion module: status polling, telemetry, log tailing, sampling (entry: basalt-companion.ps1)
# Moved verbatim from the monolith (original lines 226-252 + 293-490) in the module-split refactor.
# Dot-sourced by the entry script - never run standalone.
# Strata's /v1/status can omit machine (no telemetry snapshot): sample RAM/VRAM from the OS.
function Get-MemFallback {
    # nvidia-smi spawn is expensive (~0.5-1 s); the 2 s fast-poll window would
    # otherwise run it every tick. Serve the last sample while it is < 10 s old.
    $now = Get-Date
    if ($script:memCache -and $script:memCache.val -and (($now - $script:memCache.ts).TotalSeconds -lt 10)) {
        return $script:memCache.val
    }
    try {
        $os = Get-CimInstance Win32_OperatingSystem
        $row = (& nvidia-smi --query-gpu=memory.used,memory.total,utilization.gpu --format=csv,noheader,nounits | Select-Object -First 1)
        $f = ($row -split ',')
        $val = @{
            ramUsed      = [double]$os.TotalVisibleMemorySize / 1MB - [double]$os.FreePhysicalMemory / 1MB
            ramTotal     = [double]$os.TotalVisibleMemorySize / 1MB
            vramGiB      = [double]$f[0].Trim() / 1024.0
            vramTotalGiB = [double]$f[1].Trim() / 1024.0
            gpuPct       = [double]$f[2].Trim()
        }
        $script:memCache = @{ ts = $now; val = $val }
        return $val
    } catch { return $null }
}
function Get-MemTxt {
    # One RAM/VRAM/GPU phrase for the dashboard head and the tray tooltip, either mode.
    $s = $script:status
    if ($s -and $s.machine -and $s.machine.ram -and $s.machine.gpu) {
        return "RAM $([math]::Round([double]$s.machine.ram.used_gib,1))/$($s.machine.ram.total_gib) GiB  -  VRAM $([math]::Round([double]$s.machine.gpu.used_mib/1024.0,1))/$([math]::Round([double]$s.machine.gpu.total_mib/1024.0,1)) GiB  -  GPU $($s.machine.gpu.util_pct)%"
    }
    $fb = Get-MemFallback
    if ($fb) {
        return "RAM $([math]::Round($fb.ramUsed,1))/$([math]::Round($fb.ramTotal,1)) GiB  -  VRAM $([math]::Round($fb.vramGiB,1))/$([math]::Round($fb.vramTotalGiB,1)) GiB  -  GPU $([math]::Round($fb.gpuPct))%"
    }
    return ''
}

# ---------- mode (basalt | strata) ----------
function Set-Mode([string]$m, [string]$why) {
    if ($m -ne 'basalt' -and $m -ne 'strata') { return }
    if ($m -eq $script:mode) { return }
    $script:mode = $m
    # per-request metrics from the old backend are stale the moment the mode flips
    $script:liveRate = $null; $script:lastDone = $null; $script:expertHit = $null
    if ($script:chHit -and $script:chHit.Tag) {
        $script:chHit.Tag.Title = if ($m -eq 'strata') { 'expert cache hit' } else { 'conversation cache hit' }
    }
    $script:state.mode = $m
    $script:state.modeSince = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    Save-State
    CLog "mode -> $m ($why)"
}

# ---------- status polling ----------
function Test-Status {
    try {
        # 2 s (was 3): a hung server used to block the UI thread up to 3 s per tick
        $s = Invoke-RestMethod $StatusUrl -TimeoutSec 2
        $script:status = $s; $script:statusOk = $true
        return $true
    } catch {
        $script:statusOk = $false
        if (((Get-Date) - $script:lastErrLog).TotalSeconds -gt 120) {
            $script:lastErrLog = Get-Date
            CLog "status unreachable: $($_.Exception.Message)"
        }
        return $false
    }
}
function Get-Health {
    if (-not $script:statusOk) { return 'red' }
    $s = $script:status
    if ($s.loading) { return 'yellow' }
    # Strata's status has no concurrency.queued and its machine block can be null
    $freeGiB = $null
    if ($s.machine -and $s.machine.ram) { $freeGiB = [double]$s.machine.ram.total_gib - [double]$s.machine.ram.used_gib }
    $queued = 0
    if ($s.concurrency -and $s.concurrency.PSObject.Properties['queued']) { $queued = [int]$s.concurrency.queued }
    if (($script:mode -eq 'basalt' -and $script:gapToday -gt 0) -or ($null -ne $freeGiB -and $freeGiB -lt 6) -or $queued -gt 0) { return 'yellow' }
    if ($script:mode -eq 'basalt') {
        $cut = (Get-Date).AddMinutes(-10)
        foreach ($ev in $script:ramEvents) { if ($ev -gt $cut) { return 'yellow' } }
    }
    return 'green'
}
function Format-Ago($epochSec) {
    try {
        if ($null -eq $epochSec) { return 'n/a' }   # missing field degrades this one label
        $t = [DateTimeOffset]::FromUnixTimeSeconds([double]$epochSec).LocalDateTime
        $d = (Get-Date) - $t
        if ($d.TotalSeconds -lt 90) { return "$([math]::Round($d.TotalSeconds))s ago" }
        if ($d.TotalMinutes -lt 90) { return "$([math]::Round($d.TotalMinutes))m ago" }
        return "$([math]::Round($d.TotalHours,1))h ago"
    } catch { return 'n/a' }
}
function FmtNum($v) { if ($null -eq $v) { return '-' } return ('{0:0.##}' -f [double]$v) }

# ---------- log tailing ----------
function Read-NewLines([string]$path, [hashtable]$store) {
    if (-not (Test-Path $path)) { return @() }
    $item = Get-Item $path
    $rec = $store[$path]
    if (-not $rec -or $item.Length -lt $rec.offset) { $rec = @{ offset = 0 }; $store[$path] = $rec }
    if ($item.Length -eq $rec.offset) { return @() }
    $fs = $null
    try {
        $fs = [System.IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
        $cap = [math]::Min($item.Length - $rec.offset, 2MB)
        $fs.Seek($item.Length - $cap, 'Begin') | Out-Null
        $buf = New-Object byte[] $cap
        $read = $fs.Read($buf, 0, $cap)
        $rec.offset = $item.Length - $cap + $read
        $text = [System.Text.Encoding]::UTF8.GetString($buf, 0, $read)
        return @($text -split "`r?`n")
    } catch { return @() } finally { if ($fs) { $fs.Dispose() } }
}
function Parse-EngineTs([string]$line) {
    if ($line -match '^(\d{2})-(\d{2}) (\d{2}):(\d{2}):(\d{2}) ') {
        try {
            $dt = Get-Date -Year (Get-Date).Year -Month ([int]$Matches[1]) -Day ([int]$Matches[2]) -Hour ([int]$Matches[3]) -Minute ([int]$Matches[4]) -Second ([int]$Matches[5])
            if ($dt -gt (Get-Date).AddDays(1)) { $dt = $dt.AddYears(-1) }
            return $dt
        } catch { return $null }
    }
    return $null
}
function Tail-Logs {
    $today = Get-Date -Format 'yyyyMMdd'
    if ($today -ne $script:logDate) {
        $script:logDate = $today; $script:gapToday = 0; $script:ramToday = 0
        $script:gapEvents.Clear(); $script:ramEvents.Clear()
        CLog "new day - counters reset"
    }
    # launcher run-log (today's file) - Basalt mode only: re-reading it in Strata mode
    # restored a stale liveRate/lastDone from the last Basalt lines and poisoned samples
    if ($script:mode -eq 'basalt') {
        $runLog = Join-Path $RunLogDir ("run-$today.log")
        foreach ($line in (Read-NewLines $runLog $script:logOffsets)) {
            if ($line -match 'live \| s\d+ tg=\d+/\d+ ([\d.]+)t/s \| total (\d+)t/s') {
                $script:liveRate = [double]$Matches[1]
            }
            elseif ($line -match 's\d+ done\s+pp=(\d+)/(\d+)c\s+([\d.]+)s(?:\s+(\d+)t/s)?\s+tg=(\d+)\s+([\d.]+)t/s\s+acc=(\d+)%\s+dl=([\d.]+)\s+ttft=([\d.]+)s\s+end=(\S+)\s+hit=([\d.]+)%') {
                $ppRate = $null; if ($Matches[4]) { $ppRate = [double]$Matches[4] }
                $script:lastDone = @{ tg = [double]$Matches[5]; acc = [double]$Matches[7]; hit = [double]$Matches[11]; ppRate = $ppRate }
            }
            # NOTE: no gap counting here - the run-log is a tee of the engine's own output,
            # so counting it here too double-counted every event (gaps are engine.log-only now)
        }
    }
    # newest engine.log under the cache (rescan every 60 s).
    # NOT mode-gated: today's gap/RAM event history is recounted from the day's log on
    # attach even in Strata mode, so a companion restart never zeroes "gaps today".
    if ((Get-Date) -gt $script:engineScan -or -not $script:engineLog -or -not (Test-Path $script:engineLog)) {
        $script:engineScan = (Get-Date).AddSeconds(60)
        $cand = Get-ChildItem "$env:USERPROFILE\.cache\basalt" -Directory -ErrorAction SilentlyContinue | ForEach-Object {
            $el = Join-Path $_.FullName 'engine.log'; if (Test-Path $el) { Get-Item $el }
        } | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($cand -and $cand.FullName -ne $script:engineLog) {
            $script:engineLog = $cand.FullName
            $script:logOffsets[$script:engineLog] = @{ offset = 0 }   # read the whole file; date filter below
            CLog "engine log now: $($script:engineLog)"
        }
    }
    if ($script:engineLog -and (Test-Path $script:engineLog)) {
        foreach ($line in (Read-NewLines $script:engineLog $script:logOffsets)) {
            $isToday = $true
            $ts = Parse-EngineTs $line
            if ($ts) { $isToday = ($ts.ToString('yyyyMMdd') -eq $today) }
            # real gap events only ("basalt gap: warning: slot=N ..."): excludes the
            # "warning: summary" aggregate lines (same events, not new ones) and any
            # echo of the --gap-warnings flag itself
            if ($line -match 'basalt gap: warning: slot=\d+') {
                if ($isToday) { $script:gapToday++; if ($ts) { $script:gapEvents.Add($ts) } }
            }
            if ($line -match 'RAM low|RAM critical|left VRAM dropped') {
                if ($isToday) { $script:ramToday++; if ($ts) { $script:ramEvents.Add($ts) } }
            }
            if ($script:mode -eq 'basalt' -and $line -match 'decode expert cache hit rate: ([\d.]+)%') { $script:expertHit = [double]$Matches[1] }
        }
    }
    # Strata mode: the handoff instance's own engine log carries the serve lines
    # (no timestamps there - they are rates, not dated events, so no day filter)
    if ($script:mode -eq 'strata' -and (Test-Path $HoEngineLog)) {
        foreach ($line in (Read-NewLines $HoEngineLog $script:logOffsets)) {
            if ($line -match 'strata serve: prompt .* in [\d.]+ ms \(([\d.]+) tok/s\), (\d+) generated in [\d.]+ ms \(([\d.]+) tok/s\), drafts accepted (\d+) of (\d+)') {
                # $1 prefill t/s, $3 decode t/s, $5/$6 draft acceptance
                $script:lastDone = @{ tg = [double]$Matches[3]; acc = (100.0 * [double]$Matches[5] / [double]$Matches[6]); ppRate = [double]$Matches[1]; hit = $null }
            }
            elseif ($line -match 'strata serve: decode expert cache hit rate: ([\d.]+)%') {
                $script:expertHit = [double]$Matches[1]
            }
        }
    }
}

# ---------- sampling ----------
function Add-Sample {
    $decode = $null; $prefill = $null; $acc = $null; $hit = $null; $ram = $null; $vram = $null; $gpu = $null
    $ramTotal = $null; $vramTotal = $null
    if ($script:statusOk -and $script:status) {
        $s = $script:status
        $inFlight = 0
        if ($s.activity -and $s.activity.PSObject.Properties['in_flight']) { $inFlight = [int]$s.activity.in_flight }
        if ($inFlight -gt 0) {
            # Basalt has a live per-second line; Strata does not - its most recent
            # finished request's decode rate is the honest stand-in while busy.
            if ($script:liveRate) { $decode = $script:liveRate }
            elseif ($script:lastDone -and $script:lastDone.tg) { $decode = $script:lastDone.tg }
        }
        elseif ($s.last_timings) {
            if ($s.last_timings.predicted_per_second) { $decode = [double]$s.last_timings.predicted_per_second }
            if ($s.last_timings.prompt_per_second)    { $prefill = [double]$s.last_timings.prompt_per_second }
            if ($s.last_timings.draft_n -gt 0)        { $acc = 100.0 * [double]$s.last_timings.draft_n_accepted / [double]$s.last_timings.draft_n }
        }
        if ($script:lastDone) {
            if ($null -ne $script:lastDone.hit)    { $hit = $script:lastDone.hit }
            if ($null -ne $script:lastDone.acc)    { $acc = $script:lastDone.acc }
            if ($null -ne $script:lastDone.ppRate) { $prefill = $script:lastDone.ppRate }
        }
        # Strata has no conversation-cache metric; the expert-cache hit rate is the analog
        if ($null -eq $hit -and $script:mode -eq 'strata' -and $null -ne $script:expertHit) { $hit = $script:expertHit }
        # Strata's machine block can be null (no telemetry) - fill the gaps from the OS
        if ($s.machine) {
            if ($s.machine.ram) { $ram = [double]$s.machine.ram.used_gib; if ($s.machine.ram.PSObject.Properties['total_gib']) { $ramTotal = [double]$s.machine.ram.total_gib } }
            if ($s.machine.gpu) { $vram = [double]$s.machine.gpu.used_mib / 1024.0; $gpu = [double]$s.machine.gpu.util_pct; if ($s.machine.gpu.PSObject.Properties['total_mib']) { $vramTotal = [double]$s.machine.gpu.total_mib / 1024.0 } }
        }
    }
    if ($null -eq $ram -or $null -eq $vram) {
        $fb = Get-MemFallback
        if ($fb) {
            if ($null -eq $ram)  { $ram  = $fb.ramUsed }
            if ($null -eq $vram) { $vram = $fb.vramGiB }
            if ($null -eq $gpu)  { $gpu  = $fb.gpuPct }
            if ($null -eq $ramTotal)  { $ramTotal  = $fb.ramTotal }
            if ($null -eq $vramTotal) { $vramTotal = $fb.vramTotalGiB }
        }
    }
    $sample = [PSCustomObject]@{ ts = Get-Date; decode = $decode; prefill = $prefill; acc = $acc; hit = $hit; ram = $ram; vram = $vram; gpu = $gpu; ramTotal = $ramTotal; vramTotal = $vramTotal }
    $script:samples.Add($sample)
    while ($script:samples.Count -gt 400) { $script:samples.RemoveAt(0) }
    Write-AnalyticsSample $sample
}
