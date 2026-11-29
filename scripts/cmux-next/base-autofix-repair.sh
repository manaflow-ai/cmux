#!/usr/bin/env bash
# Base autofix's repair of a checkout (cmux-next-base-autofix.yml): runs base-autofix.sh on REPO
# with the repairs the changed areas call for, and prints its "fixed:"/"left:" lines. It makes no
# commit and never sees the push token.
#
# The workflow's Changed areas step decides the repairs (GRAPH, STRINGS, SDK, CAPABILITIES, SHORTCUTS, APPHOST,
# ACTIONS, SETTINGS, RATCHETS, CLOUD, LOCKS, ACPMUXIR, PHONEAPI, IOSFFI, FMT, CLIPPY: true or false); the Mac job hands on its verdicts
# (EXPORTS_VERIFIED, SETTINGS_VERIFIED) and its exports (EXPORTS_DIR, when it made any); the
# webviews-fmt job hands on WEBVIEWS_PATCH. The CI target graph is dumped from REPO's own manifest
# in the pinned Swift 6.2 Linux container (ci-target-graph.py).
#
# With CMUX_BASE_AUTOFIX_AGAIN=1 (base-autofix-land.sh, on a tip that moved the inputs of a held
# file) it makes only what that tip's own tree decides: the same Linux repairs. The Mac exports and
# the webviews patch were made at an older commit, so they are not applied. What is built from the
# exports (docs shortcuts, app-host files) is made from the tip's committed action exports when
# CMUX_BASE_AUTOFIX_ACTION_EXPORTS_CURRENT=1 says they are current there, and the defaults snapshot
# when CMUX_BASE_AUTOFIX_SETTINGS_EXPORTS_CURRENT=1 says the settings exports are too; otherwise
# they wait for the next run (the graph-only round has no bun).
#
# The first round makes the app-host files from the committed action exports even while the
# exports' inputs changed unverified (base-autofix.sh --app-host-committed-exports): app platform
# checks them against those, so a change to the operation catalogs
# (cmux-tui/spec/resource-operations-v2.json, backend/catalog/cloud-operations.json) never waits on
# the Mac exports. #32097 changed resource-operations-v2.json while the Mac exports were deferred,
# and app platform stayed red.
#
# CLIPPY=true runs cargo clippy --fix first (autofix-clippy.sh --affected: machine-applicable lints
# only, on the crates the changed paths in the file can affect (cargo_affected.py), from
# CLIPPY_CHANGED), so the cargo fmt after it sees its edits. A round on a moved tip makes it again
# from the same paths. Until 2026-11-20 only the pull request job ran it, and a base clippy red was
# fixed by hand in every pull request it blocked (#48173, #48184, #48186).
#
# Usage: scripts/cmux-next/base-autofix-repair.sh REPO
# CMUX_BASE_AUTOFIX_SCRIPT: the repair (default: base-autofix.sh beside this one).
# CMUX_BASE_AUTOFIX_DUMP: a command that prints REPO's package dump (default: the Swift container).
set -euo pipefail
repo="$(cd "${1:?usage: $0 REPO}" && pwd)"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
autofix="${CMUX_BASE_AUTOFIX_SCRIPT:-$here/base-autofix.sh}"
again="${CMUX_BASE_AUTOFIX_AGAIN:-}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

swift_dump() { # dump-package needs the Swift 6.2 tools. The checkout is mounted read-only at its
  # own path: the manifest's local package dependencies resolve outside the package directory.
  docker run --rm -v "$1:$1:ro" -w "$1/Packages/macOS/CmuxNext" \
    docker.io/library/swift@sha256:eccc7a97f9b9881d9659e2e788081fd7675f86d39793b51200bfb178398b3784 \
    swift package dump-package
}

args=(--app-host-committed-exports)
shortcuts="${SHORTCUTS:-false}" apphost="${APPHOST:-false}"
if [[ "$again" == 1 ]]; then
  shortcuts=false apphost=false
  if [[ "${CMUX_BASE_AUTOFIX_ACTION_EXPORTS_CURRENT:-}" == 1 ]]; then
    shortcuts=true apphost=true
  else
    args+=(--unverified-exports)
  fi
  [[ "${CMUX_BASE_AUTOFIX_SETTINGS_EXPORTS_CURRENT:-}" == 1 ]] || args+=(--unverified-settings-exports)
