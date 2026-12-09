#!/usr/bin/env bash
# nightly.yml decide: "Refuse an update that could drop saved cookies or passwords" (nightly-next only).
# Why: docs/ci/nightly-workflow-notes/2026-12-09-decide-refuse-an-update-that-drops-saved-data.md
#
# Compares the commit this nightly builds with the one people run now (the live feed's newest cmux:sourceCommit,
# else decide's published commit) through scripts/ci/safe_storage_keys.py, and fails the job when updating to this
# build, or going back from it, could make Chromium delete saved cookies, passwords or cards. It fails closed: a live
# commit it cannot find, or a file it cannot read, fails too. Git protocol only; no GitHub API call.
set -uo pipefail
head="${HEAD_SHA:-}"
if ! [[ "$head" =~ ^[0-9a-f]{40}$ ]]; then
  echo "::error title=Saved browser data check::decide named no commit to build (${head:-empty})"
  exit 1
fi

live=""
feed="${FEEDS%% *}"
if [[ -n "${NIGHTLY_NEXT_FEED_BASE:-}" && -n "$feed" ]]; then
  live="$(bash scripts/ci/timeout.sh 60 python3 scripts/ci/nightly_version.py published-source \
    --feed "${NIGHTLY_NEXT_FEED_BASE%/}/$feed" 2>/dev/null)" || live=""
fi
if ! [[ "$live" =~ ^[0-9a-f]{40}$ ]]; then
  echo "::notice title=Saved browser data check::could not read the live feed's commit; using decide's published commit"
  live="${PUBLISHED_SHA:-}"
fi
if ! [[ "$live" =~ ^[0-9a-f]{40}$ ]]; then
  echo "::error title=Saved browser data check::cannot tell which nightly people run now (feed unreadable, no published commit), so cannot tell whether this update keeps their saved cookies and passwords"
  exit 1
fi

# --depth=1 only in a checkout that is already shallow (tests/test_ci_no_shallow_dev_fetch.py). Blobless: the check
# reads three small files at each commit, fetched on demand.
depth=()
[[ "$(git rev-parse --is-shallow-repository 2>/dev/null)" == true ]] && depth=(--depth=1)
if ! "$(dirname "${BASH_SOURCE[0]}")/net-retry.sh" --timeout 90 -- git fetch --no-recurse-submodules --no-tags --quiet \
    ${depth[@]+"${depth[@]}"} --filter=blob:none origin "$head" "$live"; then
  echo "::error title=Saved browser data check::could not fetch $head and $live"
  exit 1
fi

bash scripts/ci/timeout.sh 180 python3 scripts/ci/safe_storage_keys.py check --head "$head" --live "$live" \
  --summary "${GITHUB_STEP_SUMMARY:-/dev/null}"
