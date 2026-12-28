# basalt-companion module: analytics persistence (entry: basalt-companion.ps1)
# Appends every dashboard sample (Add-Sample cadence only - no new timers/polling) to a
# daily CSV under analytics\ so tok/s, RAM/VRAM and gap trends survive companion restarts.
# Purely additive: the charts keep reading $script:samples exactly as before.
#
# Store format - one CSV row per sample (~10 s cadence), UTF-8, invariant-culture numbers,
# header line on the first row of each file:
#   ts,mode,model,decode_tps,prefill_tps,acc_pct,hit_pct,
#   ram_used_gib,ram_total_gib,vram_used_gib,vram_total_gib,gpu_pct,gap_today,
#   gpu_temp_c,gpu_power_w      (the last two added by M10, 2026-12-13 - appended
#                               AFTER gap_today so index-based readers keep working)
#   Empty metric cells = not available at sample time (e.g. server down, no telemetry).
# Retention   - roll to a new dated file basalt-samples-YYYYMMDD.csv when the day changes;
#               keep the last $Script:AnalyticsKeepFiles daily files (14 = two weeks) and
#               delete older ones whenever a new file is created. ~8640 rows/day at 10 s.
$AnalyticsDir = Join-Path $Dir 'analytics'
$Script:AnalyticsKeepFiles = 14

function Format-AnalyticsCell($v) {
    if ($null -eq $v) { return '' }
    if ($v -is [double]) { return $v.ToString('0.##', [System.Globalization.CultureInfo]::InvariantCulture) }
    return ([string]$v).Replace(',', ';')
}

function Write-AnalyticsSample($sample) {
    try {
        if (-not (Test-Path $AnalyticsDir)) { New-Item -ItemType Directory -Path $AnalyticsDir -Force | Out-Null }
        $day  = (Get-Date).ToString('yyyyMMdd')
        $file = Join-Path $AnalyticsDir "basalt-samples-$day.csv"
        $hdr  = 'ts,mode,model,decode_tps,prefill_tps,acc_pct,hit_pct,ram_used_gib,ram_total_gib,vram_used_gib,vram_total_gib,gpu_pct,gap_today,gpu_temp_c,gpu_power_w'
        $isNew = -not (Test-Path $file)
        $model = if ($script:statusOk -and $script:status -and $script:status.PSObject.Properties['model']) { [string]$script:status.model } else { '' }
        $row = @(
            (Format-AnalyticsCell $sample.ts.ToString('yyyy-MM-dd HH:mm:ss')),
            (Format-AnalyticsCell $script:mode),
            (Format-AnalyticsCell $model),
            (Format-AnalyticsCell $sample.decode),
            (Format-AnalyticsCell $sample.prefill),
            (Format-AnalyticsCell $sample.acc),
            (Format-AnalyticsCell $sample.hit),
            (Format-AnalyticsCell $sample.ram),
            (Format-AnalyticsCell $sample.ramTotal),
            (Format-AnalyticsCell $sample.vram),
            (Format-AnalyticsCell $sample.vramTotal),
            (Format-AnalyticsCell $sample.gpu),
            (Format-AnalyticsCell $script:gapToday),
            (Format-AnalyticsCell $sample.gpuTempC),
            (Format-AnalyticsCell $sample.gpuPowerW)
        ) -join ','
        if ($isNew) {
            # retention: keep only the newest N dated files, then write the fresh one with header
            $old = @(Get-ChildItem $AnalyticsDir -Filter 'basalt-samples-*.csv' -ErrorAction SilentlyContinue |
                     Sort-Object Name -Descending | Select-Object -Skip $Script:AnalyticsKeepFiles)
            foreach ($f in $old) { Remove-Item $f.FullName -Force -ErrorAction SilentlyContinue }
            [System.IO.File]::AppendAllText($file, $hdr + "`r`n" + $row + "`r`n")
            # 2026-12-29: CLog does not resolve in this hook's scope (every
            # midnight since 2026-12-14 the success line threw and the catch
            # below logged the scary text); Log-Throttled demonstrably works
            # here - the catch itself proves it. Same message, working logger.
            Log-Throttled 'analytics' "new daily file $(Split-Path $file -Leaf) (kept last $Script:AnalyticsKeepFiles, pruned $($old.Count))"
        } else {
            [System.IO.File]::AppendAllText($file, $row + "`r`n")
        }
    } catch { Log-Throttled 'analytics' $_.Exception.Message }
}