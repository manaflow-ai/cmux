#!/usr/bin/env bash
# The relaunch-after-update shift bench, before and after, on one Mac in one fleet step. Two separate relaunch-shift.sh
# steps landed on different Macs (2026-11-29), and the strictly pinned retry
# failed after 14 h when its Mac paused claims, so a before/after pair could not be compared. Leo, 2026-11-28: "first
# frame is good, second frame ruins it, then the settled frame is the same as the first frame so you shouldnt have
# torn down during second frame."
#
#   cmux-ci run --class exclusive --display --script scripts/measure/relaunch-shift-ab.sh --ref <sha> \
#     --arg=--merge=lane/a,lane/b [--arg=--before=SHA] [--arg=--rounds=3] [--arg=--frames] [--arg=--config=bench] \
#     --artifact artifacts/relaunch-shift-ab/ab.tar.gz
#
# BEFORE is --before=SHA, else this checkout's merge base with origin/feat-cmux-next (the step's own commit when it is on
# the branch). AFTER is BEFORE with each --merge branch merged in (fetched from origin or the public repository; a
# branch already in BEFORE merges as a no-op). Each arm is checked out whole into a scratch worktree, this checkout's
# harness (HARNESS below) is copied over it so both arms run the same bench, and relaunch-shift.sh runs there with the
# same arguments and its own tag. Prints both arms' tables, per-view moved lists and seed counts between
# RELAUNCH-SHIFT-AB-BEGIN and -END, then one line: RELAUNCH-SHIFT-AB machine=... before={...} after={...}.
# Test: scripts/measure/tests/relaunch-shift-ab.test.sh.
set -uo pipefail

# The files every arm runs from this checkout, whatever its commit has: the fleet entry, the bench, the journey and its
# neighbour modules (restore-journey.py imports build_names, launch_shift and its rj_* modules from its own folder).
HARNESS=(scripts/measure/relaunch-shift.sh scripts/measure/fetch-commit.sh scripts/cmux-next/relaunch-shift-bench.py
  scripts/cmux-next/launch_shift.py scripts/cmux-next/restore-journey.py scripts/cmux-next/bench_launch.py
  scripts/cmux-next/build_names.py)

# ab_plan ARGS...: prints the plan as KEY=VALUE lines (before, merge, bench), refusing unknown arguments.
ab_plan() {
  local before="" merge="" bench=() arg b branches=()
  for arg in "$@"; do
    case "$arg" in
      --before=*) before="${arg#--before=}" ;;
      --merge=*) merge="${arg#--merge=}" ;;
      --rounds=*|--seconds=*|--skip=*|--variants=*|--config=*|--frames) bench+=("$arg") ;;
      *) echo "relaunch-shift-ab: unknown argument $arg" >&2; return 2 ;;
    esac
  done
  [[ -n "$merge" ]] || { echo "relaunch-shift-ab: --merge=BRANCH[,BRANCH...] is required (the after arm)" >&2; return 2; }
  IFS=, read -r -a branches < <(printf '%s\n' "$merge")
  for b in ${branches[@]+"${branches[@]}"}; do
    [[ "$b" =~ ^[A-Za-z0-9._/-]+$ ]] || { echo "relaunch-shift-ab: bad branch name '$b'" >&2; return 2; }
  done
  echo "before=$before"
  echo "merge=${branches[*]}"
  echo "bench=${bench[*]-}"
}

# ab_fetch_branch ROOT BRANCH: puts BRANCH's head in ROOT's refs/ab/BRANCH (origin first, then the public repository;
# a fleet step's source has no origin remote).
# A fleet step's source is shallow: an unbounded fetch of a branch pulled its whole history, silent (-q, stderr
# dropped), and the controller stopped step 5a3ca004 as hung after 45 min with no line past its setup. SINCE (an ISO
# date, from ab_since) bounds the fetch to the history the merge onto BEFORE needs; each fetch prints its start and
# end and runs under ab_heartbeat, so the step log never goes quiet for long.
ab_fetch_branch() {
  local root="$1" b="$2" since="${3:-}" remote depth=() t0
  if [[ -n "$since" && "$(git -C "$root" rev-parse --is-shallow-repository 2>/dev/null)" == true ]]; then
    depth=(--shallow-since="$since")
  fi
  for remote in origin "${CMUX_MEASURE_FETCH_URL:-https://github.com/manaflow-ai/cmux.git}"; do
    [[ "$remote" == origin ]] && ! git -C "$root" remote get-url origin >/dev/null 2>&1 && continue
    t0=$SECONDS
    echo "relaunch-shift-ab: fetching $b from $remote ${depth[*]-}"
    if ab_heartbeat "fetch $b" git -C "$root" -c gc.auto=0 -c maintenance.auto=false fetch --no-recurse-submodules \
      --no-tags ${depth[@]+"${depth[@]}"} "$remote" "+refs/heads/$b:refs/ab/$b"; then
      echo "relaunch-shift-ab: fetched $b in $((SECONDS - t0)) s"
      return 0
    fi
  done
  echo "relaunch-shift-ab: cannot fetch branch $b" >&2
  return 1
}

