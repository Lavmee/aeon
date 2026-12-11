#!/bin/bash
# Builds dist/Aeon.app: the SwiftUI menu bar app with aeond inside.
#
#   scripts/build-app.sh [--universal] [--sign IDENTITY]
#
#   --universal      for Apple silicon and Intel both, as a release is (only this Mac's by default)
#   --sign IDENTITY  a Developer ID Application identity from the keychain, with the hardened
#                    runtime and a timestamp, as notarization asks. Without it the signature is
#                    ad hoc: enough to run on this Mac.
#
# Installing it: scripts/install.sh --from dist.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/dist/Aeon.app"
UNIVERSAL=0
IDENTITY=""
while [ $# -gt 0 ]; do
  case "$1" in
    --universal) UNIVERSAL=1; shift ;;
    --sign) IDENTITY="$2"; shift 2 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

echo "→ aeond (Rust, release)"
if [ "$UNIVERSAL" = 1 ]; then
  TARGETS=(aarch64-apple-darwin x86_64-apple-darwin)
  rustup target add "${TARGETS[@]}" >/dev/null
  for t in "${TARGETS[@]}"; do
    cargo build --release --locked -p aeond --target "$t" --manifest-path "$ROOT/Cargo.toml"
  done
  mkdir -p "$ROOT/target/universal"
  AEOND="$ROOT/target/universal/aeond"
  lipo -create -output "$AEOND" \
    "$ROOT/target/aarch64-apple-darwin/release/aeond" "$ROOT/target/x86_64-apple-darwin/release/aeond"
  SWIFT_ARCHS=(--arch arm64 --arch x86_64)
else
  cargo build --release -p aeond --manifest-path "$ROOT/Cargo.toml"
  AEOND="$ROOT/target/release/aeond"
  SWIFT_ARCHS=()
fi

echo "→ menu bar app (Swift, release)"
# The `+` form: the bash of macOS (3.2) takes an empty array for an unset one under `set -u`.
swift build -c release ${SWIFT_ARCHS[@]+"${SWIFT_ARCHS[@]}"} --package-path "$ROOT/mac"
BIN_DIR="$(swift build -c release ${SWIFT_ARCHS[@]+"${SWIFT_ARCHS[@]}"} --package-path "$ROOT/mac" --show-bin-path)"

echo "→ DeepSeek Harness plugin (TypeScript)"
# DSH loads plugins as JavaScript. Built afresh, so that no module of a removed source goes along.
command -v tsc >/dev/null || { echo "tsc not found: npm install --global typescript" >&2; exit 1; }
rm -rf "$ROOT/dsh-plugin/lib"
tsc -p "$ROOT/dsh-plugin"

echo "→ Antigravity plugin (TypeScript)"
rm -rf "$ROOT/agy-plugin/lib"
tsc -p "$ROOT/agy-plugin"

echo "→ assembling bundle"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/mac/Info.plist" "$APP/Contents/Info.plist"
cp "$BIN_DIR/AeonMenu" "$APP/Contents/MacOS/AeonMenu"
cp "$AEOND" "$APP/Contents/MacOS/aeond"
# The menu bar's picture, found by name in the bundle (`NSImage(named:)`).
cp "$ROOT/mac/Resources/"*.png "$APP/Contents/Resources/"
# Its texts are English; their translations are in the <language>.lproj folders, where SwiftUI and
# String(localized:) look.
cp -R "$ROOT/mac/Resources/"*.lproj "$APP/Contents/Resources/"
# The plugin the menu adds to DeepSeek Harness (HarnessPlugin.swift): what its package publishes.
mkdir -p "$APP/Contents/Resources/dsh-plugin"
cp -R "$ROOT/dsh-plugin/package.json" "$ROOT/dsh-plugin/cordis.patch.yml" "$ROOT/dsh-plugin/lib" \
  "$APP/Contents/Resources/dsh-plugin/"
# The plugin the menu adds to Antigravity (AntigravityPlugin.swift).
mkdir -p "$APP/Contents/Resources/agy-plugin"
cp -R "$ROOT/agy-plugin/plugin.json" "$ROOT/agy-plugin/hooks.json" "$ROOT/agy-plugin/sidecars" \
  "$ROOT/agy-plugin/scripts" "$ROOT/agy-plugin/lib" "$APP/Contents/Resources/agy-plugin/"

# The app's version is the daemon's: a release is tagged with it.
VERSION="$(sed -n 's/^version = "\(.*\)"$/\1/p' "$ROOT/daemon/Cargo.toml" | head -1)"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" \
  -c "Set :CFBundleVersion $VERSION" "$APP/Contents/Info.plist"

# The Aeon app on this Mac pairs through this one, which checks the app's signature: the bundle id
# and team it expects are the iOS project's signing, a Signing.local.xcconfig of one's own first.
setting() {
  grep -h "^$1 *=" "$ROOT/ios/Aeon/Signing.local.xcconfig" "$ROOT/ios/Aeon/Signing.xcconfig" 2>/dev/null \
    | head -1 | sed 's/^[^=]*= *//; s/ *$//'
}
/usr/libexec/PlistBuddy -c "Set :AeonClientBundleId $(setting AEON_BUNDLE_ID)" \
  -c "Set :AeonClientTeam $(setting DEVELOPMENT_TEAM)" "$APP/Contents/Info.plist"

if [ -n "$IDENTITY" ]; then
  # The daemon first, then the bundle around it: a bundle's signature seals what is inside.
  codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP/Contents/MacOS/aeond"
  codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP"
  codesign --verify --strict --deep "$APP"
else
  codesign --force --sign - "$APP/Contents/MacOS/aeond"
  codesign --force --sign - "$APP"
fi

echo "✓ $APP ($VERSION)"
