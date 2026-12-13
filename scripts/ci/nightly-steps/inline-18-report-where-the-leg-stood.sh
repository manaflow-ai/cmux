#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job macos-matrix-vm).
set -e
[ -s "$LEG_DIR/leg.json" ] && exit 0
phase="$(cat "$LEG_DIR/phase" 2>/dev/null || echo 'before the gate started')"
echo "::error title=nightly-next macOS matrix::macOS $MAJOR on $HOST: hung at $phase"
mkdir -p "$LEG_DIR"
python3 -I -c 'import json,sys; print(json.dumps({"major": sys.argv[1], "host": sys.argv[2], "leg": sys.argv[3], "verdict": "cannot-run", "reason": "hung at " + sys.argv[4], "seconds": 0, "checked": ""}))' "$MAJOR" "$HOST" "$LEG" "$phase" > "$LEG_DIR/leg.json"
