#!/bin/sh
# Builds the pinned TinyASR library and downloads the English-Russian-Ukrainian model and Silero VAD.
set -eu
cd "$(dirname "$0")/.."
REV=39021c5372df3d311c9968583c60331e03ab097b
MODELS=https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models
mkdir -p vendor/lib vendor/include models

fetch() { # name sha256
    [ -f "models/$1" ] && return
    curl -fL -o "models/$1.gz" "$MODELS/$1.gz"
    echo "$2  models/$1.gz" | shasum -a 256 -c -
    gunzip "models/$1.gz"
}
fetch en-ru-uk.tzf 5215d4e6c90b9c119f1267862d83833ba5b6ea9c28c5df4ebefe4265e26f2f53
fetch silero_vad.onnx 4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13

if [ ! -f vendor/lib/libtinyasr.a ]; then
    src=$(mktemp -d)
    trap 'rm -rf "$src"' EXIT
    # Without --filter the clone also downloads over a gigabyte of models.
    git clone --filter=blob:none --no-checkout https://github.com/dkaraush/tinyasr "$src"
    git -C "$src" sparse-checkout set --no-cone '/*' '!/models/' '!/web/' '!/benchmark*'
    git -C "$src" checkout "$REV"
    MACOSX_DEPLOYMENT_TARGET=15.0 cargo build --release --features c-api --manifest-path "$src/Cargo.toml"
    cp "$src/target/release/libtinyasr.a" vendor/lib/
    cp "$src/include/tinyasr.h" vendor/include/
fi
