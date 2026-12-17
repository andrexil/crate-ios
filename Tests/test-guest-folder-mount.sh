#!/bin/sh
# Run on Linux with Swift and systemd 254+. To split across machines, pipe
# this script's --generate output from a Swift host into --verify on Linux.
set -eu
case "${1:-}" in
    --generate)
        source_file="$(dirname "$0")/../Sources/Crate/Engine/GuestFolderMount.swift"
        (cat "$source_file"; cat <<'SWIFT'
let endpoint = URL(string: "http://10.0.2.2:27841/abc123/")!
precondition(GuestFolderMount.kernelArgument(endpoint: URL(string: "http://10.0.2.2:27841/")!) == nil)
print(GuestFolderMount.kernelArgument(endpoint: endpoint)!)
SWIFT
        ) | swift -
        ;;
    --verify)
        IFS= read -r cmdline
        out=$(mktemp -d)
        trap 'rm -rf "$out"' EXIT
        mkdir "$out/normal" "$out/early" "$out/late"
        generator=/usr/lib/systemd/system-generators/systemd-fstab-generator
        SYSTEMD_PROC_CMDLINE="$cmdline" "$generator" "$out/normal" "$out/early" "$out/late"
        unit="$out/normal/mnt-ios.mount"
        grep -qx 'What=http://10\.0\.2\.2:27841/abc123/' "$unit"
        grep -qx 'Where=/mnt/ios' "$unit"
        grep -qx 'Type=davfs' "$unit"
        grep -qx 'TimeoutSec=10s' "$unit"
        grep -q 'conf=/run/credentials/@system/crate-davfs.conf' "$unit"
        test -L "$out/normal/remote-fs.target.wants/mnt-ios.automount"
        test ! -e "$out/normal/remote-fs.target.requires/mnt-ios.mount"
        ;;
    "") sh "$0" --generate | sh "$0" --verify ;;
    *) exit 2 ;;
esac
