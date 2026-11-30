#!/bin/bash
# One command to get streaming: boots the Apple Vision Pro simulator if none
# is running, loads the stereo and head-tracking hook, then runs simcast.
#
#   scripts/start.sh                 stereo and head tracking
#   scripts/start.sh --mono          head tracking only
#   scripts/start.sh --no-hook       plain window capture
#   scripts/start.sh -- --crop ...   options after -- go to simcast
#
# Stop with Ctrl-C. The simulator keeps running.
set -euo pipefail
cd "$(dirname "$0")/.."

HOOK=stereo
while [ $# -gt 0 ]; do
  case "$1" in
    --mono) HOOK=mono; shift ;;
    --no-hook) HOOK=none; shift ;;
    --) shift; break ;;
    *) echo "Usage: $0 [--mono | --no-hook] [-- simcast options]"; exit 2 ;;
  esac
done

echo "Building simcast..."
swift build -c release 2>&1 | grep -E "error|warning: unre|Compiling|Build complete" | tail -3 || true
[ -x .build/release/simcast ] || { echo "Build failed. Run: swift build -c release"; exit 1; }

if ! xcrun simctl list devices booted | grep -q "(Booted)"; then
  UDID=$(xcrun simctl list devices available | grep "Apple Vision Pro" | tail -1 | grep -oE "[0-9A-F-]{36}" || true)
  [ -n "$UDID" ] || { echo "No Apple Vision Pro simulator is installed. Add one in Xcode."; exit 1; }
  echo "Booting the Apple Vision Pro simulator ($UDID)..."
  xcrun simctl boot "$UDID"
  xcrun simctl bootstatus "$UDID" >/dev/null
fi

case "$HOOK" in
  stereo) ./hook/inject.sh ;;
  mono) ./hook/inject.sh --mono ;;
  none) ;;
esac

exec .build/release/simcast "$@"
