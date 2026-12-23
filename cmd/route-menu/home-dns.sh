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
resolvers=/etc/resolver
port=15353
zone=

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

valid_ip() {
    local ip='^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$'
    local a b c d
    [[ $1 =~ $ip ]] || return 1
    IFS=. read -r a b c d <<< "$1"
    (( a <= 255 && b <= 255 && c <= 255 && d <= 255 )) || return 1
    if [[ $2 == home ]]; then
        (( a == 10 || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168) ))
    else
        (( a == 100 && b >= 64 && b <= 127 ))
    fi
}

valid_name() {
    local part='[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?'
    local fqdn="^($part\.)+$part$"
    [[ ${#1} -le 253 && $1 =~ $fqdn && ! $1 =~ ^[0-9.]+$ ]]
}

validate_names() {
    local names='^[a-z0-9.-]+( [a-z0-9.-]+)*$' name
    zone=
    if [[ $1 == \*.* ]]; then
        zone=${1#*.}
        [[ $zone != *" "* ]] || die "Enter a single domain."
        set -- "$zone"
    fi
    [[ $1 =~ $names && ${#1} -le 2048 ]] || die "Enter a domain or space-separated hostnames."
    for name in $1; do
        valid_name "$name" || die "Use full DNS names without schemes or paths."
    done
}

validate() {
    local router='^([0-9]{1,3}\.){3}[0-9]{1,3}@([0-9a-f]{2}:){5}[0-9a-f]{2}$'
    [[ $1 =~ $router && $1 != *@00:00:00:00:00:00 ]] || die "Invalid router."
    if ! valid_ip "$2" home; then
        valid_name "$2" && [[ $2 == *.home.arpa ]] || die "Enter a home.arpa hostname or private LAN IPv4 address."
    fi
    if ! valid_ip "$3" away; then
        valid_name "$3" && [[ $3 == *.ts.net ]] || die "Select a Tailscale device with a MagicDNS name or IPv4 address."
    fi
    validate_names "$4"
}

# Ask only the matched router or MagicDNS, independent of the system search
# domains and our own overrides. Existing installations can still use literals.
target_ip() {
    local target=$1 side=$2 server=$3 records ip
    if valid_ip "$target" "$side"; then
        printf '%s\n' "$target"
        return
    fi
    records=$(dig +time=2 +tries=1 +short "@$server" -t A -q "$target.") || return 1
    while IFS= read -r ip; do
        if valid_ip "$ip" "$side"; then printf '%s\n' "$ip"; return; fi
    done <<< "$records"
    return 1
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
    local address
    if routers | grep -Fx "$1" >/dev/null; then
        address=$(target_ip "$2" home "${1%@*}") || address=-
    else
        address=$(target_ip "$3" away 100.100.100.100) || address=-
    fi
    if [[ $address != "$previous" ]]; then
        if [[ -n $zone ]]; then
            printf '%s\n' "$address"
        elif [[ $address == - ]]; then
            # Do not leave a stale mapping or fall through to public DNS.
            rewrite 0.0.0.0 "$4"
        else
            rewrite "$address" "$4"
        fi
        previous=$address
    fi
}

watch_network() {
    # DHCP can learn the gateway MAC after the route changes.
    while :; do
        apply "$@"
        read -r -t 30 _ || sleep 1
    done < <(notifyutil -w com.apple.system.config.network_change)
}

resolver_file() {
    printf '# %s\nnameserver 127.0.0.1\nport %s\n' "$label" "$port"
}

answer() {
    dig +time=1 +tries=1 +short @127.0.0.1 -p "$port" -t A -q "$zone."
}

check_server() {
    local ip delay
    for delay in 0 1 1 2; do
        sleep "$delay"
        if ip=$(answer) && { valid_ip "$ip" home || valid_ip "$ip" away; }; then return; fi
    done
    die "Local DNS could not resolve the active target. Check the home router or MagicDNS."
}

check_zone() {
    local file
    [[ -x /usr/bin/perl && -x /usr/bin/dig ]] || die "Domain mode requires macOS system Perl and dig."
    [[ ! -L $resolvers ]] || die "Unexpected resolver directory symlink."
    for file in "$resolvers/$zone" "$resolvers/"*."$zone"; do
        [[ ! -e $file && ! -L $file ]] || die "Existing DNS override: $file. Move it outside /etc/resolver first."
    done
    awk -v zone="$zone" '{
        sub(/#.*/, "")
        for (i = 2; i <= NF; i++) {
            name = tolower($i)
            sub(/\.$/, "", name)
            if (name == zone || substr(name, length(name) - length(zone)) == "." zone) exit 1
        }
    }' "$hosts" || die "Check /etc/hosts for conflicting entries for $zone."
    /usr/bin/perl -MIO::Socket::INET -e '
        my %bind = (LocalAddr => "127.0.0.1", LocalPort => shift);
        my $udp = IO::Socket::INET->new(%bind, Proto => "udp") or exit 1;
        IO::Socket::INET->new(%bind, Proto => "tcp", Listen => 1, ReuseAddr => 1) or exit 1;
    ' "$port" || die "Local DNS port $port is in use."
}

loaded() { launchctl print "system/$label" >/dev/null 2>&1; }

install_helpers() {
    install -o root -g wheel -m 755 "$0" "$helper"
    if [[ -n $zone ]]; then install -o root -g wheel -m 644 "$(dirname "$0")/domain-dns.pl" "$helper.pl"; fi
}

# Keep the scope fixed and reject a stale editor before stopping the watcher.
update_settings() (
    [[ -f $plist && ! -L $plist && -f $helper && ! -L $helper ]] || die "Home/Away DNS is not installed."
    old=$(plutil -extract ProgramArguments.3 raw -o - "$plist")
    [[ $old == "$1" ]] || die "Router settings changed. Reopen Home/Away DNS."
    new="${old%@*}@$2"
    lan=$(plutil -extract ProgramArguments.4 raw -o - "$plist")
    away=$(plutil -extract ProgramArguments.5 raw -o - "$plist")
    names=$(plutil -extract ProgramArguments.6 raw -o - "$plist")
    if [[ $# == 6 && ( $lan != "$3" || $away != "$4" ) ]]; then
        die "DNS targets changed. Reopen Home/Away DNS."
    fi
    new_lan=${5-$lan}
    new_away=${6-$away}
    validate "$new" "$new_lan" "$new_away" "$names"
    if [[ -n $zone && ( ! -f $helper.pl || -L $helper.pl ) ]]; then die "Check the installed DNS listener."; fi
    [[ $old != "$new" || $lan != "$new_lan" || $away != "$new_away" ]] || return 0

    backup=$(mktemp -d "${helper}.backup.XXXXXX")
    trap 'rm -rf "$backup"' EXIT
    cp -p "$plist" "$backup/job"
    cp -p "$helper" "$backup/watch"
    if [[ -n $zone ]]; then cp -p "$helper.pl" "$backup/server"; fi
    cp -p "$plist" "$backup/new.plist"
    plutil -replace ProgramArguments.3 -string "$new" "$backup/new.plist"
    plutil -replace ProgramArguments.4 -string "$new_lan" "$backup/new.plist"
    plutil -replace ProgramArguments.5 -string "$new_away" "$backup/new.plist"
    if loaded; then launchctl bootout "system/$label"; fi
    trap '
        if loaded; then launchctl bootout "system/$label"; fi
        mv -f "$backup/job" "$plist"
        mv -f "$backup/watch" "$helper"
        if [[ -n $zone ]]; then mv -f "$backup/server" "$helper.pl"; fi
        rm -rf "$backup"
        launchctl bootstrap system "$plist" || echo "Could not restart Home/Away DNS." >&2
        previous=
        if [[ -z $zone ]]; then apply "$old" "$lan" "$away" "$names"; fi
    ' EXIT
    # Older installed watchers only understand numeric addresses.
    if [[ ! $0 -ef $helper ]]; then install_helpers; fi
    mv -f "$backup/new.plist" "$plist"
    if [[ -z $zone ]]; then
        apply "$new" "$new_lan" "$new_away" "$names"
        [[ $previous != - ]] || die "Could not resolve the active DNS target."
    fi
    launchctl bootstrap system "$plist"
    if [[ -n $zone ]]; then check_server; fi
    trap - EXIT
    rm -rf "$backup"
)

[[ $(uname -s) == Darwin ]] || die "Requires macOS."
if [[ ${1:-} == routers ]]; then routers; exit; fi
if [[ ${1:-} == answer && $# == 2 ]]; then
    validate_names "$2"
    [[ -n $zone ]] || die "Expected a domain."
    answer
    exit
fi
if [[ ${1:-} == watch && $# == 5 ]]; then
    shift
    validate "$@"
    if [[ -n $zone ]]; then
        [[ $(id -u) != 0 ]] || die "The DNS listener must run unprivileged."
        exec /usr/bin/perl "$helper.pl" "$zone" "$port" < <(watch_network "$@")
    fi
    [[ $(id -u) == 0 ]] || die "Host overrides require administrator privileges."
    watch_network "$@"
fi
[[ $(id -u) == 0 ]] || die "Run with administrator privileges."
case "${1:-}" in
    remove)
        [[ -f $plist && ! -L $plist ]] || die "Home/Away DNS is not installed."
        validate_names "$(plutil -extract ProgramArguments.6 raw -o - "$plist")"
        if [[ -n $zone && ( -e $resolvers/$zone || -L $resolvers/$zone ) ]]; then
            if [[ -L $resolvers || -L $resolvers/$zone || ! -f $resolvers/$zone ]] ||
                ! resolver_file | cmp -s - "$resolvers/$zone"; then
                die "Resolver changed. Check $resolvers/$zone before removing."
            fi
            rm "$resolvers/$zone"
        fi
        if loaded; then launchctl bootout "system/$label"; fi
        if [[ -n $zone ]]; then rm -f "$helper.pl"; else rewrite "" ""; fi
        rm -f "$plist" "$helper"
        exit ;;
    set-mac)
        [[ $# == 3 ]] || die "Expected saved router and new MAC."
        update_settings "$2" "$3"
        exit ;;
    update)
        [[ $# == 7 ]] || die "Expected router, MAC, saved targets and new targets."
        update_settings "$2" "$3" "$4" "$5" "$6" "$7"
        exit ;;
    install) [[ $# == 5 || $# == 6 ]] || die "Expected router, LAN IP, Tailscale IP, hostnames and optional MAC." ;;
    *) die "Expected routers, install, update, set-mac, watch or remove." ;;
esac
shift
validate "$@"

if loaded || [[ -e $plist || -L $plist || -e $helper || -L $helper || -e $helper.pl || -L $helper.pl ]]; then
    die "Home/Away DNS already exists. Remove it before changing settings."
fi
routers | grep -Fx "$1" >/dev/null || die "Reconnect to the selected home router."
if [[ $# == 5 ]]; then
    set -- "${1%@*}@$5" "$2" "$3" "$4"
    validate "$@"
fi
user=
if [[ -n $zone ]]; then
    check_zone
    user='<key>UserName</key><string>nobody</string>'
fi
mkdir -p "${helper%/*}"
trap 'rm -f "$plist" "$helper" "$helper.pl"' EXIT
install_helpers
# All interpolated values have passed the ASCII allowlists above.
cat > "$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$label</string>
    $user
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
if [[ -n $zone ]]; then
    launchctl bootstrap system "$plist"
    trap 'launchctl bootout "system/$label"; rm -f "$plist" "$helper" "$helper.pl"' EXIT
    check_server
    mkdir -p "$resolvers"
    (set -C; resolver_file > "$resolvers/$zone")
else
    apply "$@"
    trap 'rewrite "" ""; rm -f "$plist" "$helper"' EXIT
    launchctl bootstrap system "$plist"
fi
trap - EXIT
