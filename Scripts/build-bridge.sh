#!/bin/bash
# Builds the Rust engine bridge (crates/bridge) as Frameworks/MaestroCore.xcframework (arm64 static
# library + C header) and generates its Swift bindings into MaestroPDF/Bridge/Generated.
# Usage: Scripts/build-bridge.sh [debug|release]   (default: release)
# Release builds use the workspace's release profile (thin LTO, one codegen unit); after
# Scripts/pgo-bridge.sh they use its profile too, until `Scripts/pgo-bridge.sh --off`.
set -euo pipefail
cd "$(dirname "$0")/.."
PROFILE="${1:-release}"
TARGET=aarch64-apple-darwin
export MACOSX_DEPLOYMENT_TARGET=26.0
if [[ "$PROFILE" == release ]]; then FLAG=--release; else FLAG=; fi
TARGET_DIR=target
if [[ "$PROFILE" == release && -f target/pgo/enabled && -f target/pgo/merged.profdata ]]; then
  # Its own target directory, so switching PGO on or off never rebuilds the normal one.
  TARGET_DIR=target/pgo/use
  # Encoded (flags split on 0x1f), as the checkout path may contain spaces.
  export CARGO_ENCODED_RUSTFLAGS="-Cprofile-use=$PWD/target/pgo/merged.profdata"$'\x1f'"-Cllvm-args=-pgo-warn-mismatch=false"
  echo "bridge: profile-guided (target/pgo/merged.profdata)"
fi
export CARGO_TARGET_DIR="$TARGET_DIR"

cargo build $FLAG -p maestro-core --target "$TARGET" --lib
LIBDIR="$TARGET_DIR/$TARGET/$PROFILE"

OUT=build/bridge
rm -rf "$OUT" && mkdir -p "$OUT/headers" "$OUT/swift"
cargo run -q $FLAG -p maestro-core --target "$TARGET" --features bindgen --bin uniffi-bindgen -- \
  generate --library "$LIBDIR/libmaestro_core.dylib" --language swift --out-dir "$OUT/swift"

cp "$OUT/swift/maestro_coreFFI.h" "$OUT/headers/"
cp "$OUT/swift/maestro_coreFFI.modulemap" "$OUT/headers/module.modulemap"

rm -rf Frameworks/MaestroCore.xcframework && mkdir -p Frameworks
xcodebuild -create-xcframework -library "$LIBDIR/libmaestro_core.a" -headers "$OUT/headers" \
  -output Frameworks/MaestroCore.xcframework >/dev/null

mkdir -p MaestroPDF/Bridge/Generated
cp "$OUT/swift/maestro_core.swift" MaestroPDF/Bridge/Generated/MaestroCore.swift
echo "bridge: Frameworks/MaestroCore.xcframework ($PROFILE), MaestroPDF/Bridge/Generated/MaestroCore.swift"
