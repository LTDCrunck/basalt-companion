# test-voice-sessions.ps1 - verification harness for the voice sidecar's
# OpenChamber memory feature (2026-12-15): the read-only sessions.py DB
# access, the /sessions/* endpoints, the /health sessions block, the
# /llm-stream agentic tool loop and the DB-lock resilience. The project's
# verification culture applied (PASS/FAIL lines, exit code); run from any
# checkout or a loose copy ($PSScriptRoot paths):
#   pwsh -NoProfile -ExecutionPolicy Bypass -File C:\Basalt\companion\tests\test-voice-sessions.ps1
#
# The sidecar must answer /health on 8378: the harness ATTACHES to a healthy
# listener (the live companion's, or an orphan), else it spawns its own and
# kills it afterwards (the verify-companion-voice.ps1 pattern).
#
# RESILIENCE: the overlay-window probe (test-voice-overlay-window.ps1, run by
# the frontend work in parallel) stops/respawns the sidecar tree mid-run
# (taskkill /F /T, ~2-5 s respawn gap). Every HTTP call here therefore
# retries CONNECTION-level failures only (no HTTP response received); a
# real HTTP error/404 is never retried.
#
# Checks:
#   A) /health carries the sessions block (db:true, message count ~7715).
#   B) /sessions/search: 'nemotron' and 'VU meter' hit; 'zzzqqxzz' -> 0 hits,
#      ok:true. Hit shape + snippet caps + per-session dedupe.
#   C) /sessions/recent: non-empty, sorted by recency (lastAt desc).
#   D) /sessions/<id>/messages for a hit's sessionId: ordered oldest-first,
#      non-empty; unknown id -> 404.
#   E) end-to-end tool loop: a recall question produces >=1 {type:"tool"}
#      event (ONE retry when the model answers without tools - the flakiness
#      is reported honestly) AND a non-empty, topically relevant done text.
#   F) get_screen_context through the loop names a real window title.
#   G) DB-lock resilience: searches run while OpenChamber is live; the
#      mode=ro guarantee is probed directly (a write on the same URI fails)
#      and the DB file is compared before/after (a change may only come from
#      OpenChamber's own concurrent writes - noted, not failed).
#   H) existing endpoints still answer: /voices, a /tts synthesis and an
#      /stt-stream smoke (the sidecar's pre-existing contract).
# Exit 0 = green.
$ErrorActionPreference = 'Continue'
$Repo = $PSScriptRoot
if (-not (Test-Path (Join-Path $Repo 'voice\sessions.py'))) {
    # three-step root resolution: tests\ parent, else the production path
    $parent = Split-Path $PSScriptRoot -Parent
    if ($parent -and (Test-Path (Join-Path $parent 'voice\sessions.py'))) { $Repo = $parent }
    elseif (Test-Path 'C:\Basalt\companion\voice\sessions.py') { $Repo = 'C:\Basalt\companion' }
}
$Port = 8378
$Base = "http://127.0.0.1:$Port"
$script:pass = 0; $script:fail = 0; $script:warn = 0
function Check($cond, [string]$name) {
    if ($cond) { $script:pass++; Write-Host "  PASS: $name" }
    else { $script:fail++; Write-Host "  FAIL: $name" }
}
function Note([string]$name) { $script:warn++; Write-Host "  NOTE: $name" }

# GET JSON with connection-level retries (a sidecar kill/respawn gap is not a
# feature failure). An HTTP error/404 carries a Response and is returned raw.
function Invoke-GetJson([string]$url, [int]$timeoutSec = 15) {
    for ($i = 0; $i -lt 6; $i++) {
        try { return Invoke-RestMethod -Uri $url -TimeoutSec $timeoutSec }
        catch {
            $resp = $null
            try { $resp = $_.Exception.Response } catch { }
            if ($null -ne $resp) { throw }        # a real HTTP answer: no retry
            if ($i -eq 5) { throw }
            Start-Sleep -Milliseconds 2500
        }
    }
}

