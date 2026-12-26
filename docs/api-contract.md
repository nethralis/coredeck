# CoreDeck API & WebSocket Contract (v1)

Default Port: `51820`
Transports:
1. **USB Cable (Priority 1):** `http://127.0.0.1:51820` via `adb reverse tcp:51820 tcp:51820` (probe timeout: 400ms)
2. **Wi-Fi / Ethernet LAN (Priority 2):** `http://<active-ipv4>:51820` (probe timeout: 1500ms)
3. **Cloud (Optional Phase 2+):** Supabase Realtime Broadcast / Presence

## Authentication Headers (Required on all protected endpoints & WebSocket upgrade)

Every protected HTTP request and WebSocket upgrade (`/ws/control`) MUST send:
- `X-CoreDeck-Client`: `<clientId>` (issued once during QR pairing)
- `X-CoreDeck-Timestamp`: Unix epoch seconds (UTC), accepted within `±30` seconds
- `X-CoreDeck-Nonce`: Random unique 32-char hex string (single-use within 60s window)
- `X-CoreDeck-Signature`: Lowercase hex `HMAC-SHA256(clientSecretBytes, canonicalString)`

### Canonical String Format
```text
{UPPER_METHOD}\n{PATH_AND_QUERY}\n{TIMESTAMP}\n{NONCE}\n{LOWERCASE_HEX_SHA256_OF_RAW_BODY}
```
- Empty body / GET / WebSocket upgrade uses SHA-256 of empty byte array:
  `e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855`
- WebSocket upgrade uses `METHOD = GET` and `PATH_AND_QUERY = /ws/control`.

## Public Endpoints (No HMAC Required)

### `GET /api/v1/health`
Returns minimal discovery metadata only (never exposes secrets, PINs, or paired clients).
```json
{
  "ok": true,
  "app": "CoreDeck",
  "version": "0.1.0",
  "protocol": 1,
  "host": "LAPTOP-NAME",
  "port": 51820
}
```

### `POST /api/v1/pair/claim`
Claims a single-use, expiring (120s TTL) QR pairing token. Immediately invalidates `pairCode`.

Request:
```json
{
  "pairCode": "<64-char-hex-token>",
  "deviceName": "Pixel / Android",
  "platform": "android"
}
```

Response (`200 OK` — `clientSecret` is returned ONCE and never exposed again):
```json
{
  "clientId": "<uuid-hex>",
  "clientSecret": "<base64-256-bit-key>",
  "host": "LAPTOP-NAME",
  "port": 51820,
  "ips": ["192.168.1.10"]
}
```

## Protected Endpoints (HMAC Required)

- `GET /api/v1/auth/verify` — Verifies token & returns `{ ok, clientId, deviceName, host, serverTime }`.
- `GET /api/v1/clients` — Lists paired devices (`clientId`, `deviceName`, `platform`, `pairedAtUtc`, `lastSeenUtc`). NEVER includes `clientSecret`.
- `DELETE /api/v1/clients/{clientId}` — Revokes a paired device immediately.
- `GET /ws/control` (WebSocket) — Real-time bidirectional control channel (heartbeats, Phase 1B Touchpad/Keyboard events, Phase 2+ ClipDrop/Monitor/Guard).

### Phase 1B — Tab `Deck` Endpoints (All HMAC Protected)
- **Power:**
  - `GET /api/v1/deck/power/status`
  - `POST /api/v1/deck/power/action` — `{ action: "lock" | "sleep" | "shutdown" | "restart" | "cancel", delaySeconds?: int }`
- **Audio Mixer & Output Switcher:**
  - `GET /api/v1/deck/audio` — on-demand master, mic, active output devices, per-app sessions
  - `POST /api/v1/deck/audio/master` — `{ volumePercent?: 0..100, mute?: bool }`
  - `POST /api/v1/deck/audio/mic` — `{ mute?: bool, toggle?: bool }`
  - `POST /api/v1/deck/audio/app` — `{ pid: int, volumePercent?: 0..100, mute?: bool }`
  - `POST /api/v1/deck/audio/output` — `{ deviceId: string }` (switches Console, Multimedia, Communications via `[STAThread]` `IPolicyConfig`)
- **Shortcut Pad & Input (`SendInput`):**
  - `GET /api/v1/deck/shortcuts`
  - `POST /api/v1/deck/shortcuts` — `{ label, icon, actionType: "hotkey" | "url", payload }`
  - `DELETE /api/v1/deck/shortcuts/{id}`
  - `POST /api/v1/deck/shortcuts/{id}/run`
  - `POST /api/v1/deck/input/key` — `{ keys: string[] }`
  - `POST /api/v1/deck/input/text` — `{ text: string }`
- **Window Manager (`Alt+Tab`):**
  - `GET /api/v1/deck/windows` — on-demand active windows + cached 24x24 PNG icons + `isProtected` flag
  - `POST /api/v1/deck/windows/action` — `{ hwnd: int64, action: "focus" | "minimize" | "maximize" | "close" }`
  - `POST /api/v1/deck/windows/close-batch` — `{ hwnds: int64[] }` (polite `WM_CLOSE`, skips protected CoreDeck/Explorer windows)
