#!/usr/bin/env bash
# Build the Screen Sharing helper's executable (plans/cmux-next/screen-sharing-helper.md): the
# cmux.rd/1 host, `cmux-rd` from cmux-tui/crates/cmux-rd-host (its own Cargo workspace) with
# only the `link` feature, as the cmux CLI links it. bundle-screen-sharing-helper.sh wraps it
# in "<app> Helper.app" (Contents/Library), which the app starts with responsibility
# disclaimed so the Screen Recording and Accessibility grants are the helper's, never cmux's.
#
# Same contract as build-mobile-host.sh: CI, fleet and nx-remote builds run Cargo on a miss; a
# developer Mac only reuses the cache and never runs Cargo. The cache is keyed by the source of
# cmux-rd-host's path-dependency crates and cmux-tui/vendor, so an
# app-only commit reuses the last build.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

usage() {
  sed -n '2,11p' "$0" | sed 's/^# //'
  cat <<'USAGE'

Usage: build-screen-sharing-helper.sh [--output PATH] [--cached-only] [--print-path] [--check-build-allowed] [--print-key]
  --output PATH  also copy the binary (and PATH.ref) there
  --print-key    print the source key and exit (no build; runs on Linux too): the key the
                 signed helper `cmux app try` carries is published under
                 (cmux-tui/screen-sharing-helper/<key>/, cmux-tui-team-signed.yml)
Environment:
  CMUX_NEXT_SCREEN_HELPER_ARCHS  space/comma-separated arm64 and/or x86_64 (default: ARCHS, else host)
  CMUX_NEXT_SCREEN_HELPER_CACHE  cache root (default: cmux-tui/crates/cmux-rd-host/target/hosted/screen-sharing-helper)
USAGE
}

# A machine that carries the no-local-builds marker (an interactive Mac) takes no fleet-tag build: only CI there.
no_local_builds() { [[ -e "${CMUX_NO_LOCAL_BUILDS_FILE:-$HOME/.config/cmux/no-local-builds}" ]]; }
# CMUX_NEXT_SCREEN_HELPER_BUILD=1: a warm slot's build (scripts/cmux-next/loop.py build_env) of a change to the helper's
# own crates, so the DEV app carries the change's own helper, not the installed NIGHTLY's. Only this script reads it.
build_allowed() { [[ -n "${CI:-}${GITHUB_ACTIONS:-}${NX_JOB_ID:-}" ]] || { [[ -n "${CMUX_FLEET_BUILD_TAG:-}${CMUX_NEXT_SCREEN_HELPER_BUILD:-}" ]] && ! no_local_builds; }; }
cached_only=0
print_path=0
print_key=0
output=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --output) output="${2:?missing path after --output}"; shift 2 ;;
    --cached-only) cached_only=1; shift ;;
    --print-path) print_path=1; shift ;;
    --check-build-allowed) build_allowed; exit $? ;;
    --print-key) print_key=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "error: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

crate="$repo_root/cmux-tui/crates/cmux-rd-host"
# --print-key reads only git objects (rev-parse HEAD:<input> below), so a sparse checkout without cmux-tui/
# (cmux-tui-artifacts.yml "publish the Mac live update", #83995) asks for the crate in HEAD, not on disk.
if [[ "$print_key" -eq 1 && ! -f "$crate/Cargo.toml" ]]; then
  git -C "$repo_root" cat-file -e "HEAD:cmux-tui/crates/cmux-rd-host/Cargo.toml" 2>/dev/null \
    || { echo "error: cmux-tui/crates/cmux-rd-host is missing from HEAD" >&2; exit 1; }
else
  [[ -f "$crate/Cargo.toml" ]] || { echo "error: cmux-tui/crates/cmux-rd-host is missing" >&2; exit 1; }
fi

# The source key: the committed trees of every input, plus any uncommitted change to them (a
# --working-tree fleet build), so a stale build is never reused. The size profile is part of it.
# cmux-rd-host and every crate it reaches through a path dependency (optional ones too), not all
# of cmux-tui/crates: a daemon-only crate (acpmux, cmux-app-host) neither rebuilds the helper nor
# routes a pull request to the app scheme compile. The Xcode phase "Bundle Screen Sharing helper"
# lists the same crates; scripts/cmux-next/tests/test_screen_sharing_helper_inputs.py checks both
# against Cargo.toml.
inputs=(cmux-tui/crates/cmux-rd-host cmux-tui/crates/cmux-codecs cmux-tui/crates/cmux-computer-use cmux-tui/crates/cmux-encode
  cmux-tui/crates/cmux-file-lock
  cmux-tui/crates/cmux-hub-host cmux-tui/crates/cmux-process cmux-tui/crates/cmux-rd-core
  cmux-tui/crates/cmux-rd-engine cmux-tui/crates/cmux-rd-link cmux-tui/crates/cmux-rd-proto
  cmux-tui/crates/cmux-transport cmux-tui/crates/cmux-wg cmux-tui/vendor cmux-tui/Cargo.toml)
