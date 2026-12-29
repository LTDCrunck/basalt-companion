# Dashboard data contract (host <-> web)

The WebView2 dashboard (`web\index.html` + `web\dashboard.js` - the page script,
extracted from the inline block by audit P8c, 2026-12-29) is self-contained in
its folder (inline CSS + the adjacent script, no external resources). The
PowerShell host (`modules\dashboard-wv2.ps1`) maps this
folder to virtual host `app.basalt.local` and navigates to
`https://app.basalt.local/index.html` (the folder mapping serves dashboard.js).

## Host -> page (state)

The host sends a JSON message via `CoreWebView2.PostWebMessageAsJson`. In the page:

```js
window.chrome.webview.addEventListener('message', e => { const s = e.data; ... });
```

Message shape (missing/`null` numeric fields must render as `-`, never 0):

```json
{
  "type": "state",
  "seq": 42,
  "ts": "2026-12-13 01:10:00",
  "health": "green | yellow | red",
  "healthWhy": "engine gaps: 12 in last 10 min (last 118.4 ms, cause cpu_offload)",
  "mode": "basalt | strata",
  "backend": "Basalt | Strata",
  "engine": "0.7.3",
  "model": "Qwen4-35B-A3B",
  "loaded": true,
  "loading": false,
  "op": null,
  "opInfo": { "kind": "handoff | restart | stop", "direction": "ToStrata", "lastLine": "...", "phase": "strata engine load", "sinceAgo": "3m",
              "remoteSplit": { "total": 1, "remote": null, "remoteToday": 36 } },
  "rates": { "decode": 239.8, "prefill": 450.2, "acc": 66.5, "hit": 93.4, "expertHit": 93.4 },
  "mem":   { "ramUsed": 41.0, "ramTotal": 63.8, "vramUsed": 14.2, "vramTotal": 15.9, "gpuPct": 0 },
  "thermal": { "gpuTempC": 67.0, "gpuPowerW": 210.5 },
  "act":   { "requests": 2774, "serving": 4, "queued": 0, "inFlight": 0, "lastRequestAgo": "4m ago" },
  "counts": { "gapToday": 284, "ramToday": 0 },
  "kv":     { "backend": "basalt", "modelLabel": "Qwen4-35B-A3B abliterated (NVFP4, uncensored)", "kv": "int8", "ctx": "1048576", "resident": "auto" },
  "gateway": {
    "verdict": "working | degraded | down | off",
    "detail": "caddy up, tailscale up, token ok, bind 100.x.y.z:8443",
    "caddyUp": true, "scopeOk": true, "tokenOk": true, "tailscaleUp": true,
    "ipDrift": false, "backendOk": true, "ip": "100.x.y.z", "port": 8443
  },
  "remoteWanted": true,
  "gatewayAccess": { "remoteToday": 36, "localToday": 128, "unauth401": 2, "lastRemoteAgo": "12m ago", "remoteInFlight": null },
  "gatewayPeers": [ { "dnsName": "peer-01.example.ts.net.", "online": true, "lastSeen": null } ],
  "gatewayAlert": null,
  "cost": {
    "models": [ { "id": "claude-opus-5.5", "provider": "Anthropic", "name": "Claude Opus 5.5",
                 "benchmark": "SWE-bench Verified leader (~96%)", "source": "swebench.com", "asOf": "2026-12",
                 "inUsd": 4.0, "outUsd": 20.0 } ],
    "selectedModel": { "id": "claude-opus-5.5", "provider": "Anthropic", "name": "Claude Opus 5.5",
                       "benchmark": "...", "source": "...", "asOf": "2026-12", "inUsd": 4.0, "outUsd": 20.0 },
    "settings": { "selectedModel": "claude-opus-5.5", "kwhRateEur": 0.34, "fxUsdEur": 0.85,
                  "dailyTokensM": 20.0, "mixInShare": 0.85 },
    "cloudDailyUsd": 128.0, "cloudDailyEur": 108.8,
    "energyTodayWh": 812.18, "energyTodayEur": 0.2761,
    "avgGpuW": 73.5, "coveredHours": 11.05, "powerSamples": 3978, "currentGpuW": 214.7,
    "proj24Wh": 1764.0, "localDailyEur": 0.5998,
    "savedDailyEur": 108.2002, "savedMonthlyEur": 3289.29
  },
  "samples": [
    { "ts": 1765584600, "decode": 240.3, "prefill": 450.2, "acc": 66.5, "hit": 93.4,
      "ram": 41.0, "ramTotal": 63.8, "vram": 14.2, "vramTotal": 15.9, "gpu": 0 }
  ],
  "gapEvents": [1765584000, 1765584012],
  "ramEvents": [],
  "daily": [ { "date": "2026-12-12", "gaps": 394, "ram": 0 } ]
}
```

