#!/bin/sh
# Run on an Apple silicon Mac with the engine's macOS slice, libslirp and glib.
set -eu
cd "$(dirname "$0")/.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
slice=Frameworks/Crate.xcframework/macos-arm64
swiftc -O -DDEBUG -module-cache-path "$out/cache" -I "$slice/Headers" \
    Sources/Crate/Engine/DisplayBridge.swift Tests/DisplayBridgeTests.swift \
    "$slice/libcrate.a" "${SLIRP_LIB_DIR:-/opt/homebrew/opt/libslirp/lib}/libslirp.a" \
    -L "${GLIB_LIB_DIR:-/opt/homebrew/opt/glib/lib}" -lglib-2.0 -lresolv \
    -framework Hypervisor -o "$out/display"
"$out/display"
