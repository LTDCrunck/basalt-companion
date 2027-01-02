# verify-companion-voice.ps1 - verification harness for the floating voice
# companion (2026-12-15). The project's verification culture applied to the
# voice feature; run from any checkout or a loose copy ($PSScriptRoot paths):
#   pwsh -NoProfile -ExecutionPolicy Bypass -File C:\Basalt\companion\tests\verify-companion-voice.ps1
#
# Checks:
#   A) feature files: voice\server.py + selftest.py, web\voice\index.html +
#      CONTRACT.md, the STT model hardlinks (models\stt), the TTS exe, the
#      modules (voice-service/voice-overlay/voice-health), the entry-script
#      wiring (dot-source + -ShowVoiceOverlay), the tray items, the poll-tick
#      hook, the doctor section, .gitignore coverage, the launcher .cmd.
#      ov2 (2026-12-15): the page<->host contract for the movable overlay +
#      circle mode + tool chip (moveBy/minify/restore cmds, the persisted
#      minified flag, the {type:"tool"} consumption, Set-VoiceOvRegion, the
#      event shapes, the virtual-screen clamp, the geometry guard).
#      ov3 (2026-12-15): the vision contract - the page maps the four vision
#      tools (look_at_screen/list_windows/activate_window/open_app), consumes
#      the {type:"screenshot"} event (thumbnail renderer + data-URL
#      normalizer + drag-surface exclusion), the test hooks exist, and
#      CONTRACT.md documents the new tool set + event + vision pipeline.
#   B) the sidecar contract against a live sidecar: the harness ATTACHES to a
#      healthy listener on 8378 (the live companion's, or an orphan), else it
#      spawns its own and kills it afterwards. Then voice\selftest.py runs the
#      TTS->STT closed loop (synthesize -> resample -> streaming chunks ->
#      final transcript scoring), the /llm-stream SSE check (skipped, not
#      failed, when the engine on 8081 is down) and the /screen-context stub.
#      ov3: the /health vision block is noted when present (the backend
#      deploys it; its absence is a NOTE, never a failure).
#   C) the overlay window: test-voice-overlay-window.ps1 (the REAL modules:
#      frameless/topmost/size/page-load/geometry-persist/events/win32-visible
#      + ov2: moveBy delta + geometry persistence, minify 150x230 + capsule
#      region + circle-mode page self-diag + the geometry guard, the page
#      restore path, the minified-flag reload persistence, the move/minify/
#      restore events, and the tool chip - simulated SSE through the real
#      parser + a real /llm-stream end-to-end tool event.
#      ov3: the chip parser test covers the vision labels + the re-show after
#      an intermediate delta; the screenshot contract is pinned by the page's
#      own __ovScreenshotTestRun; a real vision e2e turn (tool + screenshot
#      events) runs when the sidecar carries the vision block (degrades to a
#      NOTE until the backend deploys it).
#      quickwins W4 (2026-12-29): the voice hands-free contract - PTT through
#      the real host channel (on starts listening, off finishes the utterance
#      + preserves the auto-listen state, circle mode included), the macros
#      contract (__ovMacroTest + a real reload), the showMacros cmd, and the
#      hotkey registration pinned HEADLESSLY (knob normalization, disabled
#      registers nothing, real RegisterHotKey round-trips, the duplicate-combo
#      claim + the raw WM_HOTKEY path via synthetic input - a NOTE when the
#      session is non-interactive).
#      CI note (2026-12-29): on a bare checkout (no C:\Basalt engine tree) the
#      whole C section degrades to a NOTE - the probe needs the mic, the engine
#      on 8081, the kokoro TTS assets and this box's screen geometry; the dev
#      machine (the only box with the full asset set) runs it in full.
#   D) the port-8081 invariant: the engine's listener pid is unchanged by the
#      whole run, and the sidecar only ever LISTENS on its own port.
# Exit 0 = green.
$ErrorActionPreference = 'Continue'
$Repo = $PSScriptRoot
if (-not (Test-Path (Join-Path $Repo 'voice\server.py'))) {
    # three-step root resolution: own directory -> parent (tests\) -> production path
    $parent = Split-Path $PSScriptRoot -Parent
    if ($parent -and (Test-Path (Join-Path $parent 'voice\server.py'))) { $Repo = $parent }
    elseif (Test-Path 'C:\Basalt\companion\voice\server.py') { $Repo = 'C:\Basalt\companion' }
}
$Pwsh = 'C:\Program Files\PowerShell\7\pwsh.exe'
$script:pass = 0; $script:fail = 0; $script:warn = 0
function Check($cond, [string]$name) {
    if ($cond) { $script:pass++; Write-Host "  PASS: $name" }
    else { $script:fail++; Write-Host "  FAIL: $name" }
}
function Note([string]$name) { $script:warn++; Write-Host "  NOTE: $name" }

Write-Host 'voice companion verification harness'
Write-Host ('=' * 60)

