#!/bin/bash
# SPDX-License-Identifier: BSD-3-Clause
# Installed separately from tailscaled. The launch job only reads root-owned files.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
umask 022

label=io.github.luixo.route-menu.home-dns
plist=/Library/LaunchDaemons/$label.plist
helper=/Library/PrivilegedHelperTools/$label
hosts=/etc/hosts

die() { echo "$*" >&2; exit 1; }

# Physical services publish both values together, even if a VPN owns the default route.
routers() {
    echo 'show State:/Network/Service/.*/IPv4 pattern' | scutil |
        awk '$1 == "NetworkSignature" && $2 == ":" && $3 ~ /^IPv4\.Router=/ {
            sub(/^IPv4\.Router=/, "", $3)
            sub(/;IPv4\.RouterHardwareAddress=/, "@", $3)
            print tolower($3)
        }' | sort -u
}

validate_ip() {
    local ip='^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$'
    local a b c d
    [[ $1 =~ $ip ]] || die "Enter IPv4 addresses."
    IFS=. read -r a b c d <<< "$1"
    (( a <= 255 && b <= 255 && c <= 255 && d <= 255 )) || die "Invalid IPv4 address."
    if [[ $2 == home ]]; then
        (( a == 10 || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168) )) ||
            die "Use a private LAN address."
    else
        (( a == 100 && b >= 64 && b <= 127 )) || die "Use a Tailscale IPv4 address."
    fi
}