else
  # Regenerated action and settings exports: the defaults snapshot follows both. The docs shortcuts
  # and app-host files follow the action exports only when this run regenerated them, never a
  # settings-only artifact.
  if [[ -n "${EXPORTS_DIR:-}" && -d "$EXPORTS_DIR" ]]; then
    args+=(--generated "$EXPORTS_DIR")
    [[ -d "$EXPORTS_DIR/plans/cmux-next" ]] && shortcuts=true apphost=true
  fi
  # Dependency order: the shortcuts and app-host files follow the action exports, so they wait while
  # the exports' inputs changed unverified. The defaults snapshot follows the settings exports the same way.
  [[ "${ACTIONS:-}" == true && "${EXPORTS_VERIFIED:-}" != true ]] && args+=(--unverified-exports)
  [[ "${SETTINGS:-}" == true && "${SETTINGS_VERIFIED:-}" != true ]] && args+=(--unverified-settings-exports)
  [[ -n "${WEBVIEWS_PATCH:-}" && -s "$WEBVIEWS_PATCH" ]] && args+=(--webviews-fmt-patch "$WEBVIEWS_PATCH")
fi
if [[ "${GRAPH:-}" == true ]]; then
  ${CMUX_BASE_AUTOFIX_DUMP:-swift_dump} "$repo" > "$work/package-dump.json"
  args+=(--package-dump "$work/package-dump.json")
fi
[[ "${STRINGS:-}" == true ]] && args+=(--strings)
[[ "${SDK:-}" == true ]] && args+=(--sdk)
[[ "${CAPABILITIES:-}" == true ]] && args+=(--capabilities)
[[ "$shortcuts" == true ]] && args+=(--docs-shortcuts)
[[ "$apphost" == true ]] && args+=(--app-host)
[[ "${RATCHETS:-}" == true ]] && args+=(--ratchets)
[[ "${CLOUD:-}" == true ]] && args+=(--cloud-clients)
[[ "${LOCKS:-}" == true ]] && args+=(--locks)
[[ "${ACPMUXIR:-}" == true ]] && args+=(--acpmux-ir)
[[ "${PHONEAPI:-}" == true ]] && args+=(--phone-api)
[[ "${IOSFFI:-}" == true ]] && args+=(--ios-ffi)
[[ "${FMT:-}" == true ]] || args+=(--no-fmt)
# clippy --fix is bounded (CMUX_BASE_AUTOFIX_CLIPPY_SECONDS, default 20 min): past it, its partial edits
# are undone and the other repairs, cargo fmt among them, still run. Unbounded, a full-workspace clippy
# (241 crates) and its second pass without unused_imports (#66445) ran the job into its 65-minute
# timeout before cargo fmt (run 46290120348, 2026-11-29: clippy 17:59-18:25Z, again until the 19:03Z
# cancel), so a fmt red stayed on feat-cmux-next all day and the tip watcher's fmt step failed 461 times
# in 24 h. A failed run also writes no "since" marker, so the next one repaired the full workspace again.
if [[ "${CLIPPY:-}" == true && -n "${CLIPPY_CHANGED:-}" && -s "$CLIPPY_CHANGED" ]]; then
  clippy_seconds="${CMUX_BASE_AUTOFIX_CLIPPY_SECONDS:-1200}"
  clippy_status=0
  timeout --kill-after=30 "$clippy_seconds" \
    "${CMUX_BASE_AUTOFIX_CLIPPY:-$here/autofix-clippy.sh}" --affected "$repo" <"$CLIPPY_CHANGED" \
    || clippy_status=$?
  if ((clippy_status == 124 || clippy_status == 137)); then
    git -C "$repo" checkout --quiet -- cmux-tui
    echo "left: cargo clippy --fix ran past ${clippy_seconds}s; its edits were undone (the next run tries again)"
  elif ((clippy_status != 0)); then
    echo "left: cargo clippy --fix failed (see the job log)"
  fi
fi
"$autofix" ${args[@]+"${args[@]}"} "$repo"
