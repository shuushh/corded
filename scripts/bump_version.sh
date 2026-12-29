#!/bin/zsh
set -euo pipefail

if [ $# -lt 1 ]; then
  echo "Usage: $0 <marketing-version> [build-number]" >&2
  echo "Example: $0 1.0.2" >&2
  exit 1
fi

NEW_VERSION="$1"
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PROJECT_YML="${PROJECT_DIR}/project.yml"

CURRENT_BUILD=$(awk '/CURRENT_PROJECT_VERSION:/ { gsub(/"/, "", $2); print $2; exit }' "${PROJECT_YML}")
NEW_BUILD="${2:-$((CURRENT_BUILD + 1))}"

sed -i '' -E "s/^([[:space:]]*MARKETING_VERSION:[[:space:]]*)\"[^\"]+\"/\1\"${NEW_VERSION}\"/" "${PROJECT_YML}"
sed -i '' -E "s/^([[:space:]]*CURRENT_PROJECT_VERSION:[[:space:]]*)\"[^\"]+\"/\1\"${NEW_BUILD}\"/" "${PROJECT_YML}"

XCODEGEN="$(command -v xcodegen || echo /opt/homebrew/bin/xcodegen)"
echo "Updated project.yml -> v${NEW_VERSION} (build ${NEW_BUILD})"
echo "Regenerating Corded.xcodeproj via xcodegen..."
(cd "${PROJECT_DIR}" && "${XCODEGEN}" generate)
echo "Done. Update CHANGELOG.md before tagging v${NEW_VERSION}."
