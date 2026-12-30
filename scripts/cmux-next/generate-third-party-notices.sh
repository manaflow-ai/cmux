#!/usr/bin/env bash
# Generates THIRD_PARTY_LICENSES.md for the cmux-next app bundle.
#
#   generate-third-party-notices.sh [--check] [--tui-source pin|tree]
#                                   [--cargo-trees DIR [--write-cargo-trees]]
#
#   --check            fail when THIRD_PARTY_LICENSES.md (or REVIEW.md) is stale
#   --tui-source pin   (default) the cmux-tui pin's crates, as release and RC
#                      builds bundle; this is the committed file
#   --tui-source tree  this checkout's crates, as dogfood and nightly builds
#                      bundle (pin-cmux-tui.sh tree mode); first-party sources
#                      point at this checkout's HEAD commit; REVIEW.md is not
#                      touched. Nightly-next runs this before its Release build.
#   --cargo-trees DIR  exact closures: DIR/<section>.txt is `cargo tree` output
#                      (rust_notices.py --cargo-tree); a section without a file
#                      keeps the conservative lock closure
#   --write-cargo-trees  first write DIR/<section>.txt with cargo (needs
#                      CMUX_NOTICES_ALLOW_CARGO=1: CI runners and Testboxes only,
#                      never a maintainer's Mac)
#
# The file is the hand-written input (scripts/cmux-next/notices/hand-written.md,
# owned by the license review, copied byte for byte with section markers), one
# generated crate list per bundled Rust binary (cmux-tui/build-support/notices/
# rust_notices.py; union of aarch64 and x86_64 macOS closures), and one shared
# block that prints each license text once, and the Ghostty themes section
# (ghostty_themes_notice.py, for Resources/ghostty/themes):
#
#   rust-cmux-cli           bin/cmux and bin/cmux-tui-ssh/*  cmux-tui/Cargo.lock
#   rust-cmux-app-host      bin/cmux-app-host                cmux-tui/Cargo.lock
#   rust-cmux-browser-host  bin/cmux-browser-host            cmux-tui/Cargo.lock
#   rust-cmux-agent-screen-detection  bin/cmux-agent-screen-detection
#                           cmux-tui/bindings/examples/rust-agent-screen-detection/Cargo.lock
#                           (its own workspace; the herdr-derived part has the
#                           hand-written section "herdr agent-detection plugin")
#   rust-cmux-cloud         bin/cmux-cloud                   first-party-apps/cloud/server
#   rust-cmux-diff-sidecar  bin/cmux-diff-sidecar            Native/DiffSidecar/Cargo.lock
#   rust-optchat-chief      bin/optchat-chief (nightly-next) Native/OptChat/optchat-chief/Cargo.lock
#   rust-mobile-host        bin/cmux-mobile-host             cmux-next-ios/rust/Cargo.lock
#                           (these three local-lock sections: this tree in tree mode;
#                           in pin mode the tree of the local-src pin's commit,
#                           scripts/cmux-next/notices/local-src.pin)
#   rust-cmux-remote-browser-host  Helpers/cmux-remote-browser-host.app
#                           cmux-tui/crates/cmux-remote-browser-host/Cargo.lock at the
#                           pinned binary's source_commit (remote-browser-host.pin.json)
#
# In pin mode first-party crates point at permanent tags of the commit each
# section reads, which must be on origin at that commit:
# cmux-tui-src-<cmux-tui pin, 11 characters> for the cmux-tui sections,
# cmux-notices-src-<local-src pin, 11 characters> for the local-lock sections and
# cmux-rbh-src-<source_commit, 11 characters> for the remote browser host.
# Bump the local-src pin: set commit= in scripts/cmux-next/notices/local-src.pin
# to a feat-cmux-next commit, push its tag
# (git tag -a cmux-notices-src-<first 11> <commit> -m "source for the committed notice's local-lock sections";
# git push origin refs/tags/cmux-notices-src-<first 11>), then regenerate and
# commit THIRD_PARTY_LICENSES.md (and REVIEW.md when it changes).
#
# Crate sources come from crates.io and git into a CARGO_HOME-shaped cache
# (CMUX_NOTICES_CACHE, default ~/.cache/cmux-notices; fetch_crates.py checks
# every .crate against its Cargo.lock sha256). The first run needs the network.
# scripts/verify-app-bundle-licenses.sh checks the bundled result against
# scripts/cmux-next/notices/bundle-map.json.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
NOTICES="$ROOT/cmux-tui/build-support/notices"
if [[ -n "${CMUX_NOTICES_CACHE:-}" ]]; then
  CACHE="$CMUX_NOTICES_CACHE"
