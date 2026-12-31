# Qove *(by Qeifry)*

Lightweight Windows 11 + Android companion super-app — **rebranded from CoreDeck to Qove** with a unified **Warm Charcoal Matte** Double-Bezel design system, Dual-Screen Q v21 icon, and 100% free local-first architecture.

## What's New in Qove
- **Full Rebrand (CoreDeck → Qove):** New Dual-Screen Q v21 emblem across Android adaptive/mipmap icons, Windows System Tray `.ico`, Browser Extension, and 3-plane intro parallax.
- **Warm Charcoal Matte Double-Bezel UI:** Solid matte surfaces (`#1C1B1A` / `#262523` / `#2E2D2B`), Champagne Amber (`#D9A773`) accents, muted semantic indicators (`#8FB573` / `#D16969` / `#7FA1C3`), unified switches, plain double-bezel navbar & sub-navbars, and locked 120 FPS performance.
- **2nd Monitor Mode Polish:** Solid matte drawers/popovers, RTSS-matched `NET / VID` latency box, and an ultra-slim 4-button Keyboard Bar (`Copy`, `Paste`, hold-to-repeat `Back`, `Enter`) with landscape anti-sink protection.

## Features
- **Tab `Deck`:** Remote Power (Lock, Sleep S3, Shutdown, Restart, Timer), Per-App Audio Mixer (`NAudio`) + Headset ↔ Speaker Switcher (`IPolicyConfig` on `[STAThread]`, all 3 roles) + Mic Mute, Custom Shortcut Pad, Low-Latency Touchpad & Keyboard (`SendInput`), and Window Manager (`Alt+Tab` + Multi-Select/Close All).
- **Tab `Apps`:** Integrated PC controls for Discord, Refryt, WhatsApp, Helium / Browser Bridge, Task Manager, OBS Studio, and Phone-as-Mic.
- **Tab `Files` (`Drop / Files / Downloads`):** Event-driven 2-way Clipboard sync (`AddClipboardFormatListener`), 1-tap PC Screenshot → Phone (GDI, zero dGPU wake), PC file browser, and fast LAN/USB File Transfer.
- **Tab `Monitor`:** Usage Monitor style telemetry (CPU, GPU, RAM/VRAM, Battery) that **auto-pauses completely** when no phone is viewing the tab so the dGPU stays in `D3cold`, plus Landscape Dashboard, Process/Download Watcher (+ Auto-Sleep S3), and optional Overheat Alert.
- **Tab `Guard`:** Event-driven `GUARD MODE` (Windows Unlock, USB arrival, Charger unplugged), NAudio Alarm, Quick Lock, and strictly on-demand Webcam capture (webcam stays OFF at idle).
- **2nd Monitor + Phone Webcam (via `Deck`):** Stream Android camera over HMAC WebSocket for OBS Studio, or stream primary/Virtual Display via iGPU/DWM with fullscreen-game auto-pause and multi-monitor `SendInput` touch.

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
