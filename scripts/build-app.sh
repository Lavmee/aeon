#!/bin/bash
# Builds dist/Aeon.app: the SwiftUI menu bar app with aeond inside.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/dist/Aeon.app"

echo "→ aeond (Rust, release)"
cargo build --release -p aeond --manifest-path "$ROOT/Cargo.toml"

echo "→ menu bar app (Swift, release)"
swift build -c release --package-path "$ROOT/mac"
BIN_DIR="$(swift build -c release --package-path "$ROOT/mac" --show-bin-path)"

echo "→ assembling bundle"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/mac/Info.plist" "$APP/Contents/Info.plist"
cp "$BIN_DIR/AeonMenu" "$APP/Contents/MacOS/AeonMenu"
cp "$ROOT/target/release/aeond" "$APP/Contents/MacOS/aeond"
# The menu bar's picture, found by name in the bundle (`NSImage(named:)`).
cp "$ROOT/mac/Resources/"*.png "$APP/Contents/Resources/"
# Its texts are English; their translations are in the <language>.lproj folders, where SwiftUI and
# String(localized:) look.
cp -R "$ROOT/mac/Resources/"*.lproj "$APP/Contents/Resources/"

# The Aeon app on this Mac pairs through this one, which checks the app's signature: the bundle id
# and team it expects are the iOS project's signing, a Signing.local.xcconfig of one's own first.
setting() {
  grep -h "^$1 *=" "$ROOT/ios/Aeon/Signing.local.xcconfig" "$ROOT/ios/Aeon/Signing.xcconfig" 2>/dev/null \
    | head -1 | sed 's/^[^=]*= *//; s/ *$//'
}
/usr/libexec/PlistBuddy -c "Set :AeonClientBundleId $(setting AEON_BUNDLE_ID)" \
  -c "Set :AeonClientTeam $(setting DEVELOPMENT_TEAM)" "$APP/Contents/Info.plist"

# Ad-hoc signature: enough to run locally. For other Macs, sign with a
# Developer ID and notarize instead.
codesign --force --sign - "$APP/Contents/MacOS/aeond"
codesign --force --sign - "$APP"

echo "✓ $APP"