elif [[ -n "${CI_SHARED_CACHE_DIR:-}" ]]; then
  CACHE="${CI_SHARED_CACHE_DIR%/}/cmux-notices"
elif [[ -n "${CMUX_CI_CACHE_DIR:-}" ]]; then
  CACHE="${CMUX_CI_CACHE_DIR%/}/cmux-notices"
else
  CACHE="$HOME/.cache/cmux-notices"
fi
CHECK=0 TUI_SOURCE=pin TREES="" WRITE_TREES=0
# remote_refs and net_retry: a remote that does not answer is never read as a missing ref.
# shellcheck source=scripts/cmux-next/lib/origin-net.sh
source "$ROOT/scripts/cmux-next/lib/origin-net.sh"
# shellcheck source=scripts/cmux-next/lib/rbh-source.sh
source "$ROOT/scripts/cmux-next/lib/rbh-source.sh"
usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --check) CHECK=1 ;;
    --tui-source) TUI_SOURCE="${2:?}"; shift ;;
    --cargo-trees) TREES="${2:?}"; shift ;;
    --write-cargo-trees) WRITE_TREES=1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
  shift
done
[[ "$TUI_SOURCE" == pin || "$TUI_SOURCE" == tree ]] || { echo "error: --tui-source is pin or tree" >&2; exit 2; }
[[ "$WRITE_TREES" == 0 || -n "$TREES" ]] || { echo "error: --write-cargo-trees needs --cargo-trees DIR" >&2; exit 2; }
if [[ "$WRITE_TREES" == 1 && "${CMUX_NOTICES_ALLOW_CARGO:-}" != 1 ]]; then
  echo "error: --write-cargo-trees runs cargo; set CMUX_NOTICES_ALLOW_CARGO=1 on a CI runner or Testbox (never on a maintainer's Mac)" >&2
  exit 2
fi
if [[ "$TUI_SOURCE" == tree && "$CHECK" == 1 ]]; then
  echo "error: --check compares the committed file, which is pin mode" >&2
  exit 2
fi

# Before any git or curl call: the tools below need Python 3.11.4 (tomllib, and tarfile's extraction
# filter). An older python3 ends the run here with one line that names the needed version and the
# interpreter.
python3 "$NOTICES/python_floor.py"


mkdir -p "$CACHE"
if [[ "$TUI_SOURCE" == pin ]]; then
  pin="$(sed -n 's/^commit=//p' "$ROOT/scripts/cmux-next/cmux-tui.pin")"
  [[ "$pin" =~ ^[0-9a-f]{40}$ ]] || { echo "error: no commit= line in scripts/cmux-next/cmux-tui.pin" >&2; exit 1; }
  ref="cmux-tui-src-${pin:0:11}"
  tag_status=0; origin_tag "$ROOT" "$ref" "" "$CACHE/origin-tags" || tag_status=$?
  ((tag_status != 2)) || exit 1
  if ((tag_status == 1)); then
    echo "error: source tag $ref (the cmux-tui pin) does not exist on origin; first-party crates must point at a permanent tag" >&2
    exit 1
  fi
  tui_src="$CACHE/cmux-src-$pin"
  # bin/cmux links the cmux VM CLI crates (workers/cmux-vm/cli) by path, from
  # the pins that have them on; an older pin has none, so they are archived
  # only when the pin has them. A cache made before they were archived (no
  # .archived-v2 stamp) is made again.
  if [[ ! -f "$tui_src/.archived-v2" ]]; then
    GIT_NO_LAZY_FETCH=1 git -C "$ROOT" cat-file -e "$pin^{commit}" 2>/dev/null || net_retry "fetch the cmux-tui pin $pin" git -C "$ROOT" fetch --no-recurse-submodules --quiet origin "$pin"
    tui_paths=(cmux-tui first-party-apps/cloud/server)
    if git -C "$ROOT" cat-file -e "$pin:workers/cmux-vm/cli" 2>/dev/null; then tui_paths+=(workers/cmux-vm/cli); fi
    rm -rf "$tui_src" "$tui_src.partial" && mkdir -p "$tui_src.partial"
    git -C "$ROOT" archive "$pin" "${tui_paths[@]}" | tar -x -C "$tui_src.partial"
    touch "$tui_src.partial/.archived-v2"
    mv "$tui_src.partial" "$tui_src"
  fi
  tui_label="at the cmux-tui pin ${pin:0:11}"