# ab_since SHA: the date the bounded branch fetches start from, AB_SINCE_DAYS (default 7) before SHA's commit date.
ab_since() {
  local ts
  ts="$(git log -1 --format=%ct "$1" 2>/dev/null)" || return 1
  [[ -n "$ts" ]] || return 1
  echo "@$((ts - ${AB_SINCE_DAYS:-7} * 86400))"
}

# ab_heartbeat LABEL CMD...: runs CMD, printing "LABEL: still running (N s)" every AB_HEARTBEAT_S (default 60) seconds
# while it runs; returns CMD's status.
ab_heartbeat() {
  local label="$1" pid beat status t0=$SECONDS
  shift
  "$@" &
  pid=$!
  ( trap '' PIPE; while sleep "${AB_HEARTBEAT_S:-60}"; do echo "relaunch-shift-ab: $label: still running ($((SECONDS - t0)) s)"; done ) &
  beat=$!
  wait "$pid"; status=$?
  # KILL: a TERM that lands before the subshell has dropped this shell's EXIT trap runs it there, and the caller's folder is gone.
  kill -KILL "$beat" 2>/dev/null; wait "$beat" 2>/dev/null || true
  return "$status"
}

# ab_make_tree ROOT TREE SHA [BRANCH...]: a worktree of ROOT at TREE, checked out at SHA with each refs/ab/BRANCH merged
# in, ROOT's harness copied over it; prints TREE. A merge conflict fails the arm: the after arm is the branches as
# they would land.
ab_make_tree() {
  local root="$1" tree="$2" sha="$3" b f
  shift 3
  git -C "$root" worktree add -q --detach "$tree" "$sha" >&2 || return 1
  # A sparse harness checkout copies its patterns into the new tree; the build needs the whole commit.
  if [[ "$(git -C "$tree" config --bool core.sparseCheckout 2>/dev/null)" == true ]]; then
    git -C "$tree" sparse-checkout disable >&2 || return 1
  fi
  for b in "$@"; do
    if ! git -C "$tree" -c user.email=ab@cmux.dev -c user.name=relaunch-shift-ab merge -q --no-edit "refs/ab/$b" >&2; then
      echo "relaunch-shift-ab: $b does not merge onto $sha" >&2
      git -C "$tree" merge --abort >&2 || true
      return 1
    fi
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
  local root plan before merge=() bench=() out arm sha tree b status=0 summary=()
  root="$(git rev-parse --show-toplevel)" || return 2
  cd "$root" || return 2
  # shellcheck source=scripts/measure/fetch-commit.sh
  . "$root/scripts/measure/fetch-commit.sh"
  plan="$(ab_plan "$@")" || return 2
  before="$(sed -n 's/^before=//p' < <(printf '%s\n' "$plan"))"
  read -r -a merge < <(printf '%s\n' "$(sed -n 's/^merge=//p' < <(printf '%s\n' "$plan"))")
  read -r -a bench < <(printf '%s\n' "$(sed -n 's/^bench=//p' < <(printf '%s\n' "$plan"))")
  out="$root/artifacts/relaunch-shift-ab"
  mkdir -p "$out"
  scratch="$(mktemp -d "${TMPDIR:-/tmp}/rshift-ab.XXXXXX")"
  ab_root="$root"
  trap ab_cleanup EXIT
  if [[ -z "$before" ]]; then
    ab_fetch_branch "$root" feat-cmux-next || return 1
    before="$(git merge-base HEAD refs/ab/feat-cmux-next 2>/dev/null || git rev-parse HEAD)"
  else
    echo "relaunch-shift-ab: fetching before $before"
    ab_heartbeat "fetch before" measure_fetch_commit "$root" "$before" || return 1
  fi
  before="$(git rev-parse "$before^{commit}")" || return 1
  local since
  since="$(ab_since "$before")" || since=""
  for b in ${branches[@]+"${branches[@]}"}; do ab_fetch_branch "$root" "$b" "$since" || return 1; done
  # A bounded fetch can stop short of the merge base on a branch older than the window: deepen until one exists.
  for b in ${branches[@]+"${branches[@]}"}; do
    git merge-base "$before" "refs/ab/$b" >/dev/null 2>&1 && continue
    echo "relaunch-shift-ab: no merge base for $b within the window; deepening"
    measure_merge_base "$root" "$before" "$(git rev-parse "refs/ab/$b")" >/dev/null || return 1
  done
  echo "RELAUNCH-SHIFT-AB-PLAN machine=$(hostname -s) before=$before merge=${merge[*]} bench=${bench[*]-}"
  for arm in before after; do
    if [[ "$arm" == before ]]; then tree="$(ab_make_tree "$root" "$scratch/before" "$before")" || return 1
    else tree="$(ab_make_tree "$root" "$scratch/after" "$before" ${branches[@]+"${branches[@]}"})" || return 1; fi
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
  echo "RELAUNCH-SHIFT-AB machine=$(hostname -s) ${summary[*]}"
  (cd "$out" && tar -czf ab.tar.gz before after) || true
  return "$status"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
