#!/usr/bin/env bash
# Build the OptChat Chief brain host (Native/OptChat/optchat-chief, its own
# Cargo workspace and lockfile) for the cmux-next app bundle, the same way build-acpmux.sh builds acpmux:
# only on CI or a fleet build (CMUX_FLEET_BUILD_TAG), into an immutable,
# commit-addressed cache that a later local reload may reuse. It never runs
# Cargo on a developer machine, and --cached-only never builds.
#
# The app starts Contents/Resources/bin/optchat-chief as its Home brain host
# when CMUX_NEXT_MUX_HOST names no other host (HomeBrainHost.swift). The
# nightly-next build passes --output and hands the file to the Release build
# through CMUX_NEXT_OPTCHAT_CHIEF_BIN (bundle-optchat-chief.sh).
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
crate="$repo_root/Native/OptChat/optchat-chief"

usage() {
  sed -n '2,12p' "$0" | sed 's/^# //'
  cat <<'USAGE'

Usage: build-optchat-chief.sh [--output PATH] [--cached-only] [--print-path] [--check-build-allowed]
  --check-build-allowed  exit 0 when this host may build optchat-chief on a miss
Environment:
  CMUX_NEXT_OPTCHAT_CHIEF_ARCHS  arm64 and/or x86_64 (default: ARCHS, else the host)
  CMUX_NEXT_OPTCHAT_CHIEF_CACHE  cache root (default: <crate>/target/hosted)
  CMUX_NEXT_OPTCHAT_CHIEF_TARGET_DIR  Cargo target dir (default: <crate>/target/app);
                                 a CI job whose checkout is cleaned each run keeps it warm here
  CMUX_NEXT_OPTCHAT_CHIEF_INPUT_KEYED=1  key the cache by the build's inputs
                                 (optchat-chief-input-key.py) instead of the commit,
                                 so a commit that changes none of them reuses the binary;
                                 keeps the 8 most recently used entries (and at
                                 most 8 commit-keyed fallback entries)
  CMUX_NEXT_OPTCHAT_CHIEF_INPUT_KEY  portable source key computed by the Linux
                                 resolver; when set, Mac does not recompute source inputs
  CMUX_NEXT_OPTCHAT_CHIEF_REQUIRE_IDENTITY=1  require a cache record to match
                                 the source and Mac environment identities
  CMUX_NEXT_OPTCHAT_CHIEF_RESULT_FILE  file this writes "reused" or "built" to,
                                 so the nightly saves only an entry it rebuilt
USAGE
}

# A build host may run Cargo on a miss: CI, a fleet build (CMUX_FLEET_BUILD_TAG)
# or an nx-remote job on a build host (NX_JOB_ID). A developer Mac never does.
# A machine that carries the no-local-builds marker (an interactive Mac) takes no fleet-tag build: only CI there.
no_local_builds() { [[ -e "${CMUX_NO_LOCAL_BUILDS_FILE:-$HOME/.config/cmux/no-local-builds}" ]]; }
build_allowed() { [[ -n "${CI:-}${GITHUB_ACTIONS:-}${NX_JOB_ID:-}" ]] || { [[ -n "${CMUX_FLEET_BUILD_TAG:-}" ]] && ! no_local_builds; }; }
output=""
cached_only=0
print_path=0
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

[[ -f "$crate/Cargo.toml" ]] || { echo "error: $crate is missing" >&2; exit 1; }
commit="$(git -C "$repo_root" rev-parse HEAD 2>/dev/null || true)"
[[ "$commit" =~ ^[0-9a-f]{40}$ ]] || { echo "error: cannot determine the source commit" >&2; exit 1; }

raw="${CMUX_NEXT_OPTCHAT_CHIEF_ARCHS:-${ARCHS:-$(uname -m)}}"
archs=""
for arch in ${raw//,/ }; do
  case "$arch" in
    arm64|aarch64) arch=arm64 ;;
    x86_64|amd64) arch=x86_64 ;;
    *) echo "error: unsupported architecture '$arch'" >&2; exit 2 ;;
  esac
  [[ " $archs " == *" $arch "* ]] || archs="${archs:+$archs }$arch"
