#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"
out=${1:-"${TMPDIR:-/tmp}/unispace-headless-probe"}
mkdir -p "$out"
xcrun clang -fobjc-arc -mmacosx-version-min=14.0 -Wall -Wextra -c VirtualDisplay.m -o "$out/VirtualDisplay.o"
xcrun swiftc -swift-version 6 -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
  -import-objc-header VirtualDisplay.h Probe.swift "$out/VirtualDisplay.o" -o "$out/HeadlessWindowProbe"
printf '%s\n' "$out/HeadlessWindowProbe"
