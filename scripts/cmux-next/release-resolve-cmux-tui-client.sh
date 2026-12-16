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
# Env: RELEASE_SHA (the commit), GH_TOKEN (actions: write), CMUX_TUI_TREE_WAIT_SECONDS, GITHUB_OUTPUT.
# Tests: CMUX_TUI_PIN_SCRIPT, CMUX_TUI_TREE_REQUEST_SCRIPT (tests/test_release_resolve_cmux_tui_client.py).
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
pin="${CMUX_TUI_PIN_SCRIPT:-$root/scripts/cmux-next/pin-cmux-tui.sh}"
request="${CMUX_TUI_TREE_REQUEST_SCRIPT:-$root/scripts/cmux-next/request-tree-publish.sh}"
sha="${RELEASE_SHA:?RELEASE_SHA is required}"
[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || { echo "error: RELEASE_SHA must be a 40-hex commit" >&2; exit 2; }

# Require a universal (arm64 + x86_64) cmux-tui manifest whenever the release
# targets Intel or is a real/prepared universal release, so request-tree-publish.sh
# and pin-cmux-tui.sh resolve-exact wait for an active x86_64 publish instead of
# resolving an earlier arm64-only trunk commit.
if [[ -z "${CMUX_TUI_TREE_REQUIRE_X86_64:-}" ]]; then
  need_x86=0
  case " ${RELEASE_VARIANTS:-} " in
    *" x86_64 "*|*" all "*|*" split "*) need_x86=1 ;;
    *" universal "*)
      if [[ "${GITHUB_EVENT_NAME:-}" != "workflow_dispatch" || -n "${PREPARE_TAG:-}" ]]; then
        need_x86=1
      fi
      ;;
  esac
  if (( need_x86 )); then
    export CMUX_TUI_TREE_REQUIRE_X86_64=1
  fi
fi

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
printf '%s\n' "$resolved"
grep -Eq '^commit=[0-9a-f]{40}$' < <(printf '%s\n' "$resolved")
grep -Eq '^key=[0-9a-f]{40}$' < <(printf '%s\n' "$resolved")
grep -Fxq "source_commit=$sha" < <(printf '%s\n' "$resolved")
printf '%s\n' "$resolved" >> "${GITHUB_OUTPUT:-/dev/null}"
