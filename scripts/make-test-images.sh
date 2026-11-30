#!/bin/bash
# Generates the sample disk images used by the Lazarus tests into TestImages/generated/.
#
#   scripts/make-test-images.sh                 # everything
#   scripts/make-test-images.sh --only exfat,carve
#
# No root needed. Requires Xcode (swiftc) and the stock macOS hdiutil/newfs_*/diskutil tools.
# Takes ~30 s. The output is git-ignored; CI regenerates it before running tests.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${LAZARUS_TEST_IMAGES:-$ROOT/TestImages/generated}"
BUILD="$ROOT/build/TestImageGenerator"
mkdir -p "$BUILD"

echo "==> Compiling generator"
# The movie writer uses AVAssetWriter APIs that macOS 27 deprecates but older SDKs (used in CI)
# still need, so compiler output is only shown if the build fails.
if ! xcrun swiftc -O -swift-version 5 \
    -o "$BUILD/TestImageGenerator" \
    "$ROOT"/scripts/TestImageGenerator/*.swift \
    "$ROOT/Packages/LazarusKit/Sources/LazarusTestSupport/TestImageManifest.swift" \
    >"$BUILD/compile.log" 2>&1; then
    cat "$BUILD/compile.log"
    exit 1
fi

"$BUILD/TestImageGenerator" "$OUT" "$@"
