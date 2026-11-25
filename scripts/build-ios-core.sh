#!/bin/bash
# Builds the Rust core for iOS (device + Apple Silicon simulator), generates the
# Swift bindings with uniffi and packs everything into an xcframework that the
# CCRemoteCore Swift package links.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PKG="$ROOT/ios/CCRemoteCore"
GEN="$ROOT/target/uniffi-swift"
LIB=libcc_remote_mobile
export IPHONEOS_DEPLOYMENT_TARGET=18.0

cd "$ROOT"
echo "→ host build + Swift bindings"
cargo build -p cc-remote-mobile --release --lib
rm -rf "$GEN" && mkdir -p "$GEN/headers"
cargo run -q -p cc-remote-mobile --features bindgen --bin uniffi-bindgen -- \
  generate --library "target/release/$LIB.dylib" --language swift --out-dir "$GEN"

for target in aarch64-apple-ios aarch64-apple-ios-sim; do
  echo "→ $target"
  cargo build -p cc-remote-mobile --release --lib --target "$target"
done

cp "$GEN/cc_remote_mobileFFI.h" "$GEN/headers/"
cp "$GEN/cc_remote_mobileFFI.modulemap" "$GEN/headers/module.modulemap"
rm -rf "$PKG/cc_remote_mobileFFI.xcframework"
xcodebuild -create-xcframework \
  -library "target/aarch64-apple-ios/release/$LIB.a" -headers "$GEN/headers" \
  -library "target/aarch64-apple-ios-sim/release/$LIB.a" -headers "$GEN/headers" \
  -output "$PKG/cc_remote_mobileFFI.xcframework" >/dev/null
cp "$GEN/cc_remote_mobile.swift" "$PKG/Sources/CCRemoteFFI/cc_remote_mobile.swift"
echo "✓ $PKG"
