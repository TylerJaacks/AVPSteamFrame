#!/bin/bash
# Loads the hook into the booted visionOS Simulator.
#
#   ./inject.sh            head tracking and stereo
#   ./inject.sh --mono     head tracking only
#   ./inject.sh --remove   take the hook out again
#   IPD=63 ./inject.sh     eye separation in millimetres (default 64)
#
# Loading or removing the hook restarts the simulator's system UI (running
# apps close). The hook lasts until the simulator shuts down or its UI
# restarts for another reason; run this again after either.
set -euo pipefail
cd "$(dirname "$0")"

MODE="${1:-}"
case "$MODE" in
  ""|--mono|--remove) ;;
  *) echo "Usage: $0 [--mono | --remove]"; exit 2 ;;
esac

if ! xcrun simctl list devices booted | grep -q "(Booted)"; then
  echo "No simulator is booted. Start the Apple Vision Pro simulator first."
  exit 1
fi

SERVICE="user/$UID/com.apple.backboardd"
LOG="$PWD/build/simhook.log"

if [ "$MODE" = "--remove" ]; then
  xcrun simctl spawn booted launchctl debug "$SERVICE" --environment DYLD_INSERT_LIBRARIES= >/dev/null 2>&1
  xcrun simctl spawn booted launchctl kill TERM "$SERVICE"
  echo "Hook removed. The simulator's UI is restarting."
  exit 0
fi

./build.sh >/dev/null
: > "$LOG"
ENVIRONMENT=(DYLD_INSERT_LIBRARIES="$PWD/build/libsimhook.dylib" SIMCAST_LOG="$LOG")
if [ "$MODE" != "--mono" ]; then
  ENVIRONMENT+=(SIMCAST_STEREO=1 SIMCAST_IPD="${IPD:-64}")
fi
# launchd applies this environment the next time the service starts, so restart it.
xcrun simctl spawn booted launchctl debug "$SERVICE" --environment "${ENVIRONMENT[@]}" >/dev/null 2>&1
xcrun simctl spawn booted launchctl kill TERM "$SERVICE"

# Wait for the hook to report in.
for _ in $(seq 1 40); do
  if grep -q "simulated headset captured" "$LOG" 2>/dev/null; then
    echo "Hook loaded:"
    sed 's/^/  /' "$LOG"
    exit 0
  fi
  sleep 0.5
done
echo "The hook did not report in within 20 seconds. Log ($LOG):"
sed 's/^/  /' "$LOG"
exit 1
