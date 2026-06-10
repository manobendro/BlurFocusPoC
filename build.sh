#!/bin/bash
# Build BlurFocusPoC.app from Sources/main.swift and ad-hoc sign it.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="$ROOT/BlurFocusPoC.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

echo "Compiling…"
swiftc -O \
  -o "$APP/Contents/MacOS/BlurFocusPoC" \
  "$ROOT/Sources/main.swift" \
  -framework Cocoa -framework QuartzCore

cp "$ROOT/Info.plist" "$APP/Contents/Info.plist"

# Ad-hoc sign so TCC/Gatekeeper give it a stable identity.
codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true

echo "Built: $APP"
