#!/usr/bin/env bash
# encode-floor.sh: --report-only turns codec-bench rows and x264 lines into the encode-floor.v1 report, keeping only
# the host's encoder, and argument errors refuse before any build.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../../.."
script=scripts/measure/encode-floor.sh
dir="$(mktemp -d)"
trap 'rm -rf "$dir"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

cat > "$dir/shipped.jsonl" <<'J'
{"label":"h264-vt","scene":"page","encode_ms":{"p50":3.0}}
{"label":"h264-vt","scene":"drag","encode_ms":{"p50":6.0}}
{"label":"h264","scene":"drag","encode_ms":{"p50":60.0}}
J
echo "encoded 300 frames, 250.00 fps, 8000.00 kb/s" > "$dir/page.x264.txt"
echo "encoded 300 frames, 200.00 fps, 8000.00 kb/s" > "$dir/drag.x264.txt"
got="$(bash "$script" --host mac --report-only "$dir")"
python3 -I - "$got" <<'PY' || fail "mac report: $got"
import json, sys
r = json.loads(sys.argv[1])
assert r["schema"] == "encode-floor.v1" and r["host"] == "mac" and r["encoder"] == "h264-vt" and r["cores"] == 4, r
assert r["scenes"]["page"] == {"shipped_p50_ms": 3.0, "floor_mean_ms": 4.0, "ratio": 0.75}, r
assert r["scenes"]["drag"] == {"shipped_p50_ms": 6.0, "floor_mean_ms": 5.0, "ratio": 1.2}, r
assert r["worst_ratio"] == 1.2, r
PY

got="$(bash "$script" --host windows --cores 8 --report-only "$dir")"
python3 -I - "$got" <<'PY' || fail "windows report: $got"
import json, sys
r = json.loads(sys.argv[1])
assert r["encoder"] == "h264" and r["cores"] == 8 and r["worst_ratio"] == 12.0, r
assert list(r["scenes"]) == ["drag"], r
PY

bash "$script" --host linux --report-only "$dir" 2>/dev/null && fail "--host linux accepted"
bash "$script" --host mac --cores 0 --report-only "$dir" 2>/dev/null && fail "--cores 0 accepted"
: > "$dir/shipped.jsonl"
bash "$script" --host mac --report-only "$dir" 2>/dev/null && fail "an empty shipped.jsonl gave a report"
echo PASS
