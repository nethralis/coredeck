# CoreDeck

Lightweight Windows 11 + Android companion super-app (100% free & permanent).

## Features (Phases 1–4 Complete)
- **Tab `Deck`:** Remote Power (Lock, Sleep S3, Shutdown, Restart, Timer), Per-App Audio Mixer (`NAudio`) + Headset ↔ Speaker Switcher (`IPolicyConfig` on `[STAThread]`, all 3 roles) + Mic Mute, Custom Shortcut Pad, Low-Latency Touchpad & Keyboard (`SendInput`), and Window Manager (`Alt+Tab` + Multi-Select/Close All with CoreDeck & Explorer whitelist).
- **Tab `ClipDrop`:** Event-driven 2-way Clipboard sync (`AddClipboardFormatListener`), 1-tap PC Screenshot → Phone (GDI, zero dGPU wake), and fast LAN/USB File Transfer (`%USERPROFILE%\Downloads\CoreDeck`).
- **Tab `Monitor`:** On-demand telemetry (CPU, GPU, RAM/VRAM, Battery) that **auto-pauses completely** when no phone is viewing the tab so the GTX 1650 Ti stays in `D3cold`, plus Landscape Dashboard (mini 2nd screen), Process/Download Watcher (+ Auto-Sleep S3), and optional Overheat Alert.
- **Tab `Guard`:** Event-driven `GUARD MODE` (Windows Unlock, USB arrival, Charger unplugged), NAudio Alarm, Quick Lock, and strictly on-demand 1-frame Webcam capture (webcam stays OFF at idle).
- **Phase 5 Bonus (via `Deck` → Media & Layar):**
  - **Phone Webcam (OBS Virtual Camera Bridge):** Stream Android camera over HMAC WebSocket → localhost-only MJPEG/HTML view for OBS Studio Browser Source + OBS Virtual Camera.
  - **2nd Monitor + Touch:** Stream primary or signed Virtual Display (`scripts/install-virtual-display.ps1` with mandatory SHA-256 check) via iGPU/DWM with fullscreen-game auto-pause and multi-monitor `SendInput` touch.

## Quick Start
1. **Firewall (Admin PowerShell, once):**
   ```powershell
   .\scripts\setup-firewall.ps1
   ```
2. **Run Windows Agent:**
   ```powershell
   dotnet run --project .\windows-agent\CoreDeck.Agent.csproj
   ```
3. **Optional USB Cable Bridge (zero Wi-Fi latency):**
   ```powershell
   .\scripts\adb-reverse.ps1
   ```
4. **Run / Build Android App:**
   ```powershell
   cd .\mobile-app
   flutter run
   # or build APK:
   flutter build apk --release
   ```
5. **Pair Phone:** Right-click CoreDeck icon in Windows System Tray → **Pair New Device (QR)** → scan in Android app.
