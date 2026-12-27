#!/bin/bash
set -eu
cd "$(dirname "$0")"
sdk=${PLATFORM_NAME:-iphonesimulator}
out=$PWD/build/$sdk
mkdir -p "$out"
target=arm64-apple-ios26.0
if [[ $sdk == iphonesimulator ]]; then target+=-simulator; fi
export GOOS=ios GOARCH=arm64 CGO_ENABLED=1
export CC="$(xcrun --sdk "$sdk" --find clang)"
export CGO_CFLAGS="-isysroot $(xcrun --sdk "$sdk" --show-sdk-path) -target $target"
export CGO_LDFLAGS="$CGO_CFLAGS"
go build -buildmode=c-archive -trimpath -ldflags='-s -w' -o "$out/libPulse.a" ./ios
