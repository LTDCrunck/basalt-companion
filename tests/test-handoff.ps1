# test-handoff.ps1 - live two-way handoff test (ToStrata -> verify aliases -> ToBasalt -> verify)
# Run in background; prints a summary at the end. Does not touch the companion process.
$ErrorActionPreference = 'Continue'
$Ho   = 'C:\Basalt\companion\handoff.ps1'
$Res  = 'C:\Basalt\companion\handoff-result.json'
$Log  = 'C:\Basalt\companion\handoff.log'
$Pwsh = 'C:\Program Files\PowerShell\7\pwsh.exe'

function Show-Result([string]$tag) {
    if (Test-Path $Res) {
        $r = Get-Content $Res -Raw | ConvertFrom-Json
        $ms = @($r.milestones)
        "[$tag] result: ok=$($r.ok) mode=$($r.mode) rolledBack=$($r.rolledBack) milestones=$($ms.Count) :: $($r.message)"
        if ($ms.Count -gt 0) { "[$tag] milestones: $(($ms | ForEach-Object { "$($_.name)+$($_.elapsedS)s" }) -join ', ')" }
        return $r
    }
    "[$tag] NO RESULT FILE"; return $null
}
function Test-ChatCompletion([string]$model) {
    try {
        $body = @{ model = $model; messages = @(@{ role = 'user'; content = 'Say ok.' }); max_tokens = 8; temperature = 0 } | ConvertTo-Json -Depth 5
        $resp = Invoke-RestMethod 'http://127.0.0.1:8081/v1/chat/completions' -Method Post -Body $body -ContentType 'application/json' -TimeoutSec 120
        $txt = $resp.choices[0].message.content
        "[$model] chat completion OK: '$($txt.Trim())'"
        return $true
    } catch { "[$model] chat completion FAILED: $($_.Exception.Message)"; return $false }
}

"=== PHASE 1: ToStrata ==="
$corr1 = (New-Guid).ToString('N')   # M8: the runner's handoff.milestone events join this corr
# P6 (audit, 2026-12-29): -ExitCode makes the process exit code honest; this
# live test pins the contract (ok -> 0, ok=false -> 1) alongside the result file.
& $Pwsh -NoProfile -ExecutionPolicy Bypass -File $Ho -Direction ToStrata -Corr $corr1 -ExitCode
$rc1 = $LASTEXITCODE
$r1 = Show-Result 'ToStrata'
if ($r1) {
    $honest1 = ($r1.ok -and $rc1 -eq 0) -or (-not $r1.ok -and $rc1 -ne 0)
    "exit-code contract (P6): ok=$($r1.ok) exit=$rc1 :: $(if ($honest1) { 'HONEST' } else { 'MISMATCH' })"
}
if (-not $r1 -or -not $r1.ok) {
    "=== PHASE 1 FAILED - not continuing ==="
    Get-Content $Log -Tail 12
    exit 0
}
Start-Sleep -Seconds 5
"=== strata-side checks ==="
try { $h = Invoke-RestMethod 'http://127.0.0.1:8081/health' -TimeoutSec 5; "health: loaded=$($h.loaded) model=$($h.model) service=$($h.service)" } catch { "health query failed: $($_.Exception.Message)" }
try { $m = Invoke-RestMethod 'http://127.0.0.1:8081/v1/models' -TimeoutSec 5; "models listed: $(($m.data | ForEach-Object { $_.id }) -join ', ')" } catch { "models query failed: $($_.Exception.Message)" }
Test-ChatCompletion 'Qwen4-35B-A3B' | Out-Null   # the pinned id this chat uses
Test-ChatCompletion 'Qwen3.8-Flash-Next UD-IQ3_XXS' | Out-Null
$v = & nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits; "vram during strata: $v MiB"

"=== PHASE 2: ToBasalt ==="
$corr2 = (New-Guid).ToString('N')
& $Pwsh -NoProfile -ExecutionPolicy Bypass -File $Ho -Direction ToBasalt -Corr $corr2 -ExitCode
$rc2 = $LASTEXITCODE
$r2 = Show-Result 'ToBasalt'
if ($r2) {
    $honest2 = ($r2.ok -and $rc2 -eq 0) -or (-not $r2.ok -and $rc2 -ne 0)
    "exit-code contract (P6): ok=$($r2.ok) exit=$rc2 :: $(if ($honest2) { 'HONEST' } else { 'MISMATCH' })"
}
if (-not $r2 -or -not $r2.ok) {
    "=== PHASE 2 FAILED ==="
    Get-Content $Log -Tail 12
    exit 0
}
Start-Sleep -Seconds 5
"=== basalt-side checks ==="
try { $s = Invoke-RestMethod 'http://127.0.0.1:8081/v1/status' -TimeoutSec 5; "status: service=$($s.service) model=$($s.model) loaded=$($s.loaded)" } catch { "status query failed: $($_.Exception.Message)" }
Test-ChatCompletion 'Qwen4-35B-A3B' | Out-Null
"=== handoff.log tail ==="
Get-Content $Log -Tail 16
"=== M8 milestone events (M5 correlation) ==="
if (Test-Path 'C:\Basalt\companion\events.jsonl') {
    $evHits = @(Select-String -Path 'C:\Basalt\companion\events.jsonl' -Pattern "$corr1|$corr2" | Where-Object { $_.Line -match 'handoff\.milestone' })
    "handoff.milestone events under the test corrs: $($evHits.Count)"
    $evHits | Select-Object -First 6 | ForEach-Object { $_.Line }
} else { "events.jsonl not found" }
"=== TEST COMPLETE ==="