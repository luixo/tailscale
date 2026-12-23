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
zones=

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

validate_domains() {
    local list='^\*\.[a-z0-9.-]+( \*\.[a-z0-9.-]+)*$' zone
    local -a entries
    zones=
    [[ ${#1} -le 2048 && $1 =~ $list ]] || die "Expected a list of wildcard domains."
    # Keep wildcards quoted until the prefixes have been removed.
    read -r -a entries <<< "$1"
    for zone in "${entries[@]}"; do
        zone=${zone#*.}
        valid_name "$zone" || die "Use full DNS names without schemes or paths."
        [[ " $zones " != *" $zone "* ]] || die "Duplicate domain."
        zones="${zones:+$zones }$zone"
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
    validate_domains "$4"
}

# Ask only the matched router or MagicDNS, independent of the system search
# domains and our own overrides.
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

previous=
apply() {
    local address
    if routers | grep -Fx "$1" >/dev/null; then
        address=$(target_ip "$2" home "${1%@*}") || address=-
    else
        address=$(target_ip "$3" away 100.100.100.100) || address=-
    fi
    if [[ $address != "$previous" ]]; then
        printf '%s\n' "$address"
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
    dig +time=1 +tries=1 +short @127.0.0.1 -p "$port" -t A -q "${zones%% *}."
}

check_server() {
    local ip delay
    for delay in 0 1 1 2; do
        sleep "$delay"
        if ip=$(answer) && { valid_ip "$ip" home || valid_ip "$ip" away; }; then return; fi
    done
    die "Local DNS could not resolve the active target. Check the home router or MagicDNS."
}

check_managed_file() {
    local file=$1
    [[ -e $file || -L $file ]] || return 0
    if [[ -L $file || ! -f $file ]] || ! resolver_file | cmp -s - "$file"; then
        die "Resolver changed. Check $file before continuing."
    fi
}

# Verify the entire change before stopping the watcher or touching any files.
check_resolvers() {
    local old=$1 new=$2 file zone
    [[ ! -L $resolvers ]] || die "Unexpected resolver directory symlink."
    for zone in $old; do
        check_managed_file "$resolvers/$zone"
    done
    for zone in $new; do
        for file in "$resolvers/$zone" "$resolvers/"*."$zone"; do
            [[ ! -e $file && ! -L $file ]] || [[ " $old " == *" ${file##*/} "* ]] ||
                die "Existing DNS override: $file. Move it outside /etc/resolver first."
        done
        awk -v zone="$zone" '{
            sub(/#.*/, "")
            for (i = 2; i <= NF; i++) {
                name = tolower($i)
                sub(/\.$/, "", name)
                if (name == zone || substr(name, length(name) - length(zone)) == "." zone) exit 1
            }
        }' "$hosts" || die "Check /etc/hosts for conflicting entries for $zone."
    done
}

# Undo only the files this operation changed if a later write or removal fails.
sync_resolvers() (
    old=$1 new=$2 added='' removed=''
    # Starting and checking the new listener can take several seconds.
    [[ ! -L $resolvers ]] || die "Unexpected resolver directory symlink."
    trap '
        for zone in $added; do rm -f "$resolvers/$zone"; done
        for zone in $removed; do (set -C; resolver_file > "$resolvers/$zone"); done
    ' EXIT
    if [[ -n $new ]]; then mkdir -p "$resolvers"; fi
    for zone in $new; do
        if [[ " $old " == *" $zone "* && -f $resolvers/$zone ]]; then
            check_managed_file "$resolvers/$zone"
            continue
        fi
        (set -C; resolver_file > "$resolvers/$zone")
        added="$added $zone"
    done
    for zone in $old; do
        if [[ " $new " == *" $zone "* || ! -e $resolvers/$zone ]]; then continue; fi
        check_managed_file "$resolvers/$zone"
        rm "$resolvers/$zone"
        removed="$removed $zone"
    done
    trap - EXIT
)

check_listener() {
    [[ -x /usr/bin/perl && -x /usr/bin/dig ]] || die "Home/Away DNS requires macOS system Perl and dig."
    /usr/bin/perl -MIO::Socket::INET -e '
        my %bind = (LocalAddr => "127.0.0.1", LocalPort => shift);
        my $udp = IO::Socket::INET->new(%bind, Proto => "udp") or exit 1;
        IO::Socket::INET->new(%bind, Proto => "tcp", Listen => 1, ReuseAddr => 1) or exit 1;
    ' "$port" || die "Local DNS port $port is in use."
}

loaded() { launchctl print "system/$label" >/dev/null 2>&1; }

install_helpers() {
    install -o root -g wheel -m 755 "$0" "$helper"
    install -o root -g wheel -m 644 "$(dirname "$0")/domain-dns.pl" "$helper.pl"
}

# Reject a stale editor before stopping the watcher.
update_settings() (
    [[ -f $plist && ! -L $plist && -f $helper && ! -L $helper ]] || die "Home/Away DNS is not installed."
    old=$(plutil -extract ProgramArguments.3 raw -o - "$plist")
    [[ $old == "$1" ]] || die "Router settings changed. Reopen Home/Away DNS."
    new="${old%@*}@$2"
    lan=$(plutil -extract ProgramArguments.4 raw -o - "$plist")
    away=$(plutil -extract ProgramArguments.5 raw -o - "$plist")
    names=$(plutil -extract ProgramArguments.6 raw -o - "$plist")
    if [[ $# -ge 6 && ( $lan != "$3" || $away != "$4" ) ]]; then
        die "DNS targets changed. Reopen Home/Away DNS."
    fi
    [[ $names == "${7-$names}" ]] || die "Domains changed. Reopen Home/Away DNS."
    validate_domains "$names"
    old_zones=$zones
    new_lan=${5-$lan}
    new_away=${6-$away}
    new_names=${8-$names}
    validate "$new" "$new_lan" "$new_away" "$new_names"
    if [[ $names != "$new_names" ]]; then check_resolvers "$old_zones" "$zones"; fi
    [[ -f $helper.pl && ! -L $helper.pl ]] || die "Check the installed DNS listener."
    [[ $old != "$new" || $lan != "$new_lan" || $away != "$new_away" || $names != "$new_names" ]] || return 0

    backup=$(mktemp -d "${helper}.backup.XXXXXX")
    trap 'rm -rf "$backup"' EXIT
    cp -p "$plist" "$backup/job"
    cp -p "$helper" "$backup/watch"
    cp -p "$helper.pl" "$backup/server"
    cp -p "$plist" "$backup/new.plist"
    plutil -replace ProgramArguments.3 -string "$new" "$backup/new.plist"
    plutil -replace ProgramArguments.4 -string "$new_lan" "$backup/new.plist"
    plutil -replace ProgramArguments.5 -string "$new_away" "$backup/new.plist"
    plutil -replace ProgramArguments.6 -string "$new_names" "$backup/new.plist"
    if loaded; then launchctl bootout "system/$label"; fi
    trap '
        if loaded; then launchctl bootout "system/$label"; fi
        mv -f "$backup/job" "$plist"
        mv -f "$backup/watch" "$helper"
        mv -f "$backup/server" "$helper.pl"
        rm -rf "$backup"
        launchctl bootstrap system "$plist" || echo "Could not restart Home/Away DNS." >&2
    ' EXIT
    if [[ ! $0 -ef $helper ]]; then install_helpers; fi
    mv -f "$backup/new.plist" "$plist"
    launchctl bootstrap system "$plist"
    check_server
    if [[ $names != "$new_names" ]]; then sync_resolvers "$old_zones" "$zones"; fi
    trap - EXIT
    rm -rf "$backup"
)

[[ $(uname -s) == Darwin ]] || die "Requires macOS."
if [[ ${1:-} == routers ]]; then routers; exit; fi
if [[ ${1:-} == answer && $# == 2 ]]; then
    validate_domains "$2"
    answer
    exit
fi
if [[ ${1:-} == watch && $# == 5 ]]; then
    shift
    validate "$@"
    [[ $(id -u) != 0 ]] || die "The DNS listener must run unprivileged."
    exec /usr/bin/perl "$helper.pl" "$zones" "$port" < <(watch_network "$1" "$2" "$3")
fi
[[ $(id -u) == 0 ]] || die "Run with administrator privileges."
case "${1:-}" in
    remove)
        [[ -f $plist && ! -L $plist ]] || die "Home/Away DNS is not installed."
        validate_domains "$(plutil -extract ProgramArguments.6 raw -o - "$plist")"
        check_resolvers "$zones" ""
        sync_resolvers "$zones" ""
        if loaded; then launchctl bootout "system/$label"; fi
        rm -f "$plist" "$helper" "$helper.pl"
        exit ;;
    set-mac)
        [[ $# == 3 ]] || die "Expected saved router and new MAC."
        update_settings "$2" "$3"
        exit ;;
    update)
        [[ $# == 7 || $# == 9 ]] || die "Expected router, MAC, saved and new targets, and optional saved and new domains."
        shift
        update_settings "$@"
        exit ;;
    install) [[ $# == 5 || $# == 6 ]] || die "Expected router, Home and Away targets, domains and optional MAC." ;;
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
check_resolvers "" "$zones"
check_listener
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
    <key>UserName</key><string>nobody</string>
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
launchctl bootstrap system "$plist"
trap 'launchctl bootout "system/$label"; rm -f "$plist" "$helper" "$helper.pl"' EXIT
check_server
sync_resolvers "" "$zones"
trap - EXIT
