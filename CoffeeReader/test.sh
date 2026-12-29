#!/bin/sh
set -eu
cd "$(dirname "$0")"
mkdir -p build
swiftc -swift-version 5 -target "$(uname -m)-apple-macosx13.0" \
  src/webbook.swift src/library.swift src/readers.swift test/main.swift -o build/test
build/test