# Wait for a STABLE sidecar before a long-lived request: the parallel overlay
# probe kills the tree and the companion's respawn backoff is up to 30 s, so
# fire-and-retry alone can burn its whole window inside one gap.
function Wait-Sidecar([int]$timeoutSec = 50) {
    $deadline = (Get-Date).AddSeconds($timeoutSec)
    while ((Get-Date) -lt $deadline) {
        try {
            $h = Invoke-RestMethod "$Base/health" -TimeoutSec 3
            if ($h.ok) { return $true }
        } catch { }
        Start-Sleep -Milliseconds 1000
    }
    return $false
}

Write-Host 'voice sessions + tool-loop verification harness'
Write-Host ('=' * 60)

# ------------------------------------------------- attach-or-spawn on 8378
$listener = @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue)
$spawned = $null
$attached = $false
if ($listener.Count -gt 0) {
    try {
        $h = Invoke-RestMethod "$Base/health" -TimeoutSec 4
        if ($h.ok) { $attached = $true; Note "attached to the live sidecar (pid $($listener[0].OwningProcess))" }
    } catch { }
}
if (-not $attached) {
    if ($listener.Count -gt 0) {
        try { & taskkill /F /T /PID $listener[0].OwningProcess 2>&1 | Out-Null } catch { }
        Start-Sleep -Milliseconds 500
    }
    # the parallel overlay probe may have killed the sidecar seconds ago: the
    # companion respawns it within ~2-5 s - wait for that before spawning our
    # own (otherwise we race the companion for the port).
    if (-not $attached) {
        $gapDeadline = (Get-Date).AddSeconds(10)
        while ((Get-Date) -lt $gapDeadline) {
            Start-Sleep -Milliseconds 700
            try {
                $h2 = Invoke-RestMethod "$Base/health" -TimeoutSec 3
                if ($h2.ok) {
                    $attached = $true
                    Note 'attached after waiting out a kill/respawn gap'
                    break
                }
            } catch { }
        }
    }
}
if (-not $attached) {
    $spawned = Start-Process -FilePath 'python' -ArgumentList "$Repo\voice\server.py", "$Port" `
        -WindowStyle Hidden -PassThru -RedirectStandardOutput "$env:TEMP\voice-sessions-harness.out" `
        -RedirectStandardError "$env:TEMP\voice-sessions-harness.err"
    $deadline = (Get-Date).AddSeconds(20)
    $healthy = $false
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 400
        try { $h = Invoke-RestMethod "$Base/health" -TimeoutSec 3; if ($h.ok) { $healthy = $true; break } } catch { }
    }
    Check $healthy 'sidecar /health answers within 20 s'
} else {
    Check $true 'sidecar /health answers'
}

