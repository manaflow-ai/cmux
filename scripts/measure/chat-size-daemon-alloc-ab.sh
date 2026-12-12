#!/usr/bin/env bash
# The Mac daemon's allocator A/B on the chat-size bench's daemon_mb (scripts/cmux-next/chat-size-ratio.py): one
# NIGHTLY, two copies, each with its daemon (Contents/Resources/bin/cmux, which bin/acpmux links to) replaced by the
# cmux-tui binary built at this commit, A with the system allocator the Mac ships, B with the bench-only
# `mimalloc-mac` feature (mimalloc with the musl packages' options, crates/cmux-tui/src/bin/cmux-tui.rs). Both copies
# are re-sealed ad hoc the same way (swap-binary.sh seal), so the arms differ only by the allocator. A measurement:
# the shipped Mac build keeps the system allocator.
#
# Leo, 2026-11-19: "we need to be able to have infinite chats, infinitely long chats".
#
#   cmux-ci run --class exclusive --measurement --display --label measure \
#     --script scripts/measure/chat-size-daemon-alloc-ab.sh --ref <sha> \
#     [--arg=sizes=mb1,gb1] [--arg=runs=3] [--arg=rounds=1] [--arg=nightly=/Applications/cmux\ NIGHTLY.app] --timeout 7200
#
# Rounds alternate the order (A B, then B A). Each arm's report.json and log go to $FAST_CHECKS_OUT. Prints
#   CSDAB build <arm> s=<seconds> mimalloc_symbols=<n>
#   CSDAB round <r> <arm> rc=<rc> <size> daemon_mb=<median> unloaded=[..] loaded=[..] ratio=<x>
#   AB-SUMMARY {json}: per arm and size the daemon_mb medians and ratios over the rounds, and B - A
# Exit 0 every arm measured, 1 a run missed a reading, 3 nothing could run (no NIGHTLY, a build failed).
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 3
nightly="/Applications/cmux NIGHTLY.app" sizes=mb1,gb1 runs=3 rounds=1
for arg in "$@"; do
  case "$arg" in
    nightly=*) nightly="${arg#nightly=}" ;;
    sizes=*) sizes="${arg#sizes=}" ;;
    runs=[1-9]*) runs="${arg#runs=}" ;;
    rounds=[1-9]*) rounds="${arg#rounds=}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
out="${FAST_CHECKS_OUT:-$PWD/.build/chat-size-daemon-alloc-ab}"
mkdir -p "$out"
work="$(mktemp -d "${TMPDIR:-/tmp}/csdab.XXXXXX")"
trap 'rm -rf "$work"' EXIT
[[ -x "$nightly/Contents/Resources/bin/cmux" ]] || { echo "CSDAB refused: no $nightly/Contents/Resources/bin/cmux"; exit 3; }
echo "CSDAB host macOS $(sw_vers -productVersion) $(sysctl -n hw.model) mem=$(( $(sysctl -n hw.memsize) / 1073741824 ))GiB" \
  "nightly=$(defaults read "$nightly/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null)" \
  "commit=$(git rev-parse HEAD) free=$(df -g "$work" | awk 'NR==2{print $4}')GiB"
command -v cargo >/dev/null || ./scripts/install-rust-ci.sh >"$out/install-rust.log" 2>&1
export PATH="$HOME/.cargo/bin:$PATH"

build() {  # ARM FEATURES...
  local arm="$1" start=$SECONDS
  shift
  (cd cmux-tui && CARGO_TARGET_DIR="$work/target" cargo build --locked --release -p cmux-tui --bin cmux-tui "$@") \
    >"$out/build-$arm.log" 2>&1 || { echo "CSDAB build $arm failed"; tail -20 "$out/build-$arm.log"; exit 3; }
  cp "$work/target/release/cmux-tui" "$work/cmux-$arm"
  echo "CSDAB build $arm s=$((SECONDS - start)) mimalloc_symbols=$(nm "$work/cmux-$arm" 2>/dev/null | grep -c 'mi_option_set')"
}
build A
build B --features mimalloc-mac
rm -rf "$work/target"  # its disk, before the 1 GB chats

