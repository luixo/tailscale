#!/bin/bash
# SPDX-License-Identifier: BSD-3-Clause
# Exercise the real installer and one network event at a time without privileges.
set -eEuo pipefail
trap 'echo "Home/Away DNS test failed at line $LINENO: $BASH_COMMAND" >&2' ERR
cd "$(dirname "$0")"
root=$(mktemp -d "${TMPDIR:-/tmp}/route-dns.XXXXXX")
testport=$(/usr/bin/perl -MIO::Socket::INET -e 'print IO::Socket::INET->new(LocalAddr=>"127.0.0.1", Listen=>1)->sockport')
export root testport
trap 'if [[ -f $root/pid ]]; then kill "$(cat "$root/pid")" 2>/dev/null || :; fi; rm -rf "$root"' EXIT
mkdir "$root/LaunchDaemons" "$root/resolver"
mkfifo "$root/updates"
cp domain-dns.pl "$root/"
script="$root/Route Menu.sh"
cat > "$script" <<'MOCK'
uname() { echo Darwin; }
id() { echo "${mock_uid:-0}"; }
scutil() { cat "$root/network"; }
notifyutil() { :; }
dig() {
    case "$*" in
        *"@127.0.0.1 "*) command dig "$@" ;;
        *"@10.1.2.1 -t A -q beta.home.arpa.") echo home >> "$root/lookups"; cat "$root/lan" ;;
        *"@100.100.100.100 -t A -q beta.example.ts.net.") echo away >> "$root/lookups"; cat "$root/peer" ;;
        *"@10.1.2.1 -t A -q gamma.home.arpa.") echo 10.1.2.10 ;;
        *"@100.100.100.100 -t A -q gamma.example.ts.net.") echo 100.64.0.10 ;;
        *) echo "Unexpected DNS query: $*" >&2; return 1 ;;
    esac
}
chown() { :; }
install() { cp "$7" "$8"; }
plutil() {
    if [[ -x /usr/bin/plutil ]]; then
        /usr/bin/plutil "$@"
        return
    fi
    python3 - "$@" <<'PY'
import pathlib, plistlib, sys
path = pathlib.Path(sys.argv[-1])
data = plistlib.loads(path.read_bytes())
if sys.argv[1] == "-extract":
    print(data["ProgramArguments"][int(sys.argv[2].split(".")[1])])
elif sys.argv[1] == "-replace":
    index = int(sys.argv[2].split(".")[1])
    assert index in (3, 4, 5, 6) and sys.argv[3] == "-string"
    data["ProgramArguments"][index] = sys.argv[4]
    path.write_bytes(plistlib.dumps(data))
PY
}
launchctl() {
    case $1 in
        print) [[ -e $root/loaded ]] ;;
        bootstrap)
            if [[ -e $root/fail ]]; then rm "$root/fail"; return 1; fi
            local args=() i zones
            for i in 3 4 5 6; do
                args+=("$(plutil -extract "ProgramArguments.$i" raw -o - "$plist")")
            done
            validate_domains "${args[3]}"
            /usr/bin/perl "$helper.pl" "$zones" "$port" <> "$root/updates" &
            echo "$!" > "$root/pid"
            # Like launchd, start the watcher outside the installer's EXIT trap.
            mock_uid=1 /bin/bash "$helper" watch "${args[@]}" > "$root/updates"
            # Rollback also starts a listener asynchronously. Wait before asserting its answers.
            check_server
            if [[ -f $root/conflict ]]; then
                mv "$root/conflict" "$root/resolver/late.test"
            fi
            if [[ -f $root/edited ]]; then
                mv "$root/edited" "$root/resolver/other.test"
            fi
            touch "$root/loaded" ;;
        bootout)
            if [[ -f $root/pid ]]; then
                kill "$(cat "$root/pid")"
                rm "$root/pid"
            fi
            rm "$root/loaded" ;;
        *) exit 2 ;;
    esac
}
MOCK
# The mock launch job owns the listener. Feed it one watcher event at a time.
# shellcheck disable=SC2016
sed -e 's@=/Library/@=$root/@' -e 's@^hosts=/etc/hosts@hosts=$root/hosts@' \
    -e 's@^resolvers=/etc/resolver@resolvers=$root/resolver@' -e 's/^port=15353/port=$testport/' \
    -e 's@^    exec /usr/bin/perl .*@    watch_network "$1" "$2" "$3"@' \
    -e 's/read -r -t 30 _ || sleep 1/exit 0/' home-dns.sh >> "$script"