- `samples`: full in-memory window (newest last, <=400 entries, 10 s idle cadence).
  `ts` is unix epoch seconds (local timezone machine). Nulls = unavailable at sample time.
  Samples carry `gpuTempC`/`gpuPowerW` since M10 (2026-12-13, null on GPU-less hosts).
- `thermal`: GPU temperature (C) + power draw (W) from the worker's nvidia-smi probe
  (M10); absent/null when the host has no GPU. The page appends "GPU 67 C / 210 W" to
  the meta line when present.
- `gapEvents` / `ramEvents`: unix epoch seconds of today's engine gap / RAM-warning
  events (gap threshold is 50 ms decode stall; RAM = low/critical/conversation dropped).
- `daily`: newest-first daily aggregates from `analytics\basalt-samples-YYYYMMDD.csv`
  (max of `gap_today` / `ram_today` per file). May be absent/empty on a fresh machine.
  Since 2026-12-16 each row also carries the per-day cost inputs: `energyWh` (that
  day's gpu_power_w integration, gaps > 300 s not attributed) and `tokOutM` (estimated
  completion tokens: SUM decode_tPS x interval while the decode cell is present, same
  300 s cap). The host then composes the money via `modules\cost.ps1`
  Get-DailyCostRows and pushes the ENRICHED rows: `localEur` (energy x the kWh tariff),
  `cloudEur` (that day's estimated total volume = tokOutM / (1 - mixInShare) at the
  selected model's per-1M rates x fx) and `savedEur` (cloud - local; NEGATIVE on idle
  days). The daily cells render "spend EUR X" + a green/red "save EUR Y" line; the
  cloud equivalent rides the cell tooltip. Null fields render `-`, never 0.