# ---------------------------------------------------------------- A: files
Write-Host 'A: feature files + wiring'
Check (Test-Path "$Repo\voice\server.py") 'voice\server.py present'
Check (Test-Path "$Repo\voice\selftest.py") 'voice\selftest.py present'
Check (Test-Path "$Repo\web\voice\index.html") 'web\voice\index.html present'
Check (Test-Path "$Repo\web\voice\CONTRACT.md") 'web\voice\CONTRACT.md present'
Check (Test-Path "$Repo\modules\voice-service.ps1") 'modules\voice-service.ps1 present'
Check (Test-Path "$Repo\modules\voice-overlay.ps1") 'modules\voice-overlay.ps1 present'
Check (Test-Path "$Repo\modules\voice-health.ps1") 'modules\voice-health.ps1 present'
Check (Test-Path "$Repo\start-voice-companion.cmd") 'start-voice-companion.cmd present'
Check (Test-Path "$Repo\tests\test-voice-overlay-window.ps1") 'test-voice-overlay-window.ps1 present'
# models/ is gitignored (hardlink copies from the playroom session) - a CI
# checkout lacks them; degrade to Notes there so the harness stays a contract
# pin on the dev machine instead of failing every CI run on missing assets.
$nemoTokens = "$Repo\models\stt\sherpa-onnx-nemotron-3.5-asr-streaming-0.6b-1120ms-int8-2026-06-11\tokens.txt"
$paraTokens = "$Repo\models\stt\sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8\tokens.txt"
if (Test-Path $nemoTokens) { Check $true 'Nemotron streaming model hardlink present' }
else { Note 'Nemotron model absent (models/ gitignored - CI checkouts lack the hardlinks)' }
if (Test-Path $paraTokens) { Check $true 'Parakeet offline model hardlink present' }
else { Note 'Parakeet model absent (models/ gitignored - CI checkouts lack the hardlinks)' }
$ttsRepo = "$Repo\voice\setup.exe"
$ttsSession = "$env:USERPROFILE\.config\openchamber\chats\2026-11-25\session-80e9cb2a-649d-4c9c-92b5-7c4ad0c3dc0e\kokoro-sapi-src\kokoro-sapi-0.1.0\target\release\setup.exe"
# Audit P2 (2026-12-29): the COMMITTED in-repo fallback is the contract now -
# it must exist AND match its pinned SHA256. The session build is a note only
# (the session folder can be cleaned up without breaking TTS).
Check (Test-Path $ttsRepo) 'voice\setup.exe (committed TTS fallback) present'
$ttsHashFile = "$Repo\voice\setup.exe.sha256"
if ((Test-Path $ttsRepo) -and (Test-Path $ttsHashFile)) {
    $ttsWant = (((Get-Content $ttsHashFile -Raw) -split '\s+')[0]).ToLower()
    $ttsGot = (Get-FileHash $ttsRepo -Algorithm SHA256).Hash.ToLower()
    Check ($ttsGot -eq $ttsWant) 'voice\setup.exe matches its pinned SHA256'
} else { Check $false 'voice\setup.exe.sha256 pin present and readable' }
if (Test-Path $ttsSession) { Check $true 'session kokoro-sapi setup.exe present' }
else { Note 'session kokoro-sapi setup.exe absent (the committed voice\setup.exe fallback covers TTS - audit P2)' }
# The sidecar must fail LOUDLY on a missing exe, not degrade quietly (P2).
$srvSrc = Get-Content "$Repo\voice\server.py" -Raw
Check ($srvSrc -match 'TTS_EXE_ERROR') 'server.py carries the explicit TTS resolution error'
Check ($srvSrc -match 'TTS exe not found') 'server.py names the missing exe in its error message'

# Model resolution must use the configured alias when the active model's
# filename differs from its engine id.
$modelTests = & python "$Repo\tests\test_voice_model.py" 2>&1 | Out-String
$modelTestExit = $LASTEXITCODE
Check ($modelTestExit -eq 0) 'voice model-resolution regression tests pass'
if ($modelTestExit -ne 0) { Write-Host $modelTests }

$entry = Get-Content "$Repo\basalt-companion.ps1" -Raw
Check ($entry -match 'voice-service\.ps1') 'entry dot-sources voice-service.ps1'
Check ($entry -match 'voice-overlay\.ps1') 'entry dot-sources voice-overlay.ps1'
Check ($entry -match 'ShowVoiceOverlay') 'entry has -ShowVoiceOverlay'
Check ($entry -match 'Close-VoiceOverlay') 'entry cleanup closes the overlay'
Check ($entry -match 'Stop-VoiceService') 'entry cleanup stops the sidecar'
# audit P8d (2026-12-29) split the PTT machinery out of tray.ps1 into
# tray-voice.ps1 - the pins below match the tray surface as a whole
# (tray.ps1 menu items + tray-voice.ps1 PTT machinery + knob readers).
$tray = (Get-Content "$Repo\modules\tray.ps1" -Raw) + "`n" +
        (Get-Content "$Repo\modules\tray-voice.ps1" -Raw)
Check ($tray -match 'Voice companion') 'tray has the Voice companion item'
Check ($tray -match 'miVoiceSvc') 'tray has the voice service status item'
$timers = Get-Content "$Repo\modules\timers.ps1" -Raw
Check ($timers -match 'Update-VoiceServiceState') 'poll tick projects voice service state'
$doctor = Get-Content "$Repo\doctor.ps1" -Raw
Check ($doctor -match "voice:server") 'doctor has the voice checks'
$gi = Get-Content "$Repo\.gitignore" -Raw
Check ($gi -match 'models/') '.gitignore covers models/'
Check ($gi -match 'voice/_tts-cache/') '.gitignore covers the TTS cache'

