#!/bin/sh
# Builds and signs build/tinyhex.app. With --install, also puts it in /Applications and opens it.
set -eu
cd "$(dirname "$0")/.."
# A stable identity keeps the Microphone and Accessibility permissions across rebuilds.
ID=${TINYHEX_SIGN_ID:-$(security find-identity -v -p codesigning | awk 'NR==1 && $2 ~ /^[0-9A-F]+$/ {print $2}')}
[ -n "$ID" ] || { echo "no code signing identity; set TINYHEX_SIGN_ID" >&2; exit 1; }
app=build/tinyhex.app
blood build -o build/tinyhex
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/models"
cp build/tinyhex "$app/Contents/MacOS/"
cp mac/Info.plist "$app/Contents/"
cp models/en-ru-uk.tzf models/silero_vad.onnx "$app/Contents/Resources/models/"
icons=$(mktemp -d)
trap 'rm -rf "$icons"' EXIT
swift mac/icon.swift mac/icon.jpg "$icons"
iconutil -c icns "$icons/icon.iconset" -o "$app/Contents/Resources/icon.icns"
cp "$icons"/menu*.png "$app/Contents/Resources/"
codesign --force --sign "$ID" "$app"
codesign --verify --strict "$app"
if [ "${1:-}" = --install ]; then
    pkill -x tinyhex || true
    rm -rf /Applications/tinyhex.app
    cp -R "$app" /Applications/
    open /Applications/tinyhex.app
fi
