#!/usr/bin/env bash
# Builds this checkout's cmux-tui client set on a build host whose tree is not
# published: cmux-tui and the companions the bundle scripts install beside it
# (cmux-tui-host, the Cloud app server as cmux-cloud-plugin, cmux-holder,
# cmux-agent-screen-detection, cmux-launch-preread).
# reload.sh uses it for an
# nx-remote build (NX_JOB_ID) or a cmux-ci fleet step (CMUX_CI_PHASE_FILE: the
# scripts/measure/ benches) when pin-cmux-tui.sh probe does not report the
# tree ready, and hands the result to the bundle as CMUX_TUI_CLIENT_LOCAL, so
# the build neither stops nor waits for a cmux-tui-artifacts run (a newer push
# to the branch replaces a pending run, so a busy branch's older trees are
# never published; cx-t3e5). The fleet recipe builds the same set
# (build-fleet/recipes/cmux-tui-client.sh in cmuxterm-hq).
#
#   build-cmux-tui-client.sh [--print-path] [--check-build-allowed]
#
# Output: cmux-tui/target/client-local/<tree key>/ (reused while the tree key
# and the build commit's tree key match). Cargo builds in the persistent
# cmux-tui/target/client-app (CMUX_TUI_CLIENT_TARGET_DIR), so the next commit
# compiles incrementally. A developer Mac never runs Cargo (same rule as
# build-acpmux.sh).
#
# A fleet host builds each tree once: a clean checkout's finished set is also
# kept by tree key in the host's shared cache (CMUX_TUI_CLIENT_SET_CACHE,
# default $CI_SHARED_CACHE_DIR/cmux-tui-client-sets), and the next step
# checkout of the same tree on that host copies it instead of linking the set
# again (Leo-ask ask-e679016ea2). It is looked up under the build lock, so a
# step that waited on another step's build of the same tree reuses it. The
# host keeps the newest CMUX_TUI_CLIENT_SET_KEEP sets (default 4); an empty
# CMUX_TUI_CLIENT_SET_CACHE turns this off. Nothing is
# uploaded: tree/<key> in R2 stays cmux-tui-artifacts' attested publication.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
pin="$repo_root/scripts/cmux-next/pin-cmux-tui.sh"

# CMUX_CI_PHASE_FILE: a cmux-ci fleet job or step (the worker sets it for both), such as a
# scripts/measure/ bench that runs reload.sh.
build_allowed() { [[ -n "${CI:-}${GITHUB_ACTIONS:-}${CMUX_FLEET_BUILD_TAG:-}${NX_JOB_ID:-}${CMUX_CI_PHASE_FILE:-}" ]]; }

print_path=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --print-path) print_path=1; shift ;;
    --check-build-allowed) build_allowed; exit $? ;;
    -h|--help) sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "error: unknown argument: $1" >&2; exit 2 ;;
  esac
done

say() { if [[ "$print_path" -eq 1 ]]; then echo "$@" >&2; else echo "$@"; fi; }

key="$("$pin" key)"
[[ "$key" =~ ^[0-9a-f]{40,64}$ ]] || { echo "error: no cmux-tui tree key for this checkout" >&2; exit 1; }
out="$repo_root/cmux-tui/target/client-local/$key"
# Uncommitted edits (an nx-remote warm tree syncs them) are not in the key:
# such a tree always rebuilds, incrementally.
dirty="$(git -C "$repo_root" status --porcelain --untracked-files=normal -- cmux-tui first-party-apps/cloud/server ghostty-next 2>/dev/null | grep -v ' cmux-tui/target/' || true)"
if [[ -z "$dirty" ]] && "$pin" local-build "$out/cmux-tui" >/dev/null 2>&1; then
  say "cmux-tui client set for tree $key already built: $out"
  [[ "$print_path" -eq 0 ]] || printf '%s\n' "$out/cmux-tui"
  exit 0
fi
build_allowed || {
  echo "error: cmux-tui tree $key is not built here, and this machine never runs Cargo; build through nx-remote or the fleet" >&2
  exit 1
}
command -v cargo >/dev/null 2>&1 || { echo "error: cargo is required to build cmux-tui" >&2; exit 1; }