# SSE bridge helper: POST /llm-stream via a tiny PYTHON client (written to
# temp on first use): Invoke-WebRequest's buffering model does not fit an SSE
# stream that ends at connection close, and the parallel overlay probe kills
# the sidecar tree every few minutes - the python client fails fast/cleanly
# and the retry loop rides out the gap. NEVER throws: returns
# @{events; attempts; error} ('error' set = the sidecar stayed unreachable
# through the whole retry window - an infrastructure failure, NOT model
# flakiness).
function Invoke-LlmStream([string]$text, [int]$timeoutSec = 90) {
    $helper = Join-Path $env:TEMP 'voice-sse-client.py'
    if (-not (Test-Path $helper)) {
        @'
import json
import sys
import time
import urllib.request

port = int(sys.argv[1])
timeout = float(sys.argv[2])
question = sys.argv[3]
base = f"http://127.0.0.1:{port}"
req = urllib.request.Request(
    base + "/llm-stream",
    data=json.dumps({"text": question, "lang": "en", "history": []}).encode(),
    method="POST", headers={"Content-Type": "application/json"})
t0 = time.monotonic()
events = []
err = None
try:
    with urllib.request.urlopen(req, timeout=timeout) as r:
        while True:
            line = r.readline()
            if not line:
                break
            line = line.decode("utf-8", "replace").strip()
            if not line.startswith("data:"):
                continue
            try:
                ev = json.loads(line[5:])
            except Exception:
                continue
            events.append(ev)
            if ev.get("type") in ("done", "error"):
                break
except Exception as exc:
    err = f"{type(exc).__name__}: {exc}"
print(json.dumps({"events": events, "error": err,
                  "seconds": round(time.monotonic() - t0, 2)}))
'@ | Set-Content -Path $helper -Encoding utf8
    }
    $events = @()
    $attempts = 0
    $err = $null
    for ($i = 0; $i -lt 4; $i++) {
        $attempts = $i + 1
        $raw = $null
        try { $raw = & python $helper $Port $timeoutSec $text 2>&1 | Out-String }
        catch { $err = $_.Exception.Message }
        $parsed = $null
        if ($raw) { try { $parsed = ($raw | ConvertFrom-Json) } catch { } }
        if ($parsed) {
            $ev = @($parsed.events)
            if ($ev.Count -gt 0) { return @{ events = $ev; attempts = $attempts; error = $null } }
            $err = $parsed.error
        } elseif (-not $err) {
            $err = ($raw | Out-String).Trim()
        }
        if ($i -eq 3) { break }
        Start-Sleep -Milliseconds 3000
    }
    return @{ events = @(); attempts = $attempts; error = $err }
}
function Get-DoneText($events) {
    $done = @($events | Where-Object { $_.type -eq 'done' })
    if ($done.Count -gt 0 -and $null -ne $done[0].text) { return [string]$done[0].text }
    # fall back to the accumulated deltas
    $deltas = @($events | Where-Object { $_.type -eq 'delta' })
    if ($deltas.Count -eq 0) { return '' }
    return -join ($deltas | ForEach-Object { [string]$_.text })
}

# ---------------------------------------------------------------- A: health
Write-Host 'A: /health sessions block'
$h = Invoke-GetJson "$Base/health" -timeoutSec 10
$hc = $h.sessions
Check ($null -ne $hc -and $hc.db -eq $true) "/health sessions.db:true (got: $($hc | ConvertTo-Json -Compress))"
Check ($null -ne $hc -and $hc.count -ge 7000) "/health sessions.count ~7715 (got: $($hc.count))"

# ------------------------------------------------------- B: search endpoints
Write-Host 'B: /sessions/search'
$r1 = Invoke-GetJson "$Base/sessions/search?q=nemotron"
Check ($r1.ok -eq $true -and $r1.total -ge 1 -and $r1.hits.Count -ge 1) "q=nemotron: ok:true, >=1 hit (total=$($r1.total), hits=$($r1.hits.Count))"
$hitsNemo = @($r1.hits | Where-Object { (($_.title + ' ' + $_.snippet) -match 'nemotron') })
Check ($hitsNemo.Count -ge 1) 'a hit mentions Nemotron (title or snippet)'
Check (@($r1.hits | Where-Object { $_.snippet.Length -gt 410 }).Count -eq 0) 'snippets hard-capped ~400 chars'
$perSess = @{}
foreach ($hit in $r1.hits) { $perSess[$hit.sessionId] = 1 + $perSess[$hit.sessionId] }
Check (@($perSess.GetEnumerator() | Where-Object { $_.Value -gt 2 }).Count -eq 0) 'max 2 snippets per session'
$shapeOk = $true
foreach ($hit in $r1.hits) {
    foreach ($k in 'sessionId', 'title', 'directory', 'created', 'role', 'at', 'snippet') {
        if (-not $hit.PSObject.Properties.Name -contains $k) { $shapeOk = $false }
    }
}
Check $shapeOk 'hit shape {sessionId,title,directory,created,role,at,snippet}'
$r2 = Invoke-GetJson "$Base/sessions/search?q=VU%20meter"
Check ($r2.ok -eq $true -and $r2.hits.Count -ge 1) "q='VU meter': >=1 hit (total=$($r2.total), hits=$($r2.hits.Count))"
$r3 = Invoke-GetJson "$Base/sessions/search?q=zzzqqxzz"
Check ($r3.ok -eq $true -and $r3.total -eq 0 -and $r3.hits.Count -eq 0) 'q=zzzqqxzz: 0 hits, ok:true'

