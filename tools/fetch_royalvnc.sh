#!/bin/bash
# Fetch RoyalVNCKit (MIT) at the pinned revision into apple/Vendor/royalvnc and
# apply tools/royalvnc.patch. Run before xcodegen. The patch: clipboard calls
# the app controls, a capped far clipboard, a locked send queue, a liveness
# request, exact versions for the library's own packages, and checks on what the
# far side sends that hold in Release too.
set -euo pipefail
REV=090b96eddeee183e9fec293c5cd881d302a4349d
TOOLS=$(cd "$(dirname "$0")" && pwd)
DEST="$TOOLS/../apple/Vendor/royalvnc"
rm -rf "$DEST"
mkdir -p "$DEST"
cd "$DEST"
git init -q
git fetch -q --depth 1 https://github.com/royalapplications/royalvnc.git "$REV"
git checkout -q FETCH_HEAD
[ "$(git rev-parse HEAD)" = "$REV" ] || { echo "wrong revision"; exit 1; }
git apply --whitespace=nowarn "$TOOLS/royalvnc.patch"
echo "RoyalVNCKit $REV + patch in apple/Vendor/royalvnc"
