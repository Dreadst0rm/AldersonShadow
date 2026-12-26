#!/usr/bin/env bash
# Check http://127.0.0.1:8080/healthz
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
require_linux
curl -fsS "http://$ALDERSON_HOST:$ALDERSON_PORT/healthz" | python3 -m json.tool
