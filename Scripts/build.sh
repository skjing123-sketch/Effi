#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
scratch="${EFFI_BUILD_PATH:-$HOME/Library/Caches/kr.effi.mac/build-$(pwd | cksum | cut -d ' ' -f1)}"
config="${CONFIGURATION:-release}"
swift build --scratch-path "$scratch" -c "$config" -j 3
bin=$(swift build --scratch-path "$scratch" -c "$config" --show-bin-path)
temp=$(mktemp -d "${TMPDIR:-/tmp}/effi-package.XXXXXX")
trap 'rm -rf "$temp"' EXIT
app="$temp/Effi.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$temp/Effi.iconset"
swift Scripts/Icon.swift "$temp/Effi.iconset"
iconutil -c icns -o "$app/Contents/Resources/Effi.icns" "$temp/Effi.iconset"
install -m 755 "$bin/Effi" "$app/Contents/MacOS/Effi"
if [[ "$config" == "release" ]]; then
    # SwiftPM debug symbols may include absolute paths from the build machine.
    if codesign --display "$app/Contents/MacOS/Effi" 2>/dev/null; then
        codesign --remove-signature "$app/Contents/MacOS/Effi"
    fi
    xcrun strip -S "$app/Contents/MacOS/Effi"
fi
cp Resources/Info.plist "$app/Contents/"
codesign --force --sign "${CODE_SIGN_IDENTITY:--}" --options runtime --entitlements Resources/Effi.entitlements "$app"
codesign --verify --strict "$app"
out="${EFFI_OUTPUT:-$PWD/dist}"
mkdir -p "$out"
ditto --norsrc --noextattr "$app" "$out/Effi.app"
codesign --verify --strict "$out/Effi.app"
echo "$out/Effi.app"
ditto -c -k --norsrc --noextattr --keepParent "$app" "$temp/Effi-macOS.zip"
ditto -x -k "$temp/Effi-macOS.zip" "$temp/check"
codesign --verify --strict "$temp/check/Effi.app"
cmp "$app/Contents/MacOS/Effi" "$temp/check/Effi.app/Contents/MacOS/Effi"
cp "$temp/Effi-macOS.zip" "$out/Effi-macOS.zip"
echo "$out/Effi-macOS.zip"
