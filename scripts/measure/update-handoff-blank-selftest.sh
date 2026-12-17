#!/bin/bash
# blank_pane breaks on purpose (rfd 0082): a video whose page area is flat white for exactly 1 s must read as one
# ~1000 ms blank span, on the path fleet Macs take (blank-frames.swift; ffprobe too when installed). A detector that
# misses it would report 0 blank rounds for any build.
set -euo pipefail
HERE="$(cd "$(dirname "$0")/../cmux-next" && pwd)"
T="$(mktemp -d)"
swiftc -O -o "$T/gen" "$HERE/blank-frames-synth.swift"
"$T/gen" "$T/synth.mov"
TMPDIR="$T" python3 - "$HERE/update-handoff-bench.py" "$T/synth.mov" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("bench", sys.argv[1])
bench = importlib.util.module_from_spec(spec); spec.loader.exec_module(bench)
paths = [("blank-frames.swift", None)] + ([("ffprobe", bench.FFPROBE)] if bench.FFPROBE else [])
bad = 0
for name, probe in paths:
    bench.FFPROBE = probe
    r = bench.blank_pane(sys.argv[2])
    ok = r is not None and 900 <= r["ms"] <= 1100 and len(r["spans_s"]) == 1
    print(f"BLANK-SELFTEST {name}: {'PASS' if ok else 'FAIL'} {r}")
    bad += not ok
sys.exit(1 if bad else 0)
PY
