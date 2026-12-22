#!/bin/sh
# Copyright (c) Tailscale Inc & contributors
# SPDX-License-Identifier: BSD-3-Clause
#
# Run from the directory containing a trusted macOS CLI and daemon.
set -eu
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 022

label=io.github.luixo.tailscaled-route
plist=/Library/LaunchDaemons/$label.plist
bin=/Library/TailscaleRoute
state=/var/db/$label
socket=$state/tailscaled.sock
menu_user=

die() { echo "$*" >&2; exit 1; }
loaded() { launchctl print "system/$label" >/dev/null 2>&1; }

# Never remove the state directory: it holds the machine identity and preferences.
remove_service() {
    if loaded; then
        launchctl bootout "system/$label"
    fi
    if [ -d "$bin/run" ] && [ ! -L "$bin/run" ]; then
        rm -f "$bin/run/tailscaled.sock"
        rmdir "$bin/run"
    fi
    rm -f "$plist" "$bin/ts" "$bin/tailscale" "$bin/tailscaled" "$bin/service"
    rmdir "$bin"
}

[ "$(uname -s)" = Darwin ] || die "This service requires macOS."
[ "$(id -u)" = 0 ] || die "Run with sudo."
case "$#:$*" in
    1:uninstall)
        [ ! -L "$bin" ] && [ -f "$bin/service" ] || die "No installation at $bin."
        remove_service
        echo "Service removed. Preserved identity and settings in $state."
        exit 0
        ;;
    1:install) ;;
    "2:install --menu")
        [ "${SUDO_UID:-0}" != 0 ] || die "Run install --menu with sudo from your own account."
        menu_user=$(id -un "$SUDO_UID")
        socket=$bin/run/tailscaled.sock
        ;;
    *) die "Usage: sudo sh $0 install [--menu] | uninstall" ;;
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
if [ -n "$menu_user" ]; then
    # Only the socket lives here. tailscaled checks the connecting user's UID.
    mkdir -m 700 "$bin/run"
    chmod +a "user:$menu_user allow search" "$bin/run"
fi
install -o root -g wheel -m 755 ./tailscale ./tailscaled "$bin/"
install -o root -g wheel -m 755 "$0" "$bin/service"
cat > "$bin/ts" <<EOF
#!/bin/sh
exec "$bin/tailscale" --socket="$socket" "\$@"
EOF
chmod 755 "$bin/ts"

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
        <string>--socket=$socket</string>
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
    if [ -S "$socket" ] && "$bin/ts" version --daemon 2>/dev/null; then
        trap - EXIT
        echo "Installed. To sign in: sudo $bin/ts up --accept-dns=false --accept-routes=false --shields-up"
        exit 0
    fi
done
die "Daemon did not answer on its private socket; rolling back installation."
