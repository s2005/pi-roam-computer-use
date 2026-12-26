#!/bin/sh
# Builds the macOS driver on a Mac with Xcode's command line tools: driver/bin/computer-use-driver-macos, one file for
# Apple silicon and Intel, stripped and signed ad hoc, and its SHA-256 beside it.
#
#   scripts/build-driver.sh
set -eu
cd "$(dirname "$0")/../driver"
minimum=13.0
name=computer-use-driver-macos
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
for arch in arm64 x86_64; do
	xcrun swiftc -O -whole-module-optimization -swift-version 5 -target "$arch-apple-macosx$minimum" -o "$work/$arch" ./*.swift
done
xcrun lipo -create "$work/arm64" "$work/x86_64" -output "$work/$name"
xcrun strip -x "$work/$name"
# A page of it that is not as signed ends it: what macOS recognizes a process by holds for every byte it runs.
codesign --force --sign - --options hard,kill --identifier badlogic.mac-cu "$work/$name"
mkdir -p bin
mv -f "$work/$name" "bin/$name"
(cd bin && shasum -a 256 "$name" | tee "$name.sha256")