done
cache_root="${CMUX_NEXT_OPTCHAT_CHIEF_CACHE:-$crate/target/hosted}"
cache_dir="$cache_root/$commit/${archs// /-}"
input_key=""
environment_key=""
if [[ "${CMUX_NEXT_OPTCHAT_CHIEF_INPUT_KEYED:-0}" == 1 ]]; then
  # A commit that changes none of the Chief's inputs (most cmux-next pushes)
  # reuses the binary an earlier commit built from the same inputs. The key
  # script exits nonzero when it cannot read them; the commit key stays then.
  key_toolchain="$(sed -n 's/^channel *= *"\(.*\)"/\1/p' "$repo_root/cmux-tui/rust-toolchain.toml")"
  input_key="${CMUX_NEXT_OPTCHAT_CHIEF_INPUT_KEY:-}"
  if [[ -z "$input_key" ]]; then
    input_key="$(python3 "$repo_root/scripts/cmux-next/optchat-chief-input-key.py" --archs "$archs" --toolchain "$key_toolchain")" || input_key=""
  fi
  if [[ "$input_key" =~ ^[0-9a-f]{64}$ ]]; then
    environment_key="${CMUX_NEXT_OPTCHAT_CHIEF_ENVIRONMENT_KEY:-}"
    if [[ -z "$environment_key" ]]; then
      environment_key="$(python3 "$repo_root/scripts/cmux-next/optchat-chief-input-key.py" --environment --archs "$archs" --toolchain "$key_toolchain")" || environment_key=""
    fi
    [[ "$environment_key" =~ ^[0-9a-f]{64}$ ]] || environment_key=""
    suffix=""
    [[ -n "$environment_key" ]] && suffix="-$environment_key"
    cache_dir="$cache_root/inputs-$input_key$suffix/${archs// /-}"
  else
    input_key=""
  fi
fi
cache_bin="$cache_dir/optchat-chief"
[[ -z "${CMUX_NEXT_OPTCHAT_CHIEF_RESULT_FILE:-}" ]] || rm -f "$CMUX_NEXT_OPTCHAT_CHIEF_RESULT_FILE"

