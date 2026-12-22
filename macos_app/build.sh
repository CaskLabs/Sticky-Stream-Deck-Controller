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

echo "[1/4] Compiling Swift release binary..."
swift build -c release

BIN_DIR="$(swift build -c release --show-bin-path)"
BINARY_PATH="${BIN_DIR}/${APP_NAME}"

if [[ ! -x "${BINARY_PATH}" ]]; then
    echo "[ERROR] Built binary not found at ${BINARY_PATH}"
    exit 1
fi

echo "[2/4] Packaging ${APP_NAME}.app bundle..."
rm -rf "${BUNDLE_DIR}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

cp "${BINARY_PATH}" "${MACOS_DIR}/${APP_NAME}"
chmod +x "${MACOS_DIR}/${APP_NAME}"

# Copy SwiftPM resource bundle if generated
SPM_BUNDLE="${BIN_DIR}/${APP_NAME}_${APP_NAME}.bundle"
if [[ -d "${SPM_BUNDLE}" ]]; then
    cp -R "${SPM_BUNDLE}" "${RESOURCES_DIR}/"
fi

# Bundle the firmware's factory StreamDeck_Bitmap.h so the preview matches flashed firmware exactly.
if [[ -f "${REPO_ROOT}/arduino_firmware/StreamDeck_Bitmap.h" ]]; then
    cp "${REPO_ROOT}/arduino_firmware/StreamDeck_Bitmap.h" "${RESOURCES_DIR}/StreamDeck_Bitmap.h"
elif [[ -f "${REPO_ROOT}/windows_app/StreamDeck_Bitmap.h" ]]; then
    cp "${REPO_ROOT}/windows_app/StreamDeck_Bitmap.h" "${RESOURCES_DIR}/StreamDeck_Bitmap.h"
fi

# Bundle macOS App Icon (rebuild native .icns via iconutil if available, fallback to prebuilt .icns)
ICON_PNG="${SCRIPT_DIR}/Sources/ReTerminalStreamDeck/Resources/AppIcon.png"
ICON_ICNS="${SCRIPT_DIR}/Sources/ReTerminalStreamDeck/Resources/AppIcon.icns"

if [[ -f "${ICON_PNG}" ]]; then
    cp "${ICON_PNG}" "${RESOURCES_DIR}/AppIcon.png"
fi

if [[ -f "${ICON_PNG}" ]] && command -v sips >/dev/null 2>&1 && command -v iconutil >/dev/null 2>&1; then
    ICONSET_TMP="$(mktemp -d)"
    ICONSET_DIR="${ICONSET_TMP}/AppIcon.iconset"
    mkdir -p "${ICONSET_DIR}"
    sips -z 16 16     "${ICON_PNG}" --out "${ICONSET_DIR}/icon_16x16.png" >/dev/null
    sips -z 32 32     "${ICON_PNG}" --out "${ICONSET_DIR}/icon_16x16@2x.png" >/dev/null
    sips -z 32 32     "${ICON_PNG}" --out "${ICONSET_DIR}/icon_32x32.png" >/dev/null
    sips -z 64 64     "${ICON_PNG}" --out "${ICONSET_DIR}/icon_32x32@2x.png" >/dev/null
    sips -z 128 128   "${ICON_PNG}" --out "${ICONSET_DIR}/icon_128x128.png" >/dev/null
    sips -z 256 256   "${ICON_PNG}" --out "${ICONSET_DIR}/icon_128x128@2x.png" >/dev/null
    sips -z 256 256   "${ICON_PNG}" --out "${ICONSET_DIR}/icon_256x256.png" >/dev/null
    sips -z 512 512   "${ICON_PNG}" --out "${ICONSET_DIR}/icon_256x256@2x.png" >/dev/null
    sips -z 512 512   "${ICON_PNG}" --out "${ICONSET_DIR}/icon_512x512.png" >/dev/null
    cp "${ICON_PNG}"  "${ICONSET_DIR}/icon_512x512@2x.png"
    iconutil -c icns "${ICONSET_DIR}" -o "${RESOURCES_DIR}/AppIcon.icns"
    rm -rf "${ICONSET_TMP}"
elif [[ -f "${ICON_ICNS}" ]]; then
    cp "${ICON_ICNS}" "${RESOURCES_DIR}/AppIcon.icns"
fi

if [[ ! -s "${RESOURCES_DIR}/AppIcon.icns" ]]; then
    echo "[ERROR] AppIcon.icns was not created in ${RESOURCES_DIR}"
    exit 1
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
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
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
    <string>2</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
EOF

echo "[3/4] Ad-hoc signing and verifying ${APP_NAME}.app..."
codesign --force --deep --sign - "${BUNDLE_DIR}"
codesign --verify --deep --strict "${BUNDLE_DIR}"

echo "[4/4] Refreshing macOS LaunchServices icon registration..."
touch "${BUNDLE_DIR}"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [[ -x "${LSREGISTER}" ]]; then
    "${LSREGISTER}" -f "${BUNDLE_DIR}" >/dev/null 2>&1 || true
fi

echo ""
echo "====================================================================="
echo " [SUCCESS] Build Complete!"
echo " Output: ${BUNDLE_DIR}"
echo " Launch: open \"${BUNDLE_DIR}\""
echo "====================================================================="
