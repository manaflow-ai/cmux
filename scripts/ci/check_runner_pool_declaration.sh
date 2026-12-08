#!/usr/bin/env bash
# Decide whether the runner-pool check should wait for declaration reconciliation.
# A history lookup or diff failure is an error: silently deferring would skip the
# live pool validation on every push.
set -euo pipefail

: "${SHA:?SHA is required}"

before="${BEFORE:-}"
if [[ -z "$before" ]]; then
  before="$(git rev-parse "$SHA^" 2>/dev/null)" || {
    echo "::error title=Runner pools::unable to resolve the commit before $SHA" >&2
    exit 1
  }
fi

if ! git cat-file -e "$before^{commit}" 2>/dev/null; then
  # Bound the fetch only in a checkout that is already shallow, so a full clone stays full.
  depth=()
  [[ "$(git rev-parse --is-shallow-repository)" == true ]] && depth=(--depth=1)
  git fetch --quiet --no-tags ${depth[@]+"${depth[@]}"} origin "$before" 2>/dev/null || {
    echo "::error title=Runner pools::unable to fetch the previous commit ($before)" >&2
    exit 1
  }
fi

if ! git cat-file -e "$before^{commit}" 2>/dev/null; then
  echo "::error title=Runner pools::previous commit is unavailable ($before)" >&2
  exit 1
fi

set +e
git diff --quiet "$before" "$SHA" -- .github/runners.json
diff_status=$?
set -e

case "$diff_status" in
  0|1)
    # Scheduled runs have no push event to defer. Read the live value's keys and
    # defer only while a recent declaration is absent. A malformed value or a
    # stale schema past the grace window remains a real failure in --check.
    schema="$(python3 - <<'PY'
import json
import os
import subprocess
import time

try:
    sha = os.environ["SHA"]
    tree = json.loads(subprocess.check_output(["git", "show", f"{sha}:.github/runners.json"], text=True))
    live = json.loads(os.environ["RUNNER_POOLS"])
    declared = {name for name in tree["pools"] if not name.startswith("$")}
    if not isinstance(live, dict):
        print("invalid")
    elif declared - live.keys():
        declaration = subprocess.check_output(
            ["git", "log", "-1", "--format=%H", "--", ".github/runners.json"], text=True).strip()
        committed_at = int(subprocess.check_output(
            ["git", "show", "-s", "--format=%ct", declaration], text=True))
        updated = live.get("_updated")
        updated_at = int(__import__("datetime").datetime.fromisoformat(updated.replace("Z", "+00:00")).timestamp()) \
            if isinstance(updated, str) else -1
        print("stale" if updated_at < committed_at and time.time() - committed_at <= 900 else "invalid")
    else:
        print("ready")
except (KeyError, OSError, subprocess.CalledProcessError, TypeError, ValueError):
    print("invalid")
PY
    )"
    if [[ "$schema" == stale ]]; then
      echo 'pending=true' >> "${GITHUB_OUTPUT:?GITHUB_OUTPUT is required}"
      echo '::notice title=Runner pools::declaration changed and the live value is missing a pool; scheduled reconciliation will validate the new value'
    else
      echo 'pending=false' >> "${GITHUB_OUTPUT:?GITHUB_OUTPUT is required}"
    fi
    ;;
  *)
    echo "::error title=Runner pools::unable to compare $before to $SHA (git diff exited $diff_status)" >&2
    exit "$diff_status"
    ;;
esac
