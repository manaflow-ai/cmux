#!/usr/bin/env bash
# Prints the acpmux a build of a checkout bundles, and never runs Cargo where that is not allowed.
#
# In order: the commit-addressed cache (build-acpmux.sh --cached-only); on a build host (CI, a fleet
# build, nx-remote: build-acpmux.sh --check-build-allowed) a Cargo build; anywhere else the acpmux the
# cmux-tui artifacts workflow published for this checkout's tree (pin-cmux-tui.sh fetch-acpmux, checksum-
# verified against the attested manifest), which build-acpmux.sh then seeds its cache from. Before that
# fetch, a fleet Mac that never runs Cargo stopped every dmg=build launch measurement with "no cached acpmux
# for this checkout" (launch-ready.sh base 2a9cba42 on a fleet Mac, 2026-11-16).
#
# Usage: resolve-acpmux.sh [--published-first] [--repo DIR]
#   --repo DIR  the checkout (default: this script's). Only DIR's own build-acpmux.sh and pin-cmux-tui.sh run,
#               so a copy of this script resolves an older commit's checkout too (launch-ready.sh base=SHA).
#   --published-first  look for the tree's published acpmux before a Cargo build on a build host (a launch
#               measurement's build of a clean commit, nightly-fresh-launch.sh build_dmg): fleet job
#               1bc54f2e57ae7323f3e3f556 compiled a published tree's acpmux for 2,800 s on a capture Mac and ran
#               out its build budget before measuring anything. A miss there still builds.
# Environment: CMUX_TUI_TREE_WAIT_SECONDS (default 0 here: look once; a tree nobody published yet fails now
#   instead of waiting 45 minutes). Prints the path on stdout and what it did on stderr; exit 1 when nothing has it.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# Prefer the published artifact by default: it avoids a caller's flat 300 s subprocess bound.
published_first=1
stage="argument parsing"
on_timeout() {
  echo "error: resolve-acpmux timed out during $stage" >&2
  exit 124
}
trap on_timeout TERM INT
while [[ $# -gt 0 ]]; do
  case "$1" in
    --published-first) published_first=1; shift ;;
    --repo) repo="$(cd "${2:?missing DIR after --repo}" && pwd)"; shift 2 ;;
    -h|--help) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "error: unknown argument: $1" >&2; exit 2 ;;
  esac
done
stage="validating checkout"
# Each run names its script's path literally: the cmux-next route follows what the app build runs
# (reload.sh, this, build-acpmux.sh, tailnet-go.sh) to keep those scripts on the Mac compile tiers.
[[ -x "$repo/scripts/cmux-next/build-acpmux.sh" ]] || { echo "error: $repo/scripts/cmux-next/build-acpmux.sh is missing" >&2; exit 1; }

cached() { stage="checking cached acpmux"; (cd "$repo" && "$repo/scripts/cmux-next/build-acpmux.sh" --cached-only --print-path 2>/dev/null); }

if path="$(cached)"; then
  echo "acpmux: cached $path" >&2
  printf '%s\n' "$path"
  exit 0
fi
stage="checking whether Cargo is allowed"
can_build=0
(cd "$repo" && "$repo/scripts/cmux-next/build-acpmux.sh" --check-build-allowed) && can_build=1
if [[ "$published_first" == 1 && "$can_build" == 1 && -x "$repo/scripts/cmux-next/pin-cmux-tui.sh" ]] \
  ; then stage="fetching published acpmux"; \
  if (cd "$repo" && CMUX_TUI_TREE_WAIT_SECONDS="${CMUX_TUI_TREE_WAIT_SECONDS:-0}" "$repo/scripts/cmux-next/pin-cmux-tui.sh" fetch-acpmux) >&2 \
  && path="$(cached)"; then
  echo "acpmux: the published acpmux of this checkout's cmux-tui tree, before a build $path" >&2
  printf '%s\n' "$path"
  exit 0
fi
fi
if [[ "$can_build" == 1 ]]; then
  stage="building acpmux with Cargo"
  (cd "$repo" && "$repo/scripts/cmux-next/build-acpmux.sh") >&2
  path="$(cached)" || { echo "error: build-acpmux.sh finished without a cached acpmux" >&2; exit 1; }
  echo "acpmux: built on this host $path" >&2
  printf '%s\n' "$path"
  exit 0
fi
if [[ -x "$repo/scripts/cmux-next/pin-cmux-tui.sh" ]]; then
  stage="fetching published acpmux"
  if (cd "$repo" && CMUX_TUI_TREE_WAIT_SECONDS="${CMUX_TUI_TREE_WAIT_SECONDS:-0}" "$repo/scripts/cmux-next/pin-cmux-tui.sh" fetch-acpmux) >&2; then
    # The fetch worked, so a miss now is build-acpmux.sh declining what it brought (an architecture the
    # tree did not publish): show its reason instead of blaming the fetch (a RAM bench on a developer Mac at 7802ece0,
    # 2026-11-22, a universal Release reload of a feat-cmux-next tree whose acpmux is arm64 only).
    why="$(mktemp "${TMPDIR:-/tmp}/resolve-acpmux.XXXXXX")"
    if path="$(cd "$repo" && "$repo/scripts/cmux-next/build-acpmux.sh" --cached-only --print-path 2>"$why")"; then
      rm -f "$why"
      echo "acpmux: the published acpmux of this checkout's cmux-tui tree $path" >&2
      printf '%s\n' "$path"
      exit 0
    fi
    cat "$why" >&2; rm -f "$why"
    echo "error: this checkout's cmux-tui tree acpmux was fetched, but build-acpmux.sh cannot use it for this build (above); set CMUX_NEXT_ACPMUX_BIN to bundle another" >&2
    exit 1
  fi
fi
echo "error: no cached acpmux for this checkout, this machine never runs Cargo, and no published acpmux of its cmux-tui tree could be fetched; build through nx-remote or the fleet, or set CMUX_NEXT_ACPMUX_BIN" >&2
exit 1
