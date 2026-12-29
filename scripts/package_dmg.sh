#!/bin/zsh
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_SRC="${PROJECT_DIR}/build/Release/Corded.app"
STAGE_DIR="/tmp/corded-dmg-staging"
DIST_DIR="${PROJECT_DIR}/dist"
DMG_OUT="${DIST_DIR}/Corded.dmg"

trap 'rm -rf "${STAGE_DIR}"' EXIT

if [ ! -d "${APP_SRC}" ]; then
  echo "Error: ${APP_SRC} not found. Build Release first." >&2
  exit 1
fi

rm -rf "${STAGE_DIR}"
mkdir -p "${STAGE_DIR}" "${DIST_DIR}"
rm -f "${DMG_OUT}"

# Copy cleanly without resource forks / Finder metadata
ditto --norsrc "${APP_SRC}" "${STAGE_DIR}/Corded.app"
xattr -cr "${STAGE_DIR}/Corded.app"
find "${STAGE_DIR}/Corded.app" -name ".DS_Store" -delete

APP_STAGED="${STAGE_DIR}/Corded.app"

# Inside-out ad-hoc code signing with strict offline entitlements
codesign --force --sign - "${APP_STAGED}/Contents/Frameworks/libusb-1.0.0.dylib"
codesign --force --sign - "${APP_STAGED}/Contents/Frameworks/libmtp.9.dylib"
codesign --force --sign - "${APP_STAGED}/Contents/Resources/adb"
codesign --force --sign - "${APP_STAGED}/Contents/PlugIns/CordedFileProvider.appex/Contents/Resources/adb"
codesign --force --sign - \
  --entitlements "${PROJECT_DIR}/CordedFileProvider/CordedFileProvider.entitlements" \
  "${APP_STAGED}/Contents/PlugIns/CordedFileProvider.appex"
codesign --force --sign - \
  --entitlements "${PROJECT_DIR}/Corded/Corded.entitlements" \
  "${APP_STAGED}"

# Strip any transient xattrs and verify strict deep signature
xattr -cr "${APP_STAGED}"
codesign --verify --deep --strict --verbose=2 "${APP_STAGED}"

# Verify zero external Homebrew paths
if otool -L \
  "${APP_STAGED}/Contents/MacOS/Corded" \
  "${APP_STAGED}/Contents/PlugIns/CordedFileProvider.appex/Contents/MacOS/CordedFileProvider" \
  "${APP_STAGED}/Contents/PlugIns/CordedFileProvider.appex/Contents/Resources/adb" \
  "${APP_STAGED}/Contents/Frameworks/libmtp.9.dylib" \
  "${APP_STAGED}/Contents/Frameworks/libusb-1.0.0.dylib" \
  "${APP_STAGED}/Contents/Resources/adb" | grep -E "(/opt/homebrew|/usr/local)"; then
  echo "Error: External Homebrew/local library path detected!" >&2
  exit 1
fi

# Package clean standalone DMG with Applications shortcut and Corded volume icon
CREATE_DMG="$(command -v create-dmg || echo /opt/homebrew/bin/create-dmg)"
if [ ! -x "${CREATE_DMG}" ]; then
  echo "Error: create-dmg not found. Install with: brew install create-dmg" >&2
  exit 1
fi

"${CREATE_DMG}" \
  --volname "Corded" \
  --volicon "${PROJECT_DIR}/Corded/Resources/AppIcon.icns" \
  --window-pos 200 120 \
  --window-size 600 400 \
  --icon-size 100 \
  --icon "Corded.app" 165 185 \
  --hide-extension "Corded.app" \
  --app-drop-link 435 185 \
  --no-internet-enable \
  "${DMG_OUT}" \
  "${STAGE_DIR}"

ls -lh "${DMG_OUT}"
