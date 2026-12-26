#!/usr/bin/env bash
# Score telemetry that you supply, from a file, through the localhost sidecar.
# Accepted inputs:
#   .jsonl  one JSON event per line ({"raw": "...", "entity_id": "...", ...}) or one raw log line per line
#   .json   one event object, or a list of event objects
#   other   plain text, one event per line
# Results are appended to decisions/scored-<timestamp>.jsonl. Nothing is blocked or sent anywhere.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
require_linux

[ $# -eq 1 ] || die "Usage: $0 <telemetry file>"
IN="$1"
[ -f "$IN" ] || die "File not found: $IN"
curl -fsS "http://$ALDERSON_HOST:$ALDERSON_PORT/healthz" >/dev/null || die "Sidecar is not running. Run start.sh first."

OUT="$ALDERSON_HOME/decisions/scored-$(date +%Y%m%d-%H%M%S).jsonl"
mkdir -p "$ALDERSON_HOME/decisions"

python3 - "$IN" "$OUT" "http://$ALDERSON_HOST:$ALDERSON_PORT" <<'PY'
import json, sys, urllib.request

src, out, base = sys.argv[1], sys.argv[2], sys.argv[3]

def as_event(x):
    if isinstance(x, dict):
        return x
    return {"raw": str(x)}

events = []
with open(src, encoding="utf-8", errors="replace") as f:
    text = f.read()

if src.endswith(".json"):
    data = json.loads(text)
    events = [as_event(x) for x in (data if isinstance(data, list) else [data])]
else:
    for line in text.splitlines():
        if not line.strip():
            continue
        if src.endswith(".jsonl"):
            try:
                events.append(as_event(json.loads(line)))
                continue
            except json.JSONDecodeError:
                pass
        events.append({"raw": line})

counts = {}
with open(out, "w", encoding="utf-8") as o:
    for i, ev in enumerate(events, 1):
        req = urllib.request.Request(
            base + "/v1/score",
            data=json.dumps(ev).encode("utf-8"),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=30) as r:
            dec = json.loads(r.read())
        tier = dec.get("tier", "unknown")
        counts[tier] = counts.get(tier, 0) + 1
        o.write(json.dumps({"line": i, "input": ev, "decision": dec}) + "\n")

print(f"Scored {len(events)} events. Results: {out}")
for t, c in sorted(counts.items()):
    print(f"  {t}: {c}")
print("Shadow mode: these are recorded decisions only. Nothing was blocked.")
PY
