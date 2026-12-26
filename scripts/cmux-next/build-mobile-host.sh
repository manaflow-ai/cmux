#!/usr/bin/env bash
# Build cmux-mobile-host, the cmux mobile iPhone host (cmux-next-ios/rust/crates/cmux-mobile-host),
# for cmux-next's Settings > Mobile > Allow iPhone Connections. The app runs it as a child
# (CMUX_MOBILE_CONTROL=stdio) from Contents/Resources/bin/cmux-mobile-host.
#
# Same contract as build-acpmux.sh: CI, fleet and nx-remote builds run Cargo on
# a miss; a developer Mac only reuses the cache and never runs Cargo. The cache
# is keyed by the source of cmux-next-ios/rust and the two cmux-tui crates it uses,
# so an app-only commit reuses the last build.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

usage() {
  sed -n '2,9p' "$0" | sed 's/^# //'
  cat <<'USAGE'

Usage: build-mobile-host.sh [--output PATH] [--cached-only] [--print-path] [--check-build-allowed]
  --output PATH  also copy the binary (and PATH.ref) there
Environment:
  CMUX_NEXT_MOBILE_HOST_ARCHS  space/comma-separated arm64 and/or x86_64 (default: ARCHS, else host)
  CMUX_NEXT_MOBILE_HOST_CACHE  cache root (default: cmux-next-ios/rust/target/hosted/cmux-mobile-host)
USAGE
}

# A machine that carries the no-local-builds marker (an interactive Mac) takes no fleet-tag build: only CI there.
no_local_builds() { [[ -e "${CMUX_NO_LOCAL_BUILDS_FILE:-$HOME/.config/cmux/no-local-builds}" ]]; }
build_allowed() { [[ -n "${CI:-}${GITHUB_ACTIONS:-}${NX_JOB_ID:-}" ]] || { [[ -n "${CMUX_FLEET_BUILD_TAG:-}" ]] && ! no_local_builds; }; }
cached_only=0
print_path=0
output=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --output) output="${2:?missing path after --output}"; shift 2 ;;
    --cached-only) cached_only=1; shift ;;
    --print-path) print_path=1; shift ;;
    --check-build-allowed) build_allowed; exit $? ;;
    -h|--help) usage; exit 0 ;;
    *) echo "error: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

rust_root="$repo_root/cmux-next-ios/rust"
[[ -f "$rust_root/crates/cmux-mobile-host/Cargo.toml" ]] || { echo "error: cmux-next-ios/rust/crates/cmux-mobile-host is missing" >&2; exit 1; }

# The source key: the committed trees of every input, plus any uncommitted
# change to them (a --working-tree fleet build), so a stale build is never reused.
# cmux-mobile-host links the remote-desktop crates through cmux-mobile-link;
# include those path trees or an rd-only edit could reuse stale host bytes.
# cmux-wg's smoltcp is the vendored copy ([patch.crates-io]), so its tree is one too.
# hostd's `folders` service embeds acpmux's protected-folder list (include_str!).
inputs=(cmux-next-ios/rust cmux-tui/crates/cmux-wg cmux-tui/crates/cmux-transport
  cmux-tui/crates/cmux-rd-proto cmux-tui/crates/cmux-rd-core
  cmux-tui/crates/cmux-rd-engine cmux-tui/crates/cmux-rd-ffi cmux-tui/Cargo.toml
  cmux-tui/vendor/smoltcp cmux-tui/crates/acpmux/data/protected-folders.json)
