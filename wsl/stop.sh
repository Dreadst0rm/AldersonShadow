#!/usr/bin/env bash
# Stop the Alderson sidecar started by start.sh.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
require_linux

PIDFILE="$ALDERSON_HOME/run/alderson.pid"
if [ ! -f "$PIDFILE" ]; then
  echo "Not running (no pid file)."
  exit 0
fi
PID="$(cat "$PIDFILE")"
if kill -0 "$PID" 2>/dev/null; then
  # Only stop the process if it is the Alderson runtime.
  if tr '\0' ' ' < "/proc/$PID/cmdline" 2>/dev/null | grep -q "alderson.runtime"; then
    kill "$PID"
    for _ in $(seq 1 20); do kill -0 "$PID" 2>/dev/null || break; sleep 0.25; done
    kill -0 "$PID" 2>/dev/null && kill -9 "$PID" || true
    echo "Stopped pid $PID."
  else
    echo "pid $PID is not alderson.runtime; not stopping it." >&2
  fi
fi
rm -f "$PIDFILE"
