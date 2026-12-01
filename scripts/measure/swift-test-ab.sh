#!/usr/bin/env bash
# A paired, interleaved A/B of one Swift test that prints its own numbers, in ONE fleet step on a shared class:
# each arm is a git worktree at its commit, built once (swift build --build-tests), then the filter runs
# base, head, base, head, ... on the same host, and each pair's head/base ratio cancels the host's load
# (hq docs/handbook/self-normalizing-metric-queued-exclusive.md: such a bench runs on a shared class, no
# measurement slot, and reports its pair spread).
#   cmux-ci run --class isolated --urgent --script scripts/measure/swift-test-ab.sh --ref <this script's sha> \
#     --arg=base=<sha> --arg=head=<sha> --arg=package=Packages/macOS/CmuxNext \
#     --arg=filter=MacScreenHomeManyHostsPerfTests --arg=prefix=MACSCREEN_PERF [--arg=rounds=5] \
#     --artifact .build/swift-test-ab/report.tgz --timeout 7200
#   base=SHA     arm A (40 hex); head=SHA arm B (40 hex)
#   package=DIR  a package under Packages/ or cmux-next-ios/
#   filter=NAME  one `swift test --filter`
#   prefix=WORD  the test's number lines: `PREFIX key=value key=value ...` (numbers); a test printing
#                several lines per run (one per size) gets keys labelled by each line's first pair, `us@n=50`
#   rounds=N     pairs (default 5, 1 to 10)
# Output: SWIFT-AB round <i> <arm> rc <N>; per key, SWIFT-AB key <k> base_p50 <v> head_p50 <v> ratio_p50 <r>
# spread_pct <s> (ratio = head/base per pair; spread = (max - min) / median of the pair ratios).
# Why: cmux#67572 (Leo, 2026-11-29: "i seemed to beachball extremely hard on the scren sharing screen like there were
# so many hosts and it just lagged everything") needed a before/after of a Swift perf test; swift-test-bench.sh is
# one arm per exclusive step, and that queue waited ~800 min.
# Verdict: exit 0 every round ran, 1 a round failed, 2 bad arguments, 3 an arm could not be built.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
here="$PWD"
base="" head="" package="" filter="" prefix="" rounds=5
for arg in "$@"; do
  case "$arg" in
    base=*) base="${arg#base=}" ;;
    head=*) head="${arg#head=}" ;;
    package=*) package="${arg#package=}" ;;
    filter=*) filter="${arg#filter=}" ;;
    prefix=*) prefix="${arg#prefix=}" ;;
    rounds=*) rounds="${arg#rounds=}" ;;
    *) echo "swift-test-ab: unknown argument '$arg'" >&2; exit 2 ;;
  esac