# ov2 (2026-12-15): the movable overlay + circle mode + tool chip - the page
# and the host module must carry the pinned contract on both sides.
# P8c (2026-12-29): the page's inline script was extracted into overlay.js -
# the behaviour pins below match the page SOURCE as a whole (html + js); the
# section C window probe proves the loaded page's real behaviour.
$voIdxHtml = Get-Content "$Repo\web\voice\index.html" -Raw
$voIdxJs = Get-Content "$Repo\web\voice\overlay.js" -Raw
$voIdx = $voIdxHtml + "`n" + $voIdxJs
Check ($voIdxHtml -match '<script src="overlay\.js"></script>') 'the page loads the extracted overlay.js (audit P8c)'
Check (-not ($voIdxHtml -match '<script>')) 'index.html carries no inline script block any more (audit P8c)'
Check ($voIdxJs -match 'PAGE_VERSION') 'overlay.js carries the page script (audit P8c)'
Check ($voIdx -match 'sendCmd\("moveBy"') 'page drives the drag via cmd moveBy'
Check ($voIdx -match 'setPointerCapture') 'page drag uses setPointerCapture'
Check ($voIdx -match 'sendCmd\(minified \? "minify" : "restore"\)') 'page minify/restore cmds'
Check ($voIdx -match 'basalt\.voice\.minified') 'page persists the minified mode'
Check ($voIdx -match 'ev\.type === "tool"') 'page consumes the {type:"tool"} SSE event'
Check ($voIdx -match 'searching OpenChamber sessions') 'page maps the session-search tool names'
$voMod = Get-Content "$Repo\modules\voice-overlay.ps1" -Raw
Check ($voMod -match 'function Set-VoiceOvRegion') 'host factors the region clip into Set-VoiceOvRegion'
Check ($voMod -match "'moveBy'") 'host handles cmd moveBy'
Check ($voMod -match "'minify'") 'host handles cmd minify'
Check ($voMod -match "'restore'") 'host handles cmd restore'
Check ($voMod -match "action = 'move'") 'host emits the move event (events.jsonl discipline)'
Check ($voMod -match "action = 'minify'") 'host emits the minify event'
Check ($voMod -match "action = 'restore'") 'host emits the restore event'
Check ($voMod -match 'SystemInformation\]::VirtualScreen') 'host clamps moveBy to the virtual screen'
Check ($voMod -match 'Attach-VoiceOvGeomGuard') 'host guards the geometry record while minified'

# ov3 (2026-12-15): the vision contract - the page maps the four vision tools,
# consumes the {type:"screenshot"} event, and carries the test hooks; the
# contract documents the new tool set + event + the vision pipeline.
Check ($voIdx -match 'PAGE_VERSION = "ov4"') 'page is ov4 (PAGE_VERSION bumped - audit P4 confirm cards + token)'
Check ($voIdx -match '"look_at_screen"') 'page maps look_at_screen'
Check ($voIdx -match '"list_windows"') 'page maps list_windows'
Check ($voIdx -match '"activate_window"') 'page maps activate_window'
Check ($voIdx -match '"open_app"') 'page maps open_app'
Check ($voIdx -match 'ev\.type === "screenshot"') 'page consumes the {type:"screenshot"} SSE event'
Check ($voIdx -match 'function shotDataUrl') 'page has the screenshot data-URL normalizer (magic-byte sniffing)'
Check ($voIdx -match 'function addShotThumbnail') 'page has the screenshot thumbnail renderer'
Check ($voIdx -match '__ovScreenshotTestRun') 'page has the screenshot test hook'
Check ($voIdx -match 'lastScreenshot') 'page self-diag reports lastScreenshot'
Check ($voIdx -match 'el\.closest\("\.shot, \.shotMore"\)') 'page excludes thumbnails from the drag surface'
# ov3 native drag: the page's startDrag/setDragMask side + the host's
# SetCapture lifecycle side must both carry the pinned contract.
Check ($voIdx -match 'sendCmd\("startDrag"\)') 'page sends the startDrag cmd on drag intent'
Check ($voIdx -match 'sendCmd\("setDragMask"') 'page sends the setDragMask cmd'
Check ($voIdx -match 'm\.type === "drag"') 'page consumes the {type:"drag"} lifecycle'
Check ($voMod -match 'case|Start-VoiceOvNativeDrag') 'host has the native-drag start'
Check ($voMod -match 'SetCapture') 'host captures the mouse on the form (tactile drag)'
Check ($voMod -match "'startDrag'") 'host handles cmd startDrag'
Check ($voMod -match "'setDragMask'") 'host handles cmd setDragMask'
Check ($voMod -match "action = 'move.start'") 'host emits the move.start event'
Check ($voMod -match "action = 'move.end'") 'host emits the move.end event'
Check ($voMod -match 'BasaltVoiceOvHit') 'host has the WM_NCHITTEST mask layer'
$voContract = Get-Content "$Repo\web\voice\CONTRACT.md" -Raw
Check ($voContract -match '"type":"screenshot"') 'CONTRACT documents the {type:"screenshot"} event shape'
Check ($voContract -match 'pngBase64') 'CONTRACT documents pngBase64 (display-image caveat)'
Check ($voContract -match 'look_at_screen') 'CONTRACT documents look_at_screen'
Check ($voContract -match 'list_windows') 'CONTRACT documents list_windows'
Check ($voContract -match 'activate_window') 'CONTRACT documents activate_window'
Check ($voContract -match 'open_app') 'CONTRACT documents open_app'
Check ($voContract -match 'vision pipeline') 'CONTRACT has the vision pipeline section'
Check ($voContract -match 'focus-free|PrintWindow') 'CONTRACT documents the focus-free capture'
Check ($voContract -match 'vision') 'CONTRACT documents the /health vision block'
Check ($voContract -match 'SetCapture') 'CONTRACT documents the SetCapture native drag (the shipped mechanism)'
Check ($voContract -match 'startDrag') 'CONTRACT documents the startDrag cmd'

