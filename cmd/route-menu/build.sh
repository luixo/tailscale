#!/bin/sh
# SPDX-License-Identifier: BSD-3-Clause
set -eu

[ "$(uname -s)" = Darwin ] || { echo "Build Route Menu on macOS 13 or later." >&2; exit 1; }
[ "$(id -u)" != 0 ] || { echo "Run this as your login user, without sudo." >&2; exit 1; }
case "${1:-}" in
    ""|install) ;;
    *) echo "Usage: $0 [install]" >&2; exit 1 ;;
esac

src=$(dirname "$0")
app="$PWD/dist/Route Menu.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$src/Info.plist" "$app/Contents/"
/bin/bash -n "$src/home-dns.sh"
cp "$src/home-dns.sh" "$src/domain-dns.pl" "$app/Contents/Resources/"
plutil -lint "$app/Contents/Info.plist"
xcrun swiftc -O -parse-as-library -target "$(uname -m)-apple-macosx13.0" \
    "$src/Service.swift" "$src/RouteMenu.swift" -o "$app/Contents/MacOS/RouteMenu"
codesign --force --sign - "$app"
codesign --verify --strict "$app"

if [ "${1:-}" = install ]; then
    mkdir -p "$HOME/Applications"
    target="$HOME/Applications/Route Menu.app"
    ditto "$app" "$target"
    open "$target"
else
    echo "Built $app"
fi
