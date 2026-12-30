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
#   build-cmux-tui-client.sh [--print-path] [--arch native|arm64|x86_64|universal] [--check-build-allowed]
#
# Output: cmux-tui/target/client-local/<tree key>/<profile key>/ (reused when
# the source tree and explicit compiler-profile environment match). Cargo builds in the persistent
# cmux-tui/target/client-app (CMUX_TUI_CLIENT_TARGET_DIR), so the next commit
# compiles incrementally. A developer Mac never runs Cargo (same rule as
# build-acpmux.sh).
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
pin="$repo_root/scripts/cmux-next/pin-cmux-tui.sh"

# CMUX_CI_PHASE_FILE: a cmux-ci fleet job or step (the worker sets it for both), such as a
# scripts/measure/ bench that runs reload.sh.
# A machine that carries the no-local-builds marker (an interactive Mac) takes no fleet-tag build: only CI there.
no_local_builds() { [[ -e "${CMUX_NO_LOCAL_BUILDS_FILE:-$HOME/.config/cmux/no-local-builds}" ]]; }
build_allowed() { [[ -n "${CI:-}${GITHUB_ACTIONS:-}${NX_JOB_ID:-}${CMUX_CI_PHASE_FILE:-}" ]] || { [[ -n "${CMUX_FLEET_BUILD_TAG:-}" ]] && ! no_local_builds; }; }

print_path=0
arch=native
while [[ $# -gt 0 ]]; do
  case "$1" in
    --print-path) print_path=1; shift ;;
    --arch)
      [[ $# -ge 2 ]] || { echo "error: --arch requires a value (native, arm64, x86_64, universal)" >&2; exit 2; }
      arch="$2"; shift 2 ;;
    --arch=*) arch="${1#--arch=}"; shift ;;
    --check-build-allowed) build_allowed; exit $? ;;
    -h|--help) sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "error: unknown argument: $1" >&2; exit 2 ;;
  esac
done
case "$arch" in
  native|arm64|x86_64|universal) ;;
  *) echo "error: unsupported --arch '$arch' (expected native, arm64, x86_64, or universal)" >&2; exit 2 ;;
esac

say() { if [[ "$print_path" -eq 1 ]]; then echo "$@" >&2; else echo "$@"; fi; }

key="$("$pin" key)"
[[ "$key" =~ ^[0-9a-f]{40,64}$ ]] || { echo "error: no cmux-tui tree key for this checkout" >&2; exit 1; }
# The published tree key identifies source, not environment profile overrides.
# Keep local output variants separate so switching LTO/CGUs/incremental settings
# cannot return a previously built executable before Cargo sees the new settings.
compute_cmux_tui_profile_key() {
  BUILD_ARCH="$1" python3 - <<'PY'
import hashlib, json, os

extra = {
    "CARGO_INCREMENTAL", "RUSTFLAGS", "CARGO_ENCODED_RUSTFLAGS", "CARGO_BUILD_RUSTFLAGS",
    "RUSTUP_TOOLCHAIN", "RUSTC", "CARGO_BUILD_RUSTC", "CARGO_BUILD_TARGET",
    "RUSTC_WRAPPER", "RUSTC_WORKSPACE_WRAPPER", "CARGO_BUILD_RUSTC_WRAPPER",
    "CARGO_BUILD_RUSTC_WORKSPACE_WRAPPER",
}
cache_wrappers = {"kache", "sccache"}


def is_transparent_cache_wrapper(val: str) -> bool:
    base = os.path.basename(val)
    if base in cache_wrappers:
        return True
    if base == "cargo-giant-lock.sh":
        return os.path.basename(os.environ.get("CARGO_GROUPS_INNER_WRAPPER", "")) in cache_wrappers
    return False


inputs = {}
for k, v in os.environ.items():
    if not (k.startswith("CARGO_PROFILE_RELEASE_") or k in extra):
        continue
    # Transparent compiler cache wrappers and Release's default incremental=false/0
    # do not change binary output; excluding them lets kache, sccache, and plain
    # Release lanes share one client-local cache entry.
    if k in ("RUSTC_WRAPPER", "CARGO_BUILD_RUSTC_WRAPPER") and is_transparent_cache_wrapper(v):
        continue
    if k == "CARGO_INCREMENTAL" and v in ("0", "false"):
        continue
    if k == "CARGO_PROFILE_RELEASE_INCREMENTAL" and v in ("0", "false"):
        continue
    inputs[k] = v
payload = {"schema": 2, "overrides": inputs}
arch = os.environ.get("BUILD_ARCH", "native")
if arch != "native":
    payload["arch"] = arch
print(hashlib.sha256(json.dumps(payload, sort_keys=True).encode()).hexdigest())
PY
}
profile_key="$(compute_cmux_tui_profile_key "$arch")"
out="$repo_root/cmux-tui/target/client-local/$key/$profile_key"
# Uncommitted edits (an nx-remote warm tree syncs them) are not in the key:
# such a tree always rebuilds, incrementally, and never replaces the clean set.
dirty="$(git -C "$repo_root" status --porcelain --untracked-files=normal -- cmux-tui first-party-apps/cloud/server workers/cmux-vm/cli ghostty ghostty-next)"
dirty="$(printf '%s\n' "$dirty" | grep -v ' cmux-tui/target/' || true)"
if [[ -n "$dirty" ]]; then
  out="$repo_root/cmux-tui/target/client-local/$key/dirty-$profile_key"
