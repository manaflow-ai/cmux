#!/usr/bin/env bash
# Fail a pull request only on a red its own change adds: new_red_only.sh NAME -- CMD [ARG...]
#
# Runs CMD in the merge commit's tree (the working directory). When it fails, runs the same CMD again in a
# worktree of the merge commit's first parent (the base), with the base's own copy of every script it calls. Red
# on the base too: the red is the base's, already fixed forward there (the base tier runs these checks on every
# feat-cmux-next tip), so this warns and passes. Green on the base: the change made it red, and this fails.
# A base that cannot be checked out (no HEAD^1, a shallow clone without it) fails as the change's red.
#
# Why: the cmux-next.yml `checks` job runs these guards only on feat-cmux-next tips, so a pull request that broke
# one merged green and the tip went red (base tier run 46080642938, 2026-11-27: 9 red checks, each from a change
# whose own run never ran the guard). ci/steps.toml runs them on the pull request through this wrapper.
set -uo pipefail
name="${1:?usage: new_red_only.sh NAME -- CMD [ARG...]}"
shift
[[ "${1:-}" == "--" ]] && shift
(( $# > 0 )) || { echo "usage: new_red_only.sh NAME -- CMD [ARG...]" >&2; exit 2; }

# A base red no longer excuses the change whole. When the base is red too, the change fails if its output names a
# failure the base's output lacks (red_lines below: normalized, compared as a multiset, so a moved line, a new timing,
# a different temp dir or a changed count is not a new failure, and a second copy of a line is). Why: the base had 3
# to 6 UI text budget reds at the parent of each of five PRs that each added one more (c7374503966e, 2ec030cb2a94,
# a20c15dcae36, 9c65bc3ae7fe, 458bd5974a65); the whole-check exit read "red on the base too" and passed all five.
#
# The base re-run is bounded by the step's own time: ci_steps.py exports CI_STEP_DEADLINE (the epoch second the
# step is stopped at), and the base re-run gets what is left of it less NEW_RED_ONLY_MARGIN_S (default 30). A base
# re-run that cannot finish in that time ends "base unknown": the step exits NO_VERDICT_EXIT (75) with a
# `ci-step: no verdict:` line, which ci_steps.py reads as no verdict (a skipped step: not red, not stored, the
# post-merge batch judges the merged tip), instead of the step running past its timeout and going red with no
# answer. Why: cmux#78558's python-tests-reading-changes (run 48386417719, 2026-12-09) had ~40 test files red on
# head and base alike; their base re-run ran past the step's 900 s, and a red the base shared blocked the pull
# request. A file the head fails and the partial base run already passed is still the change's red.
# NEW_RED_ONLY_EXIT_ONLY="reason" (optional, the reason is required): compare the exit status only, the old
# behaviour, for a check whose output cannot be compared. tests/test_new_red_only.py lists each such step from
# ci/steps.toml and fails when one has no reason, so none is opted out unseen.
# red_lines FILE ROOT: the failure lines of one run's output, one per line, normalized. In order of preference:
#  1. structured: lines "red: path: key" (a checker prints one per failure; the key is the identity);
#  2. test ids: unittest "FAIL: test (mod.Class)" / "ERROR: ...", pytest "FAILED path::test", TAP "not ok N name";
#     a runner's per-file result "FAILED tests/x.sh (exit N)" (shell_guards_reading_changes.py) or "FAILED: path
#     (exit N)" (run_python_test_lane.py), so its setup chatter (submodule init, simulator UDIDs) is not read as a
#     failure (cmux#70150 failed on it twice; cmux#78334: the colon form was compared line by line); plus, per
#     unittest failure, its finding lines (a repo path and a colon, digits masked) keyed by the id (cmux#78248);
#  3. otherwise every output line (digits masked, so a count is not an identity).
# Normalized away: colors, the checkout's path (ROOT and the working directory), temp dirs, line:column numbers,
# "line N" and a subTest's "line=N" (cmux#76955, 2026-12-09: two lines added above a base red at cmux-next.yml:5845
# printed it as "(workflow='cmux-next.yml', line=5847)", read as a new failure), any numeric subTest value (cmux#84421,
# 2026-12-15: a new workflow moved a whole-tree subTest's "count=353" to "count=354"), durations, addresses, long hex
# ids.
masknum() { sed -E 's/[0-9]+/N/g'; }
red_lines() {
  local f="$1" root="$2" pick mask=cat filtered
  # Strip lines emitted inside passing run_python_test_lane.py blocks ("==> path ok in Ns") so stdout
  # from a passing test (e.g. a unit test asserting on synthetic "FAILED ... (exit 1)" lines) is never
  # scraped as a failure identity.
  filtered="$(mktemp)"
  # Strip NUL bytes so GNU grep/mawk never classify a test log as binary and silently drop FAILED lines.
  tr -d '\000' < "$f" | awk '
    /^==> [^ ]+ ok in [0-9.]+s$/ { skip=1; next }
    /^==> [^ ]+ FAILED \(exit -?[0-9]+\) in [0-9.]+s$/ || /^==> [0-9]+ tests? in [0-9.]+s / { skip=0 }
    !skip { print }
  ' > "$filtered"
  if grep -a -q -E '^red: ' "$filtered"; then
    pick() { grep -a -E '^red: ' "$filtered" | sed -E 's/^red: //'; }
  elif grep -a -q -E '^(FAIL|ERROR): |^(FAILED|ERROR) [^ ]+::|^not ok [0-9]+|^FAILED:? [^ ]+ \(exit -?[0-9]+\)$' "$filtered"; then
    pick() {
      grep -a -E '^(FAIL|ERROR): |^(FAILED|ERROR) [^ ]+::|^not ok [0-9]+|^FAILED:? [^ ]+ \(exit -?[0-9]+\)$' "$filtered" | sed -E 's/^not ok [0-9]+ -? ?/not ok /; s/^((FAILED|ERROR) [^ ]+::[^ ]+) - .*/\1/; s/^FAILED: /FAILED /; s/^((FAIL|ERROR): )[0-9]+ /\1N /'
      # A checker's count summary ("FAIL: 2 runner guard check(s) failed:") is no identity: its leading count is
      # masked, so a change that fixes one of the base's two reds reads the same line, while each failure's own
      # line still compares. cmux#76370 (2026-12-13, land-gates job ce4692967fafd79b) fixed one of two base reds of
      # tests/test_ci_self_hosted_guard.sh and was refused on "FAIL: 1 runner guard check(s) failed:" alone.
      # A unittest failure's finding lines: inside a "FAIL: id" block, a line that starts with a repo path and a
      # colon (".github/workflows/nightly.yml: 480,969 bytes ..."), digits masked. A guard that reads the whole tree
      # fails in one test whatever it finds, so the id alone let a base red hide every finding a change added:
      # cmux#78248 pushed nightly.yml over the size limit while cmux-next.yml held the same test red on the base.
      # A Python warning ("path:N: ResourceWarning: unclosed file ...") is no finding: another test's stderr, run
      # alongside (jobs=2), lands inside the block at random, so head and base differ on noise alone. cmux#81947
      # (2026-12-13, run 49061575836) was refused on three ResourceWarning lines inside a FAIL block the base shared.
      # The same class, wider: any line of another test's stream is no finding. The block ends where the lane runner
      # starts or reports another file ("==> tests/x.py ok", "N of M tests failed"), and a line that starts with
      # unittest progress dots ("....cmux/ios-fast: post refused") is a passing test's stderr glued to its dots: a
      # finding starts at its path. cmux#81535 (2026-12-13, job 151025203742) was refused twice on
      # test_ci_ios_fast_verdict.py's (ok) status chatter read as findings of test_ci_change_areas.py's base red.
      awk '/^(FAIL|ERROR): /{id=$0; next} /^Ran [0-9]+ test|^==> |^[0-9]+ of [0-9]+ tests? failed/{id=""} id != "" && /^"?[A-Za-z0-9_.-]*\/[A-Za-z0-9_.\/-]*(:[0-9]+)*: / && !/^"?\.\./ && !/:[0-9]+: [A-Za-z]*Warning: /{l=$0; sub(/^"/, "", l); print id " finding: " l}' "$filtered" \
        | sed -E -e "s#${root//#/\\#}#<root>#g" -e "s#${PWD//#/\\#}#<root>#g" | masknum
      # The checkout's path goes before the digits do: the base replay's tree is mktemp's new-red-only.XXXXXX, and a
      # digit in it (new-red-only.BZ5zie) masked to N left the path unmatched, so the base's finding read <tmp> and
      # the head's <root>. cmux#84176 (2026-12-15, jobs 152638743775 and 152638675371) was refused twice on a
      # nightly-classic-handoff.yml finding the base printed word for word.
    }
  else
    mask=masknum
    pick() { grep -a -v -E '^[[:space:]]*$|^(-+|=+)$|^Ran [0-9]+ test|^OK( |$)|^---|^::(warning|notice)' "$filtered"; }
  fi
  pick | sed -E \
    -e $'s/\\x1b\\[[0-9;]*[A-Za-z]//g' \
    -e "s#${root//#/\\#}#<root>#g" -e "s#${PWD//#/\\#}#<root>#g" \
    -e 's#(/tmp|/var/folders/[^ ]*/T|/private/tmp)/[^ :"]*#<tmp>#g' \
    -e 's#[^ :"]*(new-red-only|tmp)\.[A-Za-z0-9]{6}[^ :"]*#<tmp>#g' \
    -e 's/:[0-9]+(:[0-9]+)?/:N/g; s/(line|lines|col|column|lineno)[ =][0-9]+/\1 N/g' \
    -e 's/([(, ][A-Za-z_][A-Za-z0-9_]*=)[0-9]+([,)])/\1N\2/g' \
    -e 's/[0-9]+(\.[0-9]+)? ?(ms|s|sec|secs|seconds|minutes)([^A-Za-z]|$)/<t>\3/g; s/in [0-9.]+s/in <t>/g' \
    -e 's/0x[0-9a-fA-F]+/<addr>/g; s/[0-9a-f]{12,40}/<sha>/g' | $mask | sort
  rm -f "$filtered"
}

# new_reds HEAD_OUT BASE_ROOT BASE_OUT: the failure lines (with how many more times than the base) the head's output
# has beyond the base's.
new_reds() {
  local h b base_source="$3"
  h="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/new-red-only-h.XXXXXX")"
  b="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/new-red-only-b.XXXXXX")"
  red_lines "$1" "$PWD" > "$h"
  if [[ "$2" == "__CACHED__" ]]; then
    cp "$3" "$b"
    base_source="${4:-/dev/null}"
  else
    red_lines "$3" "$2" > "$b"
  fi
  # A runner's per-file line "FAILED path (exit N)" cut short on either side (exit 124 or 137, the lane's timeout)
  # matches the other side's per-file line for the same path whatever its exit: the file is red on the base too,
  # and a timeout says nothing more. The test ids inside it are still compared, so a head id the base lacks fails.
  # Why: cmux#81253 (run 48980740060, 2026-12-12) timed out tests/test_cmux_next_checks_workflow.py at 359 s on
  # the head, the base failed the same file with exit 1 in 214 s, and "(exit 124)" read as a new failure.
  # A file the head's time bound cut (exit 124 or 137 after M s) that the base ran for at least M s, green or red,
  # is the base's own pace: at the head's bound the base would have been cut too, so it says nothing of the change.
  # Why: cmux#81535 (job 151061814772, 2026-12-13): tests/test_cmux_next_route.py was cut at 134.4 s at the head
  # (alone as well) and passed on the base in 145.0 s; "(exit 124)" read as a new failure.
  local slow
  slow="$(awk 'function secs(l) { l = $NF; sub(/s$/, "", l); return l + 0 }
              FILENAME == ARGV[1] { if ($0 ~ /^==> [^ ]+ (ok|FAILED.*) in [0-9.]+s$/) { n = secs($0); if (n > took[$2]) took[$2] = n }; next }
              $0 ~ /^==> [^ ]+ FAILED \(exit (124|137)\) in [0-9.]+s$/ && ($2 in took) && took[$2] >= secs($0) { print $2 }' "$base_source" "$1")"
  awk -v slow="$slow" 'function file(l) { sub(/ \(exit -?[0-9]+\)$/, "", l); return l }
       function cut(l) { return l ~ / \(exit (124|137)\)$/ }
       BEGIN { n = split(slow, s, "\n"); for (i = 1; i <= n; i++) if (s[i] != "") paced["FAILED " s[i]] = 1 }
       FILENAME == ARGV[1] { have[$0]++; if ($0 ~ /^FAILED [^ ]+ \(exit -?[0-9]+\)$/) { based[file($0)] = 1; if (cut($0)) basecut[file($0)] = 1 }; next }
       { if (seen[$0]++ < have[$0]) next
         if ($0 ~ /^FAILED [^ ]+ \(exit -?[0-9]+\)$/ && based[file($0)] && (cut($0) || basecut[file($0)])) next
         if (cut($0) && paced[file($0)]) next
         print "  " $0 }' "$b" "$h"
  rm -f "$h" "$b"
}

out="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/new-red-only-out.XXXXXX")"
[[ "$out" == /* ]] || out="$PWD/$out"
checkpoint=
head=
base=
receipt_key=
# ci_steps.py gives each routed job a private CI_TOOLS directory and retries a contended step there after
# killing it. Bind a completed Python head pass to that job's checkout, command and routing inputs.
comparison_key() {
  local interpreter wrapper_sum interpreter_sum paths_sum=
  interpreter="$(command -v "$1")" || return 1
  wrapper_sum="$(cksum < "$0")" || return 1
  interpreter_sum="$(cksum < "$interpreter")" || return 1
  if [[ -n "${CI_PATHS_FILE:-}" ]]; then
    paths_sum="$(cksum < "$CI_PATHS_FILE")" || return 1
  fi
  printf 'v1'
  printf ' %q' "$head" "$base" "$name" "$wrapper_sum" "$interpreter" "$interpreter_sum" "$PATH" "$paths_sum" "$@"
}
if [[ "$name" == python-tests-reading-changes && -n "${CI_TOOLS:-}" && -d "$CI_TOOLS" ]]; then
  checkpoint="$CI_TOOLS/python-tests-reading-changes-head"
  head="$(git rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null || true)"
  base="$(git rev-parse -q --verify 'HEAD^1^{commit}' 2>/dev/null || true)"
  if [[ -n "$head" && -n "$base" ]] && git diff --quiet HEAD --; then
    receipt_key="$(comparison_key "$@")" || receipt_key=
  fi
fi
clean_output() {
  rm -f "$out" "${base_out:-}" "${base_cache_meta:-}" "${base_cache_reds:-}" "${base_cache_timings:-}" "${base_reds_file:-}"
  [[ -z "$checkpoint" ]] || rm -f "$checkpoint" "$checkpoint.part"
}
complete_red_head() {
  grep -a -Eq '^==> [0-9]+ tests in [0-9.]+s \(jobs=[0-9]+, serial=[0-9]+\); [1-9][0-9]* failed$' "$out"
}
trap clean_output EXIT
save_head=false
# Resume is on by default (Leo's asks ship on); CMUX_NEW_RED_ONLY_RESUME=0 turns it off.
if [[ "${CMUX_NEW_RED_ONLY_RESUME:-1}" != 0 && -n "$receipt_key" && -f "$checkpoint" ]] &&
    { IFS= read -r saved && [[ "$saved" == "$receipt_key" ]] && cat > "$out"; } < "$checkpoint" && complete_red_head; then
  rc=1
  echo "Resuming $name base comparison with the completed head results for ${head:0:12}."
else
  ( unset CMUX_NEW_RED_ONLY_HEAD_OUT CI_NEW_RED_ONLY_EXCUSED_FILE; "$@" ) 2>&1 | tee "$out"
  status=("${PIPESTATUS[@]}")
  rc=${status[0]}
  if [[ -n "$receipt_key" && "$rc" == 1 && "${status[1]}" == 0 ]] && complete_red_head; then
    save_head=true
  fi
fi
(( rc == 0 )) && exit 0

# NEW_RED_ONLY_BASE_TIER=1 (cmux-next-base-linux.yml sets it): the tree is a feat-cmux-next tip, not a pull request's
# merge, so a red is the base's own and no parent excuses it. Why: on the base tier HEAD^1 is the previous tip, so
# the first tip a change broke failed once, every later tip was "red on the base too" and passed, recorded itself
# as the last green tip, and the red stayed unseen. python-tests-reading-changes was red on 20+ guard test files
# (checkout bounds, a stale label baseline, RFD 0284 lay steps, upload retention) at f5e68c88 and every tip after,
# seen only when cmux#84923 touched ci-guards.yml.
if [[ "${NEW_RED_ONLY_BASE_TIER:-}" == "1" ]]; then
  echo "::error title=$name::red on this feat-cmux-next tip (exit $rc); the base tier judges the tip itself, so a red its parent shares still fails here: fix it forward on feat-cmux-next"
  exit "$rc"
fi

base="${base:-$(git rev-parse -q --verify 'HEAD^1^{commit}' 2>/dev/null || true)}"
if [[ -z "$base" ]]; then
  echo "::error title=$name::red (exit $rc), and no base commit (HEAD^1) to tell whether the base is red too"
  exit "$rc"
fi
base_out=
NO_VERDICT_EXIT=75
python_reader=false
[[ "$name" =~ ^python-tests-reading-changes(-[0-9]+)?$ ]] && python_reader=true
# base_unknown WHY: the base could not be judged in time. A file the head fails ("==> PATH FAILED") that the partial
# base output passed ("==> PATH ok") is the change's red all the same; otherwise no verdict, not blocking.
base_unknown() {
  local own
  own="$(comm -12 <(sed -n -E 's/^==> ([^ ]+) FAILED .*/\1/p' "$out" | sort -u) \
                  <(sed -n -E 's/^==> ([^ ]+) ok in .*/\1/p' "${base_out:-/dev/null}" | sort -u))"
  if [[ -n "$own" ]]; then
    echo "::error title=$name::this change turns these red: the base ${base:0:12} passed them before its re-run was cut ($1):"
    printf '  %s\n' $own
    exit "$rc"
  fi
  echo "::warning title=$name: base unknown (not blocking)::red here (exit $rc), and the base ${base:0:12} re-run $1, so whether the base shares the red is unknown. Not blocking: the post-merge batch judges the merged tip."
  echo "ci-step: no verdict: $name: base unknown ($1)"
  exit "$NO_VERDICT_EXIT"
}
lay_base_overlay() {
  local target="$1"
  local overlay_msg_file="${2:-}"
  # The base runs the same cmux-infra overlay as the head. In a GitHub job, ci.yml lays cmux-infra's scripts/ci and
  # tests over the commit (the ci-infra-overlay-* and ci-infra-tests-* artifacts): files that differ from HEAD or are
  # not tracked. The pull request's own change is committed, so none of these is it. A bare worktree of the base ran
  # the base's older committed copies instead, and every difference read as the change's red: cmux#81253 (run
  # 48980740060, 2026-12-12) changed no scripts/ci file, yet tests/test_ci_no_bare_urlopen.py and
  # tests/test_ci_sparse_checkout_imports.py passed on the base and failed on the head, with the overlay alone.
  if [[ -n "${CMUX_CI_STABLE_ROOT:-}" && "${CMUX_LAND_GATE_WORKTREE:-}" == "$(pwd -P)" ]]; then
    # The path ties the overlay to the routed worktree, including when a guard creates a nested fixture checkout.
    # A staged test can match the candidate or the base independently. Resolve against the fresh base tree.
    python3 -IB "$CMUX_CI_STABLE_ROOT/scripts/ci/staged_tests.py" overlay --root "$CMUX_CI_STABLE_ROOT" --tree "$target" ||
      base_unknown "could not lay the ci-stable scripts and tests"
  elif [[ -n "${CMUX_LAND_GATE_CI_OVERLAY:-}" ]]; then
    mkdir -p "$target/scripts/ci" && cp -pR "$CMUX_LAND_GATE_CI_OVERLAY/." "$target/scripts/ci/" ||
      base_unknown "could not lay the fleet land-gate CI overlay"
    [[ -n "$overlay_msg_file" ]] && printf '%s\n' "laid the fleet land-gate CI overlay on the base" > "$overlay_msg_file"
    echo "$name: laid the fleet land-gate CI overlay on the base"
  elif [[ "${GITHUB_ACTIONS:-}" == true ]]; then
    local laid=0
    laid="$(python3 -I -c '
from concurrent.futures import ThreadPoolExecutor
import os, shutil, subprocess, sys
tree = sys.argv[1]
procs = [
    subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    for cmd in (
        ["git", "diff", "-z", "--name-only", "--diff-filter=d", "HEAD", "--", "scripts/ci", "tests"],
        ["git", "ls-files", "-z", "-o", "--exclude-standard", "--", "scripts/ci", "tests"],
    )
]
paths = set()
for proc in procs:
    out, _ = proc.communicate()
    for raw in out.split(bytes([0])):
        if raw:
            paths.add(os.fsdecode(raw))
to_copy = [p for p in sorted(paths) if os.path.isfile(p)]
for parent in sorted({os.path.dirname(os.path.join(tree, p)) for p in to_copy}):
    os.makedirs(parent, exist_ok=True)
if len(to_copy) >= 16:
    with ThreadPoolExecutor(max_workers=min(8, os.cpu_count() or 4)) as pool:
        list(pool.map(lambda p: shutil.copy2(p, os.path.join(tree, p)), to_copy))
else:
    for p in to_copy:
        shutil.copy2(p, os.path.join(tree, p))
print(len(to_copy))
' "$target")"
    if (( laid > 0 )); then
      local msg="laid the head's cmux-infra overlay ($laid file(s) under scripts/ci and tests) on the base"
      [[ -n "$overlay_msg_file" ]] && printf '%s\n' "$msg" > "$overlay_msg_file"
      echo "$name: $msg"
    fi
  fi
}

# Parallel checkout across CPU cores (git 2.32+; default is 1 worker over ~91k tracked files),
# with gc.auto=0 and maintenance.auto=false to prevent git 2.55.0 maintenance.lock cleanup races.
# Pass via GIT_CONFIG_COUNT/KEY/VALUE so `git worktree add` keeps its argv shape.
git_worktree_add_base() {
  local n="${GIT_CONFIG_COUNT:-0}"
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  env "GIT_CONFIG_COUNT=$((n + 4))" \
      "GIT_CONFIG_KEY_${n}=checkout.workers" \
      "GIT_CONFIG_VALUE_${n}=0" \
      "GIT_CONFIG_KEY_$((n + 1))=gc.auto" \
      "GIT_CONFIG_VALUE_$((n + 1))=0" \
      "GIT_CONFIG_KEY_$((n + 2))=maintenance.auto" \
      "GIT_CONFIG_VALUE_$((n + 2))=false" \
      "GIT_CONFIG_KEY_$((n + 3))=core.fsync" \
      "GIT_CONFIG_VALUE_$((n + 3))=none" \
      git worktree add --detach "$1" "$2" >/dev/null 2>&1
}

# Remove an ephemeral base worktree via 2-level parallel unlink + `git worktree prune`
# instead of single-threaded `git worktree remove --force` across ~94k files.
fast_remove_worktree() {
  local target="$1" rm_jobs
  [[ -n "$target" ]] || return 0
  if [[ -d "$target" ]]; then
    rm_jobs="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 8)"
    [[ "$rm_jobs" =~ ^[0-9]+$ && "$rm_jobs" -ge 1 ]] || rm_jobs=8
    (( rm_jobs > 16 )) && rm_jobs=16
    find "$target" -mindepth 2 -maxdepth 2 -print0 2>/dev/null | xargs -0 -P "$rm_jobs" -n 64 rm -rf -- 2>/dev/null || true
    rm -rf -- "$target" 2>/dev/null || true
  fi
  git -c gc.auto=0 -c maintenance.auto=false worktree prune >/dev/null 2>&1 || true
}

shared_tree_used=false
held_shared_lock=""
held_shared_tree=""
tree=""
base_cache_meta=""
base_cache_reds=""
base_cache_timings=""
base_reds_file=""
cleanup() {
  if [[ -n "$held_shared_lock" ]]; then
    if [[ -n "$held_shared_tree" && ! -f "${held_shared_tree%.tree}.ready" ]]; then
      fast_remove_worktree "$held_shared_tree"
    fi
    rmdir "$held_shared_lock" >/dev/null 2>&1 || true
  fi
  if [[ "$shared_tree_used" != true && -n "$tree" ]]; then
    fast_remove_worktree "$tree"
  fi
  clean_output
}
trap cleanup EXIT

head="${head:-$(git rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null || true)}"
cmd=("$@")
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# recheck_alone: a failure the head shows and the base lacks may be the head run's own contention (the head runs
# every selected test together; the base re-run runs only the head's failures, so it is lighter). Run the files that
# carry the new failures once more at the head, narrowed the way the base pass is, and compare that output with the
# base's. A failure the head repeats stays new; one that passes alone is not. Only python-tests-reading-changes (its
# wrapper honours CMUX_NEW_RED_ONLY_RECHECK_PATHS); bounded by the step's time; any line it cannot attribute to a
# file, or a recheck that does not finish, leaves the verdict as it was.
# Why: cmux#81157 (land-gates job dfda6729, 2026-12-12): tests/test_ci_signing_owned_mac.py hit a 30 s subprocess
# timeout beside seven other tests at the head (205 s) and passed alone on the base (160 s); it read as a new red.
recheck_alone() {
  "$python_reader" && [[ "${NEW_RED_ONLY_RECHECK:-1}" != 0 ]] || return 0
  local paths_file recheck_out rleft=0 rbound=() rhere line text file rc2
  paths_file="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/new-red-only-recheck.XXXXXX")"
  # The file each added line belongs to: its block of the head output, from "==> PATH ..." to the next header.
  while IFS= read -r line; do
    text="${line#  }"
    if [[ "$text" =~ ^FAILED\ ([^\ ]+)\ \(exit ]]; then
      echo "${BASH_REMATCH[1]}" >> "$paths_file"
      continue
    fi
    file="$(awk -v want="$text" '/^==> [^ ]+ (ok|FAILED)/ { cur = $2; next } $0 == want { print cur; exit }' "$out")"
    if [[ -z "$file" ]]; then rm -f "$paths_file"; return 0; fi
    echo "$file" >> "$paths_file"
  done < <(printf '%s\n' "$added")
  sort -u -o "$paths_file" "$paths_file"
  if [[ -n "${CI_STEP_DEADLINE:-}" ]]; then
    rleft=$(( CI_STEP_DEADLINE - $(date +%s) - ${NEW_RED_ONLY_MARGIN_S:-30} ))
    if (( rleft < 60 )); then rm -f "$paths_file"; return 0; fi
    rhere=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
    [[ -f "$rhere/timeout.sh" ]] && rbound=(bash "$rhere/timeout.sh" --kill-after=5 "$rleft")
  fi
  recheck_out="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/new-red-only-recheck-out.XXXXXX")"
  echo "$name: $(wc -l < "$paths_file" | tr -d ' ') file(s) carry failures the base lacks; running them once more alone at the head"
  ( unset CMUX_NEW_RED_ONLY_HEAD_OUT CI_NEW_RED_ONLY_EXCUSED_FILE; CMUX_NEW_RED_ONLY_RECHECK_PATHS="$paths_file" \
      ${rbound[@]+"${rbound[@]}"} "${cmd[@]}" ) 2>&1 | tee "$recheck_out" >&2
  rc2=${PIPESTATUS[0]}
  # Every file must have run (a header for it), and the recheck must have ended on its own.
  if (( ${#rbound[@]} )) && (( rc2 == 124 || rc2 == 137 )); then rm -f "$paths_file" "$recheck_out"; return 0; fi
  while IFS= read -r file; do
    grep -a -Eq "^==> ${file//./\\.} (ok|FAILED)" "$recheck_out" || { rm -f "$paths_file" "$recheck_out"; return 0; }
  done < "$paths_file"
  # A recheck that exited 0 has no failure line to compare (new_reds would fall back to free text): all passed alone.
  if (( rc2 == 0 )); then added=; else added="$(new_reds "$recheck_out" "$base_cmp_root" "$base_cmp_src" "$base_cmp_timings")"; fi
  [[ -n "$added" ]] || echo "::notice title=$name::the failures the base lacks passed when the files ran alone at the head: contention in the head run, not this change"
  rm -f "$paths_file" "$recheck_out"
}

# Fail-closed base-replay verdict cache (CMUX_NEW_RED_ONLY_BASE_CACHE=0 disables).
# Checked before base worktree checkout so a cache hit skips both git worktree add and base test execution.
base_cache_hit=false
base_cache_key=""
base_cache_rc=""
if [[ "${CMUX_NEW_RED_ONLY_BASE_CACHE:-1}" != 0 && -f "$here/new_red_only_base_cache.py" ]]; then
  base_cache_meta="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/new-red-only-cmeta.XXXXXX")"
  base_cache_reds="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/new-red-only-creds.XXXXXX")"
  base_cache_timings="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/new-red-only-ctime.XXXXXX")"
  if python3 -I "$here/new_red_only_base_cache.py" lookup \
      --base-sha "$base" \
      --head-sha "$head" \
      --step-name "$name" \
      --wrapper "${BASH_SOURCE[0]}" \
      --head-out "$out" \
      --cwd "$PWD" \
      --meta-file "$base_cache_meta" \
      --out-red-lines "$base_cache_reds" \
      --out-timings "$base_cache_timings" \
      -- "$@"; then
    cache_status=""
    while IFS='=' read -r cache_k cache_v; do
      case "$cache_k" in
        status) cache_status="$cache_v" ;;
        key) base_cache_key="$cache_v" ;;
        base_rc) base_cache_rc="$cache_v" ;;
      esac
    done < "$base_cache_meta"
    if [[ "$cache_status" == "HIT" && "$base_cache_rc" =~ ^[0-9]+$ ]]; then
      base_cache_hit=true
    fi
  fi
fi

if "$base_cache_hit"; then
  base_rc="$base_cache_rc"
  base_cmp_root="__CACHED__"
  base_cmp_src="$base_cache_reds"
  base_cmp_timings="$base_cache_timings"
  echo "--- $name is red here (exit $rc); reusing cached base verdict for ${base:0:12} (exit $base_rc)"
else
  # An already exhausted replay cannot produce a verdict. Check before the full
  # worktree materialization, then recompute the budget after checkout below.
  if [[ -n "${CI_STEP_DEADLINE:-}" ]]; then
    left=$(( CI_STEP_DEADLINE - $(date +%s) - ${NEW_RED_ONLY_MARGIN_S:-30} ))
    (( left >= 10 )) || base_unknown "had no time left in the step (${left} s)"
  fi
  if [[ -n "${NEW_RED_ONLY_BASE_CACHE:-}" && -d "${NEW_RED_ONLY_BASE_CACHE}" && -w "${NEW_RED_ONLY_BASE_CACHE}" && "${NEW_RED_ONLY_SHARED_BASE:-1}" != 0 ]]; then
    shared_tree="$NEW_RED_ONLY_BASE_CACHE/$base.tree"
    shared_ready="$NEW_RED_ONLY_BASE_CACHE/$base.ready"
    shared_lock="$NEW_RED_ONLY_BASE_CACHE/$base.lock"
    while true; do
      if [[ -f "$shared_ready" && -d "$shared_tree" ]]; then
        shared_tree_used=true
        tree="$shared_tree"
        if [[ -s "$shared_ready" ]]; then
          echo "$name: $(cat "$shared_ready")"
        fi
        break
      fi
      if mkdir "$shared_lock" 2>/dev/null; then
        held_shared_lock="$shared_lock"
        held_shared_tree="$shared_tree"
        if [[ -f "$shared_ready" && -d "$shared_tree" ]]; then
          rmdir "$shared_lock" 2>/dev/null || true
          held_shared_lock=""
          held_shared_tree=""
          shared_tree_used=true
          tree="$shared_tree"
          if [[ -s "$shared_ready" ]]; then
            echo "$name: $(cat "$shared_ready")"
          fi
          break
        fi
        rm -rf "$shared_tree" 2>/dev/null || true
        if ! git_worktree_add_base "$shared_tree" "$base"; then
          rmdir "$shared_lock" 2>/dev/null || true
          held_shared_lock=""
          held_shared_tree=""
          echo "::error title=$name::red (exit $rc); the base $base could not be checked out to compare"
          exit "$rc"
        fi
        : > "$shared_ready.tmp"
        lay_base_overlay "$shared_tree" "$shared_ready.tmp"
        mv "$shared_ready.tmp" "$shared_ready"
        rmdir "$shared_lock" 2>/dev/null || true
        held_shared_lock=""
        held_shared_tree=""
        shared_tree_used=true
        tree="$shared_tree"
        break
      fi
      if [[ -n "${CI_STEP_DEADLINE:-}" ]]; then
        left=$(( CI_STEP_DEADLINE - $(date +%s) - ${NEW_RED_ONLY_MARGIN_S:-30} ))
        (( left >= 10 )) || base_unknown "had no time left waiting for the shared base worktree (${left} s)"
      fi
      sleep 0.2
    done
  else
    tree="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/new-red-only.XXXXXX")"
    if ! git_worktree_add_base "$tree" "$base"; then
      echo "::error title=$name::red (exit $rc); the base $base could not be checked out to compare"
      exit "$rc"
    fi
    lay_base_overlay "$tree"
  fi
  export PYTHONDONTWRITEBYTECODE=1
  echo "--- $name is red here (exit $rc); the same check on the base ${base:0:12}:"
  # The base run reads what the head run read: a changed-files guard (tests/guard_delta.py) takes its paths from the
  # base's diff to this head, so a change to a rule file scans the whole tree on both sides. Without it the base run
  # saw no diff, scanned nothing and passed, and every red the base had read as this change's own.
  # Also pass CMUX_NEW_RED_ONLY_HEAD_OUT pointing to the head run's captured output so multi-file runners
  # (python_tests_reading_changes.py) can re-run only the files that failed on the head instead of repeating hundreds
  # of passing tests twice inside one step timeout.
  base_out="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/new-red-only-base.XXXXXX")"
  if "$save_head"; then
    { printf '%s\n' "$receipt_key" && cat "$out"; } > "$checkpoint.part" &&
      mv -f "$checkpoint.part" "$checkpoint" || true
  fi
  bound=()
  if [[ -n "${CI_STEP_DEADLINE:-}" ]]; then
    left=$(( CI_STEP_DEADLINE - $(date +%s) - ${NEW_RED_ONLY_MARGIN_S:-30} ))
    (( left >= 10 )) || base_unknown "had no time left in the step (${left} s)"
    # scripts/ci/timeout.sh, not a bare `timeout` (none on a Mac; cmux's CiScriptsCallPortableTimeout guard).
    [[ -f "$here/timeout.sh" ]] && bound=(bash "$here/timeout.sh" --kill-after=5 "$left")
  fi
  ( cd "$tree" && unset CI_NEW_RED_ONLY_EXCUSED_FILE && CMUX_GUARDS_HEAD_SHA="$head" CMUX_NEW_RED_ONLY_HEAD_OUT="$out" ${bound[@]+"${bound[@]}"} "$@" ) 2>&1 | tee "$base_out"
  base_status=("${PIPESTATUS[@]}")
  base_rc=${base_status[0]}
  base_tee_rc=${base_status[1]:-0}
  if (( ${#bound[@]} )) && (( base_rc == 124 || base_rc == 137 )); then
    base_unknown "ran past the ${left} s the step had left"
  fi
  # The Python runner can exit normally even when its own budget left files untested. If one of those files
  # failed on the head, the absence of its failure from the base is not evidence of an own red.
  if "$python_reader" && awk '
    FILENAME == ARGV[1] { if (/^==> [^ ]+ FAILED \(exit -?[0-9]+\) in /) failed[$2] = 1; next }
    /^not run \(past the budget\): / && ($NF in failed) { skipped = 1; exit }
    END { exit !skipped }' "$out" "$base_out"; then
    base_unknown "left files that failed on the head untested past its test budget"
  fi
  # A Python reader's base run that went red without its test runner's summary ("==> N tests in ...") never judged
  # its tests: it crashed (a traceback) before or around them. Its output is no failure list, so comparing it would
  # read every head failure as new (or, with luck, none): base unknown, never an answer. Why: cmux#81951 (2026-12-14,
  # cmuxterm-hq run 49228227946): the base replay crashed on `git diff HEAD^1...HEAD` (exit 128, a base tree with no
  # HEAD^1) and tests/test_ci_signing_secrets_need_release_environment.py, red on the base with the same 11 lines,
  # read as the change's red.
  if "$python_reader" && (( base_rc != 0 )) && ! grep -a -Eq '^==> [0-9]+ tests? in ' "$base_out"; then
    base_unknown "ended (exit $base_rc) before its test runner reported: a crash, not a verdict"
  fi
  if [[ -n "$base_cache_key" && "${CMUX_NEW_RED_ONLY_BASE_CACHE:-1}" != 0 && -f "$here/new_red_only_base_cache.py" ]] &&
      (( base_tee_rc == 0 && base_rc >= 0 && base_rc < 128 && base_rc != 124 )); then
    if ! "$python_reader" || ! grep -a -q '^not run (past the budget): ' "$base_out"; then
      base_reds_file="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/new-red-only-breds.XXXXXX")"
      if (( base_rc == 0 )) || [[ -n "${NEW_RED_ONLY_EXIT_ONLY:-}" ]] || red_lines "$base_out" "$tree" > "$base_reds_file"; then
        python3 -I "$here/new_red_only_base_cache.py" put \
          --key "$base_cache_key" \
          --base-sha "$base" \
          --step-name "$name" \
          --base-rc "$base_rc" \
          --red-lines-file "$base_reds_file" \
          --base-out "$base_out" || true
      fi
    fi
  fi
  base_cmp_root="$tree"
  base_cmp_src="$base_out"
  base_cmp_timings=""
fi
if (( base_rc != 0 )) && [[ -n "${NEW_RED_ONLY_EXIT_ONLY:-}" ]]; then
  echo "::notice title=$name::compared by exit status only: $NEW_RED_ONLY_EXIT_ONLY"
elif (( base_rc != 0 )); then
  added="$(new_reds "$out" "$base_cmp_root" "$base_cmp_src" "$base_cmp_timings")"
  [[ -z "$added" ]] || recheck_alone
  if [[ -n "$added" ]]; then
    echo "::error title=$name::the base ${base:0:12} is red on this check, and this change adds failures the base lacks:"
    echo "$added"
    exit "$rc"
  fi
fi
if (( base_rc != 0 )); then
  # Record that this pass relied on HEAD^1 being red too, so ci_steps.py never stores it as a clean head-tree pass.
  if [[ -n "${CI_NEW_RED_ONLY_EXCUSED_FILE:-}" ]]; then
    printf '%s\n' "$name" >> "$CI_NEW_RED_ONLY_EXCUSED_FILE" 2>/dev/null || true
  fi
  echo "::warning title=$name (red on the base too)::the base ${base:0:12} is red on this check already (exit $base_rc); its fix lands on feat-cmux-next, not in this pull request. No failure line of this output is new against the base output."
  exit 0
fi
echo "::error title=$name::this change turns the check red: the base ${base:0:12} passes it, the merge fails (exit $rc); see the first output above"
exit "$rc"