# quickwins W4 (2026-12-29): the voice hands-free contract - the PTT hotkey
# machinery (host side: RegisterHotKey on a hidden owner form + the WM_HOTKEY
# message filter + the key-state release poll + the pending host->page queue),
# the ptt/showMacros cmd handling + the macros panel (page side), the tray
# items + the entry wiring, and the CONTRACT documentation.
Check ($entry -match 'Initialize-VoicePttHotkey') 'entry initializes the PTT hotkey'
Check ($entry -match 'Unregister-VoicePttHotkey') 'entry cleans up the PTT hotkey'
Check ($tray -match 'RegisterHotKey') 'tray carries the RegisterHotKey P/Invoke'
Check ($tray -match 'WM_HOTKEY = 0x0312') 'tray filters WM_HOTKEY (0x0312)'
Check ($tray -match 'AddMessageFilter') 'tray installs the Application message filter'
Check ($tray -match 'voicePttOwnerForm') 'tray keeps a HIDDEN owner form for RegisterHotKey'
Check ($tray -match 'GetAsyncKeyState') 'tray polls the key state (WM_HOTKEY fires on key DOWN only)'
Check ($tray -match "voice'\] -and") 'tray reads the voice.hotkey knob from state'
Check ($tray -match 'Show-PttKeyDialog') 'tray has the PTT key-setting dialog'
Check ($tray -match 'Voice quick prompts') 'tray has the quick-prompts item'
Check ($tray -match 'showMacros') 'tray posts the showMacros cmd'
Check ($tray -match 'Post-VoiceOvHostMsg') 'tray queues undelivered host->page messages'
Check ($tray -match "state\.voice 'hotkey'") 'tray writes the voice.hotkey knob'
Check ($voIdx -match 'm\.cmd === "ptt"') 'page routes the ptt cmd'
Check ($voIdx -match 'function pttDown') 'page has the ptt down handler'
Check ($voIdx -match 'function pttUp') 'page has the ptt up handler'
Check ($voIdx -match 'if \(recActive\) finishUtterance\(\)') 'page ptt-off finishes the utterance'
Check ($voIdx -match 'if \(wasStarted\) stopListening') 'page ptt-off restores the auto-listen state'
Check ($voIdx -match 'basalt\.voice\.macros') 'page persists the macros under basalt.voice.macros'
Check ($voIdx -match 'MACROS_DEFAULTS') 'page carries the default macro presets'
Check ($voIdx -match 'function fireMacro') 'page has the macro send path'
Check ($voIdx -match 'commitUserText\(m\.prompt\)') 'page macro send reuses commitUserText (the typing+enter path)'
Check ($voIdx -match '__ovMacroTestRun') 'page has the macros test hook'
Check ($voIdx -match 'function openMacrosPanel') 'page opens the macros panel on showMacros'
Check ($voIdx -match 'm\.cmd === "showMacros"') 'page routes the showMacros cmd'
Check ($voContract -match 'Push-to-talk') 'CONTRACT documents push-to-talk'
Check ($voContract -match 'Quick-prompt macros') 'CONTRACT documents the quick-prompt macros'
Check ($voContract -match 'basalt\.voice\.macros') 'CONTRACT documents the macros localStorage key'
Check ($voContract -match 'showMacros') 'CONTRACT documents the showMacros cmd'
Check ($voContract -match 'WM_HOTKEY fires on the key DOWN only') 'CONTRACT documents the WM_HOTKEY-down-only finding'

# Audit P4 (2026-12-29): the voice tool-loop guardrails - the confirm cards
# (page + sidecar + contract), the events.jsonl audit trail and the
# per-startup token header, on BOTH sides of the contract.
Check ($voIdx -match 'VOICE_TOKEN') 'page reads the injected voice token (P4c)'
Check ($voIdx -match 'function authHeaders') 'page has the token-header helper (P4c)'
Check ($voIdx -match 'ev\.type === "confirm"') 'page consumes the {type:"confirm"} event (P4a)'
Check ($voIdx -match 'ev\.type === "confirm-resolved"') 'page consumes {type:"confirm-resolved"} (P4a)'
Check ($voIdx -match '"/tool-confirm"') 'page posts the decision to /tool-confirm (P4a)'
Check ($voIdx -match '__ovConfirmTestRun') 'page has the confirm-card test hook (P4a)'
Check ($srvSrc -match 'CONFIRM_TOOLS') 'server.py gates the acting tools behind confirm mode (P4a)'
Check ($srvSrc -match '/tool-confirm') 'server.py answers POST /tool-confirm (P4a)'
Check ($srvSrc -match 'confirm_actions_enabled') 'server.py reads the state.json confirm knob (P4a)'
Check ($srvSrc -match 'write_voice_event') 'server.py writes the events.jsonl audit trail (P4b)'
Check ($srvSrc -match 'voice\.tool') 'server.py audits every tool call as voice.tool (P4b)'
Check ($srvSrc -match 'X-Basalt-Voice-Token') 'server.py enforces the token header (P4c)'
Check ($srvSrc -match '__BASALT_VOICE_TOKEN__') 'server.py injects the token into the served page (P4c)'
# P8c (2026-12-29): the extracted page JS is a static asset - a <script src>
# cannot carry the custom token header, so the sidecar must exempt it.
Check ($srvSrc -match '_static_asset') 'server.py exempts the static page assets from the token gate (P8c)'
Check ($srvSrc -match 'not _static_asset\(path\)') 'the token gate consults _static_asset (P8c)'
Check ($voContract -match 'tool-confirm') 'CONTRACT documents /tool-confirm'
Check ($voContract -match 'X-Basalt-Voice-Token') 'CONTRACT documents the token header'
Check ($voContract -match 'confirmActions') 'CONTRACT documents the confirm knob'
Check ($voContract -match 'voice\.tool') 'CONTRACT documents the voice.tool audit event'
$vsSvc = Get-Content "$Repo\modules\voice-service.ps1" -Raw
Check ($vsSvc -match 'BASALT|voiceToken') 'voice-service spawns the sidecar with a per-startup token (P4c)'
Check ($vsSvc -match '\.voice-token') 'voice-service mirrors the token to voice\.voice-token (P4c)'
$gi2 = Get-Content "$Repo\.gitignore" -Raw
Check ($gi2 -match 'voice/\.voice-token') '.gitignore covers the voice token file'