done
[[ "$base" =~ ^[0-9a-f]{40}$ && "$head" =~ ^[0-9a-f]{40}$ ]] || { echo "swift-test-ab: base= and head= must be 40-hex commits" >&2; exit 2; }
[[ "$package" =~ ^(Packages|cmux-next-ios)/[A-Za-z0-9_][A-Za-z0-9_./-]*$ && "/$package/" != */../* ]] ||
  { echo "swift-test-ab: package= must be a directory under Packages/ or cmux-next-ios/" >&2; exit 2; }
[[ "$filter" =~ ^[A-Za-z0-9_.:/-]+$ ]] || { echo "swift-test-ab: filter= must be a test name (letters, digits, _ . : / -)" >&2; exit 2; }
[[ "$prefix" =~ ^[A-Z][A-Z0-9_-]*$ ]] || { echo "swift-test-ab: prefix= must be an UPPER_CASE word (letters, digits, _ -)" >&2; exit 2; }
[[ "$rounds" =~ ^[0-9]+$ ]] && (( rounds >= 1 && rounds <= 10 )) || { echo "swift-test-ab: rounds= must be 1 to 10" >&2; exit 2; }
[[ "${SWIFT_AB_PARSE_ONLY:-0}" == 1 ]] && { printf 'base=%s head=%s package=%s filter=%s prefix=%s rounds=%s\n' "$base" "$head" "$package" "$filter" "$prefix" "$rounds"; exit 0; }
out="$here/.build/swift-test-ab"
rm -rf "$out" && mkdir -p "$out"
trap 'exit 143' TERM; trap 'exit 130' INT; trap 'exit 129' HUP
scratch=""
cleanup() {
  local code=$?
  if [ -n "$scratch" ]; then
    for arm in base head; do
      [ -d "$scratch/$arm" ] && git -C "$here" worktree remove --force "$scratch/$arm" >/dev/null 2>&1
    done
    rm -rf "$scratch"
    git -C "$here" worktree prune >/dev/null 2>&1
  fi
  exit "$code"
}
trap cleanup EXIT
echo "SWIFT-AB host $(hostname -s) macOS $(sw_vers -productVersion 2>/dev/null) base $base head $head filter $filter rounds $rounds"
scratch="$(mktemp -d)"
for arm in base head; do
  ref="$base"; [ "$arm" = head ] && ref="$head"
  if ! git cat-file -e "$ref^{commit}" 2>/dev/null; then
    depth=()
    [[ "$(git rev-parse --is-shallow-repository)" == true ]] && depth=(--depth 1)
    for remote in origin /Users/Shared/cmux-build-fleet/git/cmux.git https://github.com/manaflow-ai/cmux.git; do
      git fetch --no-recurse-submodules --quiet ${depth[@]+"${depth[@]}"} "$remote" "$ref" 2>/dev/null && break
    done
  fi
  git worktree add --quiet --detach "$scratch/$arm" "$ref" || { echo "SWIFT-AB cannot check out $arm $ref" >&2; exit 3; }
  [ -f "$scratch/$arm/$package/Package.swift" ] || { echo "SWIFT-AB $arm $ref has no $package/Package.swift" >&2; exit 3; }
  start=$(date +%s)
  (cd "$scratch/$arm/$package" && swift build --build-tests) > "$out/build-$arm.log" 2>&1
  rc=$?
  echo "SWIFT-AB build $arm rc $rc $(( $(date +%s) - start ))s"
  (( rc == 0 )) || { grep -E 'error:' "$out/build-$arm.log" | head -n 20; exit 3; }
done
status=0
for i in $(seq 1 "$rounds"); do
  for arm in base head; do
    (cd "$scratch/$arm/$package" && swift test --skip-build --filter "$filter") > "$out/$arm-$i.log" 2>&1
    rc=$?
    echo "SWIFT-AB round $i $arm rc $rc"
    (( rc == 0 )) || status=1
    grep -E "^$prefix " "$out/$arm-$i.log" | sed "s/^/SWIFT-AB line $i $arm /"
  done
done
python3 -I - "$out" "$rounds" "$prefix" <<'PY'
import re, statistics, sys
out, rounds, prefix = sys.argv[1], int(sys.argv[2]), sys.argv[3]
vals = {}  # (arm, round) -> {key: value}
for arm in ("base", "head"):
    for i in range(1, rounds + 1):
        row = {}
        try:
            text = open(f"{out}/{arm}-{i}.log", errors="replace").read()
        except OSError:
            continue
        lines = [re.findall(r"(\w+)=([-0-9.eE+]+)", line) for line in text.splitlines() if line.startswith(prefix + " ")]
        lines = [pairs for pairs in lines if pairs]
        for pairs in lines:
            # Several lines (one per size): the first pair names the line, so n=50 and n=1000 stay apart.
            label = f"@{pairs[0][0]}={pairs[0][1]}" if len(lines) > 1 else ""
            for k, v in (pairs[1:] if label else pairs):
                row[k + label] = float(v)
        vals[(arm, i)] = row
keys = sorted({k for row in vals.values() for k in row})
for k in keys:
    b = [vals.get(("base", i), {}).get(k) for i in range(1, rounds + 1)]
    h = [vals.get(("head", i), {}).get(k) for i in range(1, rounds + 1)]
    pairs = [(x, y) for x, y in zip(b, h) if x is not None and y is not None and x > 0]
    if not pairs:
        print(f"SWIFT-AB key {k} pairs 0")
        continue
    ratios = [y / x for x, y in pairs]
    med = statistics.median(ratios)
    spread = (max(ratios) - min(ratios)) / med * 100 if med else float("nan")
    bs = [x for x, _ in pairs]; hs = [y for _, y in pairs]
    print(f"SWIFT-AB key {k} pairs {len(pairs)} base_p50 {statistics.median(bs):.3f} base_max {max(bs):.3f} "
          f"head_p50 {statistics.median(hs):.3f} head_max {max(hs):.3f} ratio_p50 {med:.4f} spread_pct {spread:.1f}")
PY
echo "SWIFT-AB verdict exit $status base $base head $head rounds $rounds"
tar -czf "$out.tgz" -C "$out" . && mv "$out.tgz" "$out/report.tgz"
exit "$status"
