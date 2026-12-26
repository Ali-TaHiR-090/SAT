#!/usr/bin/env bash
# Packages an already-built SAT.app into a UDZO DMG with /Applications symlink and verifies it.
# Usage: scripts/package-dmg.sh [path-to-SAT.app] [output.dmg] [version]
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${3:-0.1.0}"
OUT_DMG="${2:-$PWD/build/dmg/SAT-${VERSION}-macOS-arm64.dmg}"

APP_PATH="${1:-}"
if [ -z "$APP_PATH" ]; then
  for c in "$PWD/build/Build/Products/Release/SAT.app" "$HOME"/Library/Developer/Xcode/DerivedData/SAT-*/Build/Products/Release/SAT.app "$HOME"/Library/Developer/Xcode/DerivedData/SAT-*/Build/Products/Debug/SAT.app; do
    for resolved in $c; do
      if [ -d "$resolved" ]; then APP_PATH="$resolved"; break; fi
    done
    [ -n "$APP_PATH" ] && break
  done
fi

if [ -z "$APP_PATH" ] || [ ! -d "$APP_PATH" ]; then
  echo "SAT.app not found — pass its path as first argument." >&2
  exit 1
fi

STAGE_DIR="$(mktemp -d /tmp/sat-dmg-stage.XXXXXX)"
trap 'rm -rf "$STAGE_DIR"' EXIT

cp -R "$APP_PATH" "$STAGE_DIR/SAT.app"
# Strip nested xattr noise that breaks Gatekeeper signature verification after copies
xattr -cr "$STAGE_DIR/SAT.app" || true

# Re-sign cleanly with main identity if signed (keeps inner satfs signed too)
if codesign -dvv "$APP_PATH" 2>&1 | grep -q "Authority=Apple Development"; then
  SIGN_ID=$(codesign -dvv "$APP_PATH" 2>&1 | awk -F'Authority=' '/Authority=Apple Development/ {print $2; exit}' | head -n 1)
  if [ -n "$SIGN_ID" ]; then
    codesign --force --sign - "$STAGE_DIR/SAT.app/Contents/Helpers/satfs"
    codesign --force --sign "$SIGN_ID" --preserve-metadata=identifier,entitlements "$STAGE_DIR/SAT.app" 2>/dev/null || codesign --force --sign "$SIGN_ID" "$STAGE_DIR/SAT.app"
  fi
fi

codesign --verify --strict "$STAGE_DIR/SAT.app"
ln -s /Applications "$STAGE_DIR/Applications"

mkdir -p "$(dirname "$OUT_DMG")"
rm -f "$OUT_DMG"
hdiutil create -volname "SAT" -srcfolder "$STAGE_DIR" -ov -format UDZO "$OUT_DMG"
hdiutil verify "$OUT_DMG"
shasum -a 256 "$OUT_DMG"
ls -lh "$OUT_DMG"