# The published helper (cmux-tui-team-signed.yml, write-once per key) is bundled into the stub app
# screen_sharing_helper_release.py stub-app makes, and carries that stub's icon (AppIcon-Nightly), so the stub's
# code and the icon set key it too: an icon or stub change publishes a new helper, nothing else does. Not crates,
# so not in the Xcode phase (test_screen_sharing_helper_inputs.py reads only inputs=).
stub_inputs=(scripts/ci/screen_sharing_helper_release.py Assets.xcassets/AppIcon-Nightly.appiconset)
keyed=("${inputs[@]}" "${stub_inputs[@]}")
# Optimize the bundled macOS helper for size (matching cmux-tui, cmux-app-ffi, and DiffSidecar):
# ScreenCaptureKit and VideoToolbox handle capture/encode in OS frameworks, while opt-level=z cuts
# stripped binary size ~25% and release build time ~25% without disabling panic unwinding.
size_profile=(CARGO_PROFILE_RELEASE_OPT_LEVEL=z CARGO_PROFILE_RELEASE_LTO=fat CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1 CARGO_PROFILE_RELEASE_DEBUG=0)
features="link computer-use"
key_material="${size_profile[*]} features=$features"$'\n'
# Batch all 17 HEAD:<input> lookups into one git cat-file --batch-check fork
# instead of 17 sequential git rev-parse forks (byte-identical key_material).
idx=0
while IFS= read -r oid_line; do
  input="${keyed[$idx]}"
  idx=$((idx + 1))
  case "$oid_line" in
    *" missing"|*" ambiguous"|"missing"|"") key_material+="missing:$input"$'\n' ;;
    *) key_material+="$oid_line"$'\n' ;;
  esac
done < <(
  printf 'HEAD:%s\n' "${keyed[@]}" | git -C "$repo_root" cat-file --batch-check='%(objectname)' 2>/dev/null ||
  printf 'missing\n%.0s' "${keyed[@]}"
)
# --full-index: git abbreviates object names by the repository's size, so a shallow checkout keyed otherwise.
key_material+="$(git -C "$repo_root" diff --full-index HEAD -- "${keyed[@]}" 2>/dev/null || true)"
# Untracked files by content, not only by name: editing a new, uncommitted module must change the key.
untracked_files=()
while IFS= read -r untracked; do
  [[ -n "$untracked" ]] || continue
  untracked_files+=("$untracked")
done < <(git -C "$repo_root" ls-files --others --exclude-standard -- "${keyed[@]}" 2>/dev/null || true)
if (( ${#untracked_files[@]} > 0 )); then
  uidx=0
  if hashed_untracked="$(printf '%s\n' "${untracked_files[@]}" | git -C "$repo_root" hash-object --stdin-paths 2>/dev/null)"; then
    while IFS= read -r uhash; do
      key_material+="${untracked_files[$uidx]} $uhash"$'\n'
      uidx=$((uidx + 1))
    done < <(printf '%s\n' "$hashed_untracked")
  else
    for untracked in "${untracked_files[@]}"; do
      key_material+="$untracked $(git -C "$repo_root" hash-object -- "$untracked" 2>/dev/null || echo unreadable)"$'\n'
    done
  fi
fi
# shasum on a Mac; sha256sum where perl's shasum is missing (a Linux runner reading --print-key).
if command -v shasum >/dev/null 2>&1; then sha256() { shasum -a 256; }; else sha256() { sha256sum; }; fi
source_key="$(printf '%s' "$key_material" | sha256 | cut -c1-16)"
if [[ "$print_key" -eq 1 ]]; then printf '%s\n' "$source_key"; exit 0; fi

normalize_archs() {
  local raw="${CMUX_NEXT_SCREEN_HELPER_ARCHS:-${ARCHS:-}}"
  [[ -n "$raw" ]] || raw="$(uname -m)"
  raw="${raw//,/ }"
  local arch normalized=() seen=" "
  for arch in $raw; do
    case "$arch" in
      arm64|aarch64|aarch64-apple-darwin) arch=arm64 ;;
      x86_64|x86_64-apple-darwin|amd64) arch=x86_64 ;;
      *) echo "error: unsupported Screen Sharing helper architecture '$arch'" >&2; exit 2 ;;
    esac
    if [[ "$seen" != *" $arch "* ]]; then normalized+=("$arch"); seen+="$arch "; fi
  done
  printf '%s\n' "${normalized[*]}"
}

archs="$(normalize_archs)"
arch_key="${archs// /-}"
cache_root="${CMUX_NEXT_SCREEN_HELPER_CACHE:-$crate/target/hosted/screen-sharing-helper}"
cache_dir="$cache_root/$source_key/$arch_key"
cache_bin="$cache_dir/cmux-screen-sharing"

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

