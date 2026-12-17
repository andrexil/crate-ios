#!/bin/bash
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

set -euo pipefail

cd "$(dirname "$0")/../ShareServer"
go_tool="${GO:-go}"
if ! command -v "$go_tool" >/dev/null; then
    echo "error: Install Go 1.26 or newer, or set GO to its executable path." >&2
    exit 1
fi

sdk="${PLATFORM_NAME:-iphoneos}"
minimum="${IPHONEOS_DEPLOYMENT_TARGET:-18.0}"
case "$sdk" in
    iphoneos) suffix="" ;;
    iphonesimulator) suffix="-simulator" ;;
    *) echo "error: Unsupported iOS SDK $sdk" >&2; exit 1 ;;
esac
sdk_path="$(xcrun --sdk "$sdk" --show-sdk-path)"
export CC="$(xcrun --sdk "$sdk" --find clang)"
out="${DERIVED_FILE_DIR:?Set DERIVED_FILE_DIR to the build output directory}"
mkdir -p "$out"
tmp="$(mktemp -d "$out/folder-share.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
archives=()
for arch in ${ARCHS:-arm64}; do
    case "$arch" in
        arm64) go_arch="arm64" ;;
        x86_64) go_arch="amd64" ;;
        *) echo "error: Unsupported architecture $arch" >&2; exit 1 ;;
    esac
    target="$arch-apple-ios$minimum$suffix"
    export CGO_CFLAGS="-isysroot $sdk_path -target $target"
    export CGO_LDFLAGS="$CGO_CFLAGS"
    archive="$tmp/$arch.a"
    GOOS=ios GOARCH="$go_arch" CGO_ENABLED=1 "$go_tool" build \
        -mod=readonly -trimpath -tags netgo,osusergo -buildmode=c-archive -o "$archive" .
    archives+=("$archive")
done
xcrun lipo -create "${archives[@]}" -output "$tmp/libCrateFolderShare.a"
mv "$tmp/libCrateFolderShare.a" "$out/libCrateFolderShare.a"