label=io.github.luixo.route-menu.home-dns
helper=$root/PrivilegedHelperTools/$label
plist=$root/LaunchDaemons/$label.plist
router=10.1.2.1@02:12:34:56:78:ab
names='*.example.test'
args=("$router" 10.1.2.3 100.64.0.3 "$names")
run() { /bin/bash "$script" "$@"; }
reject() {
    if run install "$@" >/dev/null 2>&1; then echo "Unexpected install success" >&2; exit 1; fi
    [[ ! -e $helper && ! -e $helper.pl && ! -e $plist && ! -e $root/loaded ]]
    cmp "$root/original" "$root/hosts"
}
network() {
    echo "  NetworkSignature : IPv4.Router=10.1.2.1;IPv4.RouterHardwareAddress=$1" > "$root/network"
}
query() { dig +time=1 +tries=1 +short @127.0.0.1 -p "$testport" "$@"; }
expect() {
    local actual
    actual=$(query app.example.test. A) || { echo "$actual" >&2; return 1; }
    [[ $actual == "$1" ]] || { echo "Expected $1, got '$actual'" >&2; return 1; }
}
event() { mock_uid=1 /bin/bash "$helper" watch "$@" > "$root/updates"; }

printf '# existing\n127.0.0.1\tlocalhost  # keep me\n::1 localhost\n' > "$root/original"
cp "$root/original" "$root/hosts"
network 02:12:34:56:78:CD
reject "${args[@]}"
network 02:12:34:56:78:AB
[[ $(run routers) == "$router" ]]
reject "$router" 10.1.2.999 100.64.0.3 "$names"
reject "$router" 10.1.2.3 100.128.0.3 "$names"
reject "$router" 'beta.home.arpa</string>' beta.example.ts.net "$names"
reject "$router" beta.home.arpa beta.example.test "$names"
reject "$router" 10.1.2.3 100.64.0.3 'name.test</string>'
reject "$router" 10.1.2.3 100.64.0.3 $'one.test\n127.0.0.1 other.test'
reject "$router" 10.1.2.3 100.64.0.3 'one.test'
reject "$router" 10.1.2.3 100.64.0.3 'one.test two.test'
reject "$router" 10.1.2.3 100.64.0.3 '*.example.test other.test'
reject "$router" 10.1.2.3 100.64.0.3 'other.test *.example.test'
reject "$router" 10.1.2.3 100.64.0.3 '*.example.test *.example.test'
reject "$router" 10.1.2.3 100.64.0.3 '*.example.test *.bad.*.test'
reject "$router" 10.1.2.3 100.64.0.3 '*.example.test *.../etc/hosts'
reject "$router" 10.1.2.3 100.64.0.3 '*.test'
reject "$router" 10.1.2.3 100.64.0.3 '*.../etc/hosts'
reject "${args[@]}" 'invalid'
touch "$root/fail"
reject "${args[@]}"
[[ ! -e $root/fail ]]
echo "10.9.8.7 other.test ONE.EXAMPLE.TEST." >> "$root/hosts"
if run install "${args[@]}" 2>/dev/null; then exit 1; fi
grep -q 'ONE.EXAMPLE.TEST' "$root/hosts"
cp "$root/original" "$root/hosts"
other=02:12:34:56:78:cd
run install "${args[@]}" "$other"
expect 100.64.0.3
grep -Fq "10.1.2.1@$other" "$plist"
run remove
run install "${args[@]}"
[[ -f $plist && -f $root/loaded ]]
grep -Fq '<string>nobody</string>' "$plist"
if run watch "${args[@]}" 2>/dev/null; then exit 1; fi
expect 10.1.2.3
cp "$plist" "$root/before"
if run set-mac "$router" 00:00:00:00:00:00 2>/dev/null; then exit 1; fi
if run set-mac "10.1.2.1@$other" "$other" 2>/dev/null; then exit 1; fi
cmp "$root/before" "$plist"
touch "$root/fail"
if run set-mac "$router" "$other"; then exit 1; fi
cmp "$root/before" "$plist"
[[ -f $root/loaded && ! -e $root/fail ]]
expect 10.1.2.3
run set-mac "$router" "$other"
[[ -f $root/loaded ]]
grep -Fq "10.1.2.1@$other" "$plist"
grep -Fq "$names" "$plist"
expect 100.64.0.3
run set-mac "10.1.2.1@$other" "${router#*@}"
expect 10.1.2.3
network 02:12:34:56:78:CD
event "${args[@]}"
expect 100.64.0.3
: > "$root/network"
event "${args[@]}"
expect 100.64.0.3
network 02:12:34:56:78:AB
event "${args[@]}"
expect 10.1.2.3
echo '# added later' >> "$root/hosts"
echo '# added later' >> "$root/original"
run remove
cmp "$root/original" "$root/hosts"
[[ ! -e $helper && ! -e $plist && ! -e $root/loaded ]]

