#!/usr/bin/env bash
# Builds SAT.app (Apple Silicon arm64) and embeds satfs into Contents/Helpers.
# Environment variables:
#   SAT_DEVELOPMENT_TEAM   Apple Team ID (default: auto-detected from Apple Development cert in keychain, or DD38FDZ6KC)
#   SAT_BUILD_CONFIG       Debug or Release (default: Release)
#   EXTRA_SWIFT_FLAGS      Extra flags passed as OTHER_SWIFT_FLAGS (use "-disable-sandbox" when building inside nested Seatbelt sandboxes)
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/env.sh

CONFIG="${SAT_BUILD_CONFIG:-Release}"
TEAM_ID="${SAT_DEVELOPMENT_TEAM:-}"

if [ -z "$TEAM_ID" ]; then
  # Extract OU (Team ID) from Apple Development certificate if available
  CERT_SUBJ=$(security find-certificate -c "Apple Development" -p 2>/dev/null | openssl x509 -noout -subject 2>/dev/null || true)
  if echo "$CERT_SUBJ" | grep -q "OU="; then
    TEAM_ID=$(echo "$CERT_SUBJ" | sed -E 's/.*OU=([^,]+).*/\1/' | tr -d ' ')
  fi
fi

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "xcodegen not found. Install via 'brew install xcodegen' or see README." >&2
  exit 1
fi

cd macos
xcodegen generate

BUILD_ARGS=(
  -project SAT.xcodeproj
  -scheme SAT
  -configuration "$CONFIG"
  build
  ARCHS=arm64
  ONLY_ACTIVE_ARCH=YES
  CODE_SIGN_STYLE=Automatic
)

if [ -n "$TEAM_ID" ]; then
  BUILD_ARGS+=("DEVELOPMENT_TEAM=$TEAM_ID" "CODE_SIGN_IDENTITY=Apple Development")
else
  BUILD_ARGS+=("CODE_SIGNING_ALLOWED=NO")
  echo "No Apple Development certificate found — building unsigned." >&2
fi

if [ -n "${EXTRA_SWIFT_FLAGS:-}" ]; then
  BUILD_ARGS+=("OTHER_SWIFT_FLAGS=${EXTRA_SWIFT_FLAGS}")
fi

xcodebuild "${BUILD_ARGS[@]}"

PRODUCTS_DIR="${BUILT_PRODUCTS_DIR:-$(xcodebuild -project SAT.xcodeproj -scheme SAT -configuration "$CONFIG" -showBuildSettings 2>/dev/null | awk '/ BUILT_PRODUCTS_DIR =/ {print $3; exit}')}"
echo "Built app at: ${PRODUCTS_DIR}/SAT.app"
ls -la "${PRODUCTS_DIR}/SAT.app/Contents/Helpers/satfs"