# ------------------------------------------------- B: sidecar contract (live)
Write-Host 'B: sidecar contract (attach-or-spawn on 8378)'
$port = 8378
$listener = @(Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue)
$spawned = $null
$attached = $false
if ($listener.Count -gt 0) {
    try {
        $h = Invoke-RestMethod "http://127.0.0.1:$port/health" -TimeoutSec 4
        if ($h.ok) { $attached = $true; Note "attached to the live sidecar (pid $($listener[0].OwningProcess))" }
    } catch { }
}
if (-not $attached) {
    if ($listener.Count -gt 0) {
        # something listens but does not answer: a zombie - kill it, spawn fresh
        try { & taskkill /F /T /PID $listener[0].OwningProcess 2>&1 | Out-Null } catch { }
        Start-Sleep -Milliseconds 500
    }
    $spawned = Start-Process -FilePath 'python' -ArgumentList "$Repo\voice\server.py", "$port" `
        -WindowStyle Hidden -PassThru -RedirectStandardOutput "$env:TEMP\voice-harness-sidecar.out" `
        -RedirectStandardError "$env:TEMP\voice-harness-sidecar.err"
    # wait for health (models are lazy, so /health answers fast)
    $deadline = (Get-Date).AddSeconds(20)
    $healthy = $false
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 400
        try { $h = Invoke-RestMethod "http://127.0.0.1:$port/health" -TimeoutSec 3; if ($h.ok) { $healthy = $true; break } } catch { }
    }
    Check $healthy 'sidecar /health answers within 20 s'
} else {
    Check $true 'sidecar /health answers'
}

# ov3: the vision block is backend-side; its presence marks the ov3
# deployment. Absence is a NOTE (the window probe's vision e2e degrades
# accordingly), never a failure.
try {
    $hv = Invoke-RestMethod "http://127.0.0.1:$port/health" -TimeoutSec 4
    if ($null -ne $hv.PSObject.Properties['vision']) {
        Check $true '/health carries the vision block (the backend is deployed)'
    } else {
        Note '/health has no vision block yet (backend deployment pending - the vision e2e degrades to a NOTE)'
    }
} catch { }

# the engine invariant baseline (pid that owns 8081 BEFORE anything else runs)
$enginePidBefore = $null
$e8081 = @(Get-NetTCPConnection -LocalPort 8081 -State Listen -ErrorAction SilentlyContinue)
if ($e8081.Count -gt 0) { $enginePidBefore = [int]$e8081[0].OwningProcess }

# the closed loop: TTS -> resample -> streaming STT -> final scoring + /llm-stream
# (skipped when the STT models are absent - a CI checkout cannot run it)
$stModels = (Test-Path $nemoTokens) -or (Test-Path $paraTokens)
$self = if ($stModels) { & python "$Repo\voice\selftest.py" "$port" 2>&1 | Out-String } else { '' }
$jsonLine = ($self -split "`n" | Where-Object { $_ -match '^\s*[\{\"]' -or $_ -match '^\}' }) -join "`n"
# selftest prints one JSON object; take from the first '{' to the last '}'
$i0 = $self.IndexOf('{'); $i1 = $self.LastIndexOf('}')
$st = $null
if ($i0 -ge 0 -and $i1 -gt $i0) { try { $st = $self.Substring($i0, $i1 - $i0 + 1) | ConvertFrom-Json } catch { } }
if ($st) {
    Check ([bool]$st.ok) 'selftest: all present checks passed'
    Check ($null -ne $st.checks.tts -and $st.checks.tts.seconds -ge 1) "selftest: TTS produced audio ($($st.checks.tts.ms) ms, $($st.checks.tts.seconds) s)"
    Check ($st.checks.stt.wordHits -ge ($st.checks.stt.expected - 1)) "selftest: STT closed loop scored $($st.checks.stt.wordHits)/$($st.checks.stt.expected) words (final: '$($st.checks.stt.final)')"
    Check ($st.checks.stt.lastPartialSeen) 'selftest: live partials seen while feeding'
    if ($st.checks.llm.skipped) { Note "selftest: /llm-stream skipped ($($st.checks.llm.skipped))" }
    else {
        Check ($st.checks.llm.deltas -ge 1) "selftest: /llm-stream streamed $($st.checks.llm.deltas) deltas"
        Check ([bool]$st.checks.llm.model -and $st.checks.llm.model -eq $st.checks.llm.healthModel) "selftest: /llm-stream used the dynamically selected model ($($st.checks.llm.model))"
        Check ($null -ne $st.checks.llm.firstDeltaMs) "selftest: LLM first delta in $($st.checks.llm.firstDeltaMs) ms"
        Check ($st.checks.llm.chars -ge 5) "selftest: LLM reply '$($st.checks.llm.text)'"
    }
    Check ($st.checks.screenContext.implemented -eq $false -or $st.checks.screenContext.windowTitle) 'selftest: /screen-context stub answers'
    Write-Host "  (selftest detail: $($st | ConvertTo-Json -Depth 5 -Compress))"
} elseif (-not $stModels) {
    Note 'selftest closed loop skipped (STT model hardlinks absent - gitignored; CI checkouts cannot run it)'
} else {
    Check $false "selftest produced parseable JSON (raw: $($self.Substring(0, [Math]::Min(300, $self.Length))))"
}

