#!/bin/bash
# Makes simcast reachable as http://localhost:8765 on the Steam Frame.
#
#   scripts/tunnel.sh steamos@192.168.1.50
#   PORT=9000 scripts/tunnel.sh frame        (if simcast runs with --port 9000)
#
# Browsers only allow WebXR and video decoding on localhost or HTTPS, so the
# two simcast ports are forwarded to the Frame over SSH. Needs Developer Mode
# and SSH enabled on the Frame. Leave this running while you use the headset.
set -euo pipefail
[ $# -eq 1 ] || { echo "Usage: $0 user@frame-address"; exit 2; }
PORT="${PORT:-8765}"
STREAM=$((PORT + 1))
echo "Forwarding ports $PORT and $STREAM to $1. On the Frame, open http://localhost:$PORT"
exec ssh -N -o ExitOnForwardFailure=yes -o ServerAliveInterval=15 \
  -R "$PORT:127.0.0.1:$PORT" -R "$STREAM:127.0.0.1:$STREAM" "$1"
