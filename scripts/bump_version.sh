#!/bin/zsh
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PROJECT_YML="${PROJECT_DIR}/project.yml"

CURRENT_VERSION=$(awk '/MARKETING_VERSION:/ { gsub(/"/, "", $2); print $2; exit }' "${PROJECT_YML}")
CURRENT_BUILD=$(awk '/CURRENT_PROJECT_VERSION:/ { gsub(/"/, "", $2); print $2; exit }' "${PROJECT_YML}")

if [ $# -ge 1 ]; then
  # Explicit version (e.g. ./scripts/bump_version.sh 2.0 or 1.05)
  NEW_VERSION="${1#v}"
else
  # Auto-bump minor hundredths: 1.0 -> 1.01, 1.01 -> 1.02, ..., 2.0 -> 2.01
  MAJOR="${CURRENT_VERSION%%.*}"
  MINOR_RAW="${CURRENT_VERSION#*.}"
  if [ "${MINOR_RAW}" = "0" ] || [ "${MINOR_RAW}" = "00" ]; then
    MINOR_NUM=0
  else
    MINOR_NUM=$((10#${MINOR_RAW}))
  fi
  NEXT_MINOR=$((MINOR_NUM + 1))
  NEW_VERSION=$(printf "%s.%02d" "${MAJOR}" "${NEXT_MINOR}")
fi

NEW_BUILD="${2:-$((CURRENT_BUILD + 1))}"

sed -i '' -E "s/^([[:space:]]*MARKETING_VERSION:[[:space:]]*)\"[^\"]+\"/\1\"${NEW_VERSION}\"/" "${PROJECT_YML}"
sed -i '' -E "s/^([[:space:]]*CURRENT_PROJECT_VERSION:[[:space:]]*)\"[^\"]+\"/\1\"${NEW_BUILD}\"/" "${PROJECT_YML}"

XCODEGEN="$(command -v xcodegen || echo /opt/homebrew/bin/xcodegen)"
echo "Updated project.yml: v${CURRENT_VERSION} -> v${NEW_VERSION} (internal build ${NEW_BUILD})"
echo "Regenerating Corded.xcodeproj via xcodegen..."
(cd "${PROJECT_DIR}" && "${XCODEGEN}" generate)
echo "Done. Update CHANGELOG.md before tagging v${NEW_VERSION}."
