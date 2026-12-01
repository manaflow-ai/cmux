#!/usr/bin/env bash
# A host's shipped screen encoder against the x264 floor, on macOS or Windows (goal screen-share-encode-floor-all-pairs,
# cmuxterm-hq goals/screen-share-encode-floor-all-pairs.md). linux-encode-floor.sh is the Linux host's; this is the
# same measurement for the other hosts:
#   --host mac      VideoToolbox (codec-bench's h264-vt), what the Mac host ships: the Mac->Linux pair's encode.
#   --host windows  OpenH264 in screen usage (codec-bench's h264 on Windows), what the Windows host ships: the
#                   Windows->Mac pair's encode.
# x264, the fastest software H.264 (ultrafast, zerolatency, one-frame VBV), codes the very same frames, written out by
# `scene-dump`, with the same thread count. Linux pins both to CORES cores with taskset; macOS and Windows have no
# such pin, so both get CORES threads. Prints one JSON line:
#   {"schema":"encode-floor.v1","host":H,"encoder":E,"cores":N,"worst_ratio":R,
#    "scenes":{SCENE:{"shipped_p50_ms":..,"floor_mean_ms":..,"ratio":..}}}
# worst_ratio is the goal's number (its bound: 1.25).
# Needs: rustup's cargo, python3, x264 on PATH (or X264=PATH); Windows runs it from Git Bash.
#   scripts/measure/encode-floor.sh --host mac|windows [--cores 4] [--out DIR] [--report-only DIR]
# --report-only DIR reads DIR's shipped.jsonl and SCENE.x264.txt and prints the JSON line, measuring nothing.
set -euo pipefail
host="" cores=4 out="" report_only=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --host) host="$2"; shift 2 ;;
    --cores) cores="$2"; shift 2 ;;
    --out) out="$2"; shift 2 ;;
    --report-only) report_only="$2"; shift 2 ;;
    *) echo "unknown argument $1" >&2; exit 2 ;;
  esac
done
case "$host" in
  mac) encoder=h264-vt ;;
  windows) encoder=h264 ;;
  *) echo "encode-floor: --host must be mac or windows, not '${host}'" >&2; exit 2 ;;
esac
[[ "$cores" =~ ^[1-9][0-9]*$ ]] || { echo "encode-floor: --cores must be a positive integer" >&2; exit 2; }
scenes=(page scroll drag typing)

report() {
  python3 -I - "$1" "$host" "$encoder" "$cores" <<'PY'
import json, re, sys
out, host, encoder, cores = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
shipped = {}
for line in open(f"{out}/shipped.jsonl"):
    line = line.strip()
    if not line:
        continue
    row = json.loads(line)
    if row.get("label") not in (None, encoder):
        continue
    shipped[row["scene"]] = row["encode_ms"]["p50"]
if not shipped:
    sys.exit(f"encode-floor: shipped.jsonl has no {encoder} rows")
scenes = {}
for scene, p50 in shipped.items():
    text = open(f"{out}/{scene}.x264.txt").read()
    match = re.search(r"([0-9.]+) fps", text)
    if not match:
        sys.exit(f"encode-floor: {scene}.x264.txt has no fps")
    floor = 1000.0 / float(match.group(1))
    scenes[scene] = {"shipped_p50_ms": round(p50, 2), "floor_mean_ms": round(floor, 2), "ratio": round(p50 / floor, 2)}
result = {"schema": "encode-floor.v1", "host": host, "encoder": encoder, "cores": cores,
          "worst_ratio": max(s["ratio"] for s in scenes.values()), "scenes": scenes}
json.dump(result, open(f"{out}/result.json", "w"))
print(json.dumps(result))
PY
}

if [[ -n "$report_only" ]]; then
  report "$report_only"
  exit 0
fi

case "$(uname -s)" in
  Darwin) [[ "$host" == mac ]] || { echo "encode-floor: --host $host on macOS" >&2; exit 2; }
    present=$(sysctl -n hw.ncpu) ;;
  MINGW*|MSYS*|CYGWIN*) [[ "$host" == windows ]] || { echo "encode-floor: --host $host on Windows" >&2; exit 2; }
    present=${NUMBER_OF_PROCESSORS:-0} ;;
  *) echo "encode-floor: runs on macOS or Windows; Linux has linux-encode-floor.sh" >&2; exit 2 ;;
esac
x264="${X264:-x264}"
for tool in cargo python3 "$x264"; do
  command -v "$tool" >/dev/null || { echo "encode-floor: $tool is not installed" >&2; exit 2; }
done
(( present >= cores )) || { echo "encode-floor: $cores cores asked, $present present" >&2; exit 2; }
root="$(git rev-parse --show-toplevel)"
out="${out:-$root/artifacts/encode-floor-$host}"
mkdir -p "$out"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$root/.build/encode-floor-target}"
(cd "$root/cmux-tui/crates/cmux-codecs" &&
  cargo build --locked --release --no-default-features --bin codec-bench --bin scene-dump 2>&1 |
  grep -v -E '^ *(Compiling|Downloaded|Downloading)' | tail -5) >&2
bin="$CARGO_TARGET_DIR/release"
null=/dev/null
[[ "$host" == windows ]] && null=NUL
echo "encode-floor: $host $encoder, $cores threads of $present cores" >&2
"$bin/codec-bench" --codecs "$encoder" --scenes "$(IFS=,; echo "${scenes[*]}")" --loss 0 \
  --seconds 10 --threads "$cores" --json "$out/shipped.jsonl" >&2
for s in "${scenes[@]}"; do
  "$bin/scene-dump" "$s" 300 "$out/$s.yuv"
  "$x264" --input-res 1920x1080 --input-csp i420 --fps 30 --demuxer raw --preset ultrafast \
    --tune zerolatency --threads "$cores" --sliced-threads --profile baseline --bitrate 8000 --vbv-maxrate 8000 \
    --vbv-bufsize 267 --keyint infinite -o "$null" "$out/$s.yuv" 2>&1 | grep -E '^encoded' > "$out/$s.x264.txt"
  rm -f "$out/$s.yuv"
done
report "$out"
