#!/usr/bin/env bash
# release.yml resolve-release-cmux-tui-client: this commit's own cmux-tui tree (pin-cmux-tui.sh resolve-exact),
# requested first when nothing publishes it.
#
# Release macOS app 48193442812 (2026-12-08, a dry run dispatched at e7f058f, not the branch tip) failed after
# sitting out the whole CMUX_TUI_TREE_WAIT_SECONDS (2700 s): cmux-tui-artifacts coalesced e7f058f's push run (its
# builds skipped, run 48193212283), so tree b152dae was never published and nothing was going to publish it.
# The step only waited; it never asked for the tree, and with no GH_TOKEN its run check could not tell that no
# run was active. Now it asks first (request-tree-publish.sh: cmux-tui-tree-request.yml, which re-runs a
# coalesced or failed run of the commit, then cmux-tui-artifacts.yml on feat-cmux-next), and resolve-exact waits
# on that publisher with a token, so it fails fast when the requested run ends without publishing.
#
#
# Release macOS app 49715758418 (rc/v2.0.0 at 66d4e84, 2026-12-16) failed its slice preflight twice: tree 715ac7d was
# first published by feat-cmux-next push 9d95510 (arm64 only, as feat-cmux-next builds), so resolve-exact named that
# commit, whose manifest has no x86_64-apple-darwin companions. The RC's own push run (49712118341) had published
# cmux-tui/66d4e84.../manifest.json with all 7 x86_64 companions 16 minutes before the release resolved. When the
# publishing commit lacks a slice the release variants need and RELEASE_SHA's own manifest has them all
# (release_tui_slice_preflight.py, the job's next step, decides both), the release takes its own commit's manifest:
# the same tree, built at the commit being released, and the only one the bundle step can install for Intel.
#
# Env: RELEASE_SHA (the commit), GH_TOKEN (actions: write), CMUX_TUI_TREE_WAIT_SECONDS, GITHUB_OUTPUT,
# RELEASE_VARIANTS and PREPARE_TAG (what the preflight requires).
# Tests: CMUX_TUI_PIN_SCRIPT, CMUX_TUI_TREE_REQUEST_SCRIPT, CMUX_TUI_BASE_URL (tests/test_release_resolve_cmux_tui_client.py).
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
pin="${CMUX_TUI_PIN_SCRIPT:-$root/scripts/cmux-next/pin-cmux-tui.sh}"
request="${CMUX_TUI_TREE_REQUEST_SCRIPT:-$root/scripts/cmux-next/request-tree-publish.sh}"
preflight="$root/scripts/cmux-next/release_tui_slice_preflight.py"
sha="${RELEASE_SHA:?RELEASE_SHA is required}"
[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || { echo "error: RELEASE_SHA must be a 40-hex commit" >&2; exit 2; }

key="$(bash "$pin" key)"
[[ "$key" =~ ^[0-9a-f]{40}$ ]] || { echo "error: pin-cmux-tui.sh key printed no tree key" >&2; exit 1; }
# A pull request's merge commit is not on feat-cmux-next and has no publisher to request; it only waits.
if [[ "${GITHUB_EVENT_NAME:-}" == pull_request* ]]; then
  echo "release cmux-tui client: a pull request does not request tree $key" >&2
# request-tree-publish.sh returns at once when the tree is published or a run is publishing it.
elif ! bash "$request" "$key" "$sha"; then
  echo "::warning title=cmux-tui client::no publisher of tree $key could be started; resolve-exact waits for a push run and fails fast when none is active"
fi

# Prints commit=, key=, source_commit= (this commit), tip_key=, behind=0 and behind_hours=0 lines and writes
# them to the step summary.
resolved="$(CMUX_TUI_TREE_PUBLISHER_SHA="$sha" bash "$pin" resolve-exact)"
grep -Eq '^commit=[0-9a-f]{40}$' < <(printf '%s\n' "$resolved")
grep -Eq '^key=[0-9a-f]{40}$' < <(printf '%s\n' "$resolved")
grep -Fxq "source_commit=$sha" < <(printf '%s\n' "$resolved")

# Whether COMMIT's manifest (and the tree's universal.json) carries every slice the release variants need.
slices_pass() {
  local status
  status="$(GITHUB_OUTPUT='' GITHUB_STEP_SUMMARY='' python3 -IB "$preflight" --commit "$1" --key "$resolved_key" \
    --variants "${RELEASE_VARIANTS:-all}" --event-name "${GITHUB_EVENT_NAME:-workflow_dispatch}" \
    --prepare-tag "${PREPARE_TAG:-}" --json 2>/dev/null \
    | python3 -c 'import json,sys; print(json.load(sys.stdin).get("status", ""))' 2>/dev/null)" || true
  [[ "$status" == PASS ]]
}
resolved_commit="$(awk -F= '$1 == "commit" { print $2 }' < <(printf '%s\n' "$resolved"))"
resolved_key="$(awk -F= '$1 == "key" { print $2 }' < <(printf '%s\n' "$resolved"))"
if [[ "$resolved_commit" != "$sha" ]] && ! slices_pass "$resolved_commit" && slices_pass "$sha"; then
  echo "release cmux-tui client: ${resolved_commit:0:12} published tree $resolved_key without every slice of ${RELEASE_VARIANTS:-all}; ${sha:0:12}'s own manifest has them all, so the release installs it" >&2
  resolved="$(printf '%s\n' "$resolved" | sed "s/^commit=.*/commit=$sha/")"
fi
printf '%s\n' "$resolved"
printf '%s\n' "$resolved" >> "${GITHUB_OUTPUT:-/dev/null}"
