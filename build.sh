#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
work="$(mktemp -d "${TMPDIR:-/tmp}/OneVideo.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
args=(-swift-version 5 -target "$(uname -m)-apple-macosx15.0" -O -whole-module-optimization -suppress-warnings)
if [[ -n "${SWIFT_MODULE_CACHE_PATH:-}" ]]; then args+=(-module-cache-path "$SWIFT_MODULE_CACHE_PATH"); fi
if [[ "${1:-}" == test ]]; then
    shift
    swiftc "${args[@]}" Sources/{Project,Media,SlideMotion,Streams,Loudness,Audio,Export,Preview,Editor}.swift Tests/Smoke.swift -o "$work/Smoke"
    "$work/Smoke" "$@"
    exit 0
fi
app="$work/OneVideo.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
swiftc "${args[@]}" Sources/*.swift -o "$app/Contents/MacOS/OneVideo"
cp Info.plist "$app/Contents/"
cp OneVideo.icns "$app/Contents/Resources/"
codesign --force -s - "$app"
codesign --verify --strict "$app"
if [[ -e OneVideo.app ]]; then
    [[ -f OneVideo.app/Contents/MacOS/OneVideo ]] || exit 1
    mv OneVideo.app "$work/Previous.app"
fi
if ! mv "$app" OneVideo.app; then
    if [[ -e "$work/Previous.app" ]]; then mv "$work/Previous.app" OneVideo.app; fi
    exit 1
fi
echo "Built $PWD/OneVideo.app"
