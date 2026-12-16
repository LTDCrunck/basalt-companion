# basalt-companion module: cloud-vs-local cost comparison (2026-12-16)
# Pure data + pure functions - ZERO load-time side effects (the disk.ps1/gateway.ps1
# pattern), so BOTH the UI process and the worker pipeline can dot-source it.
#
# The feature: the dashboard lets the user pick one of the top hosted agentic models
# (OpenAI / Anthropic / Google / xAI - curated from the public agentic-repo benchmark
# leaderboards, SWE-bench & friends, and the providers' pricing pages, December 2026)
# and see what the SAME workload would cost on that hosted API versus running it on
# this machine:
#   cloud side  = assumed daily token volume x the model's per-1M-token rates
#   local side  = MEASURED GPU energy today (the worker integrates the analytics CSV's
#                 gpu_power_w column) projected to 24 h, priced at the NL kWh tariff
#   saved       = cloud - local, per day and per month
#
# The model table is a CURATED SNAPSHOT (as-of dates per row): refreshing prices =
# editing this table, the same zero-dependency way the KV preset tables work. The
# benchmark labels quote the public leaderboards (swebench.com ranks the official
# SWE-bench leaderboards; llm-stats.com / benchlm.ai / llmbenchmark.ai aggregate);
# the sources + as-of dates ride every row so the page can cite them.
#
# state.json carries the user's knobs under 'costCompare' (schema v3, migrated by
# state.ps1): selectedModel ('' = the table default), kwhRateEur, fxUsdEur,
# dailyTokensM. Get-CostSettings normalizes whatever it finds against
# $script:CostDefaults below.

# ---------- curated hosted-agentic-model table (December 2026) ----------
# Order = benchmark standing (the selector shows them in this order). Prices are USD
# per 1M tokens (input / output) from the providers' pricing pages; 'benchmark' +
# 'source' + 'asOf' are the citation the dashboard shows. Extensible: add a row and
# the selector/savings math picks it up with no other change.
$script:CloudModels = @(
    @{ id = 'claude-opus-5.5';  provider = 'Anthropic'; name = 'Claude Opus 5.5';
       benchmark = 'SWE-bench Verified leader (~96%; swebench.com ranks Claude Opus #1)';
       source = 'swebench.com + benchlm.ai'; asOf = '2026-12'; inUsd = 4.00;  outUsd = 20.00 }
    @{ id = 'gemini-4-carbon';  provider = 'Google';    name = 'Gemini 4 Carbon';
       benchmark = 'Gemini 4 flagship tier (paid tier from 2026-12-01)';
       source = 'ai.google.dev'; asOf = '2026-12'; inUsd = 4.00;  outUsd = 20.00 }
    @{ id = 'gpt-5.5';          provider = 'OpenAI';    name = 'GPT-5.5';
       benchmark = 'OpenAI flagship (<272K context tier)';
       source = 'developers.openai.com'; asOf = '2026-12'; inUsd = 5.00;  outUsd = 30.00 }
    @{ id = 'grok-4.7';         provider = 'xAI';       name = 'Grok 4.7';
       benchmark = 'xAI flagship (prompts <200K context)';
       source = 'docs.x.ai'; asOf = '2026-12'; inUsd = 2.00;  outUsd = 6.00 }
    @{ id = 'claude-sonnet-5.5'; provider = 'Anthropic'; name = 'Claude Sonnet 5.5';
       benchmark = 'agentic coding workhorse; SWE-bench Verified (agentic) leader (~77%)';
       source = 'llm-stats.com + platform.claude.com'; asOf = '2026-12'; inUsd = 2.00;  outUsd = 10.00 }
    @{ id = 'gemini-4-neon';    provider = 'Google';    name = 'Gemini 4 Neon';
       benchmark = 'Gemini 4 mid tier';
       source = 'ai.google.dev'; asOf = '2026-12'; inUsd = 3.00;  outUsd = 15.00 }
    @{ id = 'gpt-5';            provider = 'OpenAI';    name = 'GPT-5';
       benchmark = 'previous-generation flagship; widely reported rates';
       source = 'alye.ai / llmbenchmark.ai (OpenAI pricing pages)'; asOf = '2026-12'; inUsd = 1.25; outUsd = 10.00 }
    @{ id = 'grok-4.3';         provider = 'xAI';       name = 'Grok 4.3';
       benchmark = 'previous-generation (1M context)';
       source = 'benchlm.ai'; asOf = '2026-12'; inUsd = 1.25; outUsd = 2.50 }
)