# The app's copy is built for size like cmux-tui's: fat LTO, one codegen unit. Only this
# build gets it: the workspace profile stays as it is for the iPhone's xcframework. The
# profile is part of the key, so a host cached before the change is not reused.
# panic=abort drops the landing pads and unwind cleanup code (CMUX-570, cut 3 of
# cmuxterm-hq docs/perf/bundle-size.md). Nothing in the host, cmux-mobile-link or the
# rd crates it links catches a panic (no catch_unwind, JoinError::is_panic or panic
# hook), so a panic in any task now ends the process instead of one task. The app's
# MobileHostSupervisor restarts it after a backoff and the phone redials (LinkMachine,
# about 1.6 s), the same path as a host kill. The iPhone's xcframework (rd-ffi's
# catch_unwind FFI guards) keeps unwinding: it is built by its own scripts.
size_profile=(CARGO_PROFILE_RELEASE_LTO=fat CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1 CARGO_PROFILE_RELEASE_PANIC=abort)
key_material="${size_profile[*]}"$'\n'
# Batch all 10 HEAD:<input> lookups into one git cat-file --batch-check fork
# instead of 10 sequential git rev-parse forks (byte-identical key_material).
idx=0
while IFS= read -r oid_line; do
  input="${inputs[$idx]}"
  idx=$((idx + 1))
  case "$oid_line" in
    *" missing"|*" ambiguous"|"missing"|"") key_material+="missing:$input"$'\n' ;;
    *) key_material+="$oid_line"$'\n' ;;
  esac
done < <(
  printf 'HEAD:%s\n' "${inputs[@]}" | git -C "$repo_root" cat-file --batch-check='%(objectname)' 2>/dev/null ||
  printf 'missing\n%.0s' "${inputs[@]}"
)
# --full-index: git abbreviates object names by the repository's size, so a shallow checkout keyed otherwise.
key_material+="$(git -C "$repo_root" diff --full-index HEAD -- "${inputs[@]}" 2>/dev/null || true)"
key_material+="$(git -C "$repo_root" ls-files --others --exclude-standard -- "${inputs[@]}" 2>/dev/null || true)"
if command -v shasum >/dev/null 2>&1; then sha256() { shasum -a 256; }; else sha256() { sha256sum; }; fi
source_key="$(printf '%s' "$key_material" | sha256 | cut -c1-16)"

normalize_archs() {
  local raw="${CMUX_NEXT_MOBILE_HOST_ARCHS:-${ARCHS:-}}"
  [[ -n "$raw" ]] || raw="$(uname -m)"
  raw="${raw//,/ }"
  local arch normalized=() seen=" "
  for arch in $raw; do
    case "$arch" in
      arm64|aarch64|aarch64-apple-darwin) arch=arm64 ;;
      x86_64|x86_64-apple-darwin|amd64) arch=x86_64 ;;
      *) echo "error: unsupported cmux-mobile-host architecture '$arch'" >&2; exit 2 ;;
    esac
    if [[ "$seen" != *" $arch "* ]]; then normalized+=("$arch"); seen+="$arch "; fi
  done
  printf '%s\n' "${normalized[*]}"
}

archs="$(normalize_archs)"
arch_key="${archs// /-}"
cache_root="${CMUX_NEXT_MOBILE_HOST_CACHE:-$rust_root/target/hosted/cmux-mobile-host}"
cache_dir="$cache_root/$source_key/$arch_key"
cache_bin="$cache_dir/cmux-mobile-host"

copy_output() {
  [[ -n "$output" && "$output" != "$cache_bin" ]] || return 0
  mkdir -p "$(dirname "$output")"
  if ! { [[ -f "$output" && -x "$output" && ! -L "$output" ]] && cmp -s "$cache_bin" "$output"; }; then
    rm -f "$output"
    cp -c "$cache_bin" "$output" 2>/dev/null || cp -f "$cache_bin" "$output"
    chmod 755 "$output"
  fi
  if [[ -f "$cache_bin.ref" ]]; then
    if [[ ! -f "$output.ref" || -L "$output.ref" ]] || ! cmp -s "$cache_bin.ref" "$output.ref"; then
      rm -f "$output.ref"
      cp -f "$cache_bin.ref" "$output.ref"
    fi
  else
    rm -f "$output.ref"
  fi
}

if [[ -x "$cache_bin" ]]; then
  if [[ "$print_path" -eq 1 ]]; then printf '%s\n' "$cache_bin"; else echo "cmux-mobile-host $source_key $arch_key already cached at $cache_bin"; fi
  copy_output
  exit 0
fi
if [[ "$cached_only" -eq 1 ]]; then
  [[ "$print_path" -eq 1 ]] || echo "error: no cached cmux-mobile-host for $source_key $arch_key at $cache_bin" >&2
  exit 1
