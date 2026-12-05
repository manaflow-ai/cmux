#!/usr/bin/env bash
# nightly.yml await-nightly-tree-marker (the job id stays; it no longer reads a marker): "Wait for the installed cmux-tui tree to be published".
# NIGHTLY_NEXT_TREE_AT_INSTALL: a build that started before its tree was published installs the
# tree's client once it is. publish-nightly runs this first: the tree the build installed must be
# published and verified (pin-cmux-tui.sh verify-key: its sha256, source.json and the publishing
# commit's attested manifest agree) and name the commit whose client build-nightly-app installed as
# its publisher, so the published app carries exactly a published tree's client.
# The build's own tree (INSTALLED_KEY empty or KEY) is waited for up to CMUX_TREE_MARKER_WAIT_SECONDS
# (default 3000, polled every CMUX_TREE_MARKER_POLL_SECONDS, default 20). A fallback tree the bundle
# step installed because its own was not published (INSTALLED_KEY differs from KEY) is already
# published: one read, no wait (RFD 0021 row 2).
# Env: KEY, INSTALLED, INSTALLED_KEY (optional; the tree the build installed).
set -euo pipefail
[[ "$KEY" =~ ^[0-9a-f]{40}$ && "$INSTALLED" =~ ^[0-9a-f]{40}$ ]] \
  || { echo "error: the tree key or installed client commit is missing" >&2; exit 1; }
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
installed_key="${INSTALLED_KEY:-$KEY}"
[[ "$installed_key" =~ ^[0-9a-f]{40}$ ]] || { echo "error: INSTALLED_KEY '$installed_key' is not a 40-hex tree key" >&2; exit 1; }
fallback=false
[[ "$installed_key" != "$KEY" ]] && fallback=true
deadline=$(( $(date +%s) + ${CMUX_TREE_MARKER_WAIT_SECONDS:-3000} ))
while :; do
  rc=0
  out="$(bash "$here/scripts/cmux-next/pin-cmux-tui.sh" verify-key "$installed_key" 2>/dev/null)" || rc=$?
  if (( rc == 0 )); then
    published_by="${out#commit=}"
    if [[ "$published_by" != "$INSTALLED" ]]; then
      echo "::error title=tree published::tree $installed_key was published by ${published_by:-nobody}, but this build installed the client of $INSTALLED; nothing is published (the next build takes the published tree)"
      exit 1
    fi
    if [[ "$fallback" == true ]]; then
      echo "::warning title=cmux-tui fallback tree::this build ships the client of published tree $installed_key (by $INSTALLED), not its own tree $KEY, which was not published when it bundled"
    else
      echo "tree $KEY is published by $INSTALLED, the client this build installed"
    fi
    exit 0
  fi
  if [[ "$fallback" == true || $rc != 1 ]]; then
    echo "::error title=tree published::tree $installed_key is not published or could not be verified (verify-key exit $rc); nothing is published"
    exit 1
  fi
  (( $(date +%s) < deadline )) || { echo "::error title=tree published::tree $KEY is not published in time; nothing is published"; exit 1; }
  sleep "${CMUX_TREE_MARKER_POLL_SECONDS:-20}"
done
