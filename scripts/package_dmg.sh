#!/bin/zsh
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_SRC="${PROJECT_DIR}/build/Release/Corded.app"
STAGE_DIR="$(mktemp -d /tmp/corded-dmg-staging.XXXXXX)"
DIST_DIR="${PROJECT_DIR}/dist"
DMG_OUT="${DIST_DIR}/Corded.dmg"

trap 'rm -rf "${STAGE_DIR}"' EXIT

if [ ! -d "${APP_SRC}" ]; then
  echo "Error: ${APP_SRC} not found. Build Release first." >&2
  exit 1
fi

mkdir -p "${DIST_DIR}"
rm -f "${DMG_OUT}"

# Copy cleanly without resource forks / Finder metadata
ditto --norsrc "${APP_SRC}" "${STAGE_DIR}/Corded.app"
xattr -cr "${STAGE_DIR}/Corded.app"
find "${STAGE_DIR}/Corded.app" -name ".DS_Store" -delete

APP_STAGED="${STAGE_DIR}/Corded.app"

# Ensure LICENSE.md, THIRD_PARTY_NOTICES.md, and third-party license texts are bundled before signing
LIC_DIR="${APP_STAGED}/Contents/Resources/Licenses"
mkdir -p "${LIC_DIR}"
cp -f "${PROJECT_DIR}/LICENSE.md" "${LIC_DIR}/LICENSE.md"
cp -f "${PROJECT_DIR}/THIRD_PARTY_NOTICES.md" "${LIC_DIR}/THIRD_PARTY_NOTICES.md"
if [ -d "${PROJECT_DIR}/Licenses" ]; then
  cp -f "${PROJECT_DIR}/Licenses/"*.txt "${LIC_DIR}/"
fi
if [ -f "${PROJECT_DIR}/Vendor/bin/NOTICE.txt" ]; then
  cp -f "${PROJECT_DIR}/Vendor/bin/NOTICE.txt" "${LIC_DIR}/ADB_NOTICE.txt"
fi
if [ -f "${PROJECT_DIR}/Corded/Resources/Credits.rtf" ]; then
  cp -f "${PROJECT_DIR}/Corded/Resources/Credits.rtf" "${APP_STAGED}/Contents/Resources/Credits.rtf"
fi

# Inside-out ad-hoc code signing with strict offline entitlements
chmod 755 "${APP_STAGED}/Contents/Resources/adb"
chmod 755 "${APP_STAGED}/Contents/PlugIns/CordedFileProvider.appex/Contents/Resources/adb"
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

# Verify every embedded Mach-O binary has deployment target minos <= 14.0
for bin in \
  "${APP_STAGED}/Contents/MacOS/Corded" \
  "${APP_STAGED}/Contents/PlugIns/CordedFileProvider.appex/Contents/MacOS/CordedFileProvider" \
  "${APP_STAGED}/Contents/Frameworks/libmtp.9.dylib" \
  "${APP_STAGED}/Contents/Frameworks/libusb-1.0.0.dylib" \
  "${APP_STAGED}/Contents/Resources/adb" \
  "${APP_STAGED}/Contents/PlugIns/CordedFileProvider.appex/Contents/Resources/adb"; do
  minos="$(otool -l "${bin}" | awk '
    $1 == "cmd" && $2 == "LC_BUILD_VERSION" { in_bv = 1; next }
    $1 == "cmd" && $2 == "LC_VERSION_MIN_MACOSX" { in_vm = 1; next }
    $1 == "cmd" { in_bv = 0; in_vm = 0; next }
    in_bv && $1 == "minos" { print $2; exit }
    in_vm && $1 == "version" { print $2; exit }
  ')"
  if [ -z "${minos}" ]; then
    echo "Error: Could not determine macOS minos deployment target for ${bin}" >&2
    exit 1
  fi
  if ! awk -v v="${minos}" 'BEGIN { n = split(v, a, "."); maj = a[1] + 0; min = (n >= 2 ? a[2] + 0 : 0); exit (maj < 14 || (maj == 14 && min == 0)) ? 0 : 1 }'; then
    echo "Error: ${bin} has minos ${minos} (> 14.0), which breaks macOS 14 compatibility!" >&2
    exit 1
  fi
done

# Package clean standalone DMG with Applications shortcut and Corded volume icon
CREATE_DMG="$(command -v create-dmg || echo /opt/homebrew/bin/create-dmg)"
if [ ! -x "${CREATE_DMG}" ]; then
  echo "Error: create-dmg not found. Install with: brew install create-dmg" >&2
  exit 1
fi

DMG_EXTRA_ARGS=()
if [ -n "${CI:-}" ]; then
  DMG_EXTRA_ARGS+=(--skip-jenkins)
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
  "${DMG_EXTRA_ARGS[@]}" \
  "${DMG_OUT}" \
  "${STAGE_DIR}"

ls -lh "${DMG_OUT}"