- **WebSocket `/ws/control` Client Frames:**
  - `{"type":"touchpad_move","dx":int,"dy":int}`
  - `{"type":"touchpad_click","button":"left"|"right"|"middle","double":bool}`
  - `{"type":"touchpad_scroll","dy":int,"dx":int}`
  - `{"type":"keyboard_text","text":"..."}`
  - `{"type":"keyboard_key","keys":["CTRL","C"]}`

### Phase 2 — Tab `ClipDrop` Endpoints (All HMAC Protected)
- **Clipboard Sync (2-Way Event-Driven):**
  - `GET /api/v1/clipdrop/clipboard` — returns current PC clipboard & recent history
  - `POST /api/v1/clipdrop/clipboard` — `{ text: string }` pushes phone clipboard to Windows (deduplicated via SHA-256 to prevent echo loop)
  - Server → Client WS event: `{"type":"clipboard_update","text":"...","hash":"...","source":"pc","updatedAtUtc":"..."}`
- **1-Tap Screenshot:**
  - `GET /api/v1/clipdrop/screenshot?maxWidth=1920&quality=82` — returns JPEG bytes via GDI `CopyFromScreen` (zero dGPU wake)
- **Fast File Transfer (LAN / USB, `%USERPROFILE%\Downloads\CoreDeck`):**
  - `GET /api/v1/clipdrop/files` — lists shared files
  - `POST /api/v1/clipdrop/files/upload?filename=<sanitized>` — raw binary body up to 50 MB (streaming SHA-256 HMAC verified)
  - `GET /api/v1/clipdrop/files/download?name=<sanitized>` — streams file from PC to phone (path-traversal protected)

### Phase 3 — Tab `Monitor` Endpoints (All HMAC Protected, Strict Auto-Pause)
- `GET /api/v1/monitor/status` — returns `{ isPaused, activeLeaseCount, includeGpu, watcher, overheat }`
- `POST /api/v1/monitor/lease` — `{ active: bool, includeGpu?: bool }` (12s renewable lease; auto-releases on tab switch or WS disconnect, closing LibreHardwareMonitor immediately so dGPU stays `D3cold`)
- `GET /api/v1/monitor/snapshot?includeGpu=false` — one-shot telemetry read
- `GET /api/v1/monitor/processes` — top running user processes for Watcher picker
- `POST /api/v1/monitor/watcher` — `{ enabled, pid?, processName?, autoSleep }`
- `POST /api/v1/monitor/overheat` — `{ enabled, thresholdC }` (CPU temp only; never wakes dGPU)
- WS Client frame: `{"type":"monitor_subscribe","active":bool,"includeGpu":bool}`
- WS Server events: `monitor_snapshot`, `watcher_finished`, `overheat_alert`

### Phase 4 — Tab `Guard` Endpoints (All HMAC Protected, Event-Driven)
- `GET /api/v1/guard/status` — returns `{ config, alarmRinging, hasLatestSnapshot, alerts }`
- `POST /api/v1/guard/config` — `{ enabled, alertOnUnlock, alertOnUsbArrival, alertOnChargerUnplug, autoCaptureWebcam }`
- `DELETE /api/v1/guard/alerts` — clears in-memory alert log
- `POST /api/v1/guard/alarm` — `{ active: bool, maxDurationSeconds?: 30 }` (NAudio siren with auto-stop safety cap)
- `POST /api/v1/guard/lock` — quick `LockWorkStation`
- `POST /api/v1/guard/webcam/capture` — on-demand 1-frame JPEG capture (webcam stays OFF at idle and releases immediately)
- `GET /api/v1/guard/webcam/latest` — returns latest captured JPEG snapshot
- WS Server event: `{"type":"guard_alert","alert":{ id, eventType, title, detail, timestampUtc, hasSnapshot }}`

### Phase 5 — Phone Webcam & 2nd Monitor + Touch Endpoints
- **Phone Webcam (OBS Virtual Camera Bridge):**
  - `GET /api/v1/media/webcam/status` (HMAC) — returns streaming status, OBS Virtual Cam availability, and active localhost URLs
  - `POST /api/v1/media/webcam/launch-obs` (HMAC) — launches OBS Studio on PC
  - `GET /ws/webcam/ingest` (HMAC WebSocket) — binary JPEG frames from Android camera → PC; emits `webcam_ready` with ephemeral localhost URL
  - `GET /local/v1/webcam/mjpeg?token=<ephemeral>` & `/local/v1/webcam/view?token=<ephemeral>` — **loopback `127.0.0.1` ONLY + ephemeral session token** for OBS Browser/Media Source
- **2nd Monitor + Touch:**
  - `GET /api/v1/media/displays` (HMAC) — lists connected & virtual displays + fullscreen game status
  - `GET /ws/display/stream?display=1&maxWidth=1280&quality=70&fps=16&autoPauseGame=true` (HMAC WebSocket) — streams binary JPEG frames PC → Phone via `Channel.CreateBounded(1, DropOldest)` with identical-frame skip & fullscreen-game auto-pause, and receives JSON `touch` / `select_display` frames Phone → PC mapped via `MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK`
