#!/bin/sh
# Build the app's console bridge against its macOS C interface.
set -eu
cd "$(dirname "$0")/.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
swiftc -O -module-cache-path "$out/cache" -I Frameworks/Crate.xcframework/macos-arm64/Headers \
    Sources/Crate/Engine/ConsoleBridge.swift Tests/ConsoleBridgeTests.swift -o "$out/console"
"$out/console"