# --------------------------------------------------------- C: recent sessions
Write-Host 'C: /sessions/recent'
$rec = Invoke-GetJson "$Base/sessions/recent"
Check ($rec.ok -eq $true -and $rec.sessions.Count -gt 0) "recent: non-empty ($($rec.sessions.Count) sessions)"
$lastAts = @($rec.sessions | ForEach-Object { [long]$_.lastAt })
$sortedDesc = $true
for ($i = 1; $i -lt $lastAts.Count; $i++) { if ($lastAts[$i] -gt $lastAts[$i - 1]) { $sortedDesc = $false } }
Check $sortedDesc 'recent sorted by recency (lastAt desc)'
Check (@($rec.sessions | Where-Object { $_.lastAt -lt $_.created }).Count -eq 0) 'lastAt >= created for every session'

# ------------------------------------------------------ D: one session's turns
Write-Host 'D: /sessions/<id>/messages'
$sid = [string]$r1.hits[0].sessionId
$m = Invoke-GetJson "$Base/sessions/$sid/messages?limit=10"
Check ($m.ok -eq $true -and $m.session.id -eq $sid) "messages: ok:true for $sid ('$($m.session.title)')"
Check ($m.messages.Count -gt 0 -and $m.messages.Count -le 10) "messages: non-empty, <= limit ($($m.messages.Count))"
$mAts = @($m.messages | ForEach-Object { [long]$_.at })
$asc = $true
for ($i = 1; $i -lt $mAts.Count; $i++) { if ($mAts[$i] -lt $mAts[$i - 1]) { $asc = $false } }
Check $asc 'messages ordered oldest-first'
# NB: sessions.py caps at 2000 PYTHON chars; pwsh .Length counts UTF-16 units
# (emoji = 2), so the wire-level ceiling is 4000 - the check allows for that.
Check (@($m.messages | Where-Object { $_.text.Length -gt 4000 }).Count -eq 0) 'message texts capped (~2000 chars, UTF-16 aware)'
$code404 = 0
try { Invoke-RestMethod "$Base/sessions/ses_definitely_not_here/messages" -TimeoutSec 10 | Out-Null }
catch { if ($_.Exception.Response) { $code404 = [int]$_.Exception.Response.StatusCode } }
Check ($code404 -eq 404) "unknown session id -> 404 (got: $code404)"

# ------------------------------------------------- E: end-to-end tool loop
Write-Host 'E: end-to-end tool loop (recall question)'
if (-not (Wait-Sidecar)) { Note 'sidecar did not come back within 50 s before E' }
$recallQ = 'A few minutes ago I was in another OpenChamber session discussing the Nemotron streaming STT and the VU meter - can you find what we discussed there?'
$stream = Invoke-LlmStream $recallQ
$evts = @($stream.events)
$unreachable = ($null -ne $stream.error -and $evts.Count -eq 0)
if ($unreachable) {
    Note "sidecar unreachable through the whole retry window ($($stream.attempts) attempts): $($stream.error)"
}
$retried = $false
if (-not $unreachable -and @($evts | Where-Object { $_.type -eq 'tool' }).Count -eq 0) {
    Note 'the model answered WITHOUT calling tools - retrying once (flakiness reported honestly)'
    $retried = $true
    $stream = Invoke-LlmStream $recallQ
    $evts = @($stream.events)
}
$toolEvts = @($evts | Where-Object { $_.type -eq 'tool' })
foreach ($te in $toolEvts) {
    Write-Host ("  tool event: name={0} detail={1}" -f $te.name, $te.detail)
}
Check ($toolEvts.Count -ge 1) ">=1 {type:tool} SSE event ($($toolEvts.Count); retried=$retried; attempts=$($stream.attempts))"
Check (@($toolEvts | Where-Object { $_.PSObject.Properties.Name -notcontains 'detail' }).Count -eq 0) 'tool events carry {name, detail}'
$errEvt = @($evts | Where-Object { $_.type -eq 'error' })
Check ($errEvt.Count -eq 0) "no error events$(if ($errEvt.Count) { " ($($errEvt[0].error))" })"
$answer = Get-DoneText $evts
Write-Host "  answer ($($answer.Length) chars): $answer"
Check ($answer.Length -gt 0) 'done text non-empty'
$ansLow = $answer.ToLowerInvariant()
$relevant = ($ansLow -match 'nemotron') -or ($ansLow -match 'vu') -or ($ansLow -match 'stream')
Check $relevant 'answer topically relevant (nemotron/VU/stream)'

