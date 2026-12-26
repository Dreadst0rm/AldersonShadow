#!/usr/bin/env bash
# Score one benign sample event on /v1/score (localhost only).
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
require_linux
SAMPLE="$ALDERSON_HOME/input/benign-event.json"
[ -f "$SAMPLE" ] || SAMPLE="$PKG_DIR/samples/benign-event.json"
echo "Request:"
cat "$SAMPLE"
echo "Response:"
curl -fsS "http://$ALDERSON_HOST:$ALDERSON_PORT/v1/score" \
  -H "Content-Type: application/json" \
  --data-binary "@$SAMPLE" | python3 -m json.tool
