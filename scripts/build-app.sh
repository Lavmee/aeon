#!/bin/bash
# Builds dist/Aeon.app: the SwiftUI menu bar app with cc-remoted inside.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/dist/Aeon.app"

echo "→ cc-remoted (Rust, release)"
cargo build --release -p cc-remoted --manifest-path "$ROOT/Cargo.toml"

echo "→ menu bar app (Swift, release)"
swift build -c release --package-path "$ROOT/mac"
BIN_DIR="$(swift build -c release --package-path "$ROOT/mac" --show-bin-path)"

echo "→ assembling bundle"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/mac/Info.plist" "$APP/Contents/Info.plist"
cp "$BIN_DIR/CCRemoteMenu" "$APP/Contents/MacOS/CCRemoteMenu"
cp "$ROOT/target/release/cc-remoted" "$APP/Contents/MacOS/cc-remoted"
# The menu bar's picture, found by name in the bundle (`NSImage(named:)`).
cp "$ROOT/mac/Resources/"*.png "$APP/Contents/Resources/"

# Ad-hoc signature: enough to run locally. For other Macs, sign with a
# Developer ID and notarize instead.
codesign --force --sign - "$APP/Contents/MacOS/cc-remoted"
codesign --force --sign - "$APP"

echo "✓ $APP"
