#!/bin/sh
# Build and run the OpenKeyManager unit tests with clang only (Xcode not required).
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/../ModernKey"
OUT="${TMPDIR:-/tmp}/openkey-tests"
mkdir -p "$OUT"

clang -fobjc-arc -fmodules -mmacosx-version-min=10.14 -Wall -Wno-deprecated-declarations \
    -I"$SRC" \
    "$SRC/OpenKeyManager.m" "$HERE/TestStubs.m" "$HERE/OpenKeyManagerTests.m" \
    -framework Cocoa -framework Carbon -framework IOKit \
    -o "$OUT/OpenKeyManagerTests"

"$OUT/OpenKeyManagerTests"
