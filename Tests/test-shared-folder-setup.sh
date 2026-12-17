#!/bin/sh
# Drive the actual clipboard payload with isolated Debian command and mount fixtures.
set -eu
payload=$(dirname "$0")/../Resources/SharedFolderSetup.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export state="$tmp"
mkdir "$state/bin" "$state/selected"
export url=http://10.0.2.2:24040/0123456789abcdef0123456789abcdef0123456789abcdef/
export real_mktemp
real_mktemp=$(command -v mktemp)
sed -e "s|^cd /mnt/ios$|cd \"\$state/selected\"|" \
    -e "s|/run/systemd/generator/mnt-ios.mount|$state/unit|" \
    -e "s|/proc/self/fdinfo/3|$state/fdinfo|" \
    -e "s|/proc/self/mountinfo|$state/mountinfo|" "$payload" > "$state/payload"

cat > "$state/bin/stub" <<'STUB'
#!/bin/sh
set -eu
case ${0##*/} in
    id) echo 1000 ;;
    sudo) echo sudo >> "$state/log"; exec "$@" ;;
    dpkg-query) test -f "$state/installed" && printf 'install ok installed' ;;
    debconf-set-selections) grep -qx 'davfs2 davfs2/suid_file boolean false' ;;
    apt-get)
        test "$DEBIAN_FRONTEND" = noninteractive
        printf '%s\n' "$*" >> "$state/log"
        test ! -f "$state/apt-fail"
        case " $* " in *" install davfs2 ") test ! -f "$state/install-fail" ;; esac
        case " $* " in *" install davfs2 ") touch "$state/installed" ;; esac
        ;;
    systemctl)
        case "$1" in
            cat) cat "$state/unit" ;;
            is-active) test ! -f "$state/$3.failed" && test -f "$state/unit" ;;
            is-failed) test -f "$state/$3.failed" ;;
            reset-failed) rm -f "$state/$2.failed"; echo "reset $2" >> "$state/log" ;;
            start) echo "start $2" >> "$state/log" ;;
            *) exit 1 ;;
        esac
        ;;
    timeout) test "$1 $2 $3" = '-k 5 45'; shift 3; exec "$@" ;;
    mktemp) echo probe >> "$state/log"; exec "$real_mktemp" "$@" ;;
    curl)
        test "$1 $2 $3 $4 $5" = '-qfs --noproxy * --max-time 3'
        case "$6" in "$url".crate-share-check.*) ;; *) exit 1 ;; esac
        if test -f "$state/stale"; then echo wrong; else cat "${6#"$url"}"; fi
        ;;
    sleep) : ;;
esac
STUB
chmod +x "$state/bin/stub"
for cmd in id sudo dpkg-query debconf-set-selections apt-get systemctl timeout mktemp curl sleep; do
    ln -s stub "$state/bin/$cmd"
done
export PATH="$state/bin:$PATH"
printf 'What=%s\nWhere=/mnt/ios\nType=davfs\nOptions=nodev,conf=/run/credentials/@system/crate-davfs.conf\n' "$url" > "$state/unit"
echo 'mnt_id: 85' > "$state/fdinfo"
printf '84 11 0:41 / /mnt/ios rw - autofs systemd-1 rw\n85 84 0:45 / /mnt/ios rw - fuse %s rw\n' "$url" > "$state/mountinfo"
cp "$state/mountinfo" "$state/expected"
echo keep > "$state/selected/existing"
touch "$state/mnt-ios.mount.failed"

# The Swift clipboard wrapper quotes the source as one sh -c argument. The
# shell must preserve every embedded apostrophe and newline, including here-docs.
quoted=$(sed "s/'/'\"'\"'/g" "$state/payload")
command="sh -c '$quoted'"
run() { sh -c "$command" > "$state/result" 2>&1; }
fails() { ! run; }
no_probe() { ! grep -qx probe "$state/log"; }
clean() { test "$(ls -A "$state/selected")" = existing && test "$(cat "$state/selected/existing")" = keep; }

run
test "$(grep -cx sudo "$state/log")" = 1
grep -q -- '--no-upgrade --no-remove install davfs2' "$state/log"
grep -q -- 'Dpkg::Options::=--force-confold' "$state/log"
grep -qx 'reset mnt-ios.mount' "$state/log"
grep -q 'Files server returned the data' "$state/result"
clean
: > "$state/log"
run
test "$(cat "$state/log")" = probe
clean

touch "$state/mnt-ios.mount.failed"
: > "$state/log"
run
test "$(grep -cx sudo "$state/log")" = 1
grep -qx 'reset mnt-ios.mount' "$state/log"
! grep -Eq 'update|install davfs2' "$state/log"
clean

: > "$state/log"
mv "$state/unit" "$state/unit.off"
fails
test ! -s "$state/log"
mv "$state/unit.off" "$state/unit"

: > "$state/log"
rm "$state/installed"
touch "$state/apt-fail"
fails
no_probe
test ! -f "$state/installed"
rm "$state/apt-fail"
touch "$state/install-fail"
fails
no_probe
test ! -f "$state/installed"
rm "$state/install-fail"
touch "$state/installed"

for incorrect in bare different wrongid; do
    : > "$state/log"
    case "$incorrect" in
        bare) echo '85 1 8:1 / / rw - ext4 /dev/vda rw' > "$state/mountinfo" ;;
        different) sed 's/24040/24041/' "$state/expected" > "$state/mountinfo" ;;
        wrongid) sed 's/^85 84/86 84/' "$state/expected" > "$state/mountinfo" ;;
    esac
    fails
    no_probe
    clean
done
cp "$state/expected" "$state/mountinfo"
touch "$state/stale"
fails
grep -q 'server did not return the test data' "$state/result"
clean
rm "$state/stale"
mkdir "$state/no-curl"
for cmd in sh awk cat grep sed rm id systemctl dpkg-query mktemp timeout; do
    ln -s "$(command -v "$cmd")" "$state/no-curl/$cmd"
done
(PATH="$state/no-curl"; run)
grep -q 'Server readback requires curl' "$state/result"
clean
printf '%s\n' 'Debian shared folder setup checks passed.'
