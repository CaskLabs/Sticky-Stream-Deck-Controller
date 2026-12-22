# reTerminal Sticky — Stream Deck Host (macOS App)

Native macOS companion application for the **Seeed Studio reTerminal Sticky** (ESP32-S3) 15-button E-Paper Stream Deck, built with SwiftUI, AppKit, IOKit, and CoreGraphics with **zero third-party dependencies**.

## Features

- **Native Dark Seeed Studio UI**: 3×5 interactive button grid, Button Inspector with per-key draft preservation, and live Activity Console.
- **Verified USB Serial CDC (115200 baud, 8N1)**: Discovers `/dev/cu.usbmodem*` ports via IOKit + POSIX `termios` (prioritizing Seeed Studio `0x2886` & Espressif `0x303A` USB CDC devices) and verifies the reTerminal Sticky firmware via its `HELP` command before enabling button actions.
- **4 Native macOS Action Types**:
  - **Launch Application**: Launch `.app` bundles, executables, scripts, or macOS app names with optional arguments (working directory applies to executables and shell commands).
  - **Open Website URL**: Opens `https://`, `http://`, and custom schemes such as `mailto:`, `tel:`, or `obsidian://`.
  - **Media Control**: Volume Up, Volume Down, Mute Toggle (via native macOS volume control), plus Play/Pause, Next Track, and Previous Track (via system media key events).
  - **Run Shell Command**: Runs commands silently via `/bin/zsh -lc` with validated working directory and deadlock-free error logging.
- **800×480 E-Paper Image Manager**:
  - Loads the factory `StreamDeck_Bitmap.h` firmware artwork by default so the preview matches your flashed device pixel-for-pixel.
  - Import any PNG/JPEG/BMP/HEIC image with Floyd-Steinberg 1-bit monochrome dithering and an optional 15-button hitbox overlay.
  - Stream all 48,000 bytes directly to the reTerminal Sticky over USB (`UPLOAD_BITMAP` handshake with `READY_FOR_BITMAP` / `BITMAP_UPLOAD_SUCCESS` verification).
  - Export `StreamDeck_Bitmap.h` for permanent Arduino flashing or export processed 800×480 PNGs.
- **Hardware Controls**: One-click Full Refresh (`REFRESH`), Fast Partial Refresh (`FAST_REFRESH`), and Buzzer Test (`BEEP`).
- **Menu Bar Mode**: Optional background menu bar icon so buttons keep working after closing the main window.

## Requirements

- **macOS 13.0 (Ventura)** or later (Apple Silicon & Intel)
- **Swift 5.9 or newer** via **Xcode 15+** or **Xcode Command Line Tools** (`xcode-select --install`)

## Build & Run

### Option 1: Build Packaged `.app` Bundle (Recommended)

```bash
cd macos_app
./build.sh
open ReTerminalStreamDeck.app
```

You can drag `ReTerminalStreamDeck.app` into `/Applications` once built.

### Option 2: Run Directly with SwiftPM

```bash
cd macos_app
swift run
```

### Run Unit Tests

```bash
cd macos_app
swift test
```

## Notes for macOS

- **Serial Port & Firmware Verification**: The ESP32-S3 USB CDC device appears under `/dev/cu.usbmodem*`. Keep the port selector on `AUTO` or pick your port manually. Before triggering any actions, the app sends `HELP` and confirms the reTerminal Sticky Stream Deck firmware banner so unrelated serial adapters cannot trigger commands.
- **Live E-Paper Uploads vs. `REFRESH`**: In the current Arduino firmware (`arduino_firmware/reterminal_sticky_arduino.ino`), `UPLOAD_BITMAP` updates the E-Paper RAM buffer live, while `REFRESH`, `FAST_REFRESH`, or a hardware reboot redraws the flash-compiled `StreamDeck_Bitmap.h`. To make custom artwork permanent across refreshes and reboots, click **Save StreamDeck_Bitmap.h** and reflash the firmware.
- **Media Playback Keys**: Volume Up, Volume Down, and Mute work immediately. For **Play/Pause**, **Next Track**, and **Previous Track**, grant Accessibility permission under **System Settings → Privacy & Security → Accessibility** (the inspector includes a direct prompt button).
- **Configuration Storage & Import**: Settings and custom E-Paper previews are saved in `~/Library/Application Support/ReTerminalStreamDeck/`. You can import an existing `streamdeck_config.json` (including from Windows) via **Import Config...** in the Activity Console bar.
