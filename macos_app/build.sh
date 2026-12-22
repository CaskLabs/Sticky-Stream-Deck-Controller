#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
APP_NAME="ReTerminalStreamDeck"
BUNDLE_DIR="${SCRIPT_DIR}/${APP_NAME}.app"
CONTENTS_DIR="${BUNDLE_DIR}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"

echo "====================================================================="
echo " Building Seeed reTerminal Sticky Stream Deck Manager (macOS .app)"
echo "====================================================================="

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "[ERROR] This build script must be run on macOS."
    exit 1
fi

if ! command -v swift >/dev/null 2>&1; then
    echo "[ERROR] Swift 5.9+ toolchain not found. Install Xcode Command Line Tools:"
    echo "        xcode-select --install"
    exit 1
fi

if ! command -v codesign >/dev/null 2>&1; then
    echo "[ERROR] codesign not found. Install Xcode Command Line Tools:"
    echo "        xcode-select --install"
    exit 1
fi

cd "${SCRIPT_DIR}"

echo "[1/3] Compiling Swift release binary..."
swift build -c release

BIN_DIR="$(swift build -c release --show-bin-path)"
BINARY_PATH="${BIN_DIR}/${APP_NAME}"

if [[ ! -x "${BINARY_PATH}" ]]; then
    echo "[ERROR] Built binary not found at ${BINARY_PATH}"
    exit 1
fi

echo "[2/3] Packaging ${APP_NAME}.app bundle..."
rm -rf "${BUNDLE_DIR}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

cp "${BINARY_PATH}" "${MACOS_DIR}/${APP_NAME}"
chmod +x "${MACOS_DIR}/${APP_NAME}"

# Bundle the firmware's factory StreamDeck_Bitmap.h so the preview matches flashed firmware exactly.
if [[ -f "${REPO_ROOT}/arduino_firmware/StreamDeck_Bitmap.h" ]]; then
    cp "${REPO_ROOT}/arduino_firmware/StreamDeck_Bitmap.h" "${RESOURCES_DIR}/StreamDeck_Bitmap.h"
elif [[ -f "${REPO_ROOT}/windows_app/StreamDeck_Bitmap.h" ]]; then
    cp "${REPO_ROOT}/windows_app/StreamDeck_Bitmap.h" "${RESOURCES_DIR}/StreamDeck_Bitmap.h"
fi

cat > "${CONTENTS_DIR}/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>reTerminal Sticky Stream Deck</string>
    <key>CFBundleExecutable</key>
    <string>ReTerminalStreamDeck</string>
    <key>CFBundleIdentifier</key>
    <string>com.seeedstudio.reterminal-sticky-streamdeck</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>ReTerminalStreamDeck</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
EOF

echo "[3/3] Ad-hoc signing and verifying ${APP_NAME}.app..."
codesign --force --deep --sign - "${BUNDLE_DIR}"
codesign --verify --deep --strict "${BUNDLE_DIR}"

echo ""
echo "====================================================================="
echo " [SUCCESS] Build Complete!"
echo " Output: ${BUNDLE_DIR}"
echo " Launch: open \"${BUNDLE_DIR}\""
echo "====================================================================="
