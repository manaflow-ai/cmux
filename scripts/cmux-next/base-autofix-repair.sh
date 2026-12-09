#!/usr/bin/env bash
# Base autofix's repair of a checkout (cmux-next-base-autofix.yml): runs base-autofix.sh on REPO
# with the repairs the changed areas call for, and prints its "fixed:"/"left:" lines. It makes no
# commit and never sees the push token.
#
# The workflow's Changed areas step decides the repairs (GRAPH, STRINGS, SDK, CAPABILITIES, SHORTCUTS, APPHOST,
# ACTIONS, SETTINGS, RATCHETS, CLOUD, LOCKS, ACPMUXIR, PHONEAPI, IOSFFI, FMT, CLIPPY: true or false); the Mac job hands on its verdicts
# (EXPORTS_VERIFIED, SETTINGS_VERIFIED) and its exports (EXPORTS_DIR, when it made any); the
# webviews-fmt job hands on WEBVIEWS_PATCH, and the clippy-fix job its cargo clippy --fix (CLIPPY_FIX_DIR). The CI target graph is dumped from REPO's own manifest
# in the pinned Swift 6.2 Linux container (ci-target-graph.py).
#
# CARGO_REPAIRS_DIR: the cargo-repairs job's result at this commit (cmux-next-base-autofix.yml): base-autofix.sh
# --cargo-only's lines (cargo.txt) and edits (cargo.patch) for the cargo repairs the areas ask for (the locks, the
# daemon ABI surface, the acpmux protocol bless, the phone API contract, the iPhone FFI bindings). That job runs on a
# cmux-linux pool runner whose cargo target is kept between jobs (scripts/ci/pool-warm-target.sh); here, on the
# one-shot VM that holds the push token, every one of those builds was cold ("error: cargo test ran past its 900s
# budget (no warm build)" for the acpmux bless). With the patch applied the result lines are printed and
# base-autofix.sh runs without those cargo repairs; a moved tip, a patch that no longer applies or a job that did
# not finish runs them here as before.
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
# OBJC_PROBE_ANSWERS: the objc-probe job's answers (check-objc-selectors.py --probe --answers-out on a Mac) for the
# super calls the ObjC selector table had no row for; recorded on REPO for the keys its Sources still need and its
# table still lacks (--merge-answers). An answer is a fact about a macOS, not about a commit, so a round on a moved
# tip records it too. A teammate's pull request runs no agent gate (scripts/ci/pr_author.py), so this is where the
# rows a teammate's super call needs come from; without it feat-cmux-next stayed red 41 h (#58297, #72918).
#
# PACKAGE_DUMP_DIR: the package-dump job's result (cmux-next-base-autofix.yml): `--dump`'s package-dump.json and
# the key of the manifests it was dumped from (manifests.key). The jobs that hold the push token run on
# cmux-need-secret runners, which have no Docker since the 2026-12-07 runner change ("permission denied while
# trying to connect to the docker API": the CI target graph red 10 h, run 48203340246), and a Docker runner never
# holds a secret, so the container runs in a job of its own that holds none. The dump is used while REPO's
# Package.swift files are the ones it was made from; a moved tip that changed one dumps again here.
#
# Usage: scripts/cmux-next/base-autofix-repair.sh REPO
#        scripts/cmux-next/base-autofix-repair.sh --dump REPO OUT_DIR   (the dump and its key only)
# CMUX_BASE_AUTOFIX_SCRIPT: the repair (default: base-autofix.sh beside this one).
# CMUX_BASE_AUTOFIX_DUMP: a command that prints REPO's package dump (default: the Swift container).
set -euo pipefail
dump_only=
if [[ "${1:-}" == --dump ]]; then dump_only="${3:?usage: $0 --dump REPO OUT_DIR}"; shift; fi
repo="$(cd "${1:?usage: $0 REPO}" && pwd)"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
autofix="${CMUX_BASE_AUTOFIX_SCRIPT:-$here/base-autofix.sh}"
again="${CMUX_BASE_AUTOFIX_AGAIN:-}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

