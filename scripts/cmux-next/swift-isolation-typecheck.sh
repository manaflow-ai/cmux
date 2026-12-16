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
if [ -z "$base" ] && [ -z "${TYPECHECK_TARGETS:-}" ]; then
  # the pull request's own change: its merge base with the base branch when the checkout has it, else the head's parent
  base="$(git merge-base HEAD origin/feat-cmux-next 2>/dev/null || true)"
  [ -n "$base" ] || base="$(git rev-parse -q --verify 'HEAD^1' 2>/dev/null || true)"
fi

target_pairs() {
  if [ -n "${TYPECHECK_TARGETS:-}" ]; then
    printf '%s\n' "$TYPECHECK_TARGETS" | tr '[:space:]' '\n'
    return
  fi
  [ -n "$base" ] || { echo "swift-isolation-typecheck: no base commit to diff against" >&2; return 2; }
  git diff --no-renames --diff-filter=AM --name-only -z "$base" HEAD -- Packages/ |
    while IFS=/ read -r -d '' tree platform package sources target file; do
      [[ "$tree" == Packages && "$sources" == Sources && "$file" == *.swift ]] || continue
      case "$platform/$package/$target" in
        *:*|*$'\n'*) echo 'swift-isolation-typecheck: invalid package or target name' >&2; exit 2 ;;
      esac
      printf '%s/%s/%s:%s\n' "$tree" "$platform" "$package" "$target"
    done
}

if ! targets="$(target_pairs | awk 'NF && !seen[$0]++')"; then
  echo "swift-isolation-typecheck: failed to discover changed targets" >&2
  exit 2
fi
if [ -z "$targets" ]; then
  echo "the change reaches no SwiftPM source target: nothing to typecheck"
  exit 0
fi

fail=0
count=0
start=$SECONDS
while IFS= read -r pair; do
  count=$((count + 1))
  pkg="${pair%%:*}"
  tgt="${pair#*:}"
  [ -f "$pkg/Package.swift" ] || { echo "skip $pair: no $pkg/Package.swift"; continue; }
  t0=$SECONDS
  echo "::group::swift build --target $tgt ($pkg)"
  log="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/swift-isolation-typecheck-$tgt.log"
  if swift build --package-path "$pkg" --target "$tgt" </dev/null >"$log" 2>&1; then
    echo "typecheck ok: $tgt in $((SECONDS - t0)) s"
  else
    fail=1
    echo "::error title=Swift typecheck::$tgt does not compile (actor isolation, a missing await or any other Swift 6 error); fix it before the app compile has a verdict"
    grep -E 'error:' "$log" | head -20
  fi
  echo "::endgroup::"
done < <(printf '%s\n' "$targets")
echo "swift-isolation-typecheck: $count target(s), $((SECONDS - start)) s, $([ $fail -eq 0 ] && echo pass || echo FAIL)"
exit $fail
