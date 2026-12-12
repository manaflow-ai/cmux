#!/usr/bin/env bash
# nightly.yml await-nightly-tree-marker: "Wait for the build commit's tree-commit marker".
# NIGHTLY_NEXT_TREE_AT_INSTALL: main's promote guard skipped its tree-commit
# marker check (G5) for a build that started before its tree was published, so
# it runs here before publish-nightly. A verified installed tree must name the
# publisher whose client build-nightly-app installed. Without an installed key,
# the build commit's marker must name its tree key and that publisher.
# Read-only: files.cmux.com only.
# A commit with unchanged client inputs reuses its verified tree immediately:
# its per-commit marker is an alias and need not have been written yet.
# A build that bundled the newest published tree because its own was not published
# yet (app-bundle-cmux-tui-client.sh, INSTALLED_KEY differs from KEY) cannot wait for
# its commit's marker: that names a tree it did not install. It passes once tree
# INSTALLED_KEY is published and verified (tree-commit-marker.sh tree-ready) with
# INSTALLED as its publisher, so the app still carries exactly a published tree's
# client (RFD 0021 row 2). A client of the build commit itself (INSTALLED == BUILD_SHA, INSTALLED_KEY == KEY:
# the in-run tree, or the commit's own manifest) passes at once.
# Env: BUILD_SHA, KEY, INSTALLED, INSTALLED_KEY (optional; the tree the build
# installed); CMUX_TREE_MARKER_WAIT_SECONDS (default 3000),
# CMUX_TREE_MARKER_POLL_SECONDS (default 20), CMUX_TUI_PIN_BASE.
set -euo pipefail
[[ "$BUILD_SHA" =~ ^[0-9a-f]{40}$ && "$KEY" =~ ^[0-9a-f]{40}$ && "$INSTALLED" =~ ^[0-9a-f]{40}$ ]] \
  || { echo "error: the build commit, tree key or installed client commit is missing" >&2; exit 1; }
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
base="${CMUX_TUI_PIN_BASE:-https://files.cmux.com/cmux-tui}"
marker="$base/tree-commits/$BUILD_SHA.json"
deadline=$(( $(date +%s) + ${CMUX_TREE_MARKER_WAIT_SECONDS:-3000} ))
installed_key="${INSTALLED_KEY:-}"
if [[ -n "$installed_key" ]]; then
  [[ "$installed_key" =~ ^[0-9a-f]{40}$ ]] || { echo "error: INSTALLED_KEY '$installed_key' is not a 40-hex tree key" >&2; exit 1; }
  # The in-run tree (RFD 0021; app-bundle-cmux-tui-client.sh tree=in-run): the bundle installed the client
  # set this run built from the build commit itself, so it is the build's own tree whether or not tree/KEY
  # is published yet. Leo, 2026-12-10: "ok in these cases i hope you're just building off the latest".
  if [[ "$INSTALLED" == "$BUILD_SHA" && "$installed_key" == "$KEY" ]]; then
    echo "the client is the build commit's own ($BUILD_SHA, tree $KEY), built in this run or installed from its own manifest; no published-tree or marker wait is needed"
    exit 0
  fi
  # One read, no wait: a tree the bundle step installed is already published. tree-ready
  # verifies its sha256 against its publisher's manifest; any read failure refuses.
  rc=0
  out="$(bash "$here/scripts/cmux-next/tree-commit-marker.sh" tree-ready "$installed_key" 2>/dev/null)" || rc=$?
  if (( rc != 0 )); then
    echo "::error title=tree marker::installed tree $installed_key is not published or could not be verified (tree-ready exit $rc); nothing is published"
    exit 1
  fi
  published_by="$(sed -n 's/^publishedBy=//p' < <(printf '%s\n' "$out") | head -1)"
  if [[ "$published_by" != "$INSTALLED" ]]; then
    # RC universal builds may reuse tree/<key>/universal.json whose publisher differs from the
    # arm64-only tree/<key>/source.json commit; verify the attested universal marker before failing.
    univ_out="$(CMUX_TUI_TREE_REQUIRE_X86_64=1 bash "$here/scripts/cmux-next/pin-cmux-tui.sh" verify-key "$installed_key" 2>/dev/null || true)"
    univ_commit="$(sed -n 's/^commit=//p' < <(printf '%s\n' "$univ_out") | head -1)"
    if [[ "$univ_commit" == "$INSTALLED" ]]; then
      published_by="$univ_commit"
    else
      echo "::error title=tree marker::installed tree $installed_key was published by ${published_by:-nobody}, but this build installed the client of $INSTALLED; nothing is published"
      exit 1
    fi
  fi
  if [[ "$installed_key" == "$KEY" ]]; then
    echo "tree $KEY is published by $INSTALLED, the client this build installed; no commit-marker wait is needed"
  else
    echo "::warning title=cmux-tui fallback tree::this build ships the client of published tree $installed_key (by $INSTALLED), not its own tree $KEY, which was not published when it bundled"
  fi
  exit 0
fi
# RFD 0279: tree-commit-marker.sh ready answers from the marker, else from the build commit's own tree
# key (its Rust input digest, from git objects) and tree/<key> itself, so this wait ends when the tree
# publishes, not when a later mark-tree-commits job (queued behind the artifacts chain) writes the marker.
started=$(date +%s)
while :; do
  rc=0
  out="$(bash "$here/scripts/cmux-next/tree-commit-marker.sh" ready "$BUILD_SHA")" || rc=$?
  if (( rc == 0 )); then
    key="$(sed -n 's/^key=//p' < <(printf '%s\n' "$out") | head -1)"
    published_by="$(sed -n 's/^publishedBy=//p' < <(printf '%s\n' "$out") | head -1)"
    via="$(sed -n 's/^via=//p' < <(printf '%s\n' "$out") | head -1)"
    [[ "$key" == "$KEY" ]] || { echo "::error title=tree marker::the build commit $BUILD_SHA has tree ${key:-none} (${via:-?}), not the build's $KEY; nothing is published"; exit 1; }
    if [[ "$published_by" != "$INSTALLED" ]]; then
      echo "::error title=tree marker::tree $KEY was published by ${published_by:-nobody}, but this build installed the client of $INSTALLED; nothing is published (the next build takes the published tree)"
      exit 1
    fi
    echo "tree $KEY is published by $INSTALLED, the client this build installed (ready via ${via:-marker}, waited $(( $(date +%s) - started ))s)"
    exit 0
  fi
  (( rc == 1 || rc == 3 )) || { echo "error: tree-commit-marker.sh ready exited $rc" >&2; exit 1; }
  (( $(date +%s) < deadline )) || { echo "::error title=tree marker::$marker not written in time, and tree $KEY of $BUILD_SHA is not published either; nothing is published"; exit 1; }
  sleep "${CMUX_TREE_MARKER_POLL_SECONDS:-20}"
done
