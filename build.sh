#!/bin/bash
set -euo pipefail

source_folder="$(cd -- "$(dirname -- "$0")" && pwd)"
destination="${1:-$source_folder/Desktop Companion.app}"
destination_folder="$(dirname -- "$destination")"

if [[ -e "$destination" || -L "$destination" ]]; then
    printf 'A file already exists at %s. Choose a different output path.\n' "$destination" >&2
    exit 1
fi
if [[ ! -d "$destination_folder" ]]; then
    printf 'Create the output folder first: %s\n' "$destination_folder" >&2
    exit 1
fi
if ! xcrun --find swiftc >/dev/null 2>&1; then
    printf 'Install Apple Command Line Tools with xcode-select --install, then rerun this script.\n' >&2
    exit 1
fi

scratch="$(mktemp -d "${TMPDIR:-/tmp}/desktop-companion.XXXXXXXX")"
trap 'rm -rf -- "$scratch"' EXIT
app="$scratch/Desktop Companion.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp -X "$source_folder/Info.plist" "$app/Contents/Info.plist"
cp -X "$source_folder/Resources/"* "$app/Contents/Resources/"
sdk="$(xcrun --sdk macosx --show-sdk-path)"

compile() {
    xcrun swiftc -swift-version 5 -O -target "$1-apple-macosx14.0" -sdk "$sdk" \
        -module-cache-path "$scratch/cache-$1" "$source_folder/Sources/"*.swift -o "$scratch/$1"
}

compile arm64 &
arm_pid=$!
compile x86_64 &
intel_pid=$!
compile_status=0
wait "$arm_pid" || compile_status=1
wait "$intel_pid" || compile_status=1
if [[ "$compile_status" != 0 ]]; then
    exit "$compile_status"
fi

xcrun lipo -create "$scratch/arm64" "$scratch/x86_64" -output "$app/Contents/MacOS/DesktopCompanion"
codesign --force --sign - --entitlements "$source_folder/Entitlements.plist" "$app"
codesign --verify --deep --strict "$app"
mkdir "$destination"
ditto --norsrc --noextattr --noacl "$app" "$destination"
# File providers can attach Finder metadata when the bundle is copied.
xattr -dr com.apple.FinderInfo "$destination" 2>/dev/null || true
xattr -dr com.apple.ResourceFork "$destination" 2>/dev/null || true
codesign --verify --deep --strict "$destination"
printf 'Built %s\n' "$destination"