# In the input-keyed cache, which a trusted worker keeps between runs, entries
# are touched on use and only the 8 most recently used stay; so do at most 8
# commit-keyed entries that a fallback (unreadable inputs) left there.
prune_input_keyed() {
  [[ "${CMUX_NEXT_OPTCHAT_CHIEF_INPUT_KEYED:-0}" == 1 ]] || return 0
  [[ -d "$cache_dir" ]] && touch "${cache_dir%/*}"
  local pattern entry count
  for pattern in 'inputs-[0-9a-f]{64}(-[0-9a-f]{64})?' '[0-9a-f]{40}'; do
    count=0
    while IFS= read -r entry; do
      [[ "${entry##*/}" =~ ^${pattern}$ ]] || continue
      count=$((count + 1))
      [[ "$count" -gt 8 ]] && rm -rf "$entry"
    done < <(ls -1dt "$cache_root"/* 2>/dev/null)
  done
  return 0
}

# Tells the caller whether the cache entry was reused or rebuilt. An entry
# that failed validation is rebuilt, so the nightly saves it as a new
# generation instead of restoring the bad one again (cache keys are immutable).
report_result() {
  local file="${CMUX_NEXT_OPTCHAT_CHIEF_RESULT_FILE:-}"
  [[ -n "$file" ]] || return 0
  mkdir -p "$(dirname "$file")"
  rm -f "$file"
  printf '%s\n' "$1" > "$file"
}

# Copies the cached binary to --output (when given) and reports where it is.
deliver() {
  local found="$cache_bin" verb="$1"
  if [[ -n "$output" && "$output" != "$cache_bin" ]]; then
    mkdir -p "$(dirname "$output")"
    # Preserve unchanged regular executables (inode/signature); remove symlinks
    # or stale Mach-O binaries before copying so cp never follows a link or
    # overwrites a signed executable in place.
    if ! { [[ -f "$output" && -x "$output" && ! -L "$output" ]] && cmp -s "$cache_bin" "$output"; }; then
      rm -f "$output"
      cp -f "$cache_bin" "$output"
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
    found="$output"
  fi
  if [[ "$print_path" -eq 1 ]]; then printf '%s\n' "$found"; else echo "optchat-chief $verb at $found"; fi
}

# A restored entry may hold links in place of its directories. Drop them (the
# links, never their targets) so every read, removal and write below stays
# inside the cache root; the build recreates the directories.
for entry_dir in "${cache_dir%/*}" "$cache_dir"; do
  [[ ! -L "$entry_dir" ]] || rm -f "$entry_dir"
done
if [[ -f "$cache_bin" && -x "$cache_bin" ]]; then
  if [[ "${CMUX_NEXT_OPTCHAT_CHIEF_REQUIRE_IDENTITY:-0}" == 1 ]]; then
    ref="$cache_bin.ref"
    actual_sha=""
    [[ -L "$cache_bin" || -L "$ref" ]] || actual_sha="$(shasum -a 256 "$cache_bin" | awk '{print $1}')"
    if [[ ! -f "$ref" || ! -r "$ref" ]] || [[ -L "$cache_bin" || -L "$ref" ]] || ! grep -Fxq "inputs=$input_key" "$ref" || ! grep -Fxq "environment=$environment_key" "$ref" || ! grep -Fxq "archs=$archs" "$ref" || ! grep -Fxq "sha256=$actual_sha" "$ref"; then
      echo "cached optchat-chief identity does not match; rebuilding" >&2
      # Remove links themselves (or a directory in the file's place) before
      # the rebuild writes its provenance.
      rm -rf "$cache_bin" "$ref"
    else
      prune_input_keyed
      deliver "already cached"
      report_result reused
      exit 0
    fi
  else
    prune_input_keyed
    deliver "already cached"
    report_result reused
    exit 0
  fi
fi
prism_hydrate="$repo_root/scripts/dev/prism-hydrate-artifacts.py"
prism_chief_key="${input_key:-$commit}-${environment_key:-default}-${archs// /-}"
if [[ ! -x "$cache_bin" && "${CMUX_OPTCHAT_CHIEF_NO_PRISM_CACHE:-0}" != 1 && -f "$prism_hydrate" ]] && command -v python3 >/dev/null 2>&1; then
  prism_stage="$(mktemp -d "${TMPDIR:-/tmp}/optchat-chief-prism.XXXXXX")"
  if python3 -I "$prism_hydrate" hydrate --artifact optchat-chief --repo "$repo_root" --key "$prism_chief_key" --dest "$prism_stage" --strict --json >/dev/null 2>&1 \
      && [[ -f "$prism_stage/optchat-chief" && ! -L "$prism_stage/optchat-chief" ]]; then
    mkdir -p "$cache_dir"
    staged_prism="$cache_bin.prism.$$"
    cp -c "$prism_stage/optchat-chief" "$staged_prism" 2>/dev/null || cp -f "$prism_stage/optchat-chief" "$staged_prism"
    chmod 755 "$staged_prism"
    mv -f "$staged_prism" "$cache_bin"
    if command -v shasum >/dev/null 2>&1; then
      prism_sha="$(shasum -a 256 "$cache_bin" | awk '{print $1}')"
    else
      prism_sha="$(sha256sum "$cache_bin" | awk '{print $1}')"
    fi
    staged_ref="$cache_bin.ref.tmp.$$"
    printf '%s\n' "commit=$commit" "archs=$archs" ${input_key:+"inputs=$input_key"} ${environment_key:+"environment=$environment_key"} "source=prism-cas" "sha256=$prism_sha" > "$staged_ref"
    mv -f "$staged_ref" "$cache_bin.ref"
    rm -rf "$prism_stage"
    echo "optchat-chief from prism-cas (no Cargo build)" >&2
    prune_input_keyed
    deliver "hydrated from prism-cas"
    report_result reused
    exit 0
  fi
  rm -rf "$prism_stage"
fi
if [[ "$cached_only" -eq 1 ]]; then
  [[ "$print_path" -eq 1 ]] || echo "error: no cached optchat-chief at $cache_bin" >&2
  exit 1
fi
build_allowed || {
  echo "error: optchat-chief is not cached; build it on CI, the fleet or nx-remote (cargo never runs on a developer Mac)" >&2
  exit 1
}
command -v cargo >/dev/null 2>&1 || { echo "error: cargo is required to build optchat-chief" >&2; exit 1; }

# The crate is its own workspace (no rust-toolchain.toml); build it with the
# toolchain cmux-tui pins, which the fleet already has for acpmux.
toolchain="$(sed -n 's/^channel *= *"\(.*\)"/\1/p' "$repo_root/cmux-tui/rust-toolchain.toml")"
[[ -n "$toolchain" ]] || { echo "error: cannot read cmux-tui/rust-toolchain.toml" >&2; exit 1; }
fleet_target_helper=""
if [[ "${CMUX_FLEET_WORKER_TRUSTED:-0}" == 1 ]]; then
  fleet_target_helper="$repo_root/scripts/ci/fleet-rust-cache.sh"
  [[ -r "$fleet_target_helper" ]] || {
    echo "error: managed worker is missing the reviewed Rust target resolver" >&2
    exit 78
  }
  # shellcheck disable=SC1090
  source "$fleet_target_helper"
fi
# shellcheck source=scripts/lib/cargo-heal.sh
source "$repo_root/scripts/lib/cargo-heal.sh"
targets=()
for arch in $archs; do targets+=("$([[ "$arch" == arm64 ]] && printf aarch64 || printf x86_64)-apple-darwin"); done
if command -v rustup >/dev/null 2>&1; then
  # Both steps skip the network when the toolchain and its targets are on disk.
  # The build needs both cargo and rustc. A toolchain missing either is installed, or
  # repaired with --force (a plain install leaves a present toolchain's missing parts alone).
  chief_toolchain_ok() { rustup run "$toolchain" cargo --version && rustup run "$toolchain" rustc --version; }
  if ! chief_toolchain_ok >/dev/null 2>&1; then
    # A partial toolchain (rustc without the cargo component) survives --force on some
    # rustup versions: name the components, then drop the directory and reinstall if
    # it is still broken (2026-12-03 nightly-next: "cargo ... not applicable").
    rustup toolchain install "$toolchain" --profile minimal --component cargo --component rustc --force >/dev/null || true
    rustup component add --toolchain "$toolchain" cargo rustc >/dev/null 2>&1 || true
    if ! chief_toolchain_ok >/dev/null 2>&1; then
      rustup toolchain uninstall "$toolchain" >/dev/null 2>&1 || true
      rustup toolchain install "$toolchain" --profile minimal --component cargo --component rustc >/dev/null
    fi
    chief_toolchain_ok >/dev/null || { echo "error: rust toolchain $toolchain has no working cargo after repair" >&2; exit 1; }
  fi
  # shellcheck source=scripts/lib/rust-targets.sh
  source "$repo_root/scripts/lib/rust-targets.sh"
  ensure_rust_targets --toolchain "$toolchain" "${targets[@]}" >/dev/null
fi

mkdir -p "$cache_dir"
# Every rebuild path writes the binary and its provenance fresh. A restored or
# reused entry may hold links in their place (a missing binary skips the
# identity check above), so remove the links themselves, never their targets,
# and any directory in a file's place, before anything is written. The entry
# directories are not links (checked above), so this stays inside the cache.
rm -rf "$cache_bin" "$cache_bin.ref"
target_dir_for_chief() {
  local target="$1" dir
  if [[ -n "$fleet_target_helper" ]]; then
    dir="$(fleet_rust_target_dir chief "$target" "$repo_root/cmux-tui")"
  elif [[ ${#targets[@]} -gt 1 ]]; then
    dir="${CMUX_NEXT_OPTCHAT_CHIEF_TARGET_DIR:-$crate/target/app}/$target"
  else
    dir="${CMUX_NEXT_OPTCHAT_CHIEF_TARGET_DIR:-$crate/target/app}"
  fi
  mkdir -p "$dir"
  printf '%s\n' "$dir"
}

build_chief_target() {
  local target="$1" target_dir="$2"
  echo "==> building optchat-chief ($commit, $target)"
  if [[ -f "$repo_root/scripts/cmux-next/lib/rust-cache-env.sh" ]]; then
    # shellcheck source=lib/rust-cache-env.sh
    source "$repo_root/scripts/cmux-next/lib/rust-cache-env.sh"
    cmux_next_rust_cache_env
  fi
  # An app build never ships the inspector's placeholder page: build.rs fails
  # when the page was not built (build-web-bundles.sh runs before this).
  # A kept target dir that lost a build script's output fails every later
  # build the same way; it is wiped and built once more (scripts/lib/cargo-heal.sh).
  (cd "$crate" && cargo_build_healing "$target_dir" "$target_dir/$target" -- \
    env OPTCHAT_BUILD_COMMIT="${commit:0:11}" OPTCHAT_REQUIRE_INSPECTOR_PAGE=1 CARGO_TARGET_DIR="$target_dir" \
    cargo "+$toolchain" build --locked --release --bin optchat-chief --target "$target")
}

target_dirs=()
for target in "${targets[@]}"; do
  target_dirs+=("$(target_dir_for_chief "$target")")
done
if [[ ${#targets[@]} -eq 1 ]]; then
  build_chief_target "${targets[0]}" "${target_dirs[0]}"
else
  build_pids=()
  for i in "${!targets[@]}"; do
    build_chief_target "${targets[$i]}" "${target_dirs[$i]}" &
    build_pids+=("$!")
  done
  build_status=0
  for pid in "${build_pids[@]}"; do
    wait "$pid" || build_status=1
  done
  (( build_status == 0 )) || exit 1
fi
slices=()
for i in "${!targets[@]}"; do
  slice="${target_dirs[$i]}/${targets[$i]}/release/optchat-chief"
  [[ -x "$slice" ]] || { echo "error: cargo did not produce $slice" >&2; exit 1; }
  slices+=("$slice")
done
staged="$cache_bin.tmp.$$"
rm -f "$staged"
if [[ ${#slices[@]} -eq 1 ]]; then cp "${slices[0]}" "$staged"; else lipo -create "${slices[@]}" -output "$staged"; fi
chmod 755 "$staged"
mv -f "$staged" "$cache_bin"
# Write the provenance to a new file and rename it into place: a rename
# replaces a link that appeared since, and never writes through it.
staged_ref="$cache_bin.ref.tmp.$$"
rm -f "$staged_ref"
printf '%s\n' "commit=$commit" "archs=$archs" ${input_key:+"inputs=$input_key"} ${environment_key:+"environment=$environment_key"} "sha256=$(shasum -a 256 "$cache_bin" | awk '{print $1}')" > "$staged_ref"
mv -f "$staged_ref" "$cache_bin.ref"
if [[ "${CMUX_OPTCHAT_CHIEF_NO_PRISM_CACHE:-0}" != 1 && -f "$prism_hydrate" ]] && command -v python3 >/dev/null 2>&1; then
  prism_pub_dir="$(mktemp -d "${TMPDIR:-/tmp}/optchat-chief-prism-pub.XXXXXX")"
  cp -c "$cache_bin" "$prism_pub_dir/optchat-chief" 2>/dev/null || cp -f "$cache_bin" "$prism_pub_dir/optchat-chief" || true
  chmod 755 "$prism_pub_dir/optchat-chief" 2>/dev/null || true
  python3 -I "$prism_hydrate" publish --artifact optchat-chief --repo "$repo_root" --key "$prism_chief_key" --src "$prism_pub_dir" --json >/dev/null 2>&1 || true
  rm -rf "$prism_pub_dir"
fi
prune_input_keyed
deliver built
report_result built
