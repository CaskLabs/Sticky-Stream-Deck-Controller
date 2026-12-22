# reTerminal Sticky — Stream Deck Host (macOS App)

Native macOS companion application for the **Seeed Studio reTerminal Sticky** (ESP32-S3) 15-button E-Paper Stream Deck, built with SwiftUI, AppKit, IOKit, and CoreGraphics with **zero third-party dependencies**.

## Features

- **Native Dark Seeed Studio UI**: 3×5 interactive button grid, Button Inspector, and live Activity Console.
- **USB Serial CDC (115200 baud, 8N1)**: Automatic discovery of `/dev/cu.usbmodem*` (prioritizing Seeed Studio `0x2886` & Espressif `0x303A` USB CDC ports) via IOKit + POSIX `termios`.
- **4 Native macOS Action Types**:
  - **Launch Application**: Launch `.app` bundles, executables, scripts, or macOS app names with optional arguments and working directory.
  - **Open Website URL**: Opens web URLs or custom URL schemes in your default browser/handler.
  - **Media Control**: Volume Up, Volume Down, Mute Toggle (via native macOS volume control), plus Play/Pause, Next Track, and Previous Track (via system media key events).
  - **Run Shell Command**: Runs commands silently via `/bin/zsh -lc` with optional working directory and error logging.
- **800×480 E-Paper Image Manager**:
  - Load any PNG/JPEG/BMP/HEIC image and convert via Floyd-Steinberg 1-bit monochrome dithering.
  - Optional 15-button hitbox overlay to align custom icons accurately.
  - Stream all 48,000 bytes directly to the reTerminal Sticky over USB (`UPLOAD_BITMAP` handshake).
  - Export `StreamDeck_Bitmap.h` for permanent Arduino flashing or export processed 800×480 PNGs.
- **Hardware Controls**: One-click Full Refresh (`REFRESH`), Fast Partial Refresh (`FAST_REFRESH`), and Buzzer Test (`BEEP`).
- **Menu Bar Mode**: Optional background menu bar icon so buttons keep working after closing the main window.

## Requirements

- **macOS 13.0 (Ventura)** or later (Apple Silicon & Intel)
- **Xcode Command Line Tools** (`xcode-select --install`)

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

- **Serial Port**: The ESP32-S3 USB CDC device appears under `/dev/cu.usbmodem*`. Keep the port selector on `AUTO` or pick your port manually.
- **Media Playback Keys**: Volume Up, Volume Down, and Mute work immediately. For **Play/Pause**, **Next Track**, and **Previous Track**, grant Accessibility permission under **System Settings → Privacy & Security → Accessibility** (the inspector includes a direct prompt button).
- **Configuration Storage**: Settings and custom E-Paper previews are saved in `~/Library/Application Support/ReTerminalStreamDeck/`.