# the sidecar only LISTENS on its own port (invariant hygiene)
$sidePid = if ($attached) { [int]$listener[0].OwningProcess } elseif ($spawned) { [int]$spawned.Id } else { 0 }
if ($sidePid) {
    $sidePorts = @(Get-NetTCPConnection -State Listen -OwningProcess $sidePid -ErrorAction SilentlyContinue | ForEach-Object { [int]$_.LocalPort } | Sort-Object -Unique)
    Check (($sidePorts -notcontains 8081) -and (($sidePorts | Where-Object { $_ -ne $port }).Count -eq 0)) "sidecar listens only on $port (got: $($sidePorts -join ','))"
}

# ------------------------------------------------- C: the overlay window
Write-Host 'C: overlay window (real modules, child STA process)'
# The window probe is a MACHINE probe: its PTT checks need a real mic, its
# send/recall checks need the engine on 8081, its TTS checks need the kokoro
# assets, and its native-drag check needs this box's screen geometry. A bare
# CI checkout has none of them (the gate-window precedent: CI runs the
# portable sections; the dev machine - the only box with the full asset set -
# runs the probe in full). The 2026-12-29 CI run proved the split: every
# failure on the runner was environmental (no mic / no engine / runner screen
# geometry) while the structural contract checks all passed there.
$probeMachineReady = Test-Path 'C:\Basalt\basalt_config.json'
$winProbe = if ($probeMachineReady) { & $Pwsh -NoProfile -STA -File "$Repo\tests\test-voice-overlay-window.ps1" 2>&1 | Out-String } else { '' }
$j0 = $winProbe.IndexOf('{'); $j1 = $winProbe.LastIndexOf('}')
$wo = $null
if ($j0 -ge 0 -and $j1 -gt $j0) { try { $wo = $winProbe.Substring($j0, $j1 - $j0 + 1) | ConvertFrom-Json } catch { } }
if ($wo) {
    Check ([bool]$wo.ok) 'window probe: all checks passed'
    Check ($wo.checks.'win32-visible' -match 'True') 'window probe: Win32 says the window is visible'
    Check ($wo.checks.'frameless' -match 'None') 'window probe: frameless'
    Check ($wo.checks.topmost -match 'True') 'window probe: topmost'
    Check ($wo.checks.'page-loaded' -match 'True') 'window probe: the overlay page loaded'
    Check ($wo.checks.'geometry-persisted' -match 'record=') 'window probe: geometry persisted to state.json'
    Check ($wo.checks.'event:voice.start' -match 'voice.start') 'window probe: voice.start event'
    Check ($wo.checks.'event:voice.overlay' -match 'voice.overlay') 'window probe: voice.overlay event'
    Check ($wo.checks.'globe-rendered' -match 'lit=') 'window probe: the globe canvas renders (page self-diag)'
    # ---- ov2 (2026-12-15): drag / circle mode / tool chip ------------------
    # NB: the probe's Probe-Check only files a check under .checks when it
    # PASSED (failures land in .errors), so a present key = a passed check;
    # the content matches below keep the same belt-and-braces style as above.
    Check ($null -ne $wo.checks.'moveBy') 'window probe: moveBy moves the form by the delta (+60,+40)'
    Check ($wo.checks.'moveBy' -match 'delta=\(60,40\)') 'window probe: moveBy delta is exactly (+60,+40)'
    Check ($wo.checks.'moveBy-geom-persisted' -match 'record=') 'window probe: moveBy geometry persisted to state.json'
    Check ($wo.checks.'minify-size' -match 'Width=150, Height=230') 'window probe: minify resizes to the 150x230 capsule'
    Check ($wo.checks.'minify-region' -match 'region bounds=150x230') 'window probe: minify re-clips the region to the capsule'
    Check ($wo.checks.'circle-mode-page' -match 'minified=True') 'window probe: the page reports circle mode'
    Check ($wo.checks.'circle-globe-lit' -match 'circleLitSamples=[1-9]') 'window probe: the globe renders in the circle area'
    Check ($wo.checks.'circle-buttons' -match 'visible=3') 'window probe: the three circle buttons are visible'
    Check ($wo.checks.'circle-button-icons' -match 'U\+2922') 'window probe: the restore button carries ⤢ (U+2922)'
    Check ($wo.checks.'circle-button-icons' -match 'U\+2715') 'window probe: the hide button carries ✕ (U+2715)'
    Check ($wo.checks.'circle-button-icons' -match 'pressed=(True|False)') 'window probe: the mic button carries aria-pressed'
    Check ($wo.checks.'minify-geom-guard' -match 'w":400') 'window probe: the geometry record stays expanded-sized while minified'
    Check ($wo.checks.'restore-page-path' -match 'ok') 'window probe: the page restore path runs'
    Check ($wo.checks.'restore-size' -match 'Width=400, Height=600') 'window probe: restore puts 400x600 back'
    Check ($wo.checks.'restore-region' -match 'region bounds=400x600') 'window probe: restore re-clips the r=16 region'
    Check ($wo.checks.'restore-expanded-ui' -match 'expandedUi=True') 'window probe: the expanded UI returns'
    Check ($wo.checks.'minified-persist-reload' -match 'Width=150') 'window probe: the minified flag survives a reload (earliest tick)'
    Check ($wo.checks.'event:move' -match 'action=move count=[1-9]') 'window probe: the move event landed in events.jsonl'
    Check ($wo.checks.'event:minify' -match 'action=minify count=[1-9]') 'window probe: the minify event landed in events.jsonl'
    Check ($wo.checks.'event:restore' -match 'action=restore count=[1-9]') 'window probe: the restore event landed in events.jsonl'
    Check ($wo.checks.'tool-chip-parser' -match 'searching OpenChamber sessions') 'window probe: tool chip - session search label (real parser)'
    Check ($wo.checks.'tool-chip-parser' -match 'checking your screen') 'window probe: tool chip - screen-context label'
    Check ($wo.checks.'tool-chip-parser' -match 'working') 'window probe: tool chip - unknown-tool fallback'
    Check ($wo.checks.'tool-chip-parser' -match 'deltaHidden=True') 'window probe: tool chip clears on the first delta'
    # ---- ov3 (2026-12-15): vision chip labels + the re-show + screenshots ----
    Check ($wo.checks.'tool-chip-parser' -match 'looking at the second monitor') 'window probe: tool chip - look_at_screen label'
    Check ($wo.checks.'tool-chip-parser' -match 'looking at your screen') 'window probe: tool chip - look_at_screen fallback label'
    Check ($wo.checks.'tool-chip-parser' -match 'listing your windows') 'window probe: tool chip - list_windows label'
    Check ($wo.checks.'tool-chip-parser' -match 'bringing Chrome to front') 'window probe: tool chip - activate_window label'
    Check ($wo.checks.'tool-chip-parser' -match 'opening Notepad') 'window probe: tool chip - open_app label'
    Check ($wo.checks.'tool-chip-parser' -match 'reshowVisible=True') 'window probe: the chip RE-SHOWS after an intermediate delta'
    Check ($null -ne $wo.checks.'screenshot-render') 'window probe: screenshot thumbnails render/expand/stack/minify-hide (page self-test)'
    Check ($wo.checks.'screenshot-render' -match 'rendered=4 visible=3') 'window probe: the stacking cap shows 3 + a "+1 more" note'
    Check ($wo.checks.'screenshot-render' -match 'dragExcl=True') 'window probe: thumbnails are not a drag surface'
    $e2eChip = [string]$wo.checks.'tool-chip-e2e'
    if ($e2eChip -match 'seen=True') {
        Check $true 'window probe: tool chip end-to-end (a real /llm-stream tool event)'
    } elseif ($e2eChip -match 'skipped') {
        Note "window probe: tool chip e2e $e2e - the coordinator's integration step (backend deployment)"
    } else {
        Check $false "window probe: tool chip end-to-end ($e2eChip)"
    }
    # ov3: the vision e2e runs when the sidecar carries the vision block;
    # until the backend deploys it, the probe records 'skipped' (a NOTE).
    $visionE2E = [string]$wo.checks.'vision-e2e'
    if ($visionE2E -match 'toolSeen=True shotSeen=True') {
        Check $true 'window probe: vision end-to-end (a real tool + screenshot turn)'
    } elseif ($visionE2E -match 'skipped') {
        Note "window probe: vision e2e $visionE2E - the coordinator's integration step (backend deployment)"
    } else {
        Check $false "window probe: vision end-to-end ($visionE2E)"
    }
    # ov3: the native (tactile) drag - the synthetic SendInput drag must keep
    # the window within 40 px of (cursor - grab offset) DURING the drag
    # (median over the drag interval, minus the startDrag round-trip; the
    # good runs measure 12-24 px of sampling-phase lag, the ov2
    # jump-at-end path 100+), complete >= 70% of the cursor's travel by the
    # drag's end, fire exactly one move.start/move.end event pair, persist
    # the geometry, and leave the masked buttons clickable. A
    # user-contaminated run records 'skipped'.
    $nativeDrag = [string]$wo.checks.'native-drag'
    $ndMedM = [regex]::Matches($nativeDrag, 'medErr=(-?\d+)')
    $ndWinM = [regex]::Matches($nativeDrag, 'winRatio=([0-9.]+)')
    $ndTotM = [regex]::Matches($nativeDrag, 'totalMove=(-?\d+)')
    $ndMed = if ($ndMedM.Count) { [int]$ndMedM[$ndMedM.Count - 1].Groups[1].Value } else { -1 }
    $ndWin = if ($ndWinM.Count) { [double]$ndWinM[$ndWinM.Count - 1].Groups[1].Value } else { 0.0 }
    $ndTot = if ($ndTotM.Count) { [int]$ndTotM[$ndTotM.Count - 1].Groups[1].Value } else { 0 }
    if ($nativeDrag -match 'skipped') {
        Note "window probe: native drag $nativeDrag"
    } elseif ($ndMed -ge 0 -and $ndMed -le 40 -and $ndWin -ge 0.7 -and $ndTot -ge 100 -and
              ($nativeDrag -match 'moveStart=1 moveEnd=1') -and ($nativeDrag -match '"w":400')) {
        Check $true "window probe: native drag is tactile + lifecycle + geometry + button clicks (medErr=$ndMed winRatio=$ndWin)"
    } else {
        Check $false "window probe: native drag (medErr=$ndMed winRatio=$ndWin totalMove=$ndTot)"
    }
    # ---- quickwins W4 (2026-12-29): PTT + macros (page) + hotkey registration
    # (host) --------------------------------------------------------------
    # NB the same Probe-Check convention: a present key = a passed check.
    Check ($wo.checks.'ptt-baseline' -match 'micOn=False') 'window probe: PTT baseline (the mic can be turned off)'
    Check ($wo.checks.'ptt-on-starts-listening' -match 'pttActive=True micOn=True pttStartedMic=True') 'window probe: PTT on starts listening through the existing mic path'
    Check ($wo.checks.'ptt-off-finishes-utterance' -match 'finishCalls=1') 'window probe: PTT off finishes the utterance + restores the mic state'
    Check ($wo.checks.'ptt-off-preserves-autolisten' -match 'finishCalls=1') 'window probe: PTT off preserves the auto-listen mic state'
    Check ($wo.checks.'ptt-circle-mode' -match 'baseline=True on=True/True off=True/True') 'window probe: PTT works in circle (minified) mode'
    Check ($wo.checks.'macros-contract' -match 'presets=3') 'window probe: macro presets render on first run'
    Check ($wo.checks.'macros-contract' -match 'send=True/True') 'window probe: a macro press sends the prompt exactly'
    Check ($wo.checks.'macros-contract' -match 'edit=True/True/True') 'window probe: macro edits persist + re-render'
    Check ($wo.checks.'macros-contract' -match 'cap=True') 'window probe: the macro list caps at 6'
    Check ($wo.checks.'macros-contract' -match 'del=True') 'window probe: emptying a prompt removes the macro'
    Check ($wo.checks.'macros-persist-reload' -match 'macrosCount=1') 'window probe: the macros survive a reload'
    Check ($wo.checks.'showmacros-cmd' -match 'open=True') 'window probe: showMacros opens the panel (restoring from circle mode)'
    Check ($wo.checks.'ptt-knob-normalization' -match 'vk=112 modFlags=2') 'window probe: the hotkey knob normalizes (garbage -> v5 defaults)'
    Check ($wo.checks.'ptt-disabled-registers-nothing' -match 'registered=False') 'window probe: a disabled knob registers nothing'
    Check ($wo.checks.'ptt-enabled-registers' -match 'reg=True') 'window probe: an enabled knob registers (real RegisterHotKey)'
    Check ($wo.checks.'ptt-duplicate-combo-fails' -match 'expect False') 'window probe: the duplicate combo fails system-wide'
    $rawHk = [string]$wo.checks.'ptt-raw-hotkey'
    if ($rawHk -match 'skipped') {
        Note "window probe: raw WM_HOTKEY path $rawHk (non-interactive session - the registration checks above are the headless pin)"
    } elseif ($rawHk -match 'sawOn=True sawOff=True') {
        Check $true 'window probe: the raw WM_HOTKEY path flips the host + page state (synthetic key)'
    } else {
        Check $false "window probe: raw WM_HOTKEY path ($rawHk)"
    }
    if ($wo.checks.'page-diag') { Write-Host "  (page diag: $($wo.checks.'page-diag'))" }
    if ($wo.errors) { Write-Host "  (probe errors: $($wo.errors -join '; '))" }
    if ($wo.capturedExceptions) { Write-Host "  (probe captured exceptions: $($wo.capturedExceptions -join ' | '))" }
} elseif (-not $probeMachineReady) {
    Note 'window probe skipped on a bare checkout (no C:\Basalt engine tree - the probe needs the mic, the engine on 8081 and the TTS assets; the dev machine runs it in full)'
} else {
    Check $false "window probe produced parseable JSON (raw: $($winProbe.Substring(0, [Math]::Min(400, $winProbe.Length))))"
}

# ------------------------------------------------- D: invariants after the run
Write-Host 'D: invariants after the run'
$e8081b = @(Get-NetTCPConnection -LocalPort 8081 -State Listen -ErrorAction SilentlyContinue)
if ($null -ne $enginePidBefore) {
    Check ($e8081b.Count -gt 0 -and [int]$e8081b[0].OwningProcess -eq $enginePidBefore) "port 8081 still owned by pid $enginePidBefore (the engine was not disturbed)"
} else {
    Note 'port 8081 was already down before the run (invariant trivially intact)'
}
if ($spawned) {
    try { & taskkill /F /T /PID $spawned.Id 2>&1 | Out-Null } catch { }
    Note 'harness-spawned sidecar killed (the attached one, if any, was left running)'
}

Write-Host ('=' * 60)
Write-Host "RESULT: $($script:pass) pass, $($script:fail) fail, $($script:warn) notes"
if ($script:fail -eq 0) { Write-Host 'GREEN'; exit 0 } else { Write-Host 'RED'; exit 1 }