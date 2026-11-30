#!/usr/bin/env bash
# The relaunch-after-update shift bench, before and after, on one Mac in one fleet step. Two separate relaunch-shift.sh
# steps landed on different Macs (2026-11-29), and the strictly pinned retry failed after 14 h when its Mac paused
# claims, so a before/after pair could not be compared. Leo, 2026-11-28: "first frame is good, second frame ruins it,
# then the settled frame is the same as the first frame so you shouldnt have torn down during second frame."
#
#   cmux-ci run --class exclusive --display --script scripts/measure/relaunch-shift-ab.sh --ref <sha on feat-cmux-next> \
#     --arg=--before=SHA [--arg=--change=SHA,SHA] [--arg=--pr=N,N] [--arg=--rounds=3] [--arg=--frames] \
#     [--arg=--config=bench] --artifact artifacts/relaunch-shift-ab/ab.tar.gz
#
# BEFORE is --before=SHA (default: this checkout's commit). AFTER is BEFORE with each change applied as a diff, in order:
#   --change=SHA  a commit's own change (SHA^..SHA): a fix squash-merged on the branch after BEFORE
#   --pr=N        pull request N's diff, from GitHub's public .diff: a fix not merged yet
# Diffs, not merges: a step's source is a shallow checkout with no origin remote, so it has no merge base to merge with,
# and a branch fetch there downloads its whole history (step 5a3ca004, 2026-11-30, sat silent in one until the
# controller stopped it at its 45-minute limit). A change needs only its commit and parent; every fetch is bounded and
# logged. A diff that does not apply fails the arm with its reason.
# Each arm is checked out whole into a scratch worktree, this checkout's harness (HARNESS below) is copied over it so
# both arms run the same bench, and relaunch-shift.sh runs there with the same arguments and its own tag. Prints both
# arms' tables, per-view moved lists and seed counts between RELAUNCH-SHIFT-AB-BEGIN and -END, then one line:
# RELAUNCH-SHIFT-AB machine=... before={...} after={...}. Test: scripts/measure/tests/relaunch-shift-ab.test.sh.
set -uo pipefail

# The files every arm runs from this checkout, whatever its commit has: the fleet entry, the bench, the journey and its
# neighbour modules (restore-journey.py imports build_names, launch_shift and its rj_* modules from its own folder).
HARNESS=(scripts/measure/relaunch-shift.sh scripts/measure/fetch-commit.sh scripts/cmux-next/relaunch-shift-bench.py
  scripts/cmux-next/launch_shift.py scripts/cmux-next/restore-journey.py scripts/cmux-next/bench_launch.py
  scripts/cmux-next/build_names.py)
AB_PR_DIFF_URL="${AB_PR_DIFF_URL:-https://patch-diff.githubusercontent.com/raw/manaflow-ai/cmux/pull}"

# ab_plan ARGS...: prints the plan as KEY=VALUE lines (before, changes as change:SHA / pr:N items, bench), refusing
# unknown arguments, malformed items and a plan with no change.
ab_plan() {
  local before="" bench=() items=() arg x list=()
  for arg in "$@"; do
    case "$arg" in
      --before=*) before="${arg#--before=}" ;;
      --change=*)
        IFS=, read -r -a list <<<"${arg#--change=}"
        for x in ${list[@]+"${list[@]}"}; do
          [[ "$x" =~ ^[0-9a-f]{7,40}$ ]] || { echo "relaunch-shift-ab: bad commit '$x'" >&2; return 2; }
          items+=("change:$x")
        done ;;
      --pr=*)
        IFS=, read -r -a list <<<"${arg#--pr=}"
        for x in ${list[@]+"${list[@]}"}; do
          [[ "$x" =~ ^[0-9]+$ ]] || { echo "relaunch-shift-ab: bad pull request '$x'" >&2; return 2; }
          items+=("pr:$x")
        done ;;
      --rounds=*|--seconds=*|--skip=*|--variants=*|--config=*|--frames) bench+=("$arg") ;;
      *) echo "relaunch-shift-ab: unknown argument $arg" >&2; return 2 ;;
    esac
  done
  ((${#items[@]})) || { echo "relaunch-shift-ab: no change for the after arm (--change=SHA or --pr=N)" >&2; return 2; }
  [[ -z "$before" || "$before" =~ ^[0-9a-f]{7,40}$ ]] || { echo "relaunch-shift-ab: bad --before '$before'" >&2; return 2; }
  echo "before=$before"
  echo "changes=${items[*]}"
  echo "bench=${bench[*]-}"
}

# ab_bounded SECONDS CMD...: runs CMD, ended after SECONDS (macOS has no GNU timeout; Perl's alarm is everywhere).
ab_bounded() {
  local s="$1"
  shift
  if command -v timeout >/dev/null 2>&1; then timeout "$s" "$@"
  elif command -v gtimeout >/dev/null 2>&1; then gtimeout "$s" "$@"
  else perl -e 'alarm shift; exec @ARGV or exit 127' "$s" "$@"
  fi
}

# ab_patch ROOT ITEM OUT: writes ITEM's diff to OUT. change:SHA fetches SHA and its parent (bounded) and diffs them;
# pr:N downloads the pull request's diff (bounded).
ab_patch() {
  local root="$1" item="$2" out="$3" sha
  case "$item" in
    change:*)
      sha="${item#change:}"
      echo "relaunch-shift-ab: fetching $sha and its parent" >&2
      ab_bounded 600 bash -c '. "$1/scripts/measure/fetch-commit.sh"; measure_fetch_commit "$1" "$2" 2' _ "$root" "$sha" >&2 \
        || { echo "relaunch-shift-ab: cannot fetch $sha" >&2; return 1; }
      git -C "$root" diff --binary "$sha^" "$sha" >"$out" || return 1 ;;
    pr:*)
      echo "relaunch-shift-ab: downloading pull request ${item#pr:}'s diff" >&2
      curl -fsSL --max-time 180 --retry 2 -o "$out" "$AB_PR_DIFF_URL/${item#pr:}.diff" \
        || { echo "relaunch-shift-ab: cannot download pull request ${item#pr:}'s diff" >&2; return 1; }
      [[ -s "$out" ]] || { echo "relaunch-shift-ab: pull request ${item#pr:}'s diff is empty" >&2; return 1; } ;;
    *) echo "relaunch-shift-ab: unknown change $item" >&2; return 2 ;;
  esac
  echo "relaunch-shift-ab: $item: $(grep -c '^diff --git' "$out") file(s)" >&2
}

# ab_make_tree ROOT TREE SHA [PATCH...]: a worktree of ROOT at TREE, checked out at SHA with each PATCH applied and
# committed in order, ROOT's harness copied over it; prints TREE. A patch that does not apply (with --3way, then
# without) fails the arm: the after arm is the changes as they would land, or nothing.
ab_make_tree() {
  local root="$1" tree="$2" sha="$3" p f
  shift 3
  git -C "$root" worktree add -q --detach "$tree" "$sha" >&2 || return 1
  # A sparse harness checkout copies its patterns into the new tree; the build needs the whole commit.
  if [[ "$(git -C "$tree" config --bool core.sparseCheckout 2>/dev/null)" == true ]]; then
    git -C "$tree" sparse-checkout disable >&2 || return 1
  fi
  for p in "$@"; do
    if ! git -C "$tree" apply --3way --whitespace=nowarn "$p" >&2 2>/dev/null \
      && ! git -C "$tree" apply --whitespace=nowarn "$p" >&2; then
      echo "relaunch-shift-ab: $(basename "$p") does not apply onto $sha" >&2
      return 1
    fi
    git -C "$tree" add -A >&2 && git -C "$tree" -c user.email=ab@cmux.dev -c user.name=relaunch-shift-ab \
      commit -q --no-verify -m "relaunch-shift-ab: $(basename "$p")" >&2 || return 1
  done
  for f in "${HARNESS[@]}"; do
    if [[ -f "$root/$f" ]]; then mkdir -p "$(dirname "$tree/$f")" && cp "$root/$f" "$tree/$f"; fi
  done
  for f in "$root"/scripts/cmux-next/rj_*.py; do
    if [[ -f "$f" ]]; then mkdir -p "$tree/scripts/cmux-next" && cp "$f" "$tree/scripts/cmux-next/"; fi
  done
  echo "$tree"
}

# ab_seed_counts JOURNEY_DIR: "pass=N fail=M" over the journey's seed rows, then each failed row.
ab_seed_counts() {
  python3 -I - "$1/report.json" <<'EOF'
import json, sys
try:
    rows = json.load(open(sys.argv[1]))
except (OSError, ValueError):
    print("pass=? fail=? (no journey report)"); sys.exit(0)
seed = [r for r in rows if r.get("area") == "seed"]
print(f"pass={sum(1 for r in seed if r.get('ok'))} fail={sum(1 for r in seed if not r.get('ok'))}")
for r in seed:
    if not r.get("ok"):
        print(f"  FAIL {r.get('item')}: {str(r.get('detail', ''))[:200]}")
EOF
}

# ab_views JOURNEY_DIR: per relaunch and window, each frame after the first in which views moved, and what moved.
ab_views() {
  python3 -I - "$1" <<'EOF'
import glob, json, os, sys
base = os.path.join(sys.argv[1], "launch-frames")
for rnd in sorted(os.listdir(base)) if os.path.isdir(base) else []:
    for w in sorted(glob.glob(os.path.join(base, rnd, "window-*"))):
        try:
            d = json.load(open(os.path.join(w, "frames.json")))
        except (OSError, ValueError):
            continue
        ms = d.get("processMs") or []
        flags = d.get("moved") or []
        moved = [(i, ms[i] if i < len(ms) else None, d["movedViews"][i]) for i in range(1, len(flags)) if flags[i]]
        print(f"{rnd} {os.path.basename(w)}: {len(moved)} moved frames")
        for i, t, views in moved:
            at = f"{t:.0f}ms" if isinstance(t, (int, float)) else "?"
            print(f"  #{i} {at}: {'; '.join(views)}")
EOF
}

# ab_summary REPORT_JSON: the arm's medians as one compact JSON object.
ab_summary() {
  python3 -I -c 'import json,sys
try: m=json.load(open(sys.argv[1]))["median"]
except Exception: print("{}"); sys.exit(0)
print(json.dumps({k: m.get(k) for k in ("geometry_frames","pixel_frames","first_frame_is_final","shift_score","settled_match_ms")}, separators=(",",":")))' "$1"
}

# ab_cleanup: the EXIT trap: the two arm worktrees and the scratch folder go.
ab_cleanup() {
  local t
  for t in "$scratch"/before "$scratch"/after; do git -C "$ab_root" worktree remove --force "$t" >/dev/null 2>&1; done
  rm -rf "$scratch"
}

main() {
  local root plan before items=() bench=() out arm sha tree item n=0 status=0 summary=() patches=()
  root="$(git rev-parse --show-toplevel)" || return 2
  cd "$root" || return 2
  plan="$(ab_plan "$@")" || return 2
  before="$(sed -n 's/^before=//p' <<<"$plan")"
  read -r -a items <<<"$(sed -n 's/^changes=//p' <<<"$plan")"
  read -r -a bench <<<"$(sed -n 's/^bench=//p' <<<"$plan")"
  out="$root/artifacts/relaunch-shift-ab"
  mkdir -p "$out"
  scratch="$(mktemp -d "${TMPDIR:-/tmp}/rshift-ab.XXXXXX")"
  ab_root="$root"
  trap ab_cleanup EXIT
  if [[ -n "$before" ]]; then
    echo "relaunch-shift-ab: fetching before $before" >&2
    ab_bounded 600 bash -c '. "$1/scripts/measure/fetch-commit.sh"; measure_fetch_commit "$1" "$2"' _ "$root" "$before" >&2 || return 1
  fi
  before="$(git rev-parse "${before:-HEAD}^{commit}")" || return 1
  for item in ${items[@]+"${items[@]}"}; do
    n=$((n + 1))
    ab_patch "$root" "$item" "$scratch/$n-${item//[:\/]/-}.diff" || return 1
    patches+=("$scratch/$n-${item//[:\/]/-}.diff")
  done
  echo "RELAUNCH-SHIFT-AB-PLAN machine=$(hostname -s) before=$before changes=${items[*]-} bench=${bench[*]-}"
  for arm in before after; do
    if [[ "$arm" == before ]]; then tree="$(ab_make_tree "$root" "$scratch/before" "$before")" || return 1
    else tree="$(ab_make_tree "$root" "$scratch/after" "$before" ${patches[@]+"${patches[@]}"})" || return 1; fi
    sha="$(git -C "$tree" rev-parse HEAD)"
    echo "RELAUNCH-SHIFT-AB-ARM $arm $sha"
    # Each arm streams to the step log as it goes (the controller stops a measurement silent for 45 min) and builds
    # under its own tag, so the after build does not replace the before app.
    (cd "$tree" && RELAUNCH_SHIFT_TAG="rshift-$arm" bash scripts/measure/relaunch-shift.sh ${bench[@]+"${bench[@]}"}) 2>&1 \
      | sed -u "s/^/[$arm] /"
    (( PIPESTATUS[0] == 0 )) || status=1
    rm -rf "${out:?}/$arm"
    cp -R "$tree/artifacts/relaunch-shift" "$out/$arm" 2>/dev/null || { echo "relaunch-shift-ab: $arm wrote no artifacts" >&2; status=1; }
  done
  echo "RELAUNCH-SHIFT-AB-BEGIN"
  for arm in before after; do
    echo "## $arm"
    sed -n '1,/^Long chat/p' "$out/$arm/report.md" 2>/dev/null
    echo "seed: $(ab_seed_counts "$out/$arm/journey")"
    ab_views "$out/$arm/journey"
    summary+=("$arm=$(ab_summary "$out/$arm/report.json")")
  done
  echo "RELAUNCH-SHIFT-AB-END"
  echo "RELAUNCH-SHIFT-AB machine=$(hostname -s) ${summary[*]-}"
  (cd "$out" && tar -czf ab.tar.gz before after) || true
  return "$status"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
