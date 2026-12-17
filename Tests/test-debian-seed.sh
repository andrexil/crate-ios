#!/bin/sh
# Generate fixture seeds on macOS with Swift, then validate the same files
# on Debian with cloud-init, Python 3 and mtools.
set -eu
case "${1:-}" in
    --generate)
        out=$2
        mkdir -p "$out"
        source_file="$(dirname "$0")/../Sources/Crate/Install/SeedDisk.swift"
        (cat "$source_file"; cat <<'SWIFT'
let directory = URL(fileURLWithPath: CommandLine.arguments[1])
let instance = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
for id in ["debian", "ubuntu", "arch"] {
    let seed = SeedDisk(user: "tester", password: "fixture", hostname: "crate-test",
                        timeZone: "UTC", vendorData: "#cloud-config\n# {{user}}\n", distributionID: id)
    try seed.write(to: directory.appendingPathComponent(id + ".img"), instance: instance)
}
SWIFT
        ) | swift -enable-bare-slash-regex - "$out"
        ;;
    --verify)
        for id in debian ubuntu arch; do
            image="$2/$id.img"
            for name in user-data vendor-data meta-data; do
                mcopy -o -i "$image" "::/$name" "$2/$id-$name"
            done
            cloud-init schema --config-file "$2/$id-user-data"
        done
        python3 - "$2" <<'PY'
import pathlib, sys, yaml

out = pathlib.Path(sys.argv[1])
def read(distro, name):
    return (out / (distro + "-" + name)).read_text()

for distro in ("debian", "ubuntu", "arch"):
    cfg = yaml.safe_load(read(distro, "user-data"))
    assert cfg["users"][0]["name"] == "tester"
    assert read(distro, "vendor-data") == "#cloud-config\n# tester\n"
    assert yaml.safe_load(read(distro, "meta-data"))["instance-id"] == "00000000-0000-4000-8000-000000000001"
    if distro == "debian":
        assert cfg["packages"] == ["davfs2"] and cfg["package_update"] is True
        assert cfg["package_upgrade"] is False
        assert cfg["apt"]["debconf_selections"]["davfs2"] == "davfs2 davfs2/suid_file boolean false"
    else:
        assert not {"packages", "package_update", "package_upgrade", "apt"}.intersection(cfg)
PY
        ;;
    *) echo "usage: $0 --generate DIRECTORY | --verify DIRECTORY" >&2; exit 2 ;;
esac
