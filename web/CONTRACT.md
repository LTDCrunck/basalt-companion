# Dashboard data contract (host <-> web)

The WebView2 dashboard (`web\index.html`) is a self-contained HTML file (inline CSS/JS,
no external resources). The PowerShell host (`modules\dashboard-wv2.ps1`) maps this
folder to virtual host `app.basalt.local` and navigates to
`https://app.basalt.local/index.html`.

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
  "opInfo": { "kind": "handoff | restart | stop", "direction": "ToStrata", "lastLine": "...", "phase": "strata engine load", "sinceAgo": "3m" },
  "rates": { "decode": 239.8, "prefill": 450.2, "acc": 66.5, "hit": 93.4, "expertHit": 93.4 },
  "mem":   { "ramUsed": 41.0, "ramTotal": 63.8, "vramUsed": 14.2, "vramTotal": 15.9, "gpuPct": 0 },
  "thermal": { "gpuTempC": 67.0, "gpuPowerW": 210.5 },
  "act":   { "requests": 2774, "serving": 4, "queued": 0, "inFlight": 0, "lastRequestAgo": "4m ago" },
  "counts": { "gapToday": 284, "ramToday": 0 },
  "kv":     { "backend": "basalt", "modelLabel": "Qwen4-35B-A3B abliterated (NVFP4, uncensored)", "kv": "int8", "ctx": "1048576", "resident": "auto" },
  "gateway": {
    "verdict": "working | degraded | down | off",
    "detail": "caddy up, tailscale up, token ok, bind 100.69.92.43:8443",
    "caddyUp": true, "scopeOk": true, "tokenOk": true, "tailscaleUp": true,
    "ipDrift": false, "backendOk": true, "ip": "100.69.92.43", "port": 8443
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
- `gateway` (Wave A, 2026-12-14): the COMPOSITE remote-access verdict, projected by
  `status.ps1` from the worker's slow-cadence probe (`modules\gateway.ps1`
  `Get-GatewayStatus`). `verdict` = working (all up) / degraded (path up but token,
  scope, IP-drift or backend off) / down (caddy or tailscale down) / off (Wave B S4:
  caddy stopped deliberately). The boolean components (`caddyUp`, `scopeOk`, `tokenOk`,
  `tailscaleUp`, `ipDrift`, `backendOk`) may each be null when the probe could not
  determine them - render `?`, never assume. `detail` is the worker's human-readable
  one-liner (carries NO token value - fingerprint/length only). `ip`/`port` are the
  Caddyfile's bind address. **`gateway` is null until the first probe** (the companion
  starts before it; also null if the gateway module is absent) - the page must render
  the PENDING state and never throw.
- `seq` monotonically increases; `ts` is host wall time.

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
- 6 charts in 2 columns: decode (auto max), prefill (auto max), acceptance % (max 100),
  cache hit % (max 100, titled "expert cache hit" in strata mode), RAM GiB
  (max from samples `ramTotal`), VRAM GiB (max from samples `vramTotal`).
  Smooth curves (Catmull-Rom or monotone cubic), vertical gradient fill ~22%->2% alpha,
  gridlines at 25/50/75%, current-value chip in the panel corner, hover crosshair with
  time+value callout, window = last 60 min, "-60m".."now" labels.
- Timeline: TODAY (00:00..now) hourly density bins for gap events (red #f45252) and a
  second row for RAM events (darkred #be262a); hover a bin -> "N gaps, first/last HH:MM".
  Header shows "decode-gap warnings today: N   RAM alerts today: M" + legend.
- Daily row: up to 7 days of `daily[]` as small sparkline-ish bars (gaps) with date labels.
- `op != null`: header switches to the op banner (like the classic head's handoff branch).
- Page must degrade gracefully when `window.chrome` is absent: with `?mock=1` generate a
  realistic synthetic feed (same shapes as above, ~90 synthetic gap events with two
  bursts) so the page can be screenshotted from a plain browser or Edge headless.

## Hard rules

- No external resources (no CDN, no fonts download). Everything inline in `index.html`.
- No eval, no remote code. The page never fetches anything.
- Keep the page under ~60 KB. It renders offline.