fi
build_allowed || { echo "error: cmux-mobile-host is not cached; build it on CI, the fleet or nx-remote, or set CMUX_NEXT_MOBILE_HOST_BIN" >&2; exit 1; }
command -v cargo >/dev/null 2>&1 || { echo "error: cargo is required to build cmux-mobile-host" >&2; exit 1; }
command -v rustup >/dev/null 2>&1 || { echo "error: rustup is required to provision cmux-mobile-host targets" >&2; exit 1; }

rust_targets=()
for arch in $archs; do
  rust_targets+=("$([[ "$arch" == arm64 ]] && printf aarch64 || printf x86_64)-apple-darwin")
done
echo "==> ensuring Rust targets ${rust_targets[*]} for the cmux-next-ios toolchain"
# shellcheck source=scripts/lib/rust-targets.sh
source "$repo_root/scripts/lib/rust-targets.sh"
(cd "$rust_root" && ensure_rust_targets "${rust_targets[@]}")

# A persistent target dir in the tree's own (ignored) cmux-next-ios/rust/target, so
# the next build of a warm slot is incremental. Cargo locks it.
build_root="${CMUX_NEXT_MOBILE_HOST_TARGET_DIR:-$rust_root/target/cmux-mobile-host-app}"
mkdir -p "$build_root" "$cache_dir"
build_mobile_target() {
  local target="$1" target_dir="$2"
  echo "==> building cmux-mobile-host ($source_key, $target)"
  if [[ -f "$repo_root/scripts/cmux-next/lib/rust-cache-env.sh" ]]; then
    # shellcheck source=lib/rust-cache-env.sh
    source "$repo_root/scripts/cmux-next/lib/rust-cache-env.sh"
    cmux_next_rust_cache_env
  fi
  mkdir -p "$target_dir"
  (cd "$rust_root" && env "${size_profile[@]}" CARGO_TARGET_DIR="$target_dir" cargo build --locked --release --package cmux-mobile-host --bin cmux-mobile-host --target "$target")
}

target_dirs=()
for target in "${rust_targets[@]}"; do
  if [[ ${#rust_targets[@]} -gt 1 ]]; then
    target_dirs+=("$build_root/$target")
  else
    target_dirs+=("$build_root")
  fi
done
if [[ ${#rust_targets[@]} -eq 1 ]]; then
  build_mobile_target "${rust_targets[0]}" "${target_dirs[0]}"
else
  build_pids=()
  for i in "${!rust_targets[@]}"; do
    build_mobile_target "${rust_targets[$i]}" "${target_dirs[$i]}" &
    build_pids+=("$!")
  done
  build_status=0
  for pid in "${build_pids[@]}"; do
    wait "$pid" || build_status=1
  done
  (( build_status == 0 )) || exit 1
fi
slices=()
for i in "${!rust_targets[@]}"; do
  slice="${target_dirs[$i]}/${rust_targets[$i]}/release/cmux-mobile-host"
  [[ -x "$slice" ]] || { echo "error: cargo did not produce $slice" >&2; exit 1; }
  slices+=("$slice")
done

staged="$cache_bin.tmp.$$"
rm -f "$staged"
if [[ ${#slices[@]} -eq 1 ]]; then cp "${slices[0]}" "$staged"; else lipo -create "${slices[@]}" -output "$staged"; fi
chmod 755 "$staged"
mv -f "$staged" "$cache_bin"
bin_sha="$(sha256 < "$cache_bin" | awk '{print $1}')"
[[ -n "$bin_sha" ]] || { echo "error: failed to compute sha256 for $cache_bin" >&2; exit 1; }
printf '%s\n' "key=$source_key" "commit=$(git -C "$repo_root" rev-parse HEAD 2>/dev/null || true)" "archs=$archs" \
  "sha256=$bin_sha" > "$cache_bin.ref"
copy_output
if [[ "$print_path" -eq 1 ]]; then printf '%s\n' "$cache_bin"; else echo "cmux-mobile-host built at $cache_bin"; fi
