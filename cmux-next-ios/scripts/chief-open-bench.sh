#!/usr/bin/env bash
# chief-open-bench.sh --device UDID --bundle BUNDLE_ID [--runs N] [--out FILE] [--timeout SECONDS]
#
# Times opening Chief to its first page on a real iPhone, over its real link to the Mac it is paired with,
# for the three ways the phone has opened Chief (ChiefOpenBench.swift): five round trips (before #75037),
# three (#75037) and two (the follow-up). Launches the DEBUG app with CMUX_MOBILE_CHIEF_OPEN_BENCH=N, waits
# for its report in the app's data container, copies it here and prints p50 and p95 per way, with the
# interfaces the phone's route used (cellular, wifi). For a cellular number, turn the phone's Wi-Fi off
# first and keep it on USB, so devicectl still reaches it while the app's link goes over cellular.
set -euo pipefail
device="" bundle="" runs=30 out="" timeout=900
while [[ $# -gt 0 ]]; do
  case "$1" in
    --device) device="$2"; shift 2 ;;
    --bundle) bundle="$2"; shift 2 ;;
    --runs) runs="$2"; shift 2 ;;
    --out) out="$2"; shift 2 ;;
    --timeout) timeout="$2"; shift 2 ;;
    -h|--help) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "chief-open-bench.sh: unknown argument $1" >&2; exit 2 ;;
  esac
done
[[ -n "$device" && -n "$bundle" ]] || { echo "chief-open-bench.sh: --device and --bundle are required" >&2; exit 2; }
[[ "$runs" =~ ^[0-9]+$ && "$runs" -ge 1 && "$runs" -le 200 ]] || { echo "chief-open-bench.sh: --runs takes 1 to 200" >&2; exit 2; }
out="${out:-chief-open-bench-$(date -u +%Y%m%dT%H%M%SZ).json}"
work="$(mktemp -d "${TMPDIR:-/tmp}/chief-open-bench.XXXXXX")"
trap 'rm -rf "$work"' EXIT
launched="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
# The report echoes the nonce: a report is this launch's whatever the phone's clock says.
nonce="$(od -An -N8 -tx1 /dev/urandom | tr -dc '0-9a-f')"
DEVICECTL_CHILD_CMUX_MOBILE_CHIEF_OPEN_BENCH="$runs" DEVICECTL_CHILD_CMUX_MOBILE_CHIEF_OPEN_BENCH_NONCE="$nonce" \
  xcrun devicectl device process launch --terminate-existing --device "$device" "$bundle" >/dev/null \
  || { echo "chief-open-bench.sh: could not launch $bundle (is the phone unlocked?)" >&2; exit 1; }
echo "chief-open-bench.sh: launched $bundle at $launched, $runs rounds; waiting up to $timeout s for its report" >&2
deadline=$((SECONDS + timeout))
while (( SECONDS < deadline )); do
  rm -f "$work/report.json"
  if xcrun devicectl device copy from --device "$device" --domain-type appDataContainer --domain-identifier "$bundle" \
      --source "Library/Application Support/cmux-dogfood/chief-open-bench.json" --destination "$work/report.json" \
      --timeout 15 >/dev/null 2>&1 \
    && /usr/bin/python3 -I -c 'import json,sys; r=json.load(open(sys.argv[1])); sys.exit(0 if r.get("nonce") == sys.argv[2] else 1)' \
      "$work/report.json" "$nonce" 2>/dev/null; then
    cp "$work/report.json" "$out"
    /usr/bin/python3 -I - "$out" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
print(f"interfaces: {', '.join(r['interfaces']) or 'unknown'}; transport: {r['transport']}; chat: {r['messagesInChat']} messages")
print("| Opening | Round trips | p50 | p95 | Runs |")
print("| --- | ---: | ---: | ---: | ---: |")
for key, trips in (("five", 5), ("three", 3), ("two", 2)):
    t = r["timings"].get(key)
    if t: print(f"| {key} | {trips} | {t['p50Ms']:.0f} ms | {t['p95Ms']:.0f} ms | {t['runs']} |")
if r.get("error"): print(f"stopped early: {r['error']}")
PY
    echo "chief-open-bench.sh: report saved to $out" >&2
    exit 0
  fi
  sleep 5
done
echo "chief-open-bench.sh: no report in $timeout s (is Chief live on the phone? a DEBUG build?)" >&2
exit 1
