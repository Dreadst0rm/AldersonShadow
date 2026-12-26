#!/usr/bin/env bash
# Start the Alderson Python sidecar on 127.0.0.1 only, in shadow mode.
# Decisions are written to decisions/decisions.jsonl. Nothing is blocked.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
require_linux

[ -f "$ALDERSON_HOME/$ALDERSON_MARKER" ] || die "Not installed. Run setup.sh first."
PY="$ALDERSON_HOME/.venv/bin/python"
[ -x "$PY" ] || die "Virtual environment missing. Run setup.sh again."

PIDFILE="$ALDERSON_HOME/run/alderson.pid"
if [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
  echo "Already running (pid $(cat "$PIDFILE"))."
  exit 0
fi

if ss -ltn 2>/dev/null | awk '{print $4}' | grep -Eq "(^|:)$ALDERSON_PORT\$"; then
  die "Port $ALDERSON_PORT is already in use. Set ALDERSON_PORT to a free port."
fi

mkdir -p "$ALDERSON_HOME/logs" "$ALDERSON_HOME/decisions" "$ALDERSON_HOME/run"

# hooks-shadow.json logs every tier to a local JSONL file and sends nothing over the network.
cd "$ALDERSON_HOME"
nohup "$PY" -m alderson.runtime \
  --bundle "$ALDERSON_HOME/models/alderson/onnx" \
  --host "$ALDERSON_HOST" \
  --port "$ALDERSON_PORT" \
  --threads "${ALDERSON_THREADS:-4}" \
  --hooks-config "$ALDERSON_HOME/hooks-shadow.json" \
  > "$ALDERSON_HOME/logs/sidecar.log" 2>&1 &
echo $! > "$PIDFILE"

for _ in $(seq 1 60); do
  if curl -fsS "http://$ALDERSON_HOST:$ALDERSON_PORT/healthz" >/dev/null 2>&1; then
    echo "Alderson running in shadow mode at http://$ALDERSON_HOST:$ALDERSON_PORT (pid $(cat "$PIDFILE"))"
    # Show what address it actually bound to.
    ss -ltn 2>/dev/null | awk -v p=":$ALDERSON_PORT\$" '$4 ~ p {print "  listening on " $4}' || true
    exit 0
  fi
  if ! kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
    echo "Sidecar exited during startup. Log:" >&2
    cat "$ALDERSON_HOME/logs/sidecar.log" >&2
    rm -f "$PIDFILE"
    exit 1
  fi
  sleep 0.5
done
echo "Sidecar did not become healthy within 30 seconds. See $ALDERSON_HOME/logs/sidecar.log" >&2
exit 1