prism_hydrate="$repo_root/scripts/dev/prism-hydrate-artifacts.py"
prism_sh_key="${source_key}-${arch_key}"
if [[ ! -x "$cache_bin" && "${CMUX_SCREEN_HELPER_NO_PRISM_CACHE:-0}" != 1 && -f "$prism_hydrate" ]] && command -v python3 >/dev/null 2>&1; then
  prism_stage="$(mktemp -d "${TMPDIR:-/tmp}/screen-helper-prism.XXXXXX")"
  if python3 -I "$prism_hydrate" hydrate --artifact screen-sharing-helper --repo "$repo_root" --key "$prism_sh_key" --dest "$prism_stage" --strict --json >/dev/null 2>&1 \
      && [[ -f "$prism_stage/cmux-screen-sharing" && ! -L "$prism_stage/cmux-screen-sharing" ]]; then
    mkdir -p "$cache_dir"
    staged_prism="$cache_bin.prism.$$"
    cp -c "$prism_stage/cmux-screen-sharing" "$staged_prism" 2>/dev/null || cp -f "$prism_stage/cmux-screen-sharing" "$staged_prism"
    chmod 755 "$staged_prism"
    mv -f "$staged_prism" "$cache_bin"
    bin_sha="$(sha256 < "$cache_bin" | awk '{print $1}')"
    printf '%s\n' "key=$source_key" "commit=$(git -C "$repo_root" rev-parse HEAD 2>/dev/null || true)" "archs=$archs" "source=prism-cas" "sha256=$bin_sha" > "$cache_bin.ref"
    echo "Screen Sharing helper from prism-cas (no Cargo build)" >&2
  fi
  rm -rf "$prism_stage"
fi
if [[ -x "$cache_bin" ]]; then
  if [[ "$print_path" -eq 1 ]]; then printf '%s\n' "$cache_bin"; else echo "Screen Sharing helper $source_key $arch_key already cached at $cache_bin"; fi
  copy_output
  exit 0
fi
if [[ "$cached_only" -eq 1 ]]; then
  [[ "$print_path" -eq 1 ]] || echo "error: no cached Screen Sharing helper for $source_key $arch_key at $cache_bin" >&2
  exit 1
fi
build_allowed || { echo "error: the Screen Sharing helper is not cached; build it on CI, the fleet or nx-remote, or set CMUX_NEXT_SCREEN_HELPER_BIN" >&2; exit 1; }
command -v cargo >/dev/null 2>&1 || { echo "error: cargo is required to build the Screen Sharing helper" >&2; exit 1; }
command -v rustup >/dev/null 2>&1 || { echo "error: rustup is required to provision the Screen Sharing helper's targets" >&2; exit 1; }

rust_targets=()
for arch in $archs; do
  rust_targets+=("$([[ "$arch" == arm64 ]] && printf aarch64 || printf x86_64)-apple-darwin")
done
echo "==> ensuring Rust targets ${rust_targets[*]} for cmux-rd-host"
# shellcheck source=scripts/lib/rust-targets.sh
source "$repo_root/scripts/lib/rust-targets.sh"
(cd "$crate" && ensure_rust_targets "${rust_targets[@]}")

# A persistent target dir in the crate's own (ignored) target, so the next build of a warm slot
# is incremental. Cargo locks it.
build_root="${CMUX_NEXT_SCREEN_HELPER_TARGET_DIR:-$crate/target/screen-sharing-helper-app}"
mkdir -p "$build_root" "$cache_dir"
build_screen_target() {
  local target="$1" target_dir="$2"
  echo "==> building the Screen Sharing helper ($source_key, $target)"
  if [[ -f "$repo_root/scripts/cmux-next/lib/rust-cache-env.sh" ]]; then
    # shellcheck source=lib/rust-cache-env.sh
    source "$repo_root/scripts/cmux-next/lib/rust-cache-env.sh"
    cmux_next_rust_cache_env
  fi
  mkdir -p "$target_dir"
  (cd "$crate" && env "${size_profile[@]}" CARGO_TARGET_DIR="$target_dir" cargo build --locked --release \
    --no-default-features --features "$features" --bin cmux-rd --target "$target")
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
  build_screen_target "${rust_targets[0]}" "${target_dirs[0]}"
else
  build_pids=()
  for i in "${!rust_targets[@]}"; do
    build_screen_target "${rust_targets[$i]}" "${target_dirs[$i]}" &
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
  slice="${target_dirs[$i]}/${rust_targets[$i]}/release/cmux-rd"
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
if [[ "${CMUX_SCREEN_HELPER_NO_PRISM_CACHE:-0}" != 1 && -f "$prism_hydrate" ]] && command -v python3 >/dev/null 2>&1; then
  prism_pub_dir="$(mktemp -d "${TMPDIR:-/tmp}/screen-helper-prism-pub.XXXXXX")"
  cp -c "$cache_bin" "$prism_pub_dir/cmux-screen-sharing" 2>/dev/null || cp -f "$cache_bin" "$prism_pub_dir/cmux-screen-sharing" || true
  chmod 755 "$prism_pub_dir/cmux-screen-sharing" 2>/dev/null || true
  python3 -I "$prism_hydrate" publish --artifact screen-sharing-helper --repo "$repo_root" --key "$prism_sh_key" --src "$prism_pub_dir" --json >/dev/null 2>&1 || true
  rm -rf "$prism_pub_dir"
fi
copy_output
if [[ "$print_path" -eq 1 ]]; then printf '%s\n' "$cache_bin"; else echo "Screen Sharing helper built at $cache_bin"; fi
