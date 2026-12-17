# Run in the Debian guest as its normal desktop user.
set -eu
export LC_ALL=C
fail() { printf '%s
' "$1" >&2; exit 1; }

[ "$(id -u)" != 0 ] || fail "Paste the command in a terminal as your normal Debian user."
unit=/run/systemd/generator/mnt-ios.mount
[ -r "$unit" ] ||
    fail "Select a Files folder in Crate, then start this VM with the folder selected."
endpoint=$(sed -n 's/^What=//p' "$unit")
printf '%s
' "$endpoint" | grep -Eq '^http://10\.0\.2\.2:[0-9]+/[0-9a-f]{48}/$' &&
    grep -qx 'Where=/mnt/ios' "$unit" && grep -qx 'Type=davfs' "$unit" &&
    grep -Eq '^Options=.*conf=/run/credentials/@system/crate-davfs\.conf(,|$)' "$unit" ||
    fail "Crate's shared folder configuration is missing. Select the folder and start this VM again."
if ! awk '$5 == "/mnt/ios" && / - autofs / {found=1} END {exit !found}' /proc/self/mountinfo &&
   ! systemctl is-failed --quiet mnt-ios.automount 2>/dev/null; then
    fail "The shared folder automount is inactive. Start this VM with the folder selected."
fi

packages=""
for package in davfs2 curl wl-clipboard xclip; do
    dpkg-query -W -f='${Status}' "$package" 2>/dev/null | grep -qx 'install ok installed' ||
        packages="$packages $package"
done
clipboard_helper=/usr/local/bin/crate-clipboard
clipboard_autostart=/etc/xdg/autostart/crate-clipboard.desktop
install=0
if [ -n "$packages" ] || [ ! -x "$clipboard_helper" ] || [ ! -r "$clipboard_autostart" ] ||
   systemctl is-failed --quiet mnt-ios.mount 2>/dev/null ||
   systemctl is-failed --quiet mnt-ios.automount 2>/dev/null; then
    install=1
fi
if [ "$install" = 1 ]; then
    sudo sh -se -- "${packages# }" <<'DEBIAN_SETUP' || fail "Setup stopped during package installation or mount recovery. See the error above."
packages=$1
if [ -n "$packages" ]; then
    export DEBIAN_FRONTEND=noninteractive
    set -- -o DPkg::Lock::Timeout=60 -o Acquire::Retries=1 -o Acquire::http::Timeout=20 -o Acquire::https::Timeout=20
    apt-get "$@" update
    printf "%s\n" "davfs2 davfs2/suid_file boolean false" | debconf-set-selections
    # shellcheck disable=SC2086
    apt-get "$@" -o Dpkg::Options::=--force-confold -y --no-install-recommends --no-upgrade --no-remove install $packages </dev/null
fi
cat > /usr/local/bin/crate-clipboard <<'HELPER'
#!/bin/sh
# Put the latest text sent from the iPad on the desktop clipboard.
set -eu

unit=/run/systemd/generator/mnt-ios.mount
[ -r "$unit" ] || exit 0
endpoint=$(sed -n 's/^What=//p' "$unit")
printf '%s\n' "$endpoint" | grep -Eq '^http://10\.0\.2\.2:[0-9]+/[0-9a-f]{48}/$' || exit 0
url="${endpoint}.crate-clipboard"
runtime="${XDG_RUNTIME_DIR:-/tmp}"
work=$(mktemp -d "$runtime/crate-clipboard.XXXXXX") || exit 0
trap 'rm -rf "$work"' EXIT
trap 'exit 0' HUP INT TERM
last=""
while :; do
    if curl -qfsS --noproxy '*' --max-time 2 -D "$work/headers" -o "$work/body" "$url" 2>/dev/null; then
        version=$(sed -n 's/^[Xx]-[Cc]rate-[Cc]lipboard-[Vv]ersion: *\([0-9][0-9]*\).*/\1/p' "$work/headers" | tail -n 1 | tr -d '\r')
        if [ -n "$version" ] && [ "$version" != "$last" ]; then
            last="$version"
            if [ -s "$work/body" ]; then
                if [ -n "${WAYLAND_DISPLAY:-}" ] && command -v wl-copy >/dev/null 2>&1; then
                    wl-copy < "$work/body" >/dev/null 2>&1 || true
                elif [ -n "${DISPLAY:-}" ] && command -v xclip >/dev/null 2>&1; then
                    xclip -selection clipboard -in < "$work/body" >/dev/null 2>&1 &
                fi
            fi
        fi
    fi
    sleep 1
done
HELPER
chmod 0755 /usr/local/bin/crate-clipboard
cat > /etc/xdg/autostart/crate-clipboard.desktop <<'DESKTOP'
[Desktop Entry]
Type=Application
Name=Crate Clipboard
Comment=Copy text sent from the iPad into the desktop clipboard
Exec=/usr/local/bin/crate-clipboard
Terminal=false
NoDisplay=true
X-GNOME-Autostart-enabled=true
DESKTOP
chmod 0644 /etc/xdg/autostart/crate-clipboard.desktop
if systemctl is-failed --quiet mnt-ios.mount; then systemctl reset-failed mnt-ios.mount; fi
if systemctl is-failed --quiet mnt-ios.automount; then
    systemctl reset-failed mnt-ios.automount
    systemctl start mnt-ios.automount
fi
DEBIAN_SETUP
fi

# Enter the mount to trigger systemd. Pin the working directory with fd 3 and
# compare its mount ID and source before creating anything, including on retry.
timeout -k 5 45 sh -se -- "$endpoint" <<'CHECK_FOLDER' || fail "Shared folder verification failed. Check the messages above and retry."
cd /mnt/ios
exec 3<.
mid=$(awk '/^mnt_id:/ {print $2}' /proc/self/fdinfo/3)
awk -v mid="$mid" -v url="${1%/}" '
    $1 == mid && $5 == "/mnt/ios" {
        for (i = 7; i < NF; i++) if ($i == "-") {
            source = $(i+2); sub(/\/$/, "", source)
            if ($(i+1) ~ /^fuse(\.davfs)?$/ && source == url) found = 1
            break
        }
    }
    END { exit !found }
' /proc/self/mountinfo || { echo "The active directory does not match the selected Files folder." >&2; exit 1; }

probe=$(mktemp .crate-share-check.XXXXXXXXXX)
trap 'rm -f -- "$probe"' EXIT
trap "exit 1" HUP INT TERM
printf "%s\n" "$probe" > "$probe"
[ "$(cat -- "$probe")" = "$probe" ]
if command -v curl >/dev/null; then
    for attempt in 1 2 3 4; do
        received=$(curl -qfs --noproxy "*" --max-time 3 "$1$probe") && [ "$received" = "$probe" ] && break
        if [ "$attempt" = 4 ]; then echo "The Files server did not return the test data." >&2; exit 1; fi
        sleep 1
    done
    result="The Files server returned the data written from Linux."
else
    result="Linux read back the file through the mount. Server readback requires curl."
fi
rm -- "$probe"
trap - EXIT
printf "%s\n" "Shared folder ready at /mnt/ios. $result"
CHECK_FOLDER

printf '%s\n' "Clipboard sync installed. Restart the VM or log out and back in to the desktop to start it, then use the VM menu -> Paste iPad Clipboard."