- `gateway` (Wave A, 2026-12-14): the COMPOSITE remote-access verdict, projected by
  `status.ps1` from the worker's slow-cadence probe (`modules\gateway.ps1`
  `Get-GatewayStatus`). `verdict` = working (all up) / degraded (path up but token,
  scope, IP-drift or backend off) / down (caddy or tailscale down) / off (Wave B S4:
  caddy stopped deliberately). The boolean components (`caddyUp`, `scopeOk`, `tokenOk`,
  `tailscaleUp`, `ipDrift`, `backendOk`) may each be null when the probe could not
  determine them - render `?`, never assume. `detail` is the worker's human-readable
  one-liner (carries NO token value - fingerprint/length only). `ip`/`port` are the
  Caddyfile's bind address - since 2026-12-29 the production Caddyfile pins the PORT
  but binds the IP through `{$BASALT_TAILNET_IP}` (injected by autostart.vbs at every
  start), so `ip` may be null while the gateway is healthy: render `liveIp` (the
  machine's tailscale IP, in the same object) instead, never blank. **`gateway` is
  null until the first probe** (the companion
  starts before it; also null if the gateway module is absent) - the page must render
  the PENDING state and never throw.
- `remoteWanted` (Wave B S4): ALWAYS a bool - the companion-side intent flag
  (`$script:GatewayWanted`; gateway.ps1 initialises it `$true`, the tray/web toggle
  flips it, and a marker file outside the repo survives a companion restart). It is
  independent of `gateway`: wanted=false while the verdict still reads `down` (e.g.
  tailscale also down) is a legitimate combination. The page's toggle button label
  mirrors it ("Remote access: off" when wanted, "on" when not).
- `gatewayAccess` (Wave B S1, projected by `status.ps1` from the worker's snapshot):
  today's remote-access analytics from the gateway access.log - `remoteToday` (today's
  gateway requests with a non-loopback remote_ip), `localToday` (today's engine-side
  requests NOT via the gateway, best-effort), `unauth401` (today's 401 responses -
  token-mismatch / probe signal), `lastRemoteAgo` (human "Xm ago" of the newest remote
  request, null if none) and `remoteInFlight` (S6: the remote share of the engine's
  in_flight when derivable - NULL when the engine cannot distinguish remote vs local
  in-flight, which is the documented fallback case). **Null until the first probe**;
  individual fields may individually be null - render `-`, never 0.
- `gatewayPeers` (Wave B S2, projected by `status.ps1`): the tailnet peer list -
  array of `{ dnsName, online, lastSeen }` (dnsName may carry the trailing dot;
  lastSeen may be null/"never"). **Null when the peer probe fails or has not run**;
  an empty array means "no peers reported". Render `-`/`pending`, never throw.
- `gatewayAlert` (Wave B S5, projected by `status.ps1`): ONE message string when the
  gateway/tailnet verdict has been down/degraded sustained past 5 min (an INDEPENDENT
  episode latch - NOT M3's health engine; no op-suppression), null when the verdict
  recovers. The page shows it as an amber "ALERT: ..." line in the REMOTE ACCESS panel
  while it is set. (The toast side lives in timers.ps1 - one toast per episode.)
- `opInfo.remoteSplit` (Wave B S6, handoff only): `{ total, remote, remoteToday }` -
  the in-flight split during a handoff. `remote` is null when the engine cannot
  distinguish remote vs local in-flight; the page then renders the TOTAL plus the
  remoteToday context ("in flight 1 (remote today 36)"). Absent until the gateway
  probe has run.
- `cost` (2026-12-16): the cloud-vs-local comparison block, composed host-side by
  `modules\cost.ps1` (pure functions) from state.json's `costCompare` knobs + the
  worker's `costPower` projection (today's GPU-energy integration from the analytics
  CSV). `models` = the FULL curated table (the page's selector options, ordered by
  benchmark standing); `selectedModel` = the row the comparison runs against;
  `settings` echoes the normalized knobs (incl. the `mixInShare` input/output mix
  assumption - agentic coding is input-heavy). The money: `cloudDailyUsd/Eur` = the
  assumed `dailyTokensM` volume at the model's per-1M rates (USD x `fxUsdEur`);
  `energyTodayWh/Eur` + `avgGpuW` + `coveredHours` + `powerSamples` = TODAY's
  measured GPU energy (previous-rectangle integration, gaps > 300 s not attributed);
  `currentGpuW` = the live nvidia-smi wattage (same source as `thermal.gpuPowerW`);
  `proj24Wh` + `localDailyEur` = the 24 h projection at today's average; `savedDailyEur`
  = cloud - local per day, `savedMonthlyEur` = x 30.4 (NEGATIVE = the hosted API is
  cheaper at these assumptions - render it as such). **`cost` is null until the
  first successful composition** (companion start); the local fields are individually
  null until the worker's first ~60 s cycle (the cloud side still computes) - render
  `-`/pending, never throw. The page never fetches: the table is a curated snapshot
  (as-of dates per row; refresh = edit `modules\cost.ps1`).
- `seq` monotonically increases; `ts` is host wall time.

### The digest message (quickwins W3 #26, 2026-12-28)

The daily digest does NOT ride the state message (`Get-Wv2State` enumerates the
state fields explicitly). The worker composes YESTERDAY's digest once per day -
the first slow-cadence tick after 00:30 local, latched by the marker file
`analytics\digest-<yyyyMMdd>.sent` (keyed by the target day; its content IS the
composed digest JSON, so a worker respawn/companion restart restores it instead
of recomposing). `modules\timers.ps1` (`Push-Wv2Digest`) then posts it as its
OWN message type, right after each state push - deliberately edge-free (the page
is stateless and can reload under a live window; the digest re-arrives with the
next tick instead of being lost until the next composition):

```json
{ "type": "digest", "digest": null }
```

```json
{ "type": "digest", "digest": {
    "date": "2026-12-27", "composedAt": "2026-12-28 00:30:12",
    "uptimePct": 96.4, "gaps": 394, "decodeAvg": 241.3, "prefillAvg": 452.8,
    "tokOutM": 1.42, "energyWh": 880.4, "energyEur": 0.2993,
    "cloudEur": 54.4, "savedEur": 54.1007,
    "alerts": 1, "gates": 2, "bursts": 1,
    "engineUpdate": { "installed": "0.11.0", "latest": "0.12.0", "available": true },
    "savedLine": "Yesterday: saved EUR 54.1, 394 gaps, 1 alert, 2 gate holds, 1 burst"
} }
```

- The page mirrors `digest` into `window.__digest` and renders ONE summary line
  under the daily row (`#dlDigest`): null fields render `-`, never throw.
  **`digest` is null until the first composition** (the null-until-first-probe
  contract - same as `gateway`/`cost`): the page renders the PENDING line
  ("digest pending - the worker composes it once daily after 00:30").
- Field semantics: `uptimePct` = the target day's SAMPLED SPAN over 86400 s
  (the companion's own sampling coverage; 0.1 resolution, capped at 100);
  `gaps`/`decodeAvg`/`prefillAvg`/`tokOutM`/`energyWh` = the Get-DailyAgg
  aggregates (the daily CSV); `energyEur`/`cloudEur`/`savedEur` = the per-day
  money via `modules\cost.ps1` Get-DailyCostRows (the selected hosted model;
  saved is NEGATIVE on idle days - render it as such); `alerts`/`gates`/`bursts`
  = yesterday's `alert.fire`/`gate.hold`/`health.burst` event counts from the
  events.jsonl tail; `engineUpdate` = the state.json engine block (`available`
  = a different `latest` present). A day without data leaves every data field
  null (the counts stay honest zeros).
- The worker's delivery side (not the page): the `digest.daily` event (M5
  events.jsonl, carrying the same numbers + the one-liner) and an ntfy POST on
  the M3 topic when set (the quiet-hours decision applies: the ntfy/event keep
  firing even while the local toast is held). The UI toast
  (status.ps1) fires ONCE per digest date, quiet-hours held (the W1
  gateway-transition pattern).

## Page -> host (commands)

```js
window.chrome.webview.postMessage({ type: 'cmd', cmd: 'openWeb' });
```

| cmd            | host action                                  |
|----------------|----------------------------------------------|
| `openWeb`      | open http://127.0.0.1:8081/ in the browser   |
| `openAnalytics`| open the analytics folder                    |
| `openEngineLog`| open the active engine log in notepad        |
| `openRunLog`   | open today's launcher run-log in notepad     |
| `refresh`      | host pushes a fresh state message immediately|
| `restartGateway`| run the gateway restart recipe (Wave A G4): `caddy validate` -> kill caddy -> `wscript.exe gateway\autostart.vbs` -> the repo's `scripts\verify.ps1`, in a HIDDEN runner (the STA thread never blocks; validate+verify take a few seconds). One correlation GUID through events.jsonl (`gateway.restart` -> `gateway.restart.result`/`.stuck`); the host toasts the outcome. If validate fails the runner does NOT kill caddy. |
| `toggleRemote` | Wave B S4: flip `$script:GatewayWanted` (the same tray toggle - `Set-GatewayWanted` in tray.ps1). OFF kills caddy (the probe then reports the first-class `off` verdict); ON starts caddy via `gateway\autostart.vbs` (the only supported start path - it injects `BASALT_GATEWAY_TOKEN`). The intent also rides the worker's Ctl dictionary + a marker file outside the repo, so it survives worker respawns and companion restarts. Event: `gateway.remote` (wanted + trigger). |
| `toggleSuspend` | 2026-12-29: flip the suspend state (the same op as the tray Server-group item - `Start-Suspend`/`Resume-Suspend` in `modules\suspend.ps1`). Suspend records what is running (state.json `suspend`, schema v6: mode, engine/voice/overlay presence, the intentional-stop marker state), sets the intentional-stop marker (the alert suppression), stops the voice sidecar + the engine (launcher first, then the tree - or the Strata roots), reclaims their RAM/VRAM and reports the reclaim in a toast + the `server.suspend` event. Resume clears the block, restores the recorded backend through the normal start path and the recorded voice/overlay presence the way it was (`server.resume` event). The op blocks while another op runs (except the suspend's own `stop` tail). |
| `setCloudModel` | 2026-12-16: `{ model: "<id>" }` - the cost panel's model selector. The id must exist in the `modules\cost.ps1` table (an unknown id is ignored); writes state.json `costCompare.selectedModel`, logs one `cost.changed` event, pushes fresh state. |
| `setCost` | 2026-12-16: `{ kwhRateEur?, fxUsdEur?, dailyTokensM? }` (any subset) - the cost panel's assumption knobs. Each value is re-validated host-side (kwh 0.01-5, fx 0.01-3, tokens 0.01-5000; out of range = ignored), written to state.json `costCompare`, one `cost.changed` event per change batch, then a push. |

## Visual language (must match the classic dashboard palette)

bg #0d0f16, panel #1f2230, text #e9ecf4, muted #98a0b4, grid #2f3446, border #3a3f54,
hoverBg #2a2e40; series: decode #48e28c, prefill #66a6ff, acceptance #fbbf42,
cache hit #ac93ff, RAM #f77abe, VRAM #2dd4f0; red #f45252, darkred #be262a;
chip HEALTHY bg #1c6c4e/#e0fbef, DEGRADED #926a14/#fef3cd, DOWN #962a30/#fee2e2.
Font: 'Segoe UI Variable Text', 'Segoe UI Variable', 'Segoe UI' fallback.

## Layout expectations

- Header: title "Basalt <engine> - <model> - loaded/not loaded" (+ Strata variant),
  status chip top-right with `healthWhy` as tooltip/subline, two meta lines
  (rates+mem line, activity line), a small button row (Web UI / Engine log / Run log /
  Analytics folder) using the cmd channel.
- Remote access panel (Wave A): a slim panel directly under the header - "REMOTE ACCESS"
  label + verdict chip (WORKING green #1c6c4e/#e0fbef, DEGRADED #926a14/#fef3cd, DOWN
  #962a30/#fee2e2, OFF muted #2a2e40/#98a0b4, PENDING muted when `gateway` is null),
  the bind address (ip:port), a "Restart gateway" button (cmd `restartGateway`), and the
  worker's `detail` one-liner as the sub-line. Per-component flags (caddy/tailscale/
  token/scope/ip-drift/backend) render as `?` when null.
- Remote access panel, Wave B additions: a "Remote access: on/off" toggle button (cmd
  `toggleRemote`; the label mirrors `remoteWanted` - it names the ACTION) next to the
  restart button, plus a second sub-line (`#gwStats`) with today's remote-access
  analytics from `gatewayAccess` ("today: remote N - local N - unauth 401s N - last
  remote Xm ago", `-` per null field, "analytics pending" while null) and the tailnet
  peer line from `gatewayPeers` ("peers: peer-01 online" - dnsName shortened to its
  first label; `-`/`none`/`pending` per null/empty). While `gatewayAlert` is set the
  line turns amber (#fbbf42) and prefixes "ALERT: <message>   |   ".
- Memory panel (2026-12-29, `#suspendPanel`): directly under the header, above
  the remote access panel - "MEMORY" label + a chip (ACTIVE green #1c6c4e/#e0fbef
  / SUSPENDED amber #926a14/#fef3cd) + ONE toggle button (cmd `toggleSuspend`;
  the label names the ACTION: "Suspend memory" while active, "Resume - restore
  last state" while suspended) + a sub-line. While active the sub-line shows
  the current RAM usage; while suspended it shows the recorded content ("the
  engine was running - the voice sidecar was running"), the suspend time, the
  reclaimed GiB and "resume restores the last state". The `suspend` state field
  is ALWAYS a normalized hashtable (state.json's suspend block via
  `Get-SuspendInfo`, schema v6) - the page's null guard renders the pending
  state and never throws.
- Cloud-vs-local cost panel (2026-12-16, `#costPanel`): directly under the remote
  access panel - "CLOUD VS LOCAL - COST" label + the model `<select>` (options from
  `cost.models`, "Provider - Name ($in / $out per 1M)"; cmd `setCloudModel` on change)
  + the selected model's benchmark/source citation sub-line + three cells (cloud
  equivalent /day, local GPU energy /day, saved /day - green when positive, red when
  negative) with assumption sub-lines + the three editable input knobs (tok/day M,
  EUR/kWh, USD->EUR; cmd `setCost` per field on change; never overwrite while focused)
  + a muted source note. While `cost` is null the panel renders its pending state and
  never throws.
- `op != null` (Wave B S6): the op banner's second line appends the in-flight split
  from `opInfo.remoteSplit` when present - "in flight N (remote M)" when the engine's
  split is derivable, else "in flight N (remote today R)"; absent line when the field
  is absent (before the first gateway probe).
- 6 charts in 2 columns: decode (auto max), prefill (auto max), acceptance % (max 100),
  cache hit % (max 100, titled "expert cache hit" in strata mode), RAM GiB
  (max from samples `ramTotal`), VRAM GiB (max from samples `vramTotal`).
  Smooth curves (Catmull-Rom or monotone cubic), vertical gradient fill ~22%->2% alpha,
  gridlines at 25/50/75%, current-value chip in the panel corner, hover crosshair with
  time+value callout, window = last 60 min, "-60m".."now" labels.
- Timeline: TODAY (00:00..now) hourly density bins for gap events (red #f45252) and a
  second row for RAM events (darkred #be262a); hover a bin -> "N gaps, first/last HH:MM".
  Header shows "decode-gap warnings today: N   RAM alerts today: M" + legend.
- Daily row: up to 7 days of `daily[]` as small sparkline-ish bars (gaps) with date
  labels; since 2026-12-16 each cell also carries "spend EUR X" (that day's local GPU
  energy cost) + a green/red "save EUR Y" line (saved vs the selected hosted model),
  with the cloud equivalent in the cell tooltip. Since quickwins W3 #26 (2026-12-28)
  the panel carries ONE more line under the row: the daily digest summary from the
  `{type:'digest'}` message (see above) - null fields render `-`, the pending state
  renders the italic pending line, never throw.
- `op != null`: header switches to the op banner (like the classic head's handoff branch).
- Page must degrade gracefully when `window.chrome` is absent: with `?mock=1` generate a
  realistic synthetic feed (same shapes as above, ~90 synthetic gap events with two
  bursts) so the page can be screenshotted from a plain browser or Edge headless.

## Hard rules

- No external resources (no CDN, no fonts download). The page is `index.html` +
  the adjacent `dashboard.js` (audit P8c extracted the inline script block;
  same-folder only, no fetches).
- No eval, no remote code. The page never fetches anything.
- Keep the page under ~60 KB. It renders offline.
