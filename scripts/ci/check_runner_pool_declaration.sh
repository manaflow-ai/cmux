#!/usr/bin/env bash
# Decide whether the runner-pool check should wait for declaration reconciliation.
# A history lookup or diff failure is an error: silently deferring would skip the
# live pool validation on every push.
set -euo pipefail

: "${SHA:?SHA is required}"
: "${EVENT:?EVENT is required}"

# A scheduled check can start before the 10-minute writer gets a turn after a
# declaration merge.  Defer only while that merge is recent; an old missing
# pool must still fail the live-value check.
if [[ "$EVENT" == schedule ]]; then
  BEFORE="$(git rev-parse "$SHA^" 2>/dev/null)" || {
    echo "::error title=Runner pools::scheduled check cannot resolve the previous commit for $SHA" >&2
    exit 1
  }
else
  : "${BEFORE:?BEFORE is required}"
fi

if ! git cat-file -e "$BEFORE^{commit}" 2>/dev/null; then
  # Bound the fetch only in a checkout that is already shallow, so a full clone stays full.
  depth=()
  [[ "$(git rev-parse --is-shallow-repository)" == true ]] && depth=(--depth=1)
  git fetch --quiet --no-tags ${depth[@]+"${depth[@]}"} origin "$BEFORE" 2>/dev/null || {
    echo "::error title=Runner pools::unable to fetch the push's previous commit ($BEFORE)" >&2
    exit 1
  }
fi

if ! git cat-file -e "$BEFORE^{commit}" 2>/dev/null; then
  echo "::error title=Runner pools::push's previous commit is unavailable ($BEFORE)" >&2
  exit 1
fi

set +e
git diff --quiet "$BEFORE" "$SHA" -- .github/runners.json
diff_status=$?
set -e

case "$diff_status" in
  0)
    echo 'pending=false' >> "${GITHUB_OUTPUT:?GITHUB_OUTPUT is required}"
    ;;
  1)
    if [[ "$EVENT" == schedule ]]; then
      commit_epoch="$(git show -s --format=%ct "$SHA")"
      now_epoch="$(date +%s)"
      max_age="${MAX_AGE_SECONDS:-900}"
      if (( now_epoch - commit_epoch <= max_age )); then
        echo 'pending=true' >> "${GITHUB_OUTPUT:?GITHUB_OUTPUT is required}"
        echo "::notice title=Runner pools::declaration changed ${now_epoch#-} seconds ago; scheduled reconciliation will validate the new live value"
      else
        echo 'pending=false' >> "${GITHUB_OUTPUT:?GITHUB_OUTPUT is required}"
      fi
    else
      echo 'pending=true' >> "${GITHUB_OUTPUT:?GITHUB_OUTPUT is required}"
      echo '::notice title=Runner pools::declaration changed; scheduled reconciliation will validate the new live value'
    fi
    ;;
  *)
    echo "::error title=Runner pools::unable to compare $BEFORE to $SHA (git diff exited $diff_status)" >&2
    exit "$diff_status"
    ;;
esac
