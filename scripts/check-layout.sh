#!/bin/bash
# The app's layout check (App/LayoutCheck.swift) in an iOS simulator: every
# Storage access page and dialog at every iPhone, iPod touch and iPad size.
# Prints every problem; fails on any. ORCHARD_LAYOUT_SHOTS=DIR also saves a
# picture of each at every upright size.
set -euo pipefail
cd "$(dirname "$0")/.."
build=$PWD/.build/layout-check
app=$build/ResizeAPFS.app
rm -rf "$build" && mkdir -p "$app"
target=$(uname -m)-apple-ios15.0-simulator
sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
swiftc() { xcrun --sdk iphonesimulator swiftc -target "$target" -sdk "$sdk" -swift-version 5 "$@"; }
swiftc -parse-as-library -emit-library -static -emit-module -module-name ResizeCore \
  -emit-module-path "$build/ResizeCore.swiftmodule" Sources/ResizeCore/*.swift -o "$build/libResizeCore.a"
swiftc -I "$build" -L "$build" -lResizeCore App/*.swift Access/StorageAccess.swift -o "$app/ResizeAPFS"
cp App/Info.plist "$app/Info.plist"
plutil -replace CFBundleSupportedPlatforms -json '["iPhoneSimulator"]' "$app/Info.plist"
for key in CFBundleExecutable CFBundleIdentifier CFBundleName; do
  value=$(plutil -extract "$key" raw "$app/Info.plist")
  case $value in *'$('*) plutil -replace "$key" -string "$([ $key = CFBundleIdentifier ] && echo org.orchardlinux.resize-apfs || echo ResizeAPFS)" "$app/Info.plist";; esac
done
cp -R App/Fonts "$app/Fonts"
codesign --force --sign - --timestamp=none "$app" >/dev/null
id=$(plutil -extract CFBundleIdentifier raw "$app/Info.plist")

udid() { plutil -extract devices json -o - - | { grep -o '"udid" *: *"[^"]*"' || true; } | head -1 | cut -d'"' -f4; }
device=$(xcrun simctl list devices booted -j | udid)
if [ -z "$device" ]; then
  device=$(xcrun simctl list devices available -j | udid)
  [ -n "$device" ] || { echo 'No iOS simulator available' >&2; exit 1; }
  echo "Booting simulator $device"
  xcrun simctl boot "$device"
  trap 'xcrun simctl shutdown "$device"' EXIT
fi
xcrun simctl bootstatus "$device" -b >/dev/null
xcrun simctl install "$device" "$app"
[ -z "${ORCHARD_LAYOUT_SHOTS:-}" ] || { mkdir -p "$ORCHARD_LAYOUT_SHOTS"; export SIMCTL_CHILD_ORCHARD_LAYOUT_SHOTS=$ORCHARD_LAYOUT_SHOTS; }
log=$(SIMCTL_CHILD_ORCHARD_LAYOUT_CHECK=1 xcrun simctl launch --console --terminate-running-process "$device" "$id" 2>&1)
echo "$log" | grep '^LAYOUT' || { echo "$log" | tail -20; exit 1; }
echo "$log" | grep -qx 'LAYOUT OK'