for arm in A B; do
  app="$work/$arm/$(basename "$nightly")"
  mkdir -p "$work/$arm"
  cp -cR "$nightly" "$app" 2>/dev/null || ditto "$nightly" "$app" || exit 3
  rm -f "$app/Contents/Resources/bin/cmux"
  cp "$work/cmux-$arm" "$app/Contents/Resources/bin/cmux"
  bash scripts/cmux-next/swap-binary.sh seal "$app" "$nightly" >"$out/seal-$arm.log" 2>&1 \
    || { echo "CSDAB seal $arm failed"; tail -5 "$out/seal-$arm.log"; exit 3; }
  echo "CSDAB arm $arm $(tail -1 "$out/seal-$arm.log") version=$("$app/Contents/Resources/bin/acpmux" --version 2>&1 | head -1)"
done

status=0
for r in $(seq 1 "$rounds"); do
  if (( r % 2 )); then order="A B"; else order="B A"; fi
  for arm in $order; do
    report="$out/report-$arm-$r.json"
    python3 scripts/cmux-next/chat-size-ratio.py --app "$work/$arm/$(basename "$nightly")" --json "$report" \
      --sizes "$sizes" --runs "$runs" --flings 1 --fling-seconds 1 --keys 5 --work "$work" \
      >"$out/run-$arm-$r.log" 2>&1
    rc=$?
    (( rc == 0 )) || status=1
    python3 -I - "$report" "$arm" "$r" "$rc" <<'PY'
import json, statistics, sys
path, arm, r, rc = sys.argv[1:]
try:
    rep = json.load(open(path))
except (OSError, ValueError) as e:
    print(f"CSDAB round {r} {arm} rc={rc} no report: {e}"); sys.exit()
rows = {x["name"]: x.get("value") for x in rep.get("rows", []) if isinstance(x, dict) and "name" in x}
for size, rec in rep.get("sizes", {}).items():
    runs = rec.get("runs", [])
    un = [x.get("daemon_unloaded_mb") for x in runs]
    lo = [x.get("daemon_loaded_mb") for x in runs]
    d = [b - a for a, b in zip(un, lo) if a is not None and b is not None]
    print(f"CSDAB round {r} {arm} rc={rc} {size} daemon_mb={statistics.median(d) if d else None} "
          f"unloaded={un} loaded={lo} ratio={rows.get(f'chat_size.{size}.daemon_mb_ratio')}")
PY
  done
done

python3 -I - "$out" <<'PY'
import glob, json, os, statistics, sys
out = sys.argv[1]
arms = {}
for path in sorted(glob.glob(os.path.join(out, "report-*.json"))):
    arm = os.path.basename(path).split("-")[1]
    try:
        rep = json.load(open(path))
    except (OSError, ValueError):
        continue
    rows = {x["name"]: x.get("value") for x in rep.get("rows", []) if isinstance(x, dict) and "name" in x}
    for size, rec in rep.get("sizes", {}).items():
        cell = arms.setdefault(arm, {}).setdefault(size, {"daemon_mb": [], "unloaded_mb": [], "loaded_mb": [], "ratio": []})
        for x in rec.get("runs", []):
            a, b = x.get("daemon_unloaded_mb"), x.get("daemon_loaded_mb")
            if a is not None and b is not None:
                cell["daemon_mb"].append(round(b - a, 2)); cell["unloaded_mb"].append(a); cell["loaded_mb"].append(b)
        if rows.get(f"chat_size.{size}.daemon_mb_ratio") is not None:
            cell["ratio"].append(rows[f"chat_size.{size}.daemon_mb_ratio"])
med = lambda v: round(statistics.median(v), 3) if v else None
summary = {arm: {size: {**c, **{k + "_median": med(c[k]) for k in ("daemon_mb", "loaded_mb", "ratio")}}
                 for size, c in sizes.items()} for arm, sizes in arms.items()}
delta = {}
for size in set(summary.get("A", {})) & set(summary.get("B", {})):
    a, b = summary["A"][size], summary["B"][size]
    delta[size] = {k: round(b[k] - a[k], 3) for k in ("daemon_mb_median", "ratio_median")
                   if a.get(k) is not None and b.get(k) is not None}
print("AB-SUMMARY " + json.dumps({"arms": summary, "B_minus_A": delta}), flush=True)
PY
exit "$status"
