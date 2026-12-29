#!/bin/sh
set -eu
cd "$(dirname "$0")"

app=build/CoffeeReader.app
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"

compile() {
  swiftc -O -whole-module-optimization -swift-version 5 -parse-as-library \
    -module-name CoffeeReader -target "$1-apple-macosx13.0" src/*.swift \
    -o "build/CoffeeReader-$1"
}
compile arm64 & arm=$!
compile x86_64 & intel=$!
wait "$arm"
wait "$intel"

lipo -create build/CoffeeReader-arm64 build/CoffeeReader-x86_64 \
  -output "$app/Contents/MacOS/CoffeeReader"
strip -x "$app/Contents/MacOS/CoffeeReader"
cp Info.plist "$app/Contents/Info.plist"
cp Assets/CoffeeReader.icns "$app/Contents/Resources/CoffeeReader.icns"
codesign --force --sign "${CODESIGN_ID:--}" --identifier local.coffeereader "$app"
printf 'Built %s/%s\n' "$PWD" "$app"
