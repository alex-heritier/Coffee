#!/bin/sh
set -eu
cd "$(dirname "$0")"

app=build/CoffeePlayer.app
sdk=$(xcrun --show-sdk-path)
mkdir -p "$app/Contents/MacOS"
mkdir -p "$app/Contents/Resources"

for arch in arm64 x86_64; do
  for source in core bridge; do
    clang++ -std=c++20 -O2 -flto -fno-exceptions -fvisibility=hidden \
      -Wall -Wextra -Wno-unused-parameter -mmacosx-version-min=13.0 \
      -arch "$arch" -c "src/$source.cpp" -o "build/$source-$arch.o"
  done
  swiftc -O -whole-module-optimization -swift-version 5 -parse-as-library \
    -import-objc-header src/bridge.h -target "$arch-apple-macosx13.0" -emit-object \
    src/app.swift src/control.swift -o "build/app-$arch.o"
  # Link with clang++ and the SDK's Swift runtime, as in CoffeeUsage.
  clang++ "build/core-$arch.o" "build/bridge-$arch.o" "build/app-$arch.o" \
    -arch "$arch" -mmacosx-version-min=13.0 -L "$sdk/usr/lib/swift" \
    -rpath /usr/lib/swift -framework Cocoa -framework AVFoundation \
    -framework UniformTypeIdentifiers -o "build/CoffeePlayer-$arch"
done

lipo -create build/CoffeePlayer-arm64 build/CoffeePlayer-x86_64 \
  -output "$app/Contents/MacOS/CoffeePlayer"
strip -x "$app/Contents/MacOS/CoffeePlayer"
cp Info.plist "$app/Contents/Info.plist"
cp Assets/CoffeePlayer.icns "$app/Contents/Resources/CoffeePlayer.icns"
codesign --force --sign "${CODESIGN_ID:--}" --identifier local.coffeeplayer "$app"
printf 'Built %s/%s\n' "$PWD" "$app"