fi
verify_arch_slices() {
  local bin="$1"
  case "$arch" in
    native) return 0 ;;
    arm64) lipo "$bin" -verify_arch arm64 >/dev/null 2>&1 ;;
    x86_64) lipo "$bin" -verify_arch x86_64 >/dev/null 2>&1 ;;
    universal) lipo "$bin" -verify_arch arm64 >/dev/null 2>&1 && lipo "$bin" -verify_arch x86_64 >/dev/null 2>&1 ;;
  esac
}
if [[ -z "$dirty" ]] && "$pin" local-build "$out/cmux-tui" >/dev/null 2>&1 && verify_arch_slices "$out/cmux-tui"; then
  say "cmux-tui client set for tree $key already built: $out"
  [[ "$print_path" -eq 0 ]] || printf '%s\n' "$out/cmux-tui"
  exit 0
fi
prism_hydrate="$repo_root/scripts/dev/prism-hydrate-artifacts.py"
prism_client_key="client-${key}-${profile_key}"
if [[ -z "$dirty" && "${CMUX_TUI_CLIENT_NO_PRISM_CACHE:-0}" != 1 && -f "$prism_hydrate" ]] && command -v python3 >/dev/null 2>&1; then
  if python3 -I "$prism_hydrate" hydrate --artifact cmux-tui --repo "$repo_root" --key "$prism_client_key" --dest "$out" --strict --json >/dev/null 2>&1       && "$pin" local-build "$out/cmux-tui" >/dev/null 2>&1 && verify_arch_slices "$out/cmux-tui"; then
    say "hydrated the cmux-tui client set for tree $key from Prism CAS: $out"
    [[ "$print_path" -eq 0 ]] || printf '%s\n' "$out/cmux-tui"
    exit 0
  fi
fi
build_allowed || {
  echo "error: cmux-tui tree $key is not built here, and this machine never runs Cargo; build through nx-remote or the fleet" >&2
  exit 1
}
command -v cargo >/dev/null 2>&1 || { echo "error: cargo is required to build cmux-tui" >&2; exit 1; }

rust_targets=("")
case "$arch" in
  native) rust_targets=("") ;;
  arm64) rust_targets=("aarch64-apple-darwin") ;;
  x86_64) rust_targets=("x86_64-apple-darwin") ;;
  universal) rust_targets=("aarch64-apple-darwin" "x86_64-apple-darwin") ;;