# ---------- defaults + assumption knobs ----------
# kwhRateEur  0.34 = Netherlands all-in average December 2026 (incl. energiebelasting
#   + 21% btw): consumentenbond.nl reports ~0.34/kWh variabel / 0.33 eenjarig vast;
#   enfy.nl 0.337. Editable per-user under state.json costCompare.kwhRateEur.
# fxUsdEur    0.85 = ASSUMED USD->EUR rate (the prices are quoted in USD). Editable.
# dailyTokensM 20  = ASSUMED daily token volume (in+out, millions) this machine's
#   agentic workload would consume on a hosted API. Editable - it drives the whole
#   cloud-side number, the page labels it as an assumption.
# mixInShare  0.85 = ASSUMED input share of that volume (agentic coding is
#   input-heavy: long contexts, short edits). Constant - not user-facing.
# systemBaselineW 0 = GPU-only energy measurement (nvidia-smi sees the GPU, not the
#   rest of the box). Raise it (e.g. 100) for a full-system estimate. Constant.
$script:CostDefaults = @{
    kwhRateEur   = 0.34
    fxUsdEur     = 0.85
    dailyTokensM = 20.0
    mixInShare   = 0.85
    systemBaselineW = 0
}
$script:CostDefaultModelId = 'claude-opus-5.5'

function Get-CloudModels {
    # The curated table (hashtables - plain values, snapshot-safe across runspaces).
    return $script:CloudModels
}
function Get-CostModelById([string]$id) {
    if (-not $id) { return $null }
    foreach ($m in $script:CloudModels) { if ($m.id -eq $id) { return $m } }
    return $null
}

# ---------- settings normalization ----------
function Get-CostSettings($state) {
    # Reads state.json's costCompare block (missing/partial/garbage-safe) and returns
    # a normalized hashtable: selectedModel (validated against the table, '' = the
    # default), kwhRateEur, fxUsdEur, dailyTokensM. Pure - the harness pins it.
    $d = $script:CostDefaults
    $sel = $script:CostDefaultModelId
    $kwh = [double]$d.kwhRateEur; $fx = [double]$d.fxUsdEur; $tok = [double]$d.dailyTokensM
    $cc = $null
    if ($state -and $state.PSObject.Properties['costCompare']) { $cc = $state.costCompare }
    if ($cc) {
        if ($cc.PSObject.Properties['selectedModel'] -and $cc.selectedModel) {
            $cand = [string]$cc.selectedModel
            if (Get-CostModelById $cand) { $sel = $cand }
        }
        # Each knob: present + numeric + in range wins; anything else keeps the default
        # (a hand-edited garbage value degrades to the default, never to a broken number).
        if ($cc.PSObject.Properties['kwhRateEur'] -and $null -ne $cc.kwhRateEur) {
            try { $v = [double]$cc.kwhRateEur; if ($v -ge 0.01 -and $v -le 5.0) { $kwh = $v } } catch { }
        }
        if ($cc.PSObject.Properties['fxUsdEur'] -and $null -ne $cc.fxUsdEur) {
            try { $v = [double]$cc.fxUsdEur; if ($v -ge 0.01 -and $v -le 3.0) { $fx = $v } } catch { }
        }
        if ($cc.PSObject.Properties['dailyTokensM'] -and $null -ne $cc.dailyTokensM) {
            try { $v = [double]$cc.dailyTokensM; if ($v -ge 0.01 -and $v -le 5000.0) { $tok = $v } } catch { }
        }
    }
    return @{ selectedModel = $sel; kwhRateEur = $kwh; fxUsdEur = $fx; dailyTokensM = $tok }
}

