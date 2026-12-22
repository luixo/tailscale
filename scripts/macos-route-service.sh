#!/bin/sh
# Copyright (c) Tailscale Inc & contributors
# SPDX-License-Identifier: BSD-3-Clause
#
# Run from the directory containing the trusted, patched CLI and daemon.
set -eu
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 022

label=io.github.luixo.tailscaled-route
plist=/Library/LaunchDaemons/$label.plist
bin=/Library/TailscaleRoute
state=/var/db/$label
commit=87697454128b9cec857b2b119bae72dce6b3b93d

die() { echo "$*" >&2; exit 1; }
loaded() { launchctl print "system/$label" >/dev/null 2>&1; }

# Never remove the state directory: it holds the machine identity and preferences.
remove_service() {
    if loaded; then
        launchctl bootout "system/$label"
    fi
    rm -f "$plist" "$bin/ts" "$bin/tailscale" "$bin/tailscaled" "$bin/service"
    rmdir "$bin"
}

[ "$(uname -s)" = Darwin ] || die "This service requires macOS."
[ "$(id -u)" = 0 ] || die "Run with sudo."
case "${1:-}" in
    uninstall)
        [ ! -L "$bin" ] && [ -f "$bin/service" ] || die "No installation at $bin."
        remove_service
        echo "Service removed. Preserved identity and settings in $state."
        exit 0
        ;;
    install) ;;
    *) die "Usage: sudo sh $0 install|uninstall" ;;
esac

if loaded || [ -e "$plist" ] || [ -L "$plist" ] || [ -e "$bin" ] || [ -L "$bin" ]; then
    die "Service or files already exist. Check $plist and $bin before reinstalling."
fi
if pgrep -x tailscaled >/dev/null; then
    die "Stop the running tailscaled before installing this service."
fi
for exe in tailscale tailscaled; do
    [ -f "./$exe" ] && [ -x "./$exe" ] || die "Missing executable ./$exe"
done
if [ -e "$state" ] || [ -L "$state" ]; then
    [ ! -L "$state" ] && [ -d "$state" ] && [ "$(stat -f '%u:%Lp' "$state")" = 0:700 ] ||
        die "Expected a root-owned, mode 0700 directory at $state."
else
    mkdir -m 700 "$state"
fi

mkdir -m 755 "$bin"
trap remove_service EXIT
install -o root -g wheel -m 755 ./tailscale ./tailscaled "$bin/"
install -o root -g wheel -m 755 "$0" "$bin/service"
cat > "$bin/ts" <<EOF
#!/bin/sh
exec "$bin/tailscale" --socket="$state/tailscaled.sock" "\$@"
EOF
chmod 755 "$bin/ts"

# Catch a mix-up with the stock build before loading anything at boot.
"$bin/tailscaled" --version | grep -Fxq "  tailscale commit: $commit" || die "Unexpected daemon build."
"$bin/ts" version | grep -Fxq "  tailscale commit: $commit" || die "Unexpected CLI build."

cat > "$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$label</string>
    <key>ProgramArguments</key>
    <array>
        <string>$bin/tailscaled</string>
        <string>--statedir=$state</string>
        <string>--socket=$state/tailscaled.sock</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>TS_BIND_TO_INTERFACE_BY_ROUTE</key><string>true</string>
        <key>PATH</key><string>$PATH</string>
    </dict>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>ThrottleInterval</key><integer>15</integer>
</dict>
</plist>
EOF
chown root:wheel "$plist"
chmod 644 "$plist"
plutil -lint "$plist"
launchctl bootstrap system "$plist"

# A logged-out daemon can answer version requests before it can reach control.
for delay in 1 1 2 3 5; do
    sleep "$delay"
    if [ -S "$state/tailscaled.sock" ] && "$bin/ts" version --daemon 2>/dev/null; then
        trap - EXIT
        echo "Installed. To sign in: sudo $bin/ts up --accept-dns=false --accept-routes=false --shields-up"
        exit 0
    fi
done
die "Daemon did not answer on its private socket; rolling back installation."