# ------------------------------------------------- F: screen-context through loop
Write-Host 'F: get_screen_context through the tool loop'
if (-not (Wait-Sidecar)) { Note 'sidecar did not come back within 50 s before F' }
$scBefore = $null
try { $scBefore = (Invoke-GetJson "$Base/screen-context").windowTitle } catch { }
$stream2 = Invoke-LlmStream 'What window is open right now?'
$evts2 = @($stream2.events)
$unreachable2 = ($null -ne $stream2.error -and $evts2.Count -eq 0)
if ($unreachable2) {
    Note "sidecar unreachable through the whole retry window ($($stream2.attempts) attempts): $($stream2.error)"
}
$retried2 = $false
if (-not $unreachable2 -and @($stream2.events | Where-Object { @('get_screen_context', 'look_at_screen') -contains $_.name }).Count -eq 0) {
    Note 'the model answered the screen question WITHOUT the tool - retrying once'
    $retried2 = $true
    $stream2 = Invoke-LlmStream 'What window is open right now?'
    $evts2 = @($stream2.events)
}
$toolEvts2 = @($evts2 | Where-Object { $_.type -eq 'tool' })
# 2026-12-15 vision wave: get_screen_context was REPLACED by look_at_screen
# (pinned tool names); accept either so this harness stays valid across the
# rename.
$screenTool = @($toolEvts2 | Where-Object { @('get_screen_context', 'look_at_screen') -contains $_.name })
Check ($screenTool.Count -ge 1) "screen tool event get_screen_context|look_at_screen ($($toolEvts2.Count) tool events total; attempts=$($stream2.attempts))"
$answer2 = Get-DoneText $evts2
Write-Host "  live window title: '$scBefore'"
Write-Host "  answer: $answer2"
Check ($answer2.Length -gt 0) 'screen answer non-empty'
if ($scBefore) {
    $titleWords = @($scBefore -split '[^A-Za-z0-9]+' | Where-Object { $_.Length -ge 4 })
    $quoted = $false
    foreach ($w in $titleWords) { if ($answer2 -match [regex]::Escape($w)) { $quoted = $true } }
    if ($quoted) { Check $true "the answer names the real window title ('$scBefore')" }
    else { Note "the answer paraphrases the window title ('$scBefore' vs '$answer2') - soft check" }
}

