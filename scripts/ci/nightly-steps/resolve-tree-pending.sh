#!/usr/bin/env bash
# nightly.yml resolve-nightly-cmux-tui-client: "Build the tip while its tree publishes".
# NIGHTLY_NEXT_TREE_AT_INSTALL (nightly.yml env; main's promote guard reads it): a nightly-next build
# is always the tip. Leo, 2026-12-10: "ok in these cases i hope you're just building off the latest".
# NIGHTLY 48498047494 (2026-12-10) built 928c09221117, the newest commit whose cmux-tui tree was
# published (NIGHTLY_TREE_MATCH), not the tip ba2183c843d9. RFD 0021's end state, the in-run tree, replaces
# that pick: when the tip's tree is published (verify-key exit 0) the resolver step after this one takes
# the tip with it; otherwise (a clean 404 or a read failure) the tip builds now, and
# "Bundle the cmux-tui client" (app-bundle-cmux-tui-client.sh) installs the tip's tree if it is published
# by then, else the client set this run built from the tip beside the compile (build-cmux-tui-client.sh,
# started by app-prefetch-pending-cmux-tui.sh). Nothing here picks an older commit or an older tree: the
# NIGHTLY_TREE_MATCH older-commit pick, the "nothing will publish it" resolver hand-off and the older-tree
# fallback search are gone (fallback= is always empty). One exception, an RC dry run, is below.
# Env: TIP_SHA. Writes tree_pending=, and when true key=, source_commit= (the tip), candidates= (the tip
# and its first-parent ancestors with the same key, oldest first, within the last 40: the commits whose
# manifest await-tree-client.sh may install) and fallback= (empty).
set -euo pipefail
[[ "$(git rev-parse HEAD)" == "$TIP_SHA" ]] || { echo "error: the checkout is not the tip $TIP_SHA" >&2; exit 1; }
key="$(python3 scripts/ci/cmux_tui_tree_key.py --version v2 HEAD)"
[[ "$key" =~ ^[0-9a-f]{40}$ ]] || { echo "error: no tree key for $TIP_SHA" >&2; exit 1; }
if [[ "${TRACK:-}" == rc || " ${NIGHTLY_COMPILE_ARCHS:-} " == *" x86_64 "* ]]; then
  export CMUX_TUI_TREE_REQUIRE_X86_64=1
fi
rc=0
bash scripts/cmux-next/pin-cmux-tui.sh verify-key "$key" >/dev/null || rc=$?
if (( rc == 0 )); then
  echo "tree_pending=false" >> "$GITHUB_OUTPUT"
  echo "tree $key of the tip is published; the resolver takes the tip with it"
  exit 0
fi
why="is not published yet"
(( rc == 1 )) || why="could not be read (verify-key exit $rc)"
# An RC dry run (nightly.yml rc_dry=intel, or an rc-dry/ ref) needs a universal tree, and nothing builds the tip's:
# the in-run tree is arm64 only (app-prefetch-pending-cmux-tui.sh) and only the dry run's own cmux-tui artifacts
# dispatch builds an x86_64 slice, for the commit it ran on. rc-intel-dry-run.yml dispatches nightly on the branch,
# whose tip can be past that commit by then. Run 49204665898 (2026-12-14): the tip d02f643bb7b1 pended, the bundle
# step waited 3855 s, took e7da60418894's universal tree, and all six prepare jobs refused it (NIGHTLY_TREE_MATCH).
# So a dry run is not pending: the resolver step builds the newest commit with a universal tree, with that tree.
if [[ "${CMUX_TUI_TREE_REQUIRE_X86_64:-}" == 1 ]] && { [[ "${GITHUB_REF:-}" == refs/heads/rc-dry/* ]] ||
    { [[ -f "${GITHUB_EVENT_PATH:-}" ]] && python3 -c 'import json, sys
sys.exit((json.load(open(sys.argv[1])).get("inputs") or {}).get("rc_dry") != "intel")' "$GITHUB_EVENT_PATH"; }; }; then
  echo "tree_pending=false" >> "$GITHUB_OUTPUT"
  echo "::notice title=cmux-tui tree::tree $key of the tip $why and an RC dry run cannot build its x86_64 slice in run; the resolver builds the newest commit with a universal tree"
  exit 0
fi
# The tip key is already known. Keep the bounded first-parent walk in one Python process.
candidates="$(python3 - "$TIP_SHA" "$key" <<'PYTHON'
import subprocess
import sys

sys.path.insert(0, "scripts/ci")
from cmux_tui_tree_key import git, tree_key

tip, key = sys.argv[1:]
try:
    commits = git("rev-list", "--first-parent", "-n", "40", tip).splitlines()
except (OSError, RuntimeError, subprocess.SubprocessError):
    commits = []
matched = []
for commit in commits:
    if commit != tip:
        try:
            if tree_key(commit, "v2") != key:
                break
        except (OSError, RuntimeError, subprocess.SubprocessError):
            break
    matched.append(commit)
print(" ".join(reversed(matched)))
PYTHON
)"
{
  echo "tree_pending=true"
  echo "key=$key"
  echo "source_commit=$TIP_SHA"
  echo "candidates=$candidates"
  echo "fallback="
} >> "$GITHUB_OUTPUT"
echo "::notice title=cmux-tui tree::tree $key of the tip $why; the tip builds now and bundles that tree if it is published by then, else the client set this run builds from the tip (in-run tree; candidates: $candidates)"
{
  echo "### Nightly build commit"
  echo "- the tip \`$TIP_SHA\`; its cmux-tui tree \`$key\` $why, so this run builds the tip's client set itself unless the tree publishes first (in-run tree, RFD 0021)"
} >> "$GITHUB_STEP_SUMMARY"
