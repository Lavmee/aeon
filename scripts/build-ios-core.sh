#!/bin/bash
# Builds the Rust core for iOS (device + Apple Silicon simulator), generates the
# Swift bindings with uniffi and packs everything into an xcframework that the
# AeonCore Swift package links.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PKG="$ROOT/ios/AeonCore"
GEN="$ROOT/target/uniffi-swift"
LIB=libaeon_mobile
export IPHONEOS_DEPLOYMENT_TARGET=18.0

cd "$ROOT"
echo "→ host build + Swift bindings"
cargo build -p aeon-mobile --release --lib
rm -rf "$GEN" && mkdir -p "$GEN/headers"
cargo run -q -p aeon-mobile --features bindgen --bin uniffi-bindgen -- \
  generate --library "target/release/$LIB.dylib" --language swift --out-dir "$GEN"

# The toolchain rust-toolchain.toml pins comes without the iOS targets; only this script needs
# them, so they aren't in that file (Linux would download them for nothing).
rustup target add aarch64-apple-ios aarch64-apple-ios-sim

for target in aarch64-apple-ios aarch64-apple-ios-sim; do
  echo "→ $target"
  cargo build -p aeon-mobile --release --lib --target "$target"
done

cp "$GEN/aeon_mobileFFI.h" "$GEN/headers/"
cp "$GEN/aeon_mobileFFI.modulemap" "$GEN/headers/module.modulemap"
rm -rf "$PKG/aeon_mobileFFI.xcframework"
xcodebuild -create-xcframework \
  -library "target/aarch64-apple-ios/release/$LIB.a" -headers "$GEN/headers" \
  -library "target/aarch64-apple-ios-sim/release/$LIB.a" -headers "$GEN/headers" \
  -output "$PKG/aeon_mobileFFI.xcframework" >/dev/null
cp "$GEN/aeon_mobile.swift" "$PKG/Sources/AeonFFI/aeon_mobile.swift"
echo "✓ $PKG"
