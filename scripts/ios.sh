#!/bin/sh
# Builds the iPhone app with its keyboard. Needs scripts/setup.sh first, Rust, Xcode and XcodeGen.
#   scripts/ios.sh --test      dictates a spoken phrase in the simulator
#   scripts/ios.sh --install   builds for the connected iPhone and installs
set -eu
cd "$(dirname "$0")/.."
mode=${1:---test}
# The team is the OU of the development certificate. The bundle ID must be unique across all of Apple's developers.
team() { security find-certificate -c "Apple Development" -p | openssl x509 -noout -subject | sed -n 's/.*OU *= *\([A-Z0-9]*\).*/\1/p'; }
export TINYHEX_TEAM=${TINYHEX_TEAM:-$(team)}
export TINYHEX_BUNDLE_ID=${TINYHEX_BUNDLE_ID:-local.tinyhex.$(echo "$TINYHEX_TEAM" | tr A-Z a-z)}

if [ ! -f vendor/ios/device/libtinyasr.a ] || [ ! -f vendor/ios/sim/libtinyasr.a ]; then
    . scripts/tinyasr.sh
    src=$(mktemp -d)
    trap 'rm -rf "$src"' EXIT
    tinyasr_source "$src"
    for slice in device:aarch64-apple-ios sim:aarch64-apple-ios-sim; do
        rustup target add "${slice#*:}"
        IPHONEOS_DEPLOYMENT_TARGET=26.0 cargo build --release --features c-api --target "${slice#*:}" --manifest-path "$src/Cargo.toml"
        mkdir -p "vendor/ios/${slice%:*}"
        cp "$src/target/${slice#*:}/release/libtinyasr.a" "vendor/ios/${slice%:*}/"
    done
fi
mkdir -p vendor/ios/include
blood build tinyhex --emit staticlib --target ios-arm64 --emit-header vendor/ios/include/tinyhex.h -o vendor/ios/device/libtinyhex.a
blood build tinyhex --emit staticlib --target ios-sim-arm64 -o vendor/ios/sim/libtinyhex.a

icon=ios/App/Assets.xcassets/AppIcon.appiconset
mkdir -p "$icon"
sips -s format png mac/icon.jpg --out "$icon/icon.png" >/dev/null
echo '{"images":[{"filename":"icon.png","idiom":"universal","platform":"ios","size":"1024x1024"}],"info":{"author":"xcode","version":1}}' > "$icon/Contents.json"
xcodegen generate --quiet --spec ios/project.yml
xc() { xcodebuild -quiet -project ios/tinyhex.xcodeproj -scheme tinyhex -derivedDataPath build/ios "$@"; }

case $mode in
--test)
    sim=${TINYHEX_SIM:-$(xcrun simctl list devices available | sed -n 's/.*iPhone 17 Pro (\([0-9A-F-]*\)).*/\1/p' | head -1)}
    xcrun simctl bootstatus "$sim" -b >/dev/null
    xc build -configuration Release -destination "id=$sim"
    say -v Milena -o build/speech.aiff "${TINYHEX_SPEECH:-Привет, это проверка диктовки на телефоне.}"
    afconvert -f WAVE -d LEI16@16000 -c 1 build/speech.aiff /tmp/tinyhex-sim.wav
    trap 'rm -f /tmp/tinyhex-sim.wav /tmp/tinyhex-sim.txt' EXIT
    rm -f /tmp/tinyhex-sim.txt
    seconds=$(afinfo /tmp/tinyhex-sim.wav | awk '/estimated duration/ {print int($3) + 1}')
    xcrun simctl install "$sim" build/ios/Build/Products/Release-iphonesimulator/tinyhex.app
    if ! xcrun simctl spawn "$sim" defaults read .GlobalPreferences AppleKeyboards | grep -q "$TINYHEX_BUNDLE_ID.keyboard"; then
        xcrun simctl spawn "$sim" defaults write .GlobalPreferences AppleKeyboards -array "en_US@sw=QWERTY;hw=Automatic" "$TINYHEX_BUNDLE_ID.keyboard"
        # The input system reads this only when it starts.
        xcrun simctl shutdown "$sim"
        xcrun simctl bootstatus "$sim" -b >/dev/null
        sleep 10
    fi
    xcrun simctl launch --terminate-running-process "$sim" "$TINYHEX_BUNDLE_ID" --test >/dev/null
    shot() { xcrun simctl io "$sim" screenshot "build/ios-$1.png" 2>/dev/null; }
    sleep 6
    shot recording
    left=$((seconds + 20))
    until [ -s /tmp/tinyhex-sim.txt ] || [ $left -eq 0 ]; do sleep 1; left=$((left - 1)); done
    shot done
    cat /tmp/tinyhex-sim.txt 2>/dev/null || { echo "nothing was typed; see build/ios-done.png" >&2; exit 1; }
    echo
    ;;
--install)
    xc build -configuration Release -destination generic/platform=iOS -allowProvisioningUpdates
    phone=${TINYHEX_PHONE:-$(xcrun devicectl list devices | awk '/physical/ && !/unavailable/ {for (i = 1; i <= NF; i++) if ($i ~ /^[0-9A-F]+-[0-9A-F-]+$/) {print $i; exit}}')}
    [ -n "$phone" ] || { echo "no iPhone connected; the app is in build/ios/Build/Products/Release-iphoneos" >&2; exit 1; }
    xcrun devicectl device install app --device "$phone" build/ios/Build/Products/Release-iphoneos/tinyhex.app
    ;;
*) echo "usage: scripts/ios.sh [--test | --install]" >&2; exit 2 ;;
esac
