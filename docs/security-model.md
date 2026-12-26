# CoreDeck Security Model

## Core Principles
1. **No Permissive CORS:** `AllowAnyOrigin()` is never registered. Native Android clients communicate directly via HTTP/WebSocket without wildcard browser origins.
2. **Per-Device Credentials:** Each paired phone receives a unique `clientId` + 256-bit `clientSecret`. Revoking one phone never breaks other paired devices.
3. **One-Time Expiring QR Pairing:** Pairing codes are 256-bit CSPRNG tokens kept strictly in memory with a 120-second TTL and atomically burned on the first successful claim (or expired/regenerated).
4. **Encrypted Credential Storage:**
   - **Windows PC:** Paired clients & secrets are encrypted with Windows DPAPI (`ProtectedData.Protect`, `DataProtectionScope.CurrentUser`) and saved atomically to `%LOCALAPPDATA%\CoreDeck\clients.dpapi`.
   - **Android Phone:** `clientSecret` and host credentials are stored in Android Keystore via `flutter_secure_storage` (never plaintext `SharedPreferences` or SQLite).
5. **No Secret Exposure:** Neither `/api/v1/health`, `/api/v1/clients`, nor any future settings endpoint ever returns `clientSecret` or raw pairing keys.
6. **Anti-Replay HMAC:** Every authenticated HTTP request and WebSocket upgrade carries a timestamp (`±30s` skew limit) and a single-use nonce cached for 60 seconds, verified via constant-time `CryptographicOperations.FixedTimeEquals`.
7. **Zero Keylogger Footprint:** No `SetWindowsHookEx`, no `GetAsyncKeyState`, and no hidden background polling loops. Remote input uses `SendInput` strictly on authenticated user commands.
8. **Single Instance & Clean Networking:** Enforced via named `Mutex` (`Local\CoreDeck.Agent.SingleInstance`), active IPv4 adapter filtering (skipping WSL/Hyper-V/Docker/VMware/VirtualBox), and dedicated port `51820`.