commit="$(git -C "$repo_root" rev-parse HEAD)"
vt_source=ghostty
git -C "$repo_root" rev-parse --verify -q HEAD:ghostty-next >/dev/null && vt_source=ghostty-next
ghostty_commit="$(git -C "$repo_root/$vt_source" rev-parse HEAD 2>/dev/null || true)"
# A fleet step's checkout is fresh: Cargo's target goes in the host's shared cache, so the
# next step on this host compiles incrementally.
default_target="$repo_root/cmux-tui/target/client-app"
[[ -z "${CI_SHARED_CACHE_DIR:-}" ]] || default_target="$CI_SHARED_CACHE_DIR/cmux-tui-client-target"
target_dir="${CMUX_TUI_CLIENT_TARGET_DIR:-$default_target}"
# A fresh checkout (a fleet step) has no cmux-tui/target yet when Cargo builds elsewhere.
mkdir -p "$target_dir" "$repo_root/cmux-tui/target"
stage="$(mktemp -d "$repo_root/cmux-tui/target/.client-local.XXXXXX")"
trap 'rm -rf "$stage"' EXIT

# One target folder serves every checkout on a fleet host (warm slots and step
# checkouts at different paths), and Cargo calls a workspace crate fresh when
# its sources are older than the last build of the same (path-independent)
# fingerprint. A tree checked out before another tree's build would get that
# tree's artifacts, build scripts included: step 76c434d3 (cmux25, ref 744a93ed)
# ran a cmux-wallpaper build script compiled for a deleted step checkout and
# failed with "wallpapers/scene-engine/engine.wgsl: missing". So when the
# target last built another checkout, this tree's Rust sources are touched:
# Cargo rebuilds its own crates (what a new checkout path costs anyway) and
# keeps the registry crates. A lock keeps two checkouts from interleaving.
# The roots are the Rust sources this script builds: cmux-tui, the cmux-cloud
# workspace, and the path dependencies they reach outside it.
rust_roots=(cmux-tui first-party-apps/cloud/server workers/cmux-vm/cli)
exec 9>>"$target_dir/.cmux-build-lock"
python3 -c 'import fcntl; fcntl.flock(9, fcntl.LOCK_EX)' \
  || { echo "error: could not lock $target_dir" >&2; exit 1; }
# The host-shared set of this tree (a clean checkout only: the key does not
# cover uncommitted edits). Its binary must report a commit of this tree.
set_cache="${CMUX_TUI_CLIENT_SET_CACHE-${CI_SHARED_CACHE_DIR:+$CI_SHARED_CACHE_DIR/cmux-tui-client-sets}}"
shared_set=""
[[ -n "$dirty" || -z "$set_cache" ]] || shared_set="$set_cache/$key"
if [[ -n "$shared_set" ]] && "$pin" local-build "$shared_set/cmux-tui" >/dev/null 2>&1; then
  cp -Rp "$shared_set/." "$stage/"
  touch "$shared_set"
  rm -rf "$out"
  mkdir -p "$(dirname "$out")"
  mv "$stage" "$out"
  trap - EXIT
  say "cmux-tui client set for tree $key reused from this host's shared cache: $shared_set"
  [[ "$print_path" -eq 0 ]] || printf '%s\n' "$out/cmux-tui"
  exit 0
fi

root_mark="$target_dir/.cmux-last-root"
if [[ "$(cat "$root_mark" 2>/dev/null || true)" != "$repo_root" ]]; then
  # No mark but a used target: a build before this rule, from any checkout.
  if [[ -f "$root_mark" || -d "$target_dir/release" ]]; then
    say "==> $target_dir last built $(cat "$root_mark" 2>/dev/null || echo 'an unmarked checkout'): rebuilding this checkout's crates"
    (cd "$repo_root" && git ls-files -z -- "${rust_roots[@]}" | xargs -0 -r touch -c --)
  fi
  printf '%s\n' "$repo_root" > "$root_mark"
fi

# shellcheck source=scripts/lib/cargo-heal.sh
source "$repo_root/scripts/lib/cargo-heal.sh"
say "==> building cmux-tui for tree $key ($commit)"
# CARGO_PROFILE_RELEASE_CODEGEN_UNITS (the pool's fast dev builds) does not reach the crates
# cmux-tui/Cargo.toml holds at one unit by package (acpmux, cmux-tui-core, cmux-tui): cargo reads no
# environment variable for a [profile.release.package.NAME] entry. `--config` arguments do
# (cmuxterm-hq docs/handbook/release-build-is-one-thread.md).
giant_units_config=()
if [[ -n "${CARGO_PROFILE_RELEASE_CODEGEN_UNITS:-}" ]]; then
  for giant in acpmux cmux-tui-core cmux-tui; do
    giant_units_config+=(--config "profile.release.package.$giant.codegen-units=$CARGO_PROFILE_RELEASE_CODEGEN_UNITS")
  done
