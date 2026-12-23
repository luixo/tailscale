#!/bin/sh
# SPDX-License-Identifier: BSD-3-Clause
set -eu

[ "$(uname -s)" = Darwin ] || { echo "Build Route Menu on macOS 13 or later." >&2; exit 1; }
[ "$(id -u)" != 0 ] || { echo "Run this as your login user, without sudo." >&2; exit 1; }
case "${1:-}" in
    ""|install|universal) ;;
    *) echo "Usage: $0 [install|universal]" >&2; exit 1 ;;
esac

src=$(dirname "$0")
app="$PWD/dist/Route Menu.app"
exe=Contents/MacOS/RouteMenu
if [ "${1:-}" = universal ]; then
    stage=$(mktemp -d)
    trap 'rm -rf "$stage"' EXIT
    app="$stage/Route Menu.app"
fi
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$src/Info.plist" "$app/Contents/"
/bin/bash -n "$src/home-dns.sh"
cp "$src/home-dns.sh" "$src/domain-dns.pl" "$app/Contents/Resources/"
plutil -lint "$app/Contents/Info.plist"
compile() {
    xcrun swiftc -O -parse-as-library -target "$1-apple-macosx13.0" \
        "$src/Service.swift" "$src/RouteMenu.swift" -o "$2"
}
if [ "${1:-}" = universal ]; then
    compile arm64 "$stage/arm64"
    compile x86_64 "$stage/x86_64"
    lipo -create "$stage/arm64" "$stage/x86_64" -output "$app/$exe"
else
    compile "$(uname -m)" "$app/$exe"
fi
codesign --force --sign - "$app"

if [ "${1:-}" = universal ]; then
    mkdir -p dist
    zip="dist/Route Menu.app.zip"
    ditto -c -k --keepParent "$app" "$zip"
    ditto -x -k "$zip" "$stage/verify"
    check="$stage/verify/Route Menu.app"
    test -x "$check/$exe"
    lipo "$check/$exe" -verify_arch x86_64 arm64
    codesign --verify --strict --all-architectures "$check"
    echo "Built $zip"
    exit 0
fi

codesign --verify --strict "$app"
if [ "${1:-}" = install ]; then
    mkdir -p "$HOME/Applications"
    target="$HOME/Applications/Route Menu.app"
    ditto "$app" "$target"
    open "$target"
else
    echo "Built $app"
fi