# ---------- the cloud-side number ----------
function Get-CloudDailyCost($model, $settings) {
    # What the assumed daily volume would cost on the hosted API:
    #   dailyTokensM x (mixInShare x inUsd + (1 - mixInShare) x outUsd) USD, then x fx.
    # Pure. Returns @{ usd; eur } or $null for a null model.
    if (-not $model) { return $null }
    $mix = [double]$script:CostDefaults.mixInShare
    $tok = [double]$settings.dailyTokensM
    $usd = $tok * ($mix * [double]$model.inUsd + (1.0 - $mix) * [double]$model.outUsd)
    $eur = $usd * [double]$settings.fxUsdEur
    return @{ usd = [math]::Round($usd, 4); eur = [math]::Round($eur, 4) }
}

# ---------- the local-side measurement (pure integration) ----------
function Get-GpuEnergyFromSamples($samples) {
    # Integrates GPU power over time into energy. Input: an array (or any enumerable)
    # of objects with tsE (unix seconds) + a nullable watt value - the worker feeds it
    # from today's analytics CSV (gpu_power_w column, M10); the harness feeds fixtures.
    # Method: previous-rectangle over consecutive observations whose gap is <= 300 s
    # (a longer gap = the companion/telemetry was off; that time is NOT attributed,
    # and it also does not count toward the covered span - avgW stays honest).
    # Returns @{ rows; powerN; wh; coveredHours; avgW } - wh/coveredHours/avgW are
    # $null when there is no power data at all (engine down all day / GPU-less host).
    $rows = 0; $powerN = 0
    $prevTs = -1.0; $prevW = -1.0
    $firstTs = -1.0; $lastTs = -1.0
    $wh = 0.0; $covered = 0.0
    foreach ($s in $samples) {
        if (-not $s) { continue }
        $rows++
        $ts = $null; $w = $null
        try {
            if ($s -is [hashtable]) {
                if ($s.ContainsKey('tsE') -and $null -ne $s.tsE) { $ts = [double]$s.tsE }
                if ($s.ContainsKey('watt') -and $null -ne $s.watt) { $w = [double]$s.watt }
            } else {
                if ($s.PSObject.Properties['tsE'] -and $null -ne $s.tsE) { $ts = [double]$s.tsE }
                $wCell = $null
                if ($s.PSObject.Properties['watt']) { $wCell = $s.watt }
                elseif ($s.PSObject.Properties['gpuPowerW']) { $wCell = $s.gpuPowerW }
                if ($null -ne $wCell) { $w = [double]$wCell }
            }
        } catch { continue }
        if ($null -eq $ts -or $ts -le 0) { continue }
        if ($null -eq $w) { $prevTs = -1.0; continue }
        $powerN++
        if ($firstTs -lt 0) { $firstTs = $ts }
        $lastTs = $ts
        if ($prevTs -ge 0) {
            $dt = $ts - $prevTs
            if ($dt -gt 0 -and $dt -le 300) {
                $wh += $prevW * $dt / 3600.0
                $covered += $dt
            }
        }
        $prevTs = $ts; $prevW = $w
    }
    $outWh = $null; $outCov = $null; $outAvg = $null
    if ($powerN -gt 0) {
        $outWh = [math]::Round($wh, 2)
        if ($covered -gt 0) {
            $outCov = [math]::Round($covered / 3600.0, 3)
            $outAvg = [math]::Round($wh / ($covered / 3600.0), 1)
        }
    }
    return @{ rows = $rows; powerN = $powerN; wh = $outWh; coveredHours = $outCov; avgW = $outAvg }
}