fi
# A kept target that lost a build script's output fails every later build the
# same way; its release tree is wiped and built once more (scripts/lib/cargo-heal.sh).
(cd "$repo_root/cmux-tui" && cargo_build_healing "$target_dir" "$target_dir/release" -- \
  env CMUX_TUI_BUILD_COMMIT="$commit" CMUX_TUI_GHOSTTY_COMMIT="$ghostty_commit" \
  CARGO_TARGET_DIR="$target_dir" cargo build -p cmux-tui --bin cmux-tui --bin cmux-tui-host --release --locked \
  ${giant_units_config[@]+"${giant_units_config[@]}"} >&2)
install -m 755 "$target_dir/release/cmux-tui" "$stage/cmux-tui"
# The slim terminal host of the same build (one cargo invocation, one identity).
install -m 755 "$target_dir/release/cmux-tui-host" "$stage/cmux-tui-host"

# The companions this source bundles beside cmux-tui: the ones its bundle
# scripts name (the fleet recipe decides the same way).
# The terminal holder and the login-time pre-read build on their own (std and
# libc only): with cmux-tui their libc features would unify with the daemon's.
# The app host and the browser host are not built here: cmux-tui runs both by
# argv[0], and the bundle scripts link them to it (link-folded-hosts.sh).
for name in cmux-cloud cmux-holder cmux-agent-screen-detection cmux-launch-preread; do
  named=0
  for script in scripts/cmux-next/bundle-cmux-tui.sh scripts/install-cmux-tui-client.sh; do
    if [[ -f "$repo_root/$script" ]] && grep -q -- "$name" "$repo_root/$script"; then named=1; fi
  done
  [[ "$named" -eq 1 ]] || continue
  case "$name" in
    cmux-cloud) dir="first-party-apps/cloud/server" ;;
    # Its own Cargo workspace and Cargo.lock, inside the cmux-tui tree.
    cmux-agent-screen-detection) dir="cmux-tui/bindings/examples/rust-agent-screen-detection" ;;
    *) dir="cmux-tui/crates/$name" ;;
  esac
  # The pre-read reader lands in its own cmux-tui change: a tree without it bundles none.
  [[ "$name" == cmux-launch-preread && ! -f "$repo_root/$dir/Cargo.toml" ]] && continue
  [[ -f "$repo_root/$dir/Cargo.toml" ]] || { echo "error: this source bundles $name but has no $dir/Cargo.toml" >&2; exit 1; }
  say "==> building $name beside cmux-tui"
  if [[ "$name" == cmux-cloud || "$name" == cmux-agent-screen-detection ]]; then
    (cd "$repo_root/$dir" && cargo_build_healing "$target_dir" "$target_dir/release" -- \
      env CARGO_TARGET_DIR="$target_dir" cargo build --bin "$name" --release --locked >&2)
  else
    (cd "$repo_root/cmux-tui" && cargo_build_healing "$target_dir" "$target_dir/release" -- \
      env CMUX_TUI_BUILD_COMMIT="$commit" CARGO_TARGET_DIR="$target_dir" \
      cargo build -p "$name" --bin "$name" --release --locked >&2)
  fi
  # The Cloud server's Cargo binary is cmux-cloud; the bundle names it cmux-cloud-plugin
  # (cmux-cloud is the cmux Cloud CLI people type, CMUX-938).
  staged="$name"
  [[ "$name" == cmux-cloud ]] && staged=cmux-cloud-plugin
  install -m 755 "$target_dir/release/$name" "$stage/$staged"
done

if [[ -n "$shared_set" ]]; then
  # Copied whole, then renamed into place: a reader never sees half a set.
  # A full disk or a race costs only the reuse, never this build.
  if mkdir -p "$set_cache" && shared_tmp="$(mktemp -d "$set_cache/.set.XXXXXX")" &&
     cp -Rp "$stage/." "$shared_tmp/"; then
    rm -rf "$shared_set" && mv "$shared_tmp" "$shared_set" || rm -rf "$shared_tmp"
    # The newest sets stay; older trees are rebuilt from Cargo's target if asked again.
    keep="${CMUX_TUI_CLIENT_SET_KEEP:-4}"
    ls -1td "$set_cache"/*/ 2>/dev/null | tail -n "+$((keep + 1))" | while IFS= read -r old; do rm -rf "$old"; done || true
  else
    echo "warning: could not keep the cmux-tui client set in $set_cache; the next checkout of tree $key builds it again" >&2
    [[ -z "${shared_tmp:-}" ]] || rm -rf "$shared_tmp"
  fi
fi
rm -rf "$out"
mkdir -p "$(dirname "$out")"
mv "$stage" "$out"
trap - EXIT
say "built the cmux-tui client set for tree $key: $out"
[[ "$print_path" -eq 0 ]] || printf '%s\n' "$out/cmux-tui"