swift_image=docker.io/library/swift@sha256:eccc7a97f9b9881d9659e2e788081fd7675f86d39793b51200bfb178398b3784
# A pull can fail partway through unpacking a layer on the runner's containerd ("failed to Lchown
# .../usr/lib/liblldb.so.17.0.0 ... no such file or directory"): base autofix run 46298440468 failed
# that way in both its CI target graph and autofix jobs, on two runners, with nothing wrong in the
# base. A later pull unpacks the layer again, so the image is pulled first, at most
# CMUX_BASE_AUTOFIX_PULL_TRIES times (default 3), each bounded at CMUX_BASE_AUTOFIX_PULL_TIMEOUT_S
# seconds (default 300), before the run that needs it.
pull_swift_image() {
  local tries="${CMUX_BASE_AUTOFIX_PULL_TRIES:-3}" timeout_s="${CMUX_BASE_AUTOFIX_PULL_TIMEOUT_S:-300}" try
  for ((try = 1; try <= tries; try++)); do
    docker image inspect "$swift_image" >/dev/null 2>&1 && return 0
    timeout "$timeout_s" docker pull -q "$swift_image" >/dev/null && return 0
    echo "::warning::docker pull of the Swift 6.2 image failed (try $try of $tries)" >&2
    ((try < tries)) && sleep $((try * 10))
  done
  echo "::error::could not pull the Swift 6.2 image after $tries tries: the CI target graph needs it" >&2
  return 1
}

swift_dump() { # dump-package needs the Swift 6.2 tools. The checkout is mounted read-only at its
  # own path: the manifest's local package dependencies resolve outside the package directory.
  pull_swift_image
  docker run --rm -v "$1:$1:ro" -w "$1/Packages/macOS/CmuxNext" "$swift_image" swift package dump-package
}

manifests_key() { # the tracked Package.swift files' paths and contents: what dump-package reads
  local files
  files="$(git -C "$1" ls-files -- '*Package.swift' '*Package@swift-*.swift')" && [[ -n "$files" ]] || return 1
  (cd "$1" && while IFS= read -r f; do printf '%s\n' "$f"; cat -- "$f"; done < <(printf '%s\n' "$files")) | git hash-object --stdin
}

package_dump() { # REPO: the package-dump job's dump while its manifests are REPO's, else a dump made here
  local dir="${PACKAGE_DUMP_DIR:-}" key
  if [[ -n "$dir" && -s "$dir/package-dump.json" && -s "$dir/manifests.key" ]] && key="$(manifests_key "$1")" \
    && [[ "$key" == "$(cat "$dir/manifests.key")" ]]; then
    echo "The package dump from the package-dump job (manifests $key)." >&2
    cat "$dir/package-dump.json"
    return 0
  fi
  [[ -n "$dir" ]] && echo "The package-dump job's dump is missing or from other manifests; dumping here." >&2
  ${CMUX_BASE_AUTOFIX_DUMP:-swift_dump} "$1"
}

if [[ -n "$dump_only" ]]; then
  mkdir -p "$dump_only"
  ${CMUX_BASE_AUTOFIX_DUMP:-swift_dump} "$repo" > "$dump_only/package-dump.json"
  manifests_key "$repo" > "$dump_only/manifests.key"
  echo "Dumped the package (manifests $(cat "$dump_only/manifests.key")) into $dump_only."
  exit 0
fi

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
  package_dump "$repo" > "$work/package-dump.json"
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
# CLIPPY_FIX_DIR: the clippy-fix job's result at this commit (cmux-next-base-autofix.yml): its "fixed:"/"left:" lines
# (clippy.txt) and its edits (clippy.patch). That job runs on a cmux-linux pool runner, where the base's clippy build
# is warm (the clippy base seed, scripts/ci/clippy-base-seed.sh); this job runs on a one-shot VM (it holds the push
# token), whose checkout path no warm build is keyed to, so clippy here built cold and ran past its budget on
# --workspace (run 46337547931, 2026-11-30). A round on a moved tip makes it here again (the result is for the older
# commit), and so does a result whose patch no longer applies or a run whose clippy-fix job did not finish.
clippy_done=0
if [[ "$again" != 1 && -n "${CLIPPY_FIX_DIR:-}" && -f "$CLIPPY_FIX_DIR/clippy.txt" ]]; then
  if [[ ! -s "$CLIPPY_FIX_DIR/clippy.patch" ]] || git -C "$repo" apply --whitespace=nowarn "$CLIPPY_FIX_DIR/clippy.patch"; then
    cat "$CLIPPY_FIX_DIR/clippy.txt"
    clippy_done=1
  else
    echo "::warning::the clippy-fix job's patch does not apply here; cargo clippy --fix runs in this job instead" >&2
  fi
