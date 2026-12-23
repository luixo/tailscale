#!/bin/bash
# SPDX-License-Identifier: BSD-3-Clause
# Exercise the real installer and one network event at a time without privileges.
set -euo pipefail
cd "$(dirname "$0")"
root=$(mktemp -d "${TMPDIR:-/tmp}/route-dns.XXXXXX")
export root
trap 'rm -rf "$root"' EXIT
mkdir "$root/LaunchDaemons"
script="$root/Route Menu.sh"
cat > "$script" <<'MOCK'
uname() { echo Darwin; }
id() { echo 0; }
scutil() { cat "$root/network"; }
notifyutil() { :; }
chown() { :; }
install() { cp "$7" "$8"; }
plutil() { if [[ -x /usr/bin/plutil ]]; then /usr/bin/plutil "$@"; fi; }
launchctl() {
    case $1 in
        print) [[ -e $root/loaded ]] ;;
        bootstrap) [[ ! -e $root/fail ]] && touch "$root/loaded" ;;
        bootout) rm "$root/loaded" ;;
        *) exit 2 ;;
    esac
}
MOCK
# Expand $root in the generated script.
# shellcheck disable=SC2016
sed -e 's@=/Library/@=$root/@' -e 's@^hosts=/etc/hosts@hosts=$root/hosts@' \
    -e 's/read -r -t 30 _ || sleep 1/exit 0/' home-dns.sh >> "$script"

label=io.github.luixo.route-menu.home-dns
helper=$root/PrivilegedHelperTools/$label
plist=$root/LaunchDaemons/$label.plist
router=10.1.2.1@02:12:34:56:78:ab
names="one.example.test two.example.test"
args=("$router" 10.1.2.3 100.64.0.3 "$names")
run() { /bin/bash "$script" "$@"; }
reject() {
    if run install "$@" >/dev/null 2>&1; then echo "Unexpected install success" >&2; exit 1; fi
    [[ ! -e $helper && ! -e $plist && ! -e $root/loaded ]]
    cmp "$root/original" "$root/hosts"
}
network() {
    echo "  NetworkSignature : IPv4.Router=10.1.2.1;IPv4.RouterHardwareAddress=$1" > "$root/network"
}
expect() {
    { cat "$root/original"; for name in $names; do echo "$1 $name # $label"; done; } | cmp - "$root/hosts"
}

printf '# existing\n127.0.0.1\tlocalhost  # keep me\n::1 localhost\n' > "$root/original"
cp "$root/original" "$root/hosts"
network 02:12:34:56:78:CD
reject "${args[@]}"
network 02:12:34:56:78:AB
[[ $(run routers) == "$router" ]]
reject "$router" 10.1.2.999 100.64.0.3 "$names"
reject "$router" 10.1.2.3 100.128.0.3 "$names"
reject "$router" 10.1.2.3 100.64.0.3 'name.test</string>'
reject "$router" 10.1.2.3 100.64.0.3 $'one.test\n127.0.0.1 other.test'
reject "$router" 10.1.2.3 100.64.0.3 '*.example.test'
touch "$root/fail"
reject "${args[@]}"
rm "$root/fail"
echo "10.9.8.7 other.test ONE.EXAMPLE.TEST." >> "$root/hosts"
if run install "${args[@]}" 2>/dev/null; then exit 1; fi
grep -q 'ONE.EXAMPLE.TEST' "$root/hosts"
cp "$root/original" "$root/hosts"
run install "${args[@]}"
[[ -f $plist && -f $root/loaded ]]
expect 10.1.2.3
network 02:12:34:56:78:CD
/bin/bash "$helper" watch "${args[@]}"
expect 100.64.0.3
: > "$root/network"
/bin/bash "$helper" watch "${args[@]}"
expect 100.64.0.3
network 02:12:34:56:78:AB
/bin/bash "$helper" watch "${args[@]}"
expect 10.1.2.3
echo '# added later' >> "$root/hosts"
echo '# added later' >> "$root/original"
run remove
cmp "$root/original" "$root/hosts"
[[ ! -e $helper && ! -e $plist && ! -e $root/loaded ]]
echo "Home/Away DNS tests passed"
