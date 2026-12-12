#!/bin/bash
# libfipsvnc for the apps: macOS, iOS device, iOS simulator (arm64) in one
# FipsVNCCore.xcframework (module CFipsVNC). Run before building apple/.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="$HERE/build"
export CARGO_TARGET_DIR="$HERE/target"
export IPHONEOS_DEPLOYMENT_TARGET=17.0 MACOSX_DEPLOYMENT_TARGET=14.0
cd "$HERE"
args=()
for T in aarch64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim; do
    env -u SDKROOT -u LIBRARY_PATH -u CPATH cargo build --release --lib --target "$T"
    args+=(-library "$CARGO_TARGET_DIR/$T/release/libfipsvnc.a" -headers "$OUT/include")
    mkdir -p "$OUT/include"
done
cp include/fipsvnc.h "$OUT/include/"
printf 'module CFipsVNC {\n    header "fipsvnc.h"\n    export *\n}\n' > "$OUT/include/module.modulemap"
rm -rf "$OUT/FipsVNCCore.xcframework"
xcodebuild -create-xcframework "${args[@]}" -output "$OUT/FipsVNCCore.xcframework" >/dev/null
echo "FipsVNCCore.xcframework -> $OUT"