fi
if [[ "$clippy_done" == 0 && "${CLIPPY:-}" == true && -n "${CLIPPY_CHANGED:-}" && -s "$CLIPPY_CHANGED" ]]; then
  # 15 of the job's 65 minutes (autofix-clippy.sh, CMUX_AUTOFIX_CLIPPY_BUDGET_S): a cold whole-workspace pass
  # outran the job (run 46278765736), and the repairs after it took 33 cold (run 46267761313: the acpmux protocol
  # bless 18), so 1 + 15 + 33 stays inside the 57 minutes the last round's push needs. Past it clippy is left and
  # the other repairs still land; the next run's diff is narrow.
  CMUX_AUTOFIX_CLIPPY_BUDGET_S="${CMUX_AUTOFIX_CLIPPY_BUDGET_S:-900}" \
  "${CMUX_BASE_AUTOFIX_CLIPPY:-$here/autofix-clippy.sh}" --affected "$repo" <"$CLIPPY_CHANGED" \
    || echo "left: cargo clippy --fix failed (see the job log)"
fi
cargo_done=0
if [[ "$again" != 1 && -n "${CARGO_REPAIRS_DIR:-}" && -f "$CARGO_REPAIRS_DIR/cargo.txt" ]]; then
  if [[ ! -s "$CARGO_REPAIRS_DIR/cargo.patch" ]] || git -C "$repo" apply --whitespace=nowarn "$CARGO_REPAIRS_DIR/cargo.patch"; then
    cat "$CARGO_REPAIRS_DIR/cargo.txt"
    cargo_done=1
  else
    echo "::warning::the cargo-repairs job's patch does not apply here; its cargo repairs run in this job instead" >&2
  fi
fi
if [[ "$cargo_done" == 1 ]]; then
  # Only the repairs that job ran (cargo.flags, one per line) are dropped here: its areas come from its own read of
  # the last successful run, and a repair it did not run still runs here. The locks it fixed are in the patch.
  ran=" $(tr '\n' ' ' <"$CARGO_REPAIRS_DIR/cargo.flags" 2>/dev/null || true) "
  kept=()
  for arg in "${args[@]}"; do
    case "$arg" in --acpmux-ir|--phone-api|--ios-ffi) [[ "$ran" == *" $arg "* ]] && continue ;; esac
    kept+=("$arg")
  done
  args=("${kept[@]}")
  [[ "$ran" == *" --api-compat "* ]] && args+=(--no-api-compat)
fi
if [[ -n "${OBJC_PROBE_ANSWERS:-}" && -s "$OBJC_PROBE_ANSWERS" ]]; then
  python3 -I "${CMUX_BASE_AUTOFIX_OBJC_CHECK:-$here/check-objc-selectors.py}" --root "$repo" --merge-answers "$OBJC_PROBE_ANSWERS" \
    || echo "left: ${OBJC_PROBE_ANSWERS} could not be recorded in scripts/cmux-next/objc-selector-table.json (see the job log)"
fi
# Each later cargo step gets 15 minutes too (base-autofix.sh cargo_step): run 46301641807's cold acpmux bless took 32.
CMUX_BASE_AUTOFIX_CARGO_STEP_BUDGET_S="${CMUX_BASE_AUTOFIX_CARGO_STEP_BUDGET_S:-900}" \
  "$autofix" ${args[@]+"${args[@]}"} "$repo"