esac
if [[ "$arch" != native ]]; then
  [[ "$(uname -s)" == Darwin ]] || { echo "error: --arch $arch requires macOS" >&2; exit 1; }
  command -v lipo >/dev/null 2>&1 || { echo "error: lipo is required for --arch $arch" >&2; exit 1; }
  if [[ -f "$repo_root/scripts/lib/rust-targets.sh" ]]; then
    # shellcheck source=scripts/lib/rust-targets.sh
    source "$repo_root/scripts/lib/rust-targets.sh"
    (cd "$repo_root/cmux-tui" && ensure_rust_targets "${rust_targets[@]}") >&2
  fi
fi
if [[ -z "${ZIG:-}" && -n "${CMUX_VT_ZIG:-}" && -x "${CMUX_VT_ZIG:-}" ]]; then
  export ZIG="$CMUX_VT_ZIG"
fi

commit="$(git -C "$repo_root" rev-parse HEAD)"
vt_source=ghostty
git -C "$repo_root" rev-parse --verify -q HEAD:ghostty-next >/dev/null && vt_source=ghostty-next
ghostty_commit="$(git -C "$repo_root/$vt_source" rev-parse HEAD 2>/dev/null || true)"
# A fleet step's checkout is fresh: Cargo's target goes in the host's shared cache, so the
# next step on this host compiles incrementally.
default_target="$repo_root/cmux-tui/target/client-app"
_shared_cache="${CI_SHARED_CACHE_DIR:-${CMUX_CI_CACHE_DIR:-}}"
[[ -z "$_shared_cache" ]] || default_target="${_shared_cache%/}/cmux-tui-client-target"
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
root_mark="$target_dir/.cmux-last-root"
if [[ "$(cat "$root_mark" 2>/dev/null || true)" != "$repo_root" ]]; then
  # No mark but a used target: a build before this rule, from any checkout.
  if [[ -f "$root_mark" || -d "$target_dir/release" || -d "$target_dir/aarch64-apple-darwin/release" || -d "$target_dir/x86_64-apple-darwin/release" || -d "$target_dir/slice-x86_64-apple-darwin" || -d "$target_dir/companions" ]]; then
    say "==> $target_dir last built $(cat "$root_mark" 2>/dev/null || echo 'an unmarked checkout'): rebuilding this checkout's crates"
    (cd "$repo_root" && git ls-files -z -- "${rust_roots[@]}" | xargs -0 -r touch -c --)
  fi
  printf '%s\n' "$repo_root" > "$root_mark"
fi

# shellcheck source=scripts/lib/cargo-heal.sh
source "$repo_root/scripts/lib/cargo-heal.sh"
say "==> building cmux-tui for tree $key ($commit)"
if [[ -f "$repo_root/scripts/cmux-next/lib/rust-cache-env.sh" ]]; then
  # shellcheck source=lib/rust-cache-env.sh
  source "$repo_root/scripts/cmux-next/lib/rust-cache-env.sh"
  cmux_next_rust_cache_env
fi
# CARGO_PROFILE_RELEASE_CODEGEN_UNITS (the pool's fast dev builds) does not reach the crates
# cmux-tui/Cargo.toml holds at one unit by package, plus cmux-tui-lib (the large library): cargo reads no
# environment variable for a [profile.release.package.NAME] entry. `--config` arguments do
# (cmuxterm-hq docs/handbook/release-build-is-one-thread.md).
giant_units_config=()
if [[ -n "${CARGO_PROFILE_RELEASE_CODEGEN_UNITS:-}" ]]; then
  for giant in acpmux cmux-tui-core cmux-tui-lib cmux-tui; do
    giant_units_config+=(--config "profile.release.package.$giant.codegen-units=$CARGO_PROFILE_RELEASE_CODEGEN_UNITS")
  done