named=("$router" beta.home.arpa beta.example.ts.net "$names")
echo 10.1.2.7 > "$root/lan"
echo 100.64.1.8 > "$root/peer"
run install "${named[@]}"
expect 10.1.2.7
echo 10.1.2.9 > "$root/lan"
event "${named[@]}"
expect 10.1.2.9
echo 203.0.113.1 > "$root/lan"
event "${named[@]}"
query app.example.test. A +noshort +noall +comments | grep -q 'status: SERVFAIL'
network 02:12:34:56:78:CD
event "${named[@]}"
expect 100.64.1.8
echo 10.1.2.7 > "$root/peer"
event "${named[@]}"
query app.example.test. A +noshort +noall +comments | grep -q 'status: SERVFAIL'
echo 100.64.1.9 > "$root/peer"
event "${named[@]}"
expect 100.64.1.9
[[ $(cat "$root/lookups") == $'home\nhome\nhome\naway\naway\naway' ]]
change=("$router" "${router#*@}" beta.home.arpa beta.example.ts.net gamma.home.arpa gamma.example.ts.net)
cp "$plist" "$root/before"
echo '# previous watcher' >> "$helper"
touch "$root/fail"
if run update "${change[@]}"; then exit 1; fi
cmp "$root/before" "$plist"
grep -Fq 'previous watcher' "$helper"
expect 100.64.1.9
run update "${change[@]}"
expect 100.64.0.10
cmp "$script" "$helper"
if run update "${change[@]}" 2>/dev/null; then exit 1; fi
if run update "$router" "$other" gamma.home.arpa gamma.example.ts.net invalid gamma.example.ts.net 2>/dev/null; then exit 1; fi
expect 100.64.0.10
run remove
network 02:12:34:56:78:AB
echo 10.1.2.3 > "$root/lan"
echo 100.64.0.3 > "$root/peer"

resolver=$root/resolver/example.test
echo 'nameserver 10.1.2.1' > "$resolver"
reject "${named[@]}"
grep -Fq 'nameserver 10.1.2.1' "$resolver"
rm "$resolver"
run install "${named[@]}"
grep -Fxq 'nameserver 127.0.0.1' "$resolver"
grep -Fxq "port $testport" "$resolver"
cmp "$root/original" "$root/hosts"
[[ $(run answer '*.example.test') == 10.1.2.3 ]]
[[ $(query "new-$$.example.test." A) == 10.1.2.3 ]]
[[ $(query nested.deep.Example.test. A +tcp) == 10.1.2.3 ]]
[[ -z $(query example.test. AAAA) ]]
[[ -z $(query example.test. TXT) ]]
query notexample.test. A +noshort +noall +comments | grep -q 'status: REFUSED'
query example.test.invalid. A +noshort +noall +comments | grep -q 'status: REFUSED'
echo '-' > "$root/updates"
query new.example.test. A +noshort +noall +comments | grep -q 'status: SERVFAIL'
echo '100.64.0.3' > "$root/updates"
[[ $(query next.example.test. A) == 100.64.0.3 ]]
run update "${change[@]}"
[[ $(run answer '*.example.test') == 10.1.2.10 ]]
run set-mac "$router" "$other"
[[ $(run answer '*.example.test') == 100.64.0.10 ]]
[[ $(query fresh.example.test. A) == 100.64.0.10 ]]
cp "$resolver" "$root/managed"
echo '# local edit' >> "$resolver"
if run remove 2>/dev/null; then exit 1; fi
grep -Fq 'local edit' "$resolver"
cp "$root/managed" "$resolver"
run remove
cmp "$root/original" "$root/hosts"
[[ ! -e $resolver && ! -e $helper.pl && ! -e $helper && ! -e $plist && ! -e $root/loaded ]]