validate() {
    local router='^([0-9]{1,3}\.){3}[0-9]{1,3}@([0-9a-f]{2}:){5}[0-9a-f]{2}$'
    local part='[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?'
    local fqdn="^($part\.)+$part$"
    local names='^[a-z0-9.-]+( [a-z0-9.-]+)*$' name
    [[ $1 =~ $router && $1 != *@00:00:00:00:00:00 ]] || die "Invalid router."
    validate_ip "$2" home
    validate_ip "$3" away
    [[ $4 =~ $names && ${#4} -le 2048 ]] || die "Enter space-separated hostnames."
    for name in $4; do
        [[ ${#name} -le 253 && $name =~ $fqdn && ! $name =~ ^[0-9.]+$ ]] ||
            die "Use full hostnames without schemes, paths or wildcards."
    done
}

# Update only tagged lines. Preserve permissions and avoid replacing concurrent edits.
rewrite() (
    [[ -f $hosts && ! -L $hosts && -z $(tail -c 1 "$hosts") ]] ||
        die "Expected a regular /etc/hosts ending in a newline."
    work=$(mktemp -d "${hosts}.route.XXXXXX")
    trap 'rm -rf "$work"' EXIT
    cp -p "$hosts" "$work/before"
    cp -p "$work/before" "$work/after"
    awk -v tag="# $label" -v ip="$1" -v names="$2" '
        BEGIN {
            count = split(names, list, " ")
            for (i = 1; i <= count; i++) wanted[list[i]] = 1
        }
        NF == 4 && $1 ~ /^[0-9.]+$/ && $3 " " $4 == tag { next }
        {
            print
            for (i = 2; i <= NF; i++) {
                if ($1 ~ /^#/ || $i ~ /^#/) break
                name = tolower($i)
                sub(/\.$/, "", name)
                if (name in wanted) conflict = 1
            }
        }
        END {
            if (conflict) exit 1
            for (i = 1; i <= count; i++) print ip, list[i], tag
        }
    ' "$work/before" > "$work/after" || die "Check for conflicting entries in /etc/hosts."
    if ! cmp -s "$work/before" "$work/after"; then
        cmp -s "$hosts" "$work/before" || die "/etc/hosts changed. Try again."
        mv -f "$work/after" "$hosts"
    fi
)

previous=
apply() {
    local address=$3
    if routers | grep -Fx "$1" >/dev/null; then address=$2; fi
    if [[ $address != "$previous" ]]; then
        rewrite "$address" "$4"
        previous=$address
    fi
}

loaded() { launchctl print "system/$label" >/dev/null 2>&1; }

# Existing installations already accept the new router signature in watch mode.
set_mac() (
    [[ -f $plist && ! -L $plist && -f $helper && ! -L $helper ]] || die "Home/Away DNS is not installed."
    old=$(plutil -extract ProgramArguments.3 raw -o - "$plist")
    [[ $old == "$1" ]] || die "Router settings changed. Reopen Home/Away DNS."
    new="${old%@*}@$2"
    lan=$(plutil -extract ProgramArguments.4 raw -o - "$plist")
    away=$(plutil -extract ProgramArguments.5 raw -o - "$plist")
    names=$(plutil -extract ProgramArguments.6 raw -o - "$plist")
    validate "$new" "$lan" "$away" "$names"
    [[ $old != "$new" ]] || return 0

    backup=$(mktemp "${plist}.backup.XXXXXX")
    trap 'rm -f "$backup"' EXIT
    cp -p "$plist" "$backup"
    if loaded; then launchctl bootout "system/$label"; fi
    trap '
        mv -f "$backup" "$plist"
        launchctl bootstrap system "$plist" || echo "Could not restart Home/Away DNS." >&2
        previous=
        apply "$old" "$lan" "$away" "$names"
    ' EXIT
    plutil -replace ProgramArguments.3 -string "$new" "$plist"
    apply "$new" "$lan" "$away" "$names"
    launchctl bootstrap system "$plist"
    trap - EXIT
    rm -f "$backup"
)

[[ $(uname -s) == Darwin ]] || die "Requires macOS."
if [[ ${1:-} == routers ]]; then routers; exit; fi
[[ $(id -u) == 0 ]] || die "Run with administrator privileges."
case "${1:-}" in
    remove)
        [[ -f $plist && ! -L $plist ]] || die "Home/Away DNS is not installed."
        if loaded; then launchctl bootout "system/$label"; fi
        rewrite "" ""
        rm -f "$plist" "$helper"
        exit ;;
    set-mac)
        [[ $# == 3 ]] || die "Expected saved router and new MAC."
        set_mac "$2" "$3"
        exit ;;
    install) [[ $# == 5 || $# == 6 ]] || die "Expected router, LAN IP, Tailscale IP, hostnames and optional MAC." ;;
    watch) [[ $# == 5 ]] || die "Expected router, LAN IP, Tailscale IP and hostnames." ;;
    *) die "Expected routers, install, set-mac, watch or remove." ;;
esac
mode=$1
shift
validate "$@"

if [[ $mode == watch ]]; then
    # Recheck periodically too: DHCP can learn the gateway MAC after the route changes.
    while :; do
        apply "$@"
        read -r -t 30 _ || sleep 1
    done < <(notifyutil -w com.apple.system.config.network_change)
fi

if loaded || [[ -e $plist || -L $plist || -e $helper || -L $helper ]]; then
    die "Home/Away DNS already exists. Remove it before changing settings."
fi
routers | grep -Fx "$1" >/dev/null || die "Reconnect to the selected home router."
if [[ $# == 5 ]]; then
    set -- "${1%@*}@$5" "$2" "$3" "$4"
    validate "$@"
fi
mkdir -p "${helper%/*}"
install -o root -g wheel -m 755 "$0" "$helper"
trap 'rm -f "$plist" "$helper"' EXIT
# All interpolated values have passed the ASCII allowlists above.
cat > "$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$label</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string><string>$helper</string><string>watch</string>
        <string>$1</string><string>$2</string><string>$3</string><string>$4</string>
    </array>
    <key>KeepAlive</key><true/>
</dict>
</plist>
EOF
chown root:wheel "$plist"
chmod 644 "$plist"
plutil -lint "$plist"
apply "$@"
trap 'rewrite "" ""; rm -f "$plist" "$helper"' EXIT
launchctl bootstrap system "$plist"
trap - EXIT