fi
ws_target_dir_for() {
  local idx="$1" t="$2"
  if [[ "$idx" -eq 0 ]]; then
    printf '%s' "$target_dir"
  else
    printf '%s/slice-%s' "$target_dir" "$t"
  fi
}
ext_target_dir_for() {
  local name="$1" t="$2"
  if [[ -n "$t" ]]; then
    printf '%s/companions/%s/%s' "$target_dir" "$name" "$t"
  else
    printf '%s/companions/%s' "$target_dir" "$name"
  fi
}
release_dir_under() {
  local base="$1" t="$2"
  if [[ -n "$t" ]]; then printf '%s/%s/release' "$base" "$t"
  else printf '%s/release' "$base"; fi
}
stage_built_binary() {
  local bin="$1" staged="$2" kind="$3" i t base slices=() rel
  if [[ "${#rust_targets[@]}" -eq 1 ]]; then
    t="${rust_targets[0]}"
    if [[ "$kind" == ws ]]; then base="$(ws_target_dir_for 0 "$t")"
    else base="$(ext_target_dir_for "$kind" "$t")"; fi
    rel="$(release_dir_under "$base" "$t")"
    install -m 755 "$rel/$bin" "$stage/$staged"
  else
    for i in "${!rust_targets[@]}"; do
      t="${rust_targets[$i]}"
      if [[ "$kind" == ws ]]; then base="$(ws_target_dir_for "$i" "$t")"
      else base="$(ext_target_dir_for "$kind" "$t")"; fi
      slices+=("$(release_dir_under "$base" "$t")/$bin")
    done
    lipo -create "${slices[@]}" -output "$stage/$staged"
    chmod 755 "$stage/$staged"
  fi
  verify_arch_slices "$stage/$staged" || { echo "error: $stage/$staged does not satisfy --arch $arch" >&2; exit 1; }
}

# The companions this source bundles beside cmux-tui: the ones its bundle
# scripts name (the fleet recipe decides the same way).
# The terminal holder and the login-time pre-read build on their own (std and
# libc only): with cmux-tui their libc features would unify with the daemon's.
# The app host and the browser host are not built here: cmux-tui runs both by
# argv[0], and the bundle scripts link them to it (link-folded-hosts.sh).
enabled_companions=()
ws_companions=()
ext_companions=()
ext_count=0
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
  enabled_companions+=("$name")
  if [[ "$name" == cmux-cloud || "$name" == cmux-agent-screen-detection ]]; then
    ext_companions+=("$name")
    ext_count=$((ext_count + 1))
  else
    ws_companions+=("$name")
  fi
done

# A kept target that lost a build script's output fails every later build the
# same way; its release tree is wiped and built once more (scripts/lib/cargo-heal.sh).
# Run multi-arch slices and separate-workspace companions concurrently in their
# own persistent CARGO_TARGET_DIRs while keeping the primary cmux-tui target_dir
# intact for incremental reuse.
build_ws_lane() {
  local idx="$1" t="$2" ws_tdir rel_dir target_args=() cname
  ws_tdir="$(ws_target_dir_for "$idx" "$t")"
  mkdir -p "$ws_tdir"
  rel_dir="$(release_dir_under "$ws_tdir" "$t")"
  [[ -n "$t" ]] && target_args=(--target "$t")
  [[ -z "$t" ]] || say "==> building cmux-tui ($t)"
  # Give each lane its own Zig local cache so concurrent universal slices never
  # race on ghostty-next/.zig-cache when vt_cache misses (ghostty-vt-sys/build.rs).
  local zig_cache="$ws_tdir/zig-cache"
  (cd "$repo_root/cmux-tui" && cargo_build_healing "$ws_tdir" "$rel_dir" -- \
    env CMUX_TUI_BUILD_COMMIT="$commit" CMUX_TUI_GHOSTTY_COMMIT="$ghostty_commit" \
    CARGO_TARGET_DIR="$ws_tdir" ZIG_LOCAL_CACHE_DIR="$zig_cache" \
    cargo build -p cmux-tui --bin cmux-tui --bin cmux-tui-host --release --locked \
    ${target_args[@]+"${target_args[@]}"} ${giant_units_config[@]+"${giant_units_config[@]}"} >&2)
  for cname in ${ws_companions[@]+"${ws_companions[@]}"}; do
    say "==> building $cname beside cmux-tui${t:+ ($t)}"
    (cd "$repo_root/cmux-tui" && cargo_build_healing "$ws_tdir" "$rel_dir" -- \
      env CMUX_TUI_BUILD_COMMIT="$commit" CARGO_TARGET_DIR="$ws_tdir" \
      ZIG_LOCAL_CACHE_DIR="$zig_cache" \
      cargo build -p "$cname" --bin "$cname" --release --locked \
      ${target_args[@]+"${target_args[@]}"} >&2)
  done
}