# ---------- the composed comparison (everything the page renders) ----------
function Get-CostAggField($obj, [string]$name) {
    # Read one field from the worker's power aggregation. TRAP: a bare [hashtable]
    # does NOT expose its entries through .PSObject.Properties (that surface lists
    # the hashtable's own Keys/Values/Count properties - the harness caught this:
    # every local field came back $null). Dictionary indexer first, property surface
    # for the PSCustomObject shape.
    if ($null -eq $obj) { return $null }
    if ($obj -is [System.Collections.IDictionary]) {
        if ($obj.Contains($name)) { return $obj[$name] }
        return $null
    }
    $p = $obj.PSObject.Properties[$name]
    if ($p) { return $obj.$name }
    return $null
}
function Get-CostComparison($settings, $powerAgg) {
    # Pure composition: the selected model row + the full table (the page's selector),
    # the settings echo, the cloud-side daily cost, the local-side energy numbers
    # (measured today + 24 h projection + € prices) and the saved/day + saved/month.
    # $powerAgg $null (worker's first cycle not landed, engine down all day) -> the
    # local fields are $null; the cloud side still computes. Never throws.
    $set = $settings
    if (-not $set) { $set = Get-CostSettings $null }
    $model = Get-CostModelById ([string]$set.selectedModel)
    if (-not $model) { $model = $script:CloudModels[0] }
    $cloud = Get-CloudDailyCost $model $set

    $models = New-Object System.Collections.Generic.List[object]
    foreach ($m in $script:CloudModels) {
        $models.Add(@{ id = $m.id; provider = $m.provider; name = $m.name; benchmark = $m.benchmark;
                        source = $m.source; asOf = $m.asOf; inUsd = $m.inUsd; outUsd = $m.outUsd })
    }

    $wh = $null; $avgW = $null; $covH = $null; $powerN = 0
    if ($powerAgg) {
        try {
            $v = Get-CostAggField $powerAgg 'wh';           if ($null -ne $v) { $wh = $v }
            $v = Get-CostAggField $powerAgg 'avgW';        if ($null -ne $v) { $avgW = $v }
            $v = Get-CostAggField $powerAgg 'coveredHours'; if ($null -ne $v) { $covH = $v }
            $v = Get-CostAggField $powerAgg 'powerN';      if ($null -ne $v) { $powerN = [int]$v }
        } catch { }
    }
    $energyTodayEur = $null; $proj24Wh = $null; $localDailyEur = $null
    $kwh = [double]$set.kwhRateEur
    $baseWh = [double]$script:CostDefaults.systemBaselineW * 24.0
    if ($null -ne $wh)  { $energyTodayEur = [math]::Round($wh / 1000.0 * $kwh, 4) }
    if ($null -ne $avgW) {
        $proj24Wh = [math]::Round($avgW * 24.0 + $baseWh, 1)
        $localDailyEur = [math]::Round($proj24Wh / 1000.0 * $kwh, 4)
    }
    $savedDaily = $null; $savedMonthly = $null
    if ($null -ne $cloud -and $null -ne $localDailyEur) {
        $savedDaily = [math]::Round($cloud.eur - $localDailyEur, 4)
        $savedMonthly = [math]::Round($savedDaily * 30.4, 4)
    }

    return @{
        models          = $models.ToArray()
        selectedModel   = @{ id = $model.id; provider = $model.provider; name = $model.name;
                             benchmark = $model.benchmark; source = $model.source; asOf = $model.asOf;
                             inUsd = $model.inUsd; outUsd = $model.outUsd }
        settings        = @{ selectedModel = [string]$set.selectedModel; kwhRateEur = $kwh;
                             fxUsdEur = [double]$set.fxUsdEur; dailyTokensM = [double]$set.dailyTokensM;
                             mixInShare = [double]$script:CostDefaults.mixInShare }
        cloudDailyUsd   = $(if ($cloud) { $cloud.usd } else { $null })
        cloudDailyEur   = $(if ($cloud) { $cloud.eur } else { $null })
        energyTodayWh   = $wh
        energyTodayEur  = $energyTodayEur
        avgGpuW         = $avgW
        coveredHours    = $covH
        powerSamples    = $powerN
        proj24Wh        = $proj24Wh
        localDailyEur   = $localDailyEur
        savedDailyEur   = $savedDaily
        savedMonthlyEur = $savedMonthly
    }
}

# ---------- per-day spend/save from the daily aggregates ----------
function Get-DailyCostRows($dailyRows, $model, $settings) {
    # The user follow-up (2026-12-16): the DAILY - LAST 7 DAYS row must carry the
    # same money story per day. Input rows are the worker's Get-DailyAgg aggregates
    # (date/gaps/decodeAvg + energyWh/tokOutM - the daily CSV integrations); this
    # turns them into EUR via the PURE composition:
    #   localEur = that day's measured GPU energy at the kWh tariff
    #   cloudEur = that day's estimated completion tokens scaled by the output-share
    #              assumption (total volume = tokOut / (1 - mixInShare)) at the
    #              selected model's per-1M rates, then x fx
    #   savedEur = cloud - local (NEGATIVE on idle days: energy spent, no cloud work)
    # date/gaps/decodeAvg pass through so the page renders one row per day. $null
    # fields render '-'. Never throws. NB the hashtable trap: the rows arrive as
    # hashtables from the snapshot, so every read goes through Get-CostAggField.
    $set = $settings
    if (-not $set) { $set = Get-CostSettings $null }
    if (-not $model) { $model = Get-CostModelById ([string]$set.selectedModel) }
    if (-not $model) { $model = $script:CloudModels[0] }
    $mix = [double]$script:CostDefaults.mixInShare
    $outShare = 1.0 - $mix
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($r in @($dailyRows)) {
        if (-not $r) { continue }
        $wh = Get-CostAggField $r 'energyWh'
        $tok = Get-CostAggField $r 'tokOutM'
        $localEur = $null; $cloudEur = $null; $savedEur = $null
        if ($null -ne $wh) {
            try { $localEur = [math]::Round([double]$wh / 1000.0 * [double]$set.kwhRateEur, 4) } catch { }
        }
        if ($null -ne $tok) {
            try {
                $totalM = [double]$tok / $outShare
                $cloudEur = [math]::Round($totalM * ($mix * [double]$model.inUsd + $outShare * [double]$model.outUsd) * [double]$set.fxUsdEur, 4)
            } catch { }
        }
        if ($null -ne $cloudEur -and $null -ne $localEur) { $savedEur = [math]::Round($cloudEur - $localEur, 4) }
        $out.Add(@{
            date      = Get-CostAggField $r 'date'
            gaps      = Get-CostAggField $r 'gaps'
            decodeAvg = Get-CostAggField $r 'decodeAvg'
            energyWh  = $(if ($null -ne $wh) { [double]$wh } else { $null })
            tokOutM   = $(if ($null -ne $tok) { [double]$tok } else { $null })
            localEur  = $localEur
            cloudEur  = $cloudEur
            savedEur  = $savedEur
        })
    }
    return ,$out.ToArray()   # the COMMA: a 1-element array unrolls to a bare object
                             # through the pipeline (and .Count on it counts hashtable
                             # KEYS); the comma forces the array through as one object.
}

# ---------- the classic-dashboard one-liner ----------
function Get-CostHeadTxt {
    # One COMPACT phrase for the classic dashboard head (the web page gets the full
    # panel): 'cloud vs local: saves ~EUR X/day vs <model> (GPU EUR Y/day)'. The
    # assumption knobs + model citation live in the web panel only - head2 has no
    # room for them. '' when the comparison cannot be composed (no power measurement
    # yet -> the cloud-equivalent-only variant; nothing at all -> ''). Never throws
    # (the head runs from load).
    try {
        $set = Get-CostSettings $script:state
        $cmp = Get-CostComparison $set $script:costPower
        if (-not $cmp -or -not $cmp.selectedModel) { return '' }
        $name = [string]$cmp.selectedModel.name
        if ($null -ne $cmp.savedDailyEur) {
            return ('cloud vs local: saves ~€{0:0.#}/day vs {1} (GPU €{2:0.##}/day)' -f
                [math]::Round($cmp.savedDailyEur, 1), $name, [math]::Round($cmp.localDailyEur, 2))
        }
        if ($null -ne $cmp.cloudDailyEur) {
            return ('cloud vs local: {0} equiv ~€{1:0.#}/day (power measurement pending)' -f $name, [math]::Round($cmp.cloudDailyEur, 1))
        }
        return ''
    } catch { return '' }
}