else
  ref="$(git -C "$ROOT" rev-parse HEAD)"
  tui_src="$ROOT"
  tui_label="at ${ref:0:11}"
fi

# The agent screen-detection plugin is its own Cargo workspace inside cmux-tui.
asd_rel=cmux-tui/bindings/examples/rust-agent-screen-detection
asd_src="$tui_src/$asd_rel"


# The remote browser host is a prebuilt, pinned binary (ensure-remote-browser-host.sh),
# not a build of this tree: its notices come from the crate at the pin's
# source_commit, checked against the pin's crate_tree.
rbh_pin="$ROOT/scripts/cmux-next/remote-browser-host.pin.json"
read -r rbh_rev rbh_tree < <(python3 -c 'import json, sys
pin = json.load(open(sys.argv[1]))
print(pin["source_commit"], pin["crate_tree"])' "$rbh_pin")
[[ "$rbh_rev" =~ ^[0-9a-f]{40}$ && "$rbh_tree" =~ ^[0-9a-f]{40}$ ]] || { echo "error: no source_commit and crate_tree in $rbh_pin" >&2; exit 1; }
rbh_crate=cmux-tui/crates/cmux-remote-browser-host
# source_commit need not be on a branch, so a permanent tag holds it (publish-remote-browser-host.sh
# pushes it), as cmux-tui-src-<pin> does for the cmux-tui pin; the first-party links name the tag.
rbh_ref="cmux-rbh-src-${rbh_rev:0:11}"
rbh_src="$CACHE/cmux-rbh-src-$rbh_rev"
# A kept extract is used only when its files still hash to the trees its commit had (written beside it as
# $rbh_src.trees when it was extracted) and the crate's tree is the pin's crate_tree; otherwise it is read again.
if [[ -d "$rbh_src" ]]; then
  if [[ -s "$rbh_src.trees" ]] && grep -qxF "$rbh_crate $rbh_tree" "$rbh_src.trees" &&
     [[ "$(rbh_tree_ids "$rbh_src" "${RBH_CACHE_PATHS[@]}" "$rbh_crate")" == "$(cat "$rbh_src.trees")" ]]; then
    echo "remote browser host source $rbh_rev: kept copy verified against its key"
  else
    echo "warn: remote browser host source $rbh_rev: the kept copy does not match its key; reading it again" >&2
    rm -rf "$rbh_src" "$rbh_src.trees"
  fi
fi
tag_status=0; origin_tag "$ROOT" "$rbh_ref" "$rbh_rev" "$CACHE/origin-tags" || tag_status=$?
# origin did not answer (2) and this host has never verified the tag (run 47442234064: the runner's proxy to github.com
# died here). The check is skipped only when the source itself needs no network: it is in this cache or in the
# optional source cache (lib/rbh-source.sh, CMUX_SOURCE_CACHE_URL). An answer without the tag (1) still fails.
if ((tag_status == 2)) && { [[ -d "$rbh_src" ]] || rbh_cache_has "$rbh_rev"; }; then
  echo "warn: origin did not answer for tag $rbh_ref; its source is pinned by hash and read without the network, so the tag check is skipped this run" >&2
  tag_status=0
fi
((tag_status != 2)) || exit 1
if ((tag_status == 1)); then
  echo "error: source tag $rbh_ref (the remote browser host pin's source_commit) is not on origin at $rbh_rev; push it: git push origin $rbh_rev:refs/tags/$rbh_ref" >&2
  exit 1
fi
if [[ ! -d "$rbh_src" ]]; then
  rm -rf "$rbh_src.partial" && mkdir -p "$rbh_src.partial"
  rbh_fetch_source "$ROOT" "$rbh_src.git" "$rbh_rev" "${CMUX_NOTICES_RBH_REMOTE:-https://github.com/manaflow-ai/cmux.git}"
  [[ "$(git -C "$rbh_src.git" rev-parse FETCH_HEAD)" == "$rbh_rev" ]] || { echo "error: fetched commit is not $rbh_rev" >&2; exit 1; }
  [[ "$(git -C "$rbh_src.git" rev-parse "FETCH_HEAD:$rbh_crate")" == "$rbh_tree" ]] ||
    { echo "error: $rbh_crate at $rbh_rev is not the pin's crate_tree $rbh_tree" >&2; exit 1; }
  rbh_extract "$rbh_src.git" "$rbh_src.partial"
  rbh_commit_ids "$rbh_src.git" "${RBH_CACHE_PATHS[@]}" "$rbh_crate" >"$rbh_src.trees"
  rm -rf "$rbh_src.git"
  mv "$rbh_src.partial" "$rbh_src"
fi

# The local-lock sections (diff sidecar, Home Chief brain host, iPhone connection host) build from
# this repository's own Cargo.lock files, not from the cmux-tui pin. Tree mode reads this tree. Pin
# mode reads the tree of the local-src pin's commit (a feat-cmux-next commit), so the committed file
# describes one commit; a permanent tag holds it, as cmux-tui-src-<pin> does for the cmux-tui pin,
# and the first-party links name the tag. The archive holds all of cmux-tui, so its workspace scan
# and cargo tree answer what this tree's would at that commit. Bump: set commit=, push the tag,
# regenerate (header).
if [[ "$TUI_SOURCE" == pin ]]; then
  local_pin="$ROOT/scripts/cmux-next/notices/local-src.pin"
  local_rev="$(sed -n 's/^commit=//p' "$local_pin")"
  [[ "$local_rev" =~ ^[0-9a-f]{40}$ ]] || { echo "error: no commit= line in scripts/cmux-next/notices/local-src.pin" >&2; exit 1; }
  local_ref="cmux-notices-src-${local_rev:0:11}"
  tag_status=0; origin_tag "$ROOT" "$local_ref" "$local_rev" "$CACHE/origin-tags" || tag_status=$?
  ((tag_status != 2)) || exit 1
  if ((tag_status == 1)); then
    echo "error: source tag $local_ref (the local-src pin) is not on origin at $local_rev; push it: git push origin $local_rev:refs/tags/$local_ref" >&2
    exit 1
  fi
  local_src="$CACHE/cmux-notices-src-$local_rev"
  if [[ ! -f "$local_src/.archived-v1" ]]; then
    GIT_NO_LAZY_FETCH=1 git -C "$ROOT" cat-file -e "$local_rev^{commit}" 2>/dev/null || net_retry "fetch the local-src pin $local_rev" git -C "$ROOT" fetch --no-recurse-submodules --quiet origin "$local_rev"
    rm -rf "$local_src" "$local_src.partial" && mkdir -p "$local_src.partial"
    git -C "$ROOT" archive "$local_rev" Native/DiffSidecar Native/OptChat cmux-next-ios/rust cmux-tui | tar -x -C "$local_src.partial"
    touch "$local_src.partial/.archived-v1"
    mv "$local_src.partial" "$local_src"
  fi
  local_label=" at ${local_rev:0:11} (local-src pin)"
else
  local_src="$ROOT" local_ref="$ref" local_label=""
fi

if [[ "$WRITE_TREES" == 1 ]]; then
  mkdir -p "$TREES"
  # Resolve each workspace's rust-toolchain.toml before the parallel tree calls.
  # On a cold runner, rustup otherwise races to rename the same cargo/clippy
  # .partial downloads (stable release 49545097489). Keep the actual trees parallel.
  for dir in "$tui_src/cmux-tui" "$asd_src" "$tui_src/first-party-apps/cloud/server" \
             "$local_src/Native/DiffSidecar" "$local_src/Native/OptChat/optchat-chief" \
             "$local_src/cmux-next-ios/rust" "$rbh_src/$rbh_crate"; do
    (cd "$dir" && cargo --version >/dev/null)
  done
  cargo_tree() { # <section> <dir> <package>...
    local id="$1" dir="$2"
    shift 2
    local packages=()
    for p in "$@"; do packages+=(-p "$p"); done
    (cd "$dir" && cargo tree --locked -e normal,no-proc-macro \
      --target aarch64-apple-darwin --target x86_64-apple-darwin \
      --prefix none -f '{p}' "${packages[@]}") > "$TREES/$id.txt"
    echo "cargo tree $id: $(sort -u "$TREES/$id.txt" | wc -l | tr -d ' ') lines"
  }
  tree_pids=()
  cargo_tree rust-cmux-cli "$tui_src/cmux-tui" cmux-tui acpmux & tree_pids+=($!)
  cargo_tree rust-cmux-app-host "$tui_src/cmux-tui" cmux-app-host & tree_pids+=($!)
  cargo_tree rust-cmux-browser-host "$tui_src/cmux-tui" cmux-browser-host & tree_pids+=($!)
  cargo_tree rust-cmux-agent-screen-detection "$asd_src" cmux-agent-screen-detection & tree_pids+=($!)
  cargo_tree rust-cmux-cloud "$tui_src/first-party-apps/cloud/server" cmux-cloud & tree_pids+=($!)
  cargo_tree rust-cmux-diff-sidecar "$local_src/Native/DiffSidecar" cmux-diff-sidecar & tree_pids+=($!)
  cargo_tree rust-optchat-chief "$local_src/Native/OptChat/optchat-chief" optchat-chief & tree_pids+=($!)
  cargo_tree rust-mobile-host "$local_src/cmux-next-ios/rust" cmux-mobile-host & tree_pids+=($!)
  cargo_tree rust-cmux-remote-browser-host "$rbh_src/$rbh_crate" cmux-remote-browser-host & tree_pids+=($!)
  tree_fail=0
  for pid in "${tree_pids[@]}"; do
    wait "$pid" || tree_fail=1
  done
  (( tree_fail == 0 )) || exit 1
fi

python3 "$NOTICES/fetch_crates.py" --cache "$CACHE" \
  --lock "$tui_src/cmux-tui/Cargo.lock" \
  --lock "$tui_src/first-party-apps/cloud/server/Cargo.lock" \
  --lock "$asd_src/Cargo.lock" \
  --lock "$local_src/Native/DiffSidecar/Cargo.lock" \
  --lock "$local_src/Native/OptChat/optchat-chief/Cargo.lock" \
  --lock "$local_src/cmux-next-ios/rust/Cargo.lock" \
  --lock "$rbh_src/$rbh_crate/Cargo.lock"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

section() {
  local id="$1" title="$2" tree_arg=()
  shift 2
  if [[ -n "$TREES" && -f "$TREES/$id.txt" ]]; then tree_arg=(--cargo-tree "$TREES/$id.txt"); fi
  CARGO_HOME="$CACHE" python3 "$NOTICES/rust_notices.py" \
    --reviewed "$NOTICES/reviewed.json" \
    --first-party-license "$ROOT/cmux-tui/dist/npm/cmux/LICENSE" \
    --source-tag "$ref" \
    --target aarch64-apple-darwin --target x86_64-apple-darwin \
    --format markdown --section-id "$id" --title "$title" \
    ${tree_arg[@]+"${tree_arg[@]}"} --out "$work/$id.md" "$@"
}

vm_cli_args=()
if [[ -d "$tui_src/workers/cmux-vm/cli" ]]; then
  vm_cli_args=(--workspace "$tui_src/workers/cmux-vm/cli" --first-party 'workers/cmux-vm/cli/crates/*')
fi
section_pids=()
section rust-cmux-cli "Rust crates: cmux CLI and daemon (bin/cmux)" \
  --lock "$tui_src/cmux-tui/Cargo.lock" --lock-label "cmux-tui/Cargo.lock $tui_label" \
  --root cmux-tui --root acpmux --workspace "$tui_src/cmux-tui" --repo-root "$tui_src" \
  --first-party 'cmux-tui/crates/*' --first-party 'cmux-tui/bindings/*' --first-party 'cmux-tui/bindings/examples/*' \
  --first-party 'first-party-apps/cloud/server' ${vm_cli_args[@]+"${vm_cli_args[@]}"} & section_pids+=($!)
section rust-cmux-app-host "Rust crates: app host (bin/cmux-app-host)" \
  --lock "$tui_src/cmux-tui/Cargo.lock" --lock-label "cmux-tui/Cargo.lock $tui_label" \
  --root cmux-app-host --workspace "$tui_src/cmux-tui" --repo-root "$tui_src" \
  --first-party 'cmux-tui/crates/*' --first-party 'cmux-tui/bindings/*' & section_pids+=($!)
section rust-cmux-browser-host "Rust crates: browser host (bin/cmux-browser-host)" \
  --lock "$tui_src/cmux-tui/Cargo.lock" --lock-label "cmux-tui/Cargo.lock $tui_label" \
  --root cmux-browser-host --workspace "$tui_src/cmux-tui" --repo-root "$tui_src" \
  --first-party 'cmux-tui/crates/*' --first-party 'cmux-tui/bindings/*' & section_pids+=($!)
section rust-cmux-agent-screen-detection "Rust crates: agent screen-detection plugin (bin/cmux-agent-screen-detection)" \
  --lock "$asd_src/Cargo.lock" --lock-label "$asd_rel/Cargo.lock $tui_label" \
  --root cmux-agent-screen-detection --workspace "$asd_src" --repo-root "$tui_src" \
  --first-party 'cmux-tui/bindings/*' --first-party 'cmux-tui/bindings/examples/*' & section_pids+=($!)
section rust-cmux-cloud "Rust crates: Cloud app server (bin/cmux-cloud)" \
  --lock "$tui_src/first-party-apps/cloud/server/Cargo.lock" --lock-label "first-party-apps/cloud/server/Cargo.lock $tui_label" \
  --root cmux-cloud --workspace "$tui_src/first-party-apps/cloud/server" --workspace "$tui_src/cmux-tui" --repo-root "$tui_src" \
  --first-party 'first-party-apps/cloud/server' --first-party 'cmux-tui/crates/*' --first-party 'cmux-tui/bindings/*' & section_pids+=($!)
section rust-cmux-diff-sidecar "Rust crates: diff viewer sidecar (bin/cmux-diff-sidecar)" \
  --lock "$local_src/Native/DiffSidecar/Cargo.lock" --lock-label "Native/DiffSidecar/Cargo.lock$local_label" \
  --root cmux-diff-sidecar --workspace "$local_src/Native/DiffSidecar" --repo-root "$local_src" \
  --first-party 'Native/DiffSidecar' --first-party 'cmux-tui/crates/*' --first-party 'cmux-tui/bindings/*' \
  --source-tag "$local_ref" & section_pids+=($!)
section rust-optchat-chief "Rust crates: Home Chief brain host (bin/optchat-chief, cmux-next nightly)" \
  --lock "$local_src/Native/OptChat/optchat-chief/Cargo.lock" --lock-label "Native/OptChat/optchat-chief/Cargo.lock$local_label" \
  --root optchat-chief --workspace "$local_src/Native/OptChat/optchat-chief" --workspace "$local_src/Native/OptChat/optchat-core" --workspace "$local_src/Native/OptChat/optchat-host" --workspace "$local_src/cmux-tui" --repo-root "$local_src" \
  --first-party 'Native/OptChat/*' --first-party 'cmux-tui/crates/*' --first-party 'cmux-tui/bindings/*' \
  --source-tag "$local_ref" & section_pids+=($!)
section rust-mobile-host "Rust crates: iPhone connection host (bin/cmux-mobile-host)" \
  --lock "$local_src/cmux-next-ios/rust/Cargo.lock" --lock-label "cmux-next-ios/rust/Cargo.lock$local_label" \
  --root cmux-mobile-host --workspace "$local_src/cmux-next-ios/rust" --workspace "$local_src/cmux-tui" --repo-root "$local_src" \
  --first-party 'cmux-next-ios/rust/crates/*' --first-party 'cmux-tui/crates/*' --first-party 'cmux-tui/bindings/*' \
  --source-tag "$local_ref" & section_pids+=($!)
section rust-cmux-remote-browser-host "Rust crates: remote browser host (Helpers/cmux-remote-browser-host.app)" \
  --lock "$rbh_src/$rbh_crate/Cargo.lock" --lock-label "$rbh_crate/Cargo.lock at ${rbh_rev:0:11} (the pinned binary's source)" \
  --root cmux-remote-browser-host --workspace "$rbh_src/$rbh_crate" --repo-root "$rbh_src" \
  --first-party 'cmux-tui/crates/*' --source-tag "$rbh_ref" & section_pids+=($!)
python3 "$ROOT/scripts/cmux-next/notices/ghostty_themes_notice.py" --root "$ROOT" --out "$work/ghostty-themes.md" & section_pids+=($!)
section_fail=0
for pid in "${section_pids[@]}"; do
  wait "$pid" || section_fail=1
done
(( section_fail == 0 )) || exit 1
# CMUX_NOTICES_OUT (tree mode only): write the notices there instead of the checkout's file. nightly-next-one generates
# them in the background while the Release build copies the committed file (app-third-party-notices.sh generate).
OUT_FILE="$ROOT/THIRD_PARTY_LICENSES.md"
if [[ "$TUI_SOURCE" == tree && -n "${CMUX_NOTICES_OUT:-}" ]]; then OUT_FILE="$CMUX_NOTICES_OUT"; fi
compose=(python3 "$ROOT/scripts/cmux-next/notices/compose_notices.py"
  --hand-written "$ROOT/scripts/cmux-next/notices/hand-written.md"
  --section "$work/ghostty-themes.md"
  --section "$work/rust-cmux-cli.md" --section "$work/rust-cmux-app-host.md"
  --section "$work/rust-cmux-browser-host.md"
  --section "$work/rust-cmux-agent-screen-detection.md"
  --section "$work/rust-cmux-cloud.md" --section "$work/rust-cmux-diff-sidecar.md"
  --section "$work/rust-optchat-chief.md"
  --section "$work/rust-mobile-host.md"
  --section "$work/rust-cmux-remote-browser-host.md"
  --out "$OUT_FILE")
review=(python3 "$NOTICES/review_list.py" --cache "$CACHE"
  --lock "$tui_src/cmux-tui/Cargo.lock" --lock "$tui_src/first-party-apps/cloud/server/Cargo.lock" --lock "$asd_src/Cargo.lock"
  --lock "$local_src/Native/DiffSidecar/Cargo.lock" --lock "$local_src/Native/OptChat/optchat-chief/Cargo.lock"
  --lock "$local_src/cmux-next-ios/rust/Cargo.lock" --lock "$rbh_src/$rbh_crate/Cargo.lock")
if [[ "$TUI_SOURCE" == tree ]]; then
  "${compose[@]}"
  echo "wrote $OUT_FILE for this tree (${ref:0:11}; $(wc -c < "$OUT_FILE" | tr -d ' ') bytes)"
elif [[ "$CHECK" == 1 ]]; then
  "${review[@]}" --check
  "${compose[@]}" --check
  echo "THIRD_PARTY_LICENSES.md is current"
else
  "${review[@]}"
  "${compose[@]}"
  echo "wrote THIRD_PARTY_LICENSES.md ($(wc -c < "$ROOT/THIRD_PARTY_LICENSES.md" | tr -d ' ') bytes)"
fi
