#!/bin/bash
# Fetch bitcoin-core's libsecp256k1 (MIT) at the pinned revision (v0.7.1) into
# apple/Vendor/secp256k1, as a package with only what checking a BIP-340
# signature needs (NodeProof.swift). Run before xcodegen.
set -euo pipefail
REV=1a53f4961f337b4d166c25fce72ef0dc88806618
DEST="$(cd "$(dirname "$0")" && pwd)/../apple/Vendor/secp256k1"
rm -rf "$DEST"
mkdir -p "$DEST/Sources/secp256k1"
cd "$DEST/Sources/secp256k1"
git init -q
git fetch -q --depth 1 https://github.com/bitcoin-core/secp256k1.git "$REV"
git checkout -q FETCH_HEAD
[ "$(git rev-parse HEAD)" = "$REV" ] || { echo "wrong revision"; exit 1; }
rm -rf .git
cat > include/module.modulemap <<'M'
module secp256k1 {
    header "secp256k1.h"
    header "secp256k1_extrakeys.h"
    header "secp256k1_schnorrsig.h"
    export *
}
M
cat > "$DEST/Package.swift" <<'P'
// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "secp256k1",
    products: [.library(name: "secp256k1", targets: ["secp256k1"])],
    targets: [
        .target(name: "secp256k1",
                sources: ["src/secp256k1.c", "src/precomputed_ecmult.c", "src/precomputed_ecmult_gen.c"],
                cSettings: [.define("ENABLE_MODULE_EXTRAKEYS"), .define("ENABLE_MODULE_SCHNORRSIG")])
    ]
)
P
echo "secp256k1 $REV in apple/Vendor/secp256k1"
