#!/bin/bash
# Amethyst's executable, for the route without DFU on iOS 12 and 13: compiled from the pinned
# commit of Amethyst's source (tools.py, AMETHYST_SOURCE), with nothing of it changed, into the
# file given. The official release's executable is stripped, so Access/AmethystBridge.m could not
# find the functions it calls; this one keeps their names. scripts/embed.py puts it in place of
# the official executable on the user's computer; every other file of the app is the official
# release's.
#
# Amethyst's Xcode project cannot be used: current Xcode refuses its iOS 12.0 deployment target.
# So the sources are compiled as the project does (Release, ARC, arm64, the frameworks and
# run path it names), with clang for arm64-apple-ios12.0. Only the source files are fetched,
# not the bootstrap and packages, which come with the official release.
set -euo pipefail
cd "$(dirname "$0")/.."
output=${1:?usage: build-amethyst.sh OUTPUT}
source=.work/amethyst-source
read -r repository commit < <(python3 -c 'import sys; sys.path.insert(0, "scripts"); import tools; print(tools.AMETHYST_SOURCE["repository"], tools.AMETHYST_SOURCE["commit"])')
if [[ "$(git -C "$source" rev-parse HEAD 2>/dev/null)" != "$commit" ]]; then
  rm -rf "$source"
  git clone --quiet --filter=blob:none --no-checkout "$repository" "$source"
  git -C "$source" sparse-checkout set --no-cone '/Amethyst/Amethyst/**/*.[chms]' '/Amethyst/Amethyst/*.[chms]'
  git -C "$source" -c advice.detachedHead=false checkout --quiet "$commit"
fi
[[ "$(git -C "$source" rev-parse HEAD)" == "$commit" ]] || { echo "Amethyst source is not at $commit." >&2; exit 1; }
[[ -z "$(git -C "$source" status --porcelain)" ]] || { echo 'Amethyst source has local changes.' >&2; exit 1; }

sdk=$(xcrun --sdk iphoneos --show-sdk-path)
code="$source/Amethyst/Amethyst"
includes=()
while IFS= read -r folder; do includes+=("-I$folder"); done < <(find "$code" -type d)
sources=()
while IFS= read -r file; do sources+=("$file"); done < <(find "$code" -name '*.c' -o -name '*.m' -o -name '*.s' | sort)
mkdir -p "$(dirname "$output")"
# -w: Amethyst's own warnings are not ours to fix here.
xcrun --sdk iphoneos clang -target arm64-apple-ios12.0 -isysroot "$sdk" -Os -fobjc-arc -fmodules -w \
  "${includes[@]}" "${sources[@]}" \
  -framework UIKit -framework Foundation -framework CoreFoundation -framework IOKit -framework IOSurface \
  -Xlinker -rpath -Xlinker @executable_path/Frameworks -o "$output"
# Debug maps only (they name the builder's folders); the exported names stay.
xcrun --sdk iphoneos strip -S "$output"
minos=$(xcrun vtool -show-build "$output" | awk '/minos/ {print $2}')
[[ "$minos" == 12.0 ]] || { echo "Amethyst is built for iOS $minos, not 12.0." >&2; exit 1; }
# What Access/AmethystBridge.m looks up (Access/AmethystInterface.h).
exported=$(xcrun nm -gU "$output")
for name in run_jailbreak jbserver_heartbeat jbserver_post_jailbreak run_jbutil amethyst mainController; do
  grep -q " _$name\$" <<<"$exported" || { echo "Amethyst's executable does not export $name." >&2; exit 1; }
done
codesign --force --sign - --timestamp=none "$output"
echo "Built Amethyst's executable from $commit: $output"
