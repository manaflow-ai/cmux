#!/usr/bin/env bash
# The pre-land Swift isolation typecheck: every SwiftPM target a change reaches is built (Debug, Swift 6 language
# mode from its Package.swift, so actor-isolation errors and a missing `await` are errors) on a warm incremental
# .build, and a target that does not compile fails the step in minutes, before the 25-35 min app compile has a verdict.
#
# Why: cmux#79975 (2026-12-11 01:05Z) merged main-actor-isolated stat helpers called from detached tasks and a missing
# `await` in WorkingURL.swift with its compile still queued (land-judge never waits on a queued compile, by Leo's
# 2026-11-19 trade); the base was red 37 min until #80006. Leo, 2026-12-11: "these need to be guarded and caught super
# fast".
#
# usage: swift-isolation-typecheck.sh [BASE]   (BASE defaults to HEAD^1: the merge commit's base)
# env:   TYPECHECK_TARGETS="PackageDir:Target ..."  skip the diff and build exactly these (a timing sample)
set -uo pipefail
root="${CMUX_MAC_ROOT:-$PWD}"
cd "$root" || exit 2
base="${1:-}"
if [ -z "$base" ]; then
  # the pull request's own change: its merge base with the base branch when the checkout has it, else the head's parent
  base="$(git merge-base HEAD origin/feat-cmux-next 2>/dev/null || true)"
  [ -n "$base" ] || base="$(git rev-parse -q --verify 'HEAD^1' 2>/dev/null || true)"
fi

pairs=()
if [ -n "${TYPECHECK_TARGETS:-}" ]; then
  # shellcheck disable=SC2206
  pairs=($TYPECHECK_TARGETS)
else
  [ -n "$base" ] || { echo "swift-isolation-typecheck: no base commit to diff against"; exit 2; }
  while IFS= read -r f; do
    case "$f" in
      Packages/*/*/Sources/*/*.swift) ;;
      *) continue ;;
    esac
    pkg="$(printf '%s' "$f" | cut -d/ -f1-3)"
    tgt="$(printf '%s' "$f" | cut -d/ -f5)"
    pairs+=("$pkg:$tgt")
  done < <(git diff --no-renames --diff-filter=AM --name-only "$base" HEAD)
fi
if [ ${#pairs[@]} -eq 0 ]; then
  echo "the change reaches no SwiftPM source target: nothing to typecheck"
  exit 0
fi
# unique, in order
uniq_pairs=()
for p in "${pairs[@]}"; do
  seen=0
  for q in ${uniq_pairs[@]+"${uniq_pairs[@]}"}; do [ "$p" = "$q" ] && seen=1; done
  [ $seen -eq 1 ] || uniq_pairs+=("$p")
done

fail=0
start=$SECONDS
for p in "${uniq_pairs[@]}"; do
  pkg="${p%%:*}"
  tgt="${p#*:}"
  [ -f "$pkg/Package.swift" ] || { echo "skip $p: no $pkg/Package.swift"; continue; }
  t0=$SECONDS
  echo "::group::swift build --target $tgt ($pkg)"
  log="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/swift-isolation-typecheck-$tgt.log"
  if swift build --package-path "$pkg" --target "$tgt" >"$log" 2>&1; then
    echo "typecheck ok: $tgt in $((SECONDS - t0)) s"
  else
    fail=1
    echo "::error title=Swift typecheck::$tgt does not compile (actor isolation, a missing await or any other Swift 6 error); fix it before the app compile has a verdict"
    grep -E 'error:' "$log" | head -20
  fi
  echo "::endgroup::"
done
echo "swift-isolation-typecheck: ${#uniq_pairs[@]} target(s), $((SECONDS - start)) s, $([ $fail -eq 0 ] && echo pass || echo FAIL)"
exit $fail