# All domains share a watcher. An invalid list must leave every resolver intact.
rules='*.example.test *.other.test'
second=$root/resolver/other.test
multi=("$router" beta.home.arpa beta.example.ts.net "$rules")
edit=("$router" "${router#*@}" beta.home.arpa beta.example.ts.net beta.home.arpa beta.example.ts.net)
network 02:12:34:56:78:AB
echo "nameserver 10.1.2.1" > "$second"
reject "${multi[@]}"
[[ ! -e $resolver ]]
grep -Fxq "nameserver 10.1.2.1" "$second"
rm "$second"
run install "${multi[@]}"
cmp "$resolver" "$second"
[[ $(query example.test. A) == 10.1.2.3 ]]
[[ $(query other.test. A +tcp) == 10.1.2.3 ]]
[[ $(query nested.new.OTHER.test. A) == 10.1.2.3 ]]
query notother.test. A +noshort +noall +comments | grep -q 'status: REFUSED'
echo '100.64.0.3' > "$root/updates"
[[ $(query new.example.test. A) == 100.64.0.3 ]]
[[ $(query new.other.test. A +tcp) == 100.64.0.3 ]]
cp "$plist" "$root/before"
if run update "${edit[@]}" '*.example.test' '*.new.test' 2>/dev/null; then exit 1; fi
if run update "${edit[@]}" "$rules" 'one.test' 2>/dev/null; then exit 1; fi
echo "10.1.2.3 sub.new.test" >> "$root/hosts"
if run update "${edit[@]}" "$rules" '*.other.test *.new.test' 2>/dev/null; then exit 1; fi
cp "$root/original" "$root/hosts"
cmp "$root/before" "$plist"
[[ $(query other.test. A) == 100.64.0.3 ]]

# A resolver created between preflight and writing must survive rollback.
echo "unrelated" > "$root/conflict"
if run update "${edit[@]}" "$rules" '*.new.test *.late.test' 2>/dev/null; then exit 1; fi
cmp "$root/before" "$plist"
cmp "$resolver" "$second"
[[ ! -e $root/resolver/new.test ]]
grep -Fxq "unrelated" "$root/resolver/late.test"
[[ $(run answer "$rules") == 10.1.2.3 ]]
[[ $(query other.test. A) == 10.1.2.3 ]]

# An edit to a file about to be removed must also survive. Restore the first
# resolver if the second changes while the replacement listener is starting.
echo "changed during save" > "$root/edited"
if run update "${edit[@]}" "$rules" '*.new.test' 2>/dev/null; then exit 1; fi
cmp "$root/before" "$plist"
cmp "$root/managed" "$resolver"
grep -Fxq "changed during save" "$second"
[[ ! -e $root/resolver/new.test ]]
cp "$resolver" "$second"
[[ $(run answer "$rules") == 10.1.2.3 ]]

new_rules='*.other.test *.new.test'
run update "${edit[@]}" "$rules" "$new_rules"
[[ ! -e $resolver ]]
cmp "$second" "$root/resolver/new.test"
[[ $(query fresh.new.test. A) == 10.1.2.3 ]]
query example.test. A +noshort +noall +comments | grep -q 'status: REFUSED'
run update "${change[@]}" "$new_rules" "$new_rules"
[[ $(query app.other.test. A) == 10.1.2.10 ]]
[[ $(query new.test. A +tcp) == 10.1.2.10 ]]
echo "# local change" >> "$root/resolver/new.test"
if run remove 2>/dev/null; then exit 1; fi
[[ -f $second && -e $root/loaded ]]
cp "$second" "$root/resolver/new.test"
run remove
[[ ! -e $second && ! -e $root/resolver/new.test && ! -e $root/loaded ]]
grep -Fxq "unrelated" "$root/resolver/late.test"
cmp "$root/original" "$root/hosts"
echo "Home/Away DNS tests passed"