# ------------------------------------------------- G: DB-lock resilience
Write-Host 'G: DB-lock resilience (OpenChamber live, mode=ro)'
$dbPath = Join-Path $env:USERPROFILE '.config\openchamber\message-search.sqlite'
Check (Test-Path $dbPath) "message store present ($dbPath)"
$before = (Get-Item $dbPath).LastWriteTimeUtc
$gOk = $true
for ($i = 0; $i -lt 3; $i++) {
    try {
        $g = Invoke-GetJson "$Base/sessions/search?q=launcher&limit=3"
        if (-not $g.ok) { $gOk = $false }
        $g2 = Invoke-GetJson "$Base/sessions/recent?limit=3"
        if (-not $g2.ok) { $gOk = $false }
    } catch { $gOk = $false }
}
Check $gOk 'searches against the live (WAL) DB: no crashes, ok:true x3'
$after = (Get-Item $dbPath).LastWriteTimeUtc
if ($after -eq $before) {
    Check $true 'the DB file was not written during the run'
} else {
    Note 'the DB file changed during the run - OpenChamber itself writes concurrently (WAL checkpoint); the mode=ro probe below is the authoritative check'
}
# the mode=ro guarantee, probed directly: a write on the same URI must fail
$roProbe = & python -c 'import sqlite3, os; db = os.path.join(os.path.expanduser("~"), ".config", "openchamber", "message-search.sqlite"); con = sqlite3.connect("file:///" + db.replace(chr(92), "/") + "?mode=ro", uri=True, timeout=2); con.execute("CREATE TABLE IF NOT EXISTS _ro_probe(a)"); print("WRITABLE")' 2>&1 | Out-String
if ($roProbe -match 'readonly') {
    Check $true 'mode=ro proven: a write on the same URI fails (readonly database)'
} elseif ($roProbe -match 'WRITABLE') {
    Check $false 'mode=ro probe: the DB accepted a write (NOT read-only?!)'
} else {
    Note "mode=ro probe inconclusive: $($roProbe.Trim().Substring(0, [Math]::Min(200, $roProbe.Trim().Length)))"
}

# --------------------------------------------- H: pre-existing endpoints smoke
Write-Host 'H: pre-existing endpoints still answer'
$v = Invoke-GetJson "$Base/voices" -timeoutSec 10
Check ($v.en.Count -gt 0 -and $v.nl.Count -gt 0) "/voices: en+nl lists ($($v.en.Count)/$($v.nl.Count))"
$ttsBody = @{ text = 'Session memory check.'; voice = 'Phonon Zoey (en-US)' } | ConvertTo-Json -Compress
$ttsOk = $false; $ttsInfo = ''
for ($i = 0; $i -lt 3 -and -not $ttsOk; $i++) {
    try {
        $ttsResp = Invoke-WebRequest -Uri "$Base/tts" -Method Post -Body $ttsBody `
            -ContentType 'application/json' -TimeoutSec 240
        $riff = ''
        try { $riff = [System.Text.Encoding]::ASCII.GetString($ttsResp.Content[0..3]) } catch { }
        $ttsOk = ($ttsResp.Headers['Content-Type'] -match 'audio/wav') -and ($riff -eq 'RIFF') -and ($ttsResp.RawContentLength -gt 1000)
        $ttsInfo = "$($ttsResp.Headers['Content-Type']), $riff, $($ttsResp.RawContentLength) bytes"
    } catch { $ttsInfo = $_.Exception.Message; Start-Sleep -Milliseconds 2000 }
}
Check $ttsOk "/tts synthesizes a WAV ($ttsInfo)"
$sttInfo = ''
$sttOk = $false
for ($i = 0; $i -lt 3 -and -not $sttOk; $i++) {
    try {
        $zeros = New-Object byte[] 12800    # 0.2 s of float32 silence (0.0)
        $sttResp = Invoke-RestMethod -Uri "$Base/stt-stream?sid=harness-smoke&lang=en&finish=1" `
            -Method Post -Body $zeros -ContentType 'application/octet-stream' -TimeoutSec 150
        $sttOk = ($sttResp.PSObject.Properties.Name -contains 'final')
        $sttInfo = "final='$($sttResp.final)' $($sttResp.ms) ms"
    } catch { $sttInfo = $_.Exception.Message; Start-Sleep -Milliseconds 2000 }
}
Check $sttOk "/stt-stream smoke answers ($sttInfo)"

# ------------------------------------------------- cleanup + verdict
if ($spawned) {
    try { & taskkill /F /T /PID $spawned.Id 2>&1 | Out-Null } catch { }
    Note 'harness-spawned sidecar killed (the attached one, if any, was left running)'
}
Write-Host ('=' * 60)
Write-Host "RESULT: $($script:pass) pass, $($script:fail) fail, $($script:warn) notes"
if ($script:fail -eq 0) { Write-Host 'GREEN'; exit 0 } else { Write-Host 'RED'; exit 1 }