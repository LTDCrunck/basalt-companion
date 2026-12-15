# basalt-companion module: KV cache presets + fine-tune window (entry: basalt-companion.ps1)
# Moved verbatim from the monolith (original lines 1053-1294) in the module-split refactor.
# Dot-sourced by the entry script - never run standalone.
# ---------- KV cache ----------
function Get-ArgVal([string[]]$argList, [string]$flag) {
    # NB: the parameter is NOT named $args - that is a PowerShell automatic variable.
    $i = [array]::IndexOf($argList, $flag)
    if ($i -ge 0 -and ($i + 1) -lt $argList.Count) { return [string]$argList[$i + 1] }
    return $null
}
function Get-KvCostText([string]$stem) {
    if ($stem -notmatch 'qwen4') { return $null }
    $lines = foreach ($k in @('fp16', 'int8', 'fp8', 'k8v4', 'q4_0')) {
        '{0,-5} {1,6:N2} MiB / 1k tokens' -f $k, (($KvBytesPerToken[$k] + $KvIndexerBytes) * 1000 / 1MB)
    }
    return ("KV cost, qwen4 family (incl. the 1.22 MiB/1k indexer):`n" + ($lines -join "`n") + "`nqwen4 .strata max context: 512K released (1M on engine >= 0.1.75).")
}
function Get-KvInfo {
    try {
        if ($script:mode -eq 'strata') {
            $base = Get-StrataBaseConfig
            if (-not $base) { return $null }
            $j = Get-Content $base -Raw | ConvertFrom-Json
            $argList = @($j.args)
            $stem = [System.IO.Path]::GetFileNameWithoutExtension($base)
            $label = $stem
            if ($script:strataPretty.ContainsKey($stem)) { $label = $script:strataPretty[$stem] }
            elseif ($j.PSObject.Properties['display_name'] -and $j.display_name) { $label = [string]$j.display_name }
            elseif ($j.PSObject.Properties['model_name'] -and $j.model_name) { $label = [string]$j.model_name }
            $kv = Get-ArgVal $argList '--kv'; $res = Get-ArgVal $argList '--kv-resident'
            $ctx = Get-ArgVal $argList '--max-context'
            if (-not $ctx) { $ctx = Get-ArgVal $argList '--max-ctx' }   # the qwen4-lite engine's flag name
            # the cost table keys on the model family, not the config stem: base_family (custom
            # builds) or arch (qwen4exp_q4_lite ...), else the stem
            $family = $stem
            if ($j.PSObject.Properties['base_family'] -and $j.base_family) { $family = [string]$j.base_family }
            elseif ($j.PSObject.Properties['arch'] -and $j.arch) { $family = [string]$j.arch }
            return @{ backend = 'strata'; modelLabel = $label; stem = $stem
                     kv = $(if ($kv) { $kv } else { '(engine default)' })
                     resident = $(if ($res) { $res } else { 'auto' })
                     ctx = $(if ($ctx) { $ctx } else { '(engine default)' })
                     kvOptions = @('int8', 'fp16', 'k8v4', 'fp8', 'q4_0')
                     costText = (Get-KvCostText $family); cfgPath = $base; entryModel = $null }
        }
        $cfg = Get-Content "$BasaltDir\basalt_config.json" -Raw | ConvertFrom-Json
        # target = the last-active / pinned entry, NOT simply the loaded model: after a restart the
        # preload target (formerly always FN) is loaded before the chat model ever is, and KV edits
        # cascaded onto it (issue #3, 2026-12-09). See Get-BasaltKvTargetEntry.
        $entry = Get-BasaltKvTargetEntry
        if (-not $entry) { return $null }
        $cj = Get-Content "$BasaltDir\basalt_config.json" -Raw | ConvertFrom-Json
        $raw = @($cj.models | Where-Object { $_.model -eq $entry.file }) | Select-Object -First 1
        $label = if ($script:modelPretty.ContainsKey($entry.name)) { $script:modelPretty[$entry.name] } else { $entry.name }
        return @{ backend = 'basalt'; modelLabel = $label; stem = $entry.name
                 kv = $(if ($raw.PSObject.Properties['kv']) { [string]$raw.kv } else { '(engine default)' })
                 resident = $(if ($raw.PSObject.Properties['kv-resident']) { [string]$raw.'kv-resident' } else { 'auto' })
                 ctx = $(if ($raw.PSObject.Properties['max-context']) { [string]$raw.'max-context' } else { '(engine default)' })
                 # 0.8.0: Basalt Qwen4/FN accept fp16/int8/nvfp4/k8v4/k8v5 (q4_0 removed = nvfp4's old
    # spelling); /v1/models kv.supported is the authoritative list. nvfp4 halves the KV
    # footprint vs int8 - offered here since 2026-12-15.
    kvOptions = @('int8', 'fp16', 'nvfp4')
                 costText = $null   # Basalt's engine-managed elastic KV: no published per-token table
                 cfgPath = "$BasaltDir\basalt_config.json"; entryModel = $entry.file }
    } catch { CLog "Get-KvInfo: $($_.Exception.Message)"; return $null }
}
# ---------- M12 (2026-12-13 wave 3): pre-write validation ----------
# The config writers patch basalt_config.json / a Strata launch config and write them
# atomically; the engine parses both at startup (python, BOM-intolerant). A typo'd KV
# name or an out-of-range context written SILENTLY = a server that refuses to start.
# Validate the inputs and the resulting object BEFORE every write; throw with all
# problems joined so the caller's toast/log carries the truth.
function Test-KvPresetInputs([string]$kv, [int]$resident, [int]$ctx) {
    $problems = New-Object System.Collections.Generic.List[string]
    if (-not $KvBytesPerToken.ContainsKey($kv)) { $problems.Add("KV preset '$kv' unknown (known: $($KvBytesPerToken.Keys -join ', '))") }
    if ($ctx -gt 0 -and ($ctx -lt 32768 -or $ctx -gt 1048576)) { $problems.Add("max-context $ctx out of range 32768..1048576 (0 = keep)") }
    if ($resident -gt 1048576) { $problems.Add("resident-KV $resident out of range 0..1048576 (-1 = keep, 0 = auto)") }
    if ($problems.Count) {
        Write-Event 'ui' 'config.reject' @{ validator = 'Test-KvPresetInputs'; problems = @($problems) } ''   # M5
        throw ($problems -join '; ')
    }
}
function Assert-BasaltConfigShape($j) {
    $problems = New-Object System.Collections.Generic.List[string]
    if ($null -eq $j) { throw 'basalt_config validation: empty object' }
    if (-not $j.PSObject.Properties['models']) { $problems.Add('models[] missing') } else {
        $models = @($j.models)
        if ($models.Count -eq 0) { $problems.Add('models[] is empty') }
        $seen = @{}
        foreach ($m in $models) {
            if (-not $m.PSObject.Properties['model'] -or [string]::IsNullOrWhiteSpace([string]$m.model)) { $problems.Add('an entry has no model name'); continue }
            $key = [string]$m.model
            if ($seen.ContainsKey($key)) { $problems.Add("duplicate entry: $key") } else { $seen[$key] = $true }
            if ($m.PSObject.Properties['kv'] -and $m.kv -isnot [string]) { $problems.Add("$key : kv is not a string") }
            if ($m.PSObject.Properties['max-context']) {
                $ctxOk = $false; try { $ctxOk = ([int]$m.'max-context' -gt 0) } catch { }
                if (-not $ctxOk) { $problems.Add("$key : max-context is not a positive integer") }
            }
        }
    }
    if ($problems.Count) {
        Write-Event 'ui' 'config.reject' @{ validator = 'Assert-BasaltConfigShape'; problems = @($problems) } ''   # M5
        throw "basalt_config validation failed: $($problems -join '; ')"
    }
}
function Assert-StrataConfigShape($j) {
    # The launch config's args drive the engine; validate the KV/ctx/resident pairs.
    $problems = New-Object System.Collections.Generic.List[string]
    if (-not $j.PSObject.Properties['args']) { $problems.Add('args missing') } else {
        $a = @($j.args)
        for ($i = 0; $i -lt $a.Count; $i++) {
            $flag = [string]$a[$i]
            $val = if (($i + 1) -lt $a.Count) { [string]$a[$i + 1] } else { '' }
            $numOk = $false
            switch ($flag) {
                '--kv'          { if (-not $KvBytesPerToken.ContainsKey($val)) { $problems.Add("--kv '$val' is not a known preset") } }
                '--kv-resident' { try { $numOk = ([int]$val -ge 0 -and [int]$val -le 1048576) } catch { }; if (-not $numOk) { $problems.Add("--kv-resident '$val' out of range 0..1048576") } }
                '--max-context' { try { $numOk = ([int]$val -ge 32768 -and [int]$val -le 1048576) } catch { }; if (-not $numOk) { $problems.Add("--max-context '$val' out of range 32768..1048576") } }
                '--max-ctx'     { try { $numOk = ([int]$val -ge 32768 -and [int]$val -le 1048576) } catch { }; if (-not $numOk) { $problems.Add("--max-ctx '$val' out of range 32768..1048576") } }
            }
        }
    }
    if ($problems.Count) {
        Write-Event 'ui' 'config.reject' @{ validator = 'Assert-StrataConfigShape'; problems = @($problems) } ''   # M5
        throw "strata config validation failed: $($problems -join '; ')"
    }
}
function Set-StrataKv([string]$cfgPath, [string]$kv, [int]$resident, [int]$ctx) {
    Test-KvPresetInputs $kv $resident $ctx   # M12 (wave 3): fail loudly BEFORE touching the file
    $j = Get-Content $cfgPath -Raw | ConvertFrom-Json
    $list = New-Object 'System.Collections.Generic.List[string]'
    $list.AddRange([string[]]@($j.args))
    $i = $list.IndexOf('--kv')
    if ($i -ge 0 -and ($i + 1) -lt $list.Count) { $list[$i + 1] = $kv } else { $list.Add('--kv'); $list.Add($kv) }
    # $resident: -1 = leave untouched, 0 = auto (flag removed), N = set
    $i = $list.IndexOf('--kv-resident')
    if ($resident -ge 0) {
        if ($resident -gt 0) {
            if ($i -ge 0 -and ($i + 1) -lt $list.Count) { $list[$i + 1] = "$resident" } else { $list.Add('--kv-resident'); $list.Add("$resident") }
        } elseif ($i -ge 0 -and ($i + 1) -lt $list.Count) { $list.RemoveRange($i, 2) }
    }
    # the context flag differs per engine: --max-ctx on the qwen4-lite engine, --max-context on
    # the iq3 one. Keep whichever the config already uses; default to --max-context.
    $ctxFlag = '--max-context'
    if ($list.Contains('--max-ctx')) { $ctxFlag = '--max-ctx' }
    $i = $list.IndexOf($ctxFlag)
    if ($ctx -gt 0) {
        if ($i -ge 0 -and ($i + 1) -lt $list.Count) { $list[$i + 1] = "$ctx" } else { $list.Add($ctxFlag); $list.Add("$ctx") }
    }
    $j.args = $list.ToArray()
    Assert-StrataConfigShape $j   # M12 (wave 3): validate the RESULT before the write
    # Atomic write (tmp + Move-Item), UTF-8 no-BOM - same mechanism as the basalt
    # config writers (the strata engine parses this file the same way).
    [System.IO.File]::WriteAllText("$cfgPath.tmp", ($j | ConvertTo-Json -Depth 20), (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -Force "$cfgPath.tmp" $cfgPath
    CLog "strata KV written: $cfgPath kv=$kv resident=$resident ctx=$ctx"
}
function Set-BasaltKv([string]$modelFile, [string]$kv, [int]$resident, [int]$ctx) {
    Test-KvPresetInputs $kv $resident $ctx   # M12 (wave 3): fail loudly BEFORE touching the file
    $path = "$BasaltDir\basalt_config.json"
    $j = Get-Content $path -Raw | ConvertFrom-Json
    $entry = @($j.models | Where-Object { $_.model -eq $modelFile }) | Select-Object -First 1
    if (-not $entry) { throw "no models[] entry for $modelFile" }
    if ($entry.PSObject.Properties['kv']) { $entry.kv = $kv } else { $entry | Add-Member -NotePropertyName kv -NotePropertyValue $kv }
    if ($ctx -gt 0) {
        if ($entry.PSObject.Properties['max-context']) { $entry.'max-context' = $ctx }
        else { $entry | Add-Member -NotePropertyName 'max-context' -NotePropertyValue $ctx }
    }
    if ($resident -gt 0) {
        if ($entry.PSObject.Properties['kv-resident']) { $entry.'kv-resident' = $resident }
        else { $entry | Add-Member -NotePropertyName 'kv-resident' -NotePropertyValue $resident }
    } else { $entry.PSObject.Properties.Remove('kv-resident') }
    Assert-BasaltConfigShape $j   # M12 (wave 3): validate the RESULT before the write
    # Atomic write (tmp + Move-Item) - see models.ps1 Set-BasaltDefaultOrder; UTF-8
    # no-BOM is load-bearing (the engine's python parser refuses a BOM).
    [System.IO.File]::WriteAllText("$path.tmp", ($j | ConvertTo-Json -Depth 20), (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -Force "$path.tmp" $path
    CLog "basalt KV written: $modelFile kv=$kv resident=$resident ctx=$ctx"
}
function Restart-BackendForKv {
    if ($script:mode -eq 'strata') {
        if (-not $script:statusOk) { Toast 'Strata' 'The server is stopped - the KV change loads at the next start.' 'Info'; return }
        Start-Handoff 'RestartStrata' -baseConfig (Get-StrataBaseConfig)
    } else {
        Restart-BasaltForConfig 'KV change applied.'
    }
}
function Ask-RestartNow([string]$what) {
    $r = [System.Windows.Forms.MessageBox]::Show("$what`n`nRestart $($script:mode) now to apply?", 'KV change applied',
        [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
    return ($r -eq [System.Windows.Forms.DialogResult]::Yes)
}
function Apply-KvPreset([string]$name) {
    $info = Get-KvInfo
    if (-not $info) { Toast 'KV' 'Cannot read the KV configuration.' 'Error'; return }
    # Presets change the KV type (Basalt Compact also shrinks the resident pool); context untouched.
    $table = @{
        basalt = @{ Compact = @{ kv = 'int8'; resident = 16384 }; Balanced = @{ kv = 'int8'; resident = 0 }; Quality = @{ kv = 'fp16'; resident = 0 } }
        strata = @{ Compact = @{ kv = 'q4_0'; resident = -1 };  Balanced = @{ kv = 'int8'; resident = -1 }; Quality = @{ kv = 'fp16'; resident = -1 } }
    }
    $p = $table[$info.backend][$name]
    if (-not $p) { return }
    try {
        if ($info.backend -eq 'strata') {
            $curCtx = 0; if ($info.ctx -match '^\d+$') { $curCtx = [int]$info.ctx }
            Set-StrataKv $info.cfgPath $p.kv $p.resident $curCtx
        } else {
            $curCtx = 0; if ($info.ctx -match '^\d+$') { $curCtx = [int]$info.ctx }
            Set-BasaltKv $info.entryModel $p.kv $p.resident $curCtx
        }
    } catch { Toast 'KV' "Write failed: $($_.Exception.Message)" 'Error'; return }
    $txt = "KV preset '$name' written: $($p.kv)$(if ($p.resident -gt 0) { ", resident $($p.resident)" })."
    if (Ask-RestartNow $txt) { Restart-BackendForKv } else { Toast 'KV' "$txt Applies at the next start." 'Info' }
}
function Build-KvSubmenu($mi) {
    $mi.DropDownItems.Clear()
    $info = Get-KvInfo
    # name the model being tuned: the window targets the last-active/pinned entry, which is not
    # always the one currently loaded (issue #3)
    $hdrText = if ($info) { "Current ($($info.backend) - $($info.modelLabel)): kv $($info.kv), resident $($info.resident), context $($info.ctx)" } else { 'Current: (unreadable)' }
    $hdr = New-Object System.Windows.Forms.ToolStripMenuItem($hdrText); $hdr.Enabled = $false
    $mi.DropDownItems.Add($hdr) | Out-Null
    $mi.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null
    foreach ($p in @(@{ n = 'Compact';  d = 'smallest KV (Basalt also shrinks the resident pool)' },
                     @{ n = 'Balanced'; d = 'int8 KV (the default recommendation)' },
                     @{ n = 'Quality';  d = 'fp16 KV (largest, most faithful)' })) {
        $it = New-Object System.Windows.Forms.ToolStripMenuItem("$($p.n) - $($p.d)")
        $it.Tag = $p.n; $it.Enabled = [bool]$info
        $it.Add_Click({ param($s) try { Apply-KvPreset $s.Tag } catch { CLog "kv preset: $($_.Exception.Message)"; Toast 'KV' $_.Exception.Message 'Error' } })
        $mi.DropDownItems.Add($it) | Out-Null
    }
    $mi.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null
    $ft = New-Object System.Windows.Forms.ToolStripMenuItem('Fine-tune...')
    $ft.Enabled = [bool]$info
    $ft.Add_Click({ try { Show-KvWindow } catch { CLog "kv window: $($_.Exception.Message)"; Toast 'KV' $_.Exception.Message 'Error' } })
    $mi.DropDownItems.Add($ft) | Out-Null
}
function Show-KvWindow {
    $info = Get-KvInfo
    if (-not $info) { Toast 'KV' 'Cannot read the KV configuration.' 'Error'; return }
    $f = New-Object System.Windows.Forms.Form
    $f.Text = "KV cache - $($info.backend) / $($info.modelLabel)"
    $f.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
    $f.MaximizeBox = $false; $f.MinimizeBox = $false; $f.ShowInTaskbar = $false
    $f.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
    $f.ClientSize = New-Object System.Drawing.Size(480, 330)

    $tbl = New-Object System.Windows.Forms.TableLayoutPanel
    $tbl.Dock = [System.Windows.Forms.DockStyle]::Fill
    $tbl.ColumnCount = 2; $tbl.RowCount = 6
    $tbl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize, 0)))
    $tbl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    for ($r = 0; $r -lt 6; $r++) { $tbl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize, 0))) | Out-Null }
    $tbl.Padding = New-Object System.Windows.Forms.Padding(12)

    $lblCur = New-Object System.Windows.Forms.Label
    $lblCur.Text = "Current: kv $($info.kv)  -  resident-KV $($info.resident) tokens  -  max-context $($info.ctx)"
    $lblCur.AutoSize = $true; $tbl.Controls.Add($lblCur, 0, 0); $tbl.SetColumnSpan($lblCur, 2)

    $lblT = New-Object System.Windows.Forms.Label; $lblT.Text = 'KV type:'; $lblT.AutoSize = $true; $lblT.Margin = New-Object System.Windows.Forms.Padding(0, 10, 6, 3)
    $cb = New-Object System.Windows.Forms.ComboBox
    $cb.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
    $cb.Items.AddRange([string[]]$info.kvOptions) | Out-Null
    if ($info.kvOptions -contains $info.kv) { $cb.SelectedItem = $info.kv } else { $cb.SelectedIndex = 0 }
    $cb.Margin = New-Object System.Windows.Forms.Padding(0, 10, 0, 3)
    $tbl.Controls.Add($lblT, 0, 1); $tbl.Controls.Add($cb, 1, 1)

    $lblR = New-Object System.Windows.Forms.Label; $lblR.Text = 'Resident-KV tokens (0 = auto):'; $lblR.AutoSize = $true; $lblR.Margin = New-Object System.Windows.Forms.Padding(0, 10, 6, 3)
    $numR = New-Object System.Windows.Forms.NumericUpDown
    $numR.Minimum = 0; $numR.Maximum = 1048576; $numR.Increment = 16384
    $r0 = 0; if ($info.resident -match '^\d+$') { $r0 = [int]$info.resident }
    $numR.Value = [decimal][Math]::Min($r0, 1048576)
    $numR.Margin = New-Object System.Windows.Forms.Padding(0, 10, 0, 3)
    $tbl.Controls.Add($lblR, 0, 2); $tbl.Controls.Add($numR, 1, 2)

    $lblC = New-Object System.Windows.Forms.Label; $lblC.Text = 'Max context:'; $lblC.AutoSize = $true; $lblC.Margin = New-Object System.Windows.Forms.Padding(0, 10, 6, 3)
    $numC = New-Object System.Windows.Forms.NumericUpDown
    $numC.Minimum = 32768; $numC.Maximum = 1048576; $numC.Increment = 32768
    $c0 = 262144; if ($info.ctx -match '^\d+$') { $c0 = [int]$info.ctx }
    $numC.Value = [decimal][Math]::Min([Math]::Max($c0, 32768), 1048576)
    $numC.Margin = New-Object System.Windows.Forms.Padding(0, 10, 0, 3)
    $tbl.Controls.Add($lblC, 0, 3); $tbl.Controls.Add($numC, 1, 3)

    $lblCost = New-Object System.Windows.Forms.Label
    $lblCost.Text = $(if ($info.costText) { $info.costText } else { 'KV is engine-managed here (elastic pool; idle conversations offload to RAM on their own).' })
    $lblCost.AutoSize = $true; $lblCost.MaximumSize = New-Object System.Drawing.Size(440, 0)
    $lblCost.Margin = New-Object System.Windows.Forms.Padding(0, 12, 0, 3)
    $tbl.Controls.Add($lblCost, 0, 4); $tbl.SetColumnSpan($lblCost, 2)

    $btns = New-Object System.Windows.Forms.FlowLayoutPanel
    $btns.FlowDirection = [System.Windows.Forms.FlowDirection]::LeftToRight
    $btns.AutoSize = $true; $btns.Margin = New-Object System.Windows.Forms.Padding(0, 10, 0, 0)
    $bApply = New-Object System.Windows.Forms.Button; $bApply.Text = 'Apply'; $bApply.Width = 90
    $bApplyR = New-Object System.Windows.Forms.Button; $bApplyR.Text = 'Apply + restart now'; $bApplyR.Width = 140
    $bCancel = New-Object System.Windows.Forms.Button; $bCancel.Text = 'Cancel'; $bCancel.Width = 80; $bCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $btns.Controls.Add($bApply); $btns.Controls.Add($bApplyR); $btns.Controls.Add($bCancel)
    $tbl.Controls.Add($btns, 0, 5); $tbl.SetColumnSpan($btns, 2)

    $f.Controls.Add($tbl)
    $f.AcceptButton = $bApply
    $applyAction = {
        param($restartNow)
        $kv = [string]$cb.SelectedItem
        $res = [int]$numR.Value; $ctx = [int]$numC.Value
        try {
            if ($info.backend -eq 'strata') { Set-StrataKv $info.cfgPath $kv $res $ctx }
            else { Set-BasaltKv $info.entryModel $kv $res $ctx }
        } catch { Toast 'KV' "Write failed: $($_.Exception.Message)" 'Error'; return }
        $f.Close()
        $txt = "KV written: $kv, resident $(if ($res -gt 0) { $res } else { 'auto' }), context $ctx."
        if ($restartNow) { Toast 'KV' $txt 'Info'; Restart-BackendForKv }
        elseif (Ask-RestartNow $txt) { Restart-BackendForKv }
        else { Toast 'KV' "$txt Applies at the next start." 'Info' }
    }
    $bApply.Add_Click({ & $applyAction $false })
    $bApplyR.Add_Click({ & $applyAction $true })
    $f.Add_Shown({ $f.Activate() })
    if ($script:dashboard) { [void]$f.ShowDialog($script:dashboard) } else { [void]$f.ShowDialog() }
    $f.Dispose()
}
