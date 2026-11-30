#!/bin/bash
# Builds hook/build/libsimhook.dylib for the visionOS Simulator.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
xcrun -sdk xrsimulator clang -target arm64-apple-xros26.0-simulator \
  -Os -fno-objc-arc -fmodules -Wall \
  -shared -o build/libsimhook.dylib simhook.m \
  -framework Foundation -framework Metal -framework CompositorServices
echo "Built $PWD/build/libsimhook.dylib"