build_ext_companion() {
  local cname="$1" t="$2" cdir ext_tdir rel_dir target_args=()
  case "$cname" in
    cmux-cloud) cdir="first-party-apps/cloud/server" ;;
    cmux-agent-screen-detection) cdir="cmux-tui/bindings/examples/rust-agent-screen-detection" ;;
  esac
  ext_tdir="$(ext_target_dir_for "$cname" "$t")"
  mkdir -p "$ext_tdir"
  rel_dir="$(release_dir_under "$ext_tdir" "$t")"
  [[ -n "$t" ]] && target_args=(--target "$t")
  say "==> building $cname beside cmux-tui${t:+ ($t)}"
  (cd "$repo_root/$cdir" && cargo_build_healing "$ext_tdir" "$rel_dir" -- \
    env CARGO_TARGET_DIR="$ext_tdir" cargo build --bin "$cname" --release --locked \
    ${target_args[@]+"${target_args[@]}"} >&2)
}

if [[ "${#rust_targets[@]}" -eq 1 && "$ext_count" -eq 0 ]]; then
  build_ws_lane 0 "${rust_targets[0]}"
else
  build_pids=()
  for i in "${!rust_targets[@]}"; do
    build_ws_lane "$i" "${rust_targets[$i]}" 9>&- &
    build_pids+=("$!")
  done
  for name in ${ext_companions[@]+"${ext_companions[@]}"}; do
    for t in "${rust_targets[@]}"; do
      build_ext_companion "$name" "$t" 9>&- &
      build_pids+=("$!")
    done
  done
  build_status=0
  for pid in "${build_pids[@]}"; do
    wait "$pid" || build_status=1
  done
  (( build_status == 0 )) || exit 1
fi

stage_built_binary cmux-tui cmux-tui ws
# The slim terminal host of the same build (one cargo invocation per target, one identity).
stage_built_binary cmux-tui-host cmux-tui-host ws
for name in ${enabled_companions[@]+"${enabled_companions[@]}"}; do
  # The Cloud server's Cargo binary is cmux-cloud; the bundle names it cmux-cloud-plugin
  # (cmux-cloud is the cmux Cloud CLI people type, CMUX-938).
  staged="$name"
  [[ "$name" == cmux-cloud ]] && staged=cmux-cloud-plugin
  if [[ "$name" == cmux-cloud || "$name" == cmux-agent-screen-detection ]]; then
    stage_built_binary "$name" "$staged" "$name"
  else
    stage_built_binary "$name" "$staged" ws
  fi
done

rm -rf "$out"
mkdir -p "$(dirname "$out")"
mv "$stage" "$out"
trap - EXIT
if [[ -z "$dirty" && "${CMUX_TUI_CLIENT_NO_PRISM_CACHE:-0}" != 1 && -f "$prism_hydrate" ]] && command -v python3 >/dev/null 2>&1; then
  python3 -I "$prism_hydrate" publish --artifact cmux-tui --repo "$repo_root" --key "$prism_client_key" --src "$out" --json >/dev/null 2>&1 || true
fi
say "built the cmux-tui client set for tree $key: $out"
[[ "$print_path" -eq 0 ]] || printf '%s\n' "$out/cmux-tui"
