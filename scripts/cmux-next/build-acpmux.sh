#!/usr/bin/env bash
# Build the acpmux daemon from the in-tree cmux-tui workspace for cmux-next.
#
# CI and fleet reload jobs call this script after installing Rust. It keeps an
# immutable, commit-addressed result under cmux-tui/target/hosted so a tagged
# reload can reuse the result without compiling locally. The script never
# downloads or builds when --cached-only is used.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

usage() {
  sed -n '2,9p' "$0" | sed 's/^# //'
  cat <<'USAGE'

Usage: build-acpmux.sh [--output PATH] [--cached-only] [--print-path] [--check-build-allowed]
  --check-build-allowed  exit 0 when this host may build acpmux on a miss
Environment:
  CMUX_NEXT_ACPMUX_ARCHS  space/comma-separated arm64 and/or x86_64 (default: host)
  CMUX_NEXT_ACPMUX_CACHE  cache root (default: cmux-tui/target/hosted/acpmux)
USAGE
}

# A build host may run Cargo on a miss: CI, a fleet build (CMUX_FLEET_BUILD_TAG)
# or an nx-remote job on a build host (NX_JOB_ID). A developer Mac never does.
# A machine that carries the no-local-builds marker (an interactive Mac) takes no fleet-tag build: only CI there.
no_local_builds() { [[ -e "${CMUX_NO_LOCAL_BUILDS_FILE:-$HOME/.config/cmux/no-local-builds}" ]]; }
build_allowed() { [[ -n "${CI:-}${GITHUB_ACTIONS:-}${NX_JOB_ID:-}" ]] || { [[ -n "${CMUX_FLEET_BUILD_TAG:-}" ]] && ! no_local_builds; }; }
cached_only=0
print_path=0
output=""
build_root=""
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

source_mode=in-tree
source_root="$repo_root"
source_commit="$(git -C "$repo_root" rev-parse HEAD 2>/dev/null || true)"
[[ "$source_commit" =~ ^[0-9a-f]{40}$ ]] || {
  echo "error: cannot determine the in-tree acpmux source commit" >&2
  exit 1
}
[[ -f "$source_root/cmux-tui/crates/acpmux/Cargo.toml" ]] || {
  echo "error: in-tree cmux-tui/crates/acpmux is missing" >&2
  exit 1
}

normalize_archs() {
  local raw="${CMUX_NEXT_ACPMUX_ARCHS:-${ARCHS:-}}"
  if [[ -z "$raw" ]]; then
    raw="$(uname -m)"
  fi
  raw="${raw//,/ }"
  local arch normalized=() seen=" "
  for arch in $raw; do
    case "$arch" in
      arm64|aarch64|aarch64-apple-darwin) arch=arm64 ;;
      x86_64|x86_64-apple-darwin|amd64) arch=x86_64 ;;
      *) echo "error: unsupported acpmux architecture '$arch' (use arm64 and/or x86_64)" >&2; exit 2 ;;
    esac
    if [[ "$seen" != *" $arch "* ]]; then
      normalized+=("$arch")
      seen+="$arch "
    fi
  done
  [[ ${#normalized[@]} -gt 0 ]] || { echo "error: no acpmux architectures selected" >&2; exit 2; }
  printf '%s\n' "${normalized[*]}"
}

archs="$(normalize_archs)"
arch_key="${archs// /-}"
cache_root="${CMUX_NEXT_ACPMUX_CACHE:-$repo_root/cmux-tui/target/hosted/acpmux}"
# A build under CARGO_PROFILE_RELEASE_* overrides (tools/devbuild, a fast
# reload-build) is not the shipped binary: its cache entry and Cargo target dir
# name the overrides, so a nightly or release never picks up a DEV binary and
# the two profiles never invalidate each other's incremental state. With no
# override both paths are exactly what they were.
profile_spec=""
for profile_var in $(compgen -v CARGO_PROFILE_RELEASE_ | LC_ALL=C sort); do
  # Cargo's Release profile defaults to incremental=false; rust-cache-env.sh
  # explicitly exports CARGO_PROFILE_RELEASE_INCREMENTAL=false under kache/sccache.
  # Ignore that no-op default so cached lanes share the same acpmux cache and
  # Cargo target directory as plain Nightly/RC/DEV Release builds.
  if [[ "$profile_var" == "CARGO_PROFILE_RELEASE_INCREMENTAL" ]] && [[ "${!profile_var}" == "false" || "${!profile_var}" == "0" ]]; then
    continue
  fi
  profile_spec+="${profile_var#CARGO_PROFILE_RELEASE_}=${!profile_var};"
done
copy_cow() {
  local src="$1" dst="$2"
  rm -f "$dst"
  /bin/cp -c "$src" "$dst" 2>/dev/null || cp -f "$src" "$dst"
}

profile_suffix=""
if [[ -n "$profile_spec" ]]; then
  if command -v sha256sum >/dev/null 2>&1; then
    read -r _profile_sha _ < <(printf '%s' "$profile_spec" | sha256sum)
    profile_suffix="-profile-${_profile_sha:0:12}"
  else
    profile_suffix="-profile-$(python3 -I -c 'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest()[:12])' "$profile_spec")"
  fi
fi
cache_dir="$cache_root/in-tree-$source_commit$profile_suffix/$arch_key"
cache_bin="$cache_dir/acpmux"

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    local sum _
    read -r sum _ < <(sha256sum "$1")
    printf '%s\n' "$sum"
  else
    python3 -I -c '
import hashlib, sys
h = hashlib.sha256()
with open(sys.argv[1], "rb") as f:
    for chunk in iter(lambda: f.read(1048576), b""):
        h.update(chunk)
print(h.hexdigest())
' "$1"
  fi
}

write_acpmux_ref() {
  local bin_path="$1"
  shift
  local bin_sha
  bin_sha="$(sha256_of "$bin_path")"
  [[ -n "$bin_sha" ]] || { echo "error: failed to compute sha256 for $bin_path" >&2; return 1; }
  local tmp_ref="$bin_path.ref.tmp.$$"
  printf '%s\n' "$@" "sha256=$bin_sha" > "$tmp_ref"
  mv -f "$tmp_ref" "$bin_path.ref"
}

deliver_acpmux_output() {
  local src="$1" dst="$2"
  [[ -n "$dst" && "$dst" != "$src" ]] || return 0
  local dst_dir="${dst%/*}"
  [[ "$dst_dir" != "$dst" && -n "$dst_dir" ]] && mkdir -p "$dst_dir"
  if ! { [[ -f "$dst" && ! -L "$dst" && -x "$dst" ]] && { [[ "$src" -ef "$dst" ]] || cmp -s "$src" "$dst"; }; }; then
    local tmp_bin="$dst.tmp.$$"
    copy_cow "$src" "$tmp_bin"
    chmod 755 "$tmp_bin"
    mv -f "$tmp_bin" "$dst"
  fi
  if [[ -f "$src.ref" ]]; then
    if ! { [[ -f "$dst.ref" && ! -L "$dst.ref" ]] && { [[ "$src.ref" -ef "$dst.ref" ]] || cmp -s "$src.ref" "$dst.ref"; }; }; then
      local tmp_ref="$dst.ref.tmp.$$"
      copy_cow "$src.ref" "$tmp_ref"
      mv -f "$tmp_ref" "$dst.ref"
    fi
  fi
}

# A binary's architectures, space separated: `lipo -archs`, else what file(1) names (a Mac with only the
# /usr/bin/lipo stub, no developer tools: air-blue, 2026-11-21, where the fetched acpmux was skipped in silence).
binary_archs() {
  local out
  if out="$(lipo -archs "$1" 2>/dev/null)" && [[ -n "$out" ]]; then printf '%s\n' "$out"; return 0; fi
  out="$(file -b "$1" 2>/dev/null || true)"
  [[ "$out" == *Mach-O* ]] || return 0
  printf '%s\n' "$(grep -oE 'arm64|x86_64' < <(printf '%s\n' "$out") | sort -u | tr '\n' ' ' | sed 's/ $//')"
}

# An nx-remote --app-from-fleet job (NX_APP set, for example
# `nx-remote --needs gui --app-from-fleet cmux --tag T --ref SHA -- scripts/cmux-next/build-acpmux.sh --print-path`):
# the fleet-built app carries acpmux in Resources/bin, with acpmux.version
# naming the commit it was built from. Seed the commit-addressed cache from it
# instead of running Cargo, only when that commit is this tree's commit, the
# binary is a regular file and it has every requested architecture. Without
# NX_APP, or when any check fails, nothing changes.
if [[ -n "${NX_APP:-}" && ! -x "$cache_bin" ]]; then
  app_bin="$NX_APP/Contents/Resources/bin/acpmux"
  app_commit="$(awk -F= '$1 == "commit" { print $2; exit }' "$NX_APP/Contents/Resources/bin/acpmux.version" 2>/dev/null || true)"
  app_archs="$(binary_archs "$app_bin")"
  why=""
  if [[ ! -f "$app_bin" || -L "$app_bin" || ! -x "$app_bin" ]]; then
    why="no regular executable at $app_bin"
  elif [[ "$app_commit" != "$source_commit" ]]; then
    why="the app's acpmux is from commit ${app_commit:-unknown}, not $source_commit"
  else
    for arch in $archs; do
      [[ " $app_archs " == *" $arch "* ]] || why="the app's acpmux has architectures ${app_archs:-unknown}, not $archs"
    done
  fi
  if [[ -z "$why" ]]; then
    mkdir -p "$cache_dir"
    copy_cow "$app_bin" "$cache_bin.tmp.$$"
    chmod 755 "$cache_bin.tmp.$$"
    mv -f "$cache_bin.tmp.$$" "$cache_bin"
    write_acpmux_ref "$cache_bin" "commit=$source_commit" "source=nx-app" "archs=$app_archs"
    echo "acpmux from the fleet-built app $NX_APP (no Cargo build)" >&2
  else
    echo "warning: not using the acpmux of NX_APP: $why" >&2
  fi
fi

# A tree fetch (pin-cmux-tui.sh fetch or fetch-acpmux) puts the published acpmux
# of this cmux-tui tree next to cmux-tui, checksum-verified, at the path
# `pin-cmux-tui.sh acpmux-path` names (the one place that path is computed).
# Any commit of that tree, including a local merge commit no workflow
# publishes, seeds its cache from it, so a developer Mac does not stop on "no
# cached acpmux" for a binary it already has. The published companion is thin
# arm64; a universal request (a Release reload) also takes the x86_64 slice
# fetch-acpmux brings beside it (CMUX_TUI_TREE_TARGET=x86_64-apple-darwin) and
# joins the two with lipo. When a slice is missing this says which, instead of
# the resolver blaming the fetch (a RAM bench on a developer Mac at 7802ece0, 2026-11-22).
#
# Only this commit's own tree seeds it: the path is asked for with CMUX_TUI_TREE_KEY unset. That
# override names an older published tree a build runs on when its own is not published yet
# (path routing's fallback, the DEV daily's older tree), and that tree's acpmux is another
# commit's. Seeding from it stamped an older acpmux with this commit and the app shipped it: the
# NEXT DEV app at bc030e71 (run 46287127857) bundled tree b4bb880a's acpmux, built at ea55962b
# without `acpmux machine echo` (#67510), though the step above it asks for a Cargo build on
# exactly that mismatch. A cache entry an earlier run seeded that way (its ref names another
# tree's path) is dropped and built again.
cached_source=""
if [[ -r "$cache_bin.ref" ]]; then
  while IFS= read -r _ref_line; do
    case "$_ref_line" in
      source=*) cached_source="$_ref_line"; break ;;
    esac
  done < "$cache_bin.ref"
fi
own_tree_dir=""
own_tree_bin_arm64=""
if [[ ! -x "$cache_bin" || "$cached_source" == "source=same-tree "* ]]; then
  if [[ -x "$repo_root/scripts/cmux-next/pin-cmux-tui.sh" ]]; then
    own_tree_bin_arm64="$(env -u CMUX_TUI_TREE_KEY CMUX_TUI_TREE_TARGET=aarch64-apple-darwin \
      "$repo_root/scripts/cmux-next/pin-cmux-tui.sh" acpmux-path 2>/dev/null || true)"
    own_tree_dir="${own_tree_bin_arm64%/acpmux}"
  fi
fi
if [[ -x "$cache_bin" && "$cached_source" == "source=same-tree "* &&
      ( -z "$own_tree_dir" || "$cached_source" != "source=same-tree $own_tree_dir/"* ) ]]; then
  echo "acpmux: dropping $cache_bin, seeded from another commit's tree (${cached_source})" >&2
  rm -f "$cache_bin" "$cache_bin.ref"
fi
if [[ ! -x "$cache_bin" && -n "$own_tree_dir" ]]; then
  tree_bins=()
  for tree_target in aarch64-apple-darwin x86_64-apple-darwin; do
    if [[ "$tree_target" == "aarch64-apple-darwin" ]]; then
      tree_bin="$own_tree_bin_arm64"
    else
      tree_bin="$(env -u CMUX_TUI_TREE_KEY CMUX_TUI_TREE_TARGET="$tree_target" "$repo_root/scripts/cmux-next/pin-cmux-tui.sh" acpmux-path 2>/dev/null || true)"
    fi
    [[ -n "$tree_bin" && -f "$tree_bin" && ! -L "$tree_bin" && -x "$tree_bin" ]] || continue
    [[ " ${tree_bins[*]-} " == *" $tree_bin "* ]] || tree_bins+=("$tree_bin")
  done
  if [[ ${#tree_bins[@]} -gt 0 ]]; then
    tree_bin_archs=()
    have=""
    for _ti in "${!tree_bins[@]}"; do
      tb_archs="$(binary_archs "${tree_bins[$_ti]}")"
      tree_bin_archs+=("$tb_archs")
      have+=" ${tree_bins[$_ti]} (${tb_archs:-unknown})"
    done
    # For each requested architecture, the first fetched binary that has it.
    missing="" picks=() pick_archs=()
    for arch in $archs; do
      pick="" pick_tb_archs=""
      for _ti in "${!tree_bins[@]}"; do
        if [[ " ${tree_bin_archs[$_ti]} " == *" $arch "* ]]; then
          pick="${tree_bins[$_ti]}"
          pick_tb_archs="${tree_bin_archs[$_ti]}"
          break
        fi
      done
      if [[ -n "$pick" ]]; then
        picks+=("$arch=$pick")
        pick_archs+=("$pick_tb_archs")
      else
        missing+=" $arch"
      fi
    done
    if [[ -z "$missing" ]]; then
      mkdir -p "$cache_dir"
      staged="$cache_bin.tmp.$$"
      first="${picks[0]#*=}" one=1
      for p in "${picks[@]}"; do [[ "${p#*=}" == "$first" ]] || one=0; done
      if [[ "$one" -eq 1 ]]; then
        copy_cow "$first" "$staged"
      else
        slices=()
        for _pi in "${!picks[@]}"; do
          p="${picks[$_pi]}"
          arch="${p%%=*}" tree_bin="${p#*=}"
          if [[ "${pick_archs[$_pi]}" == "$arch" ]]; then
            slices+=("$tree_bin")
          else
            lipo "$tree_bin" -thin "$arch" -output "$staged.$arch"
            slices+=("$staged.$arch")
          fi
        done
        lipo -create "${slices[@]}" -output "$staged"
        rm -f "$staged".arm64 "$staged".x86_64
      fi
      chmod 755 "$staged"
      mv -f "$staged" "$cache_bin"
      tree_archs="$(binary_archs "$cache_bin")"; tree_archs="${tree_archs:-$archs}"
      write_acpmux_ref "$cache_bin" "commit=$source_commit" "source=same-tree${have}" "archs=$tree_archs"
      echo "acpmux from the same-tree fetch${have} (no Cargo build)" >&2
    else
      echo "acpmux: the same-tree fetch has no${missing} slice for this build (needs $archs; fetched:${have})." \
        "The cmux-tui artifacts workflow publishes x86_64 only on main and rc/**: build for this Mac alone" \
        "(reload.sh --native-arch, or CMUX_NEXT_ACPMUX_ARCHS=arm64 on Apple silicon), or build universal on the fleet or nx-remote" >&2
    fi
  fi
fi

prism_hydrate="$repo_root/scripts/dev/prism-hydrate-artifacts.py"
prism_acpmux_key="in-tree-${source_commit}${profile_suffix}-${arch_key}"
if [[ ! -x "$cache_bin" && "${CMUX_ACPMUX_NO_PRISM_CACHE:-0}" != 1 && -f "$prism_hydrate" ]] && command -v python3 >/dev/null 2>&1; then
  prism_stage="$(mktemp -d "${TMPDIR:-/tmp}/acpmux-prism-hydrate.XXXXXX")"
  if python3 -I "$prism_hydrate" hydrate --artifact acpmux --repo "$repo_root" --key "$prism_acpmux_key" --dest "$prism_stage" --strict --json >/dev/null 2>&1       && [[ -f "$prism_stage/acpmux" && ! -L "$prism_stage/acpmux" ]]; then
    mkdir -p "$cache_dir"
    chmod 755 "$prism_stage/acpmux"
    staged_prism="$cache_bin.prism.$$"
    copy_cow "$prism_stage/acpmux" "$staged_prism"
    chmod 755 "$staged_prism"
    mv -f "$staged_prism" "$cache_bin"
    write_acpmux_ref "$cache_bin" "commit=$source_commit" "source=prism-cas" "profile=${profile_spec:-release}" "archs=$archs"
    echo "acpmux from prism-cas (no Cargo build)" >&2
  fi
  rm -rf "$prism_stage"
fi

if [[ -x "$cache_bin" ]]; then
  if [[ "$print_path" -eq 1 ]]; then
    printf '%s\n' "$cache_bin"
  else
    echo "acpmux ${source_mode} $arch_key already cached at $cache_bin"
  fi
  deliver_acpmux_output "$cache_bin" "$output"
  exit 0
fi

if [[ "$cached_only" -eq 1 ]]; then
  [[ "$print_path" -eq 1 ]] || echo "error: no cached acpmux for ${source_mode} ${arch_key} at $cache_bin" >&2
  exit 1
fi

build_allowed || {
  echo "error: acpmux is not cached; build it on CI, the fleet or nx-remote, or set CMUX_NEXT_ACPMUX_BIN" >&2
  exit 1
}

# Fleet steps call this script directly, without GitHub's setup-go. Prepare Go
# only on a feature-enabled cache miss, keeping its downloads inside this job.
# Prefer acpmux-standalone (stamps acpmux-build-id in the binary only, leaving libacpmux cached
# across unrelated commits); fall back to acpmux on older trees without acpmux-standalone.
acpmux_pkg="acpmux"
acpmux_bin_args=()
acpmux_manifest="$source_root/cmux-tui/crates/acpmux/Cargo.toml"
if [[ -f "$source_root/cmux-tui/crates/acpmux-standalone/Cargo.toml" ]]; then
  acpmux_pkg="acpmux-standalone"
  acpmux_bin_args=(--bin acpmux-standalone)
  acpmux_manifest="$source_root/cmux-tui/crates/acpmux-standalone/Cargo.toml"
fi
shipping_features="$("$repo_root/scripts/ci/acpmux-build-features.sh" \
  "$acpmux_manifest" aarch64-apple-darwin)"
if [[ -n "$shipping_features" && -z "${LIBTAILSCALE_A:-}" ]]; then
  source "$repo_root/scripts/ci/tailnet-go.sh"
  ensure_tailnet_go "$source_root"
fi

command -v cargo >/dev/null 2>&1 || { echo "error: cargo is required to build acpmux" >&2; exit 1; }

# CARGO_PROFILE_RELEASE_CODEGEN_UNITS does not reach acpmux: cmux-tui/Cargo.toml holds it at one unit
# with a [profile.release.package.acpmux] entry, and cargo reads no environment variable for a package
# entry (cmuxterm-hq docs/handbook/release-build-is-one-thread.md). A `--config` argument does. Without
# it every fast build that set the variable (tools/devbuild, the pool's dev builds, the app compiles'
# miss builds) still compiled the 1M-line acpmux crate as one unit on one thread. The variable is in
# profile_spec above, so the cache entry and target dir already name it.
acpmux_units_config=()
if [[ -n "${CARGO_PROFILE_RELEASE_CODEGEN_UNITS:-}" ]]; then
  acpmux_units_config=(--config "profile.release.package.acpmux.codegen-units=$CARGO_PROFILE_RELEASE_CODEGEN_UNITS")
fi
command -v rustup >/dev/null 2>&1 || { echo "error: rustup is required to provision acpmux targets" >&2; exit 1; }

# HQ marks managed workers explicitly. Public CI and developer invocations keep
# their job-private temporary target directories.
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
# Install the targets into the toolchain cargo actually uses: cmux-tui pins its
# own channel in rust-toolchain.toml, so rustup must run from that directory
# (from the repo root it would provision the default toolchain instead, and the
# x86_64 slice would fail with "can't find crate for core"). Only missing
# targets are added, so a warm toolchain needs no network here.
rust_targets=()
for arch in $archs; do
  rust_targets+=("$([[ "$arch" == arm64 ]] && printf aarch64 || printf x86_64)-apple-darwin")
done
echo "==> ensuring Rust targets ${rust_targets[*]} for the cmux-tui toolchain"
# shellcheck source=scripts/lib/rust-targets.sh
source "$repo_root/scripts/lib/rust-targets.sh"
(cd "$source_root/cmux-tui" && ensure_rust_targets "${rust_targets[@]}")

# acpmux links cmux-tui-core, whose ghostty-vt-sys build script compiles libghostty-vt from the
# ghostty-next submodule with ghostty-next's Zig (0.17, not a Mac's default 0.16). A job that
# reaches this Cargo build without them, the NEXT DEV app compile among them (it checks out no
# submodules and installs only the app's Zig), otherwise panics in that build script ("missing
# build.zig"): NEXT DEV daily runs 46326627258 and 46325925345 (2026-11-30), on a fallback
# cmux-tui tree whose acpmux is another commit's and so is built here (#68808). Nightly installs
# both itself first.
if [[ -z "${CMUX_GHOSTTY_SRC:-}" && ! -f "$source_root/ghostty-next/build.zig" ]]; then
  echo "==> initializing the ghostty-next submodule (libghostty-vt for acpmux)"
  (cd "$source_root" && bash scripts/ci/init-submodule.sh ghostty-next)
fi
if [[ -z "${ZIG:-}" && -n "${CMUX_VT_ZIG:-}" ]]; then
  export ZIG="$CMUX_VT_ZIG"
elif [[ -z "${ZIG:-}" && "${GITHUB_ACTIONS:-}" == true ]]; then
  vt_zig_env="$(mktemp)"
  (cd "$source_root" && GITHUB_ENV="$vt_zig_env" GITHUB_PATH="" GHOSTTY_ZIG_SOURCE=ghostty-next \
    ZIG_FORCE_LOCAL_INSTALL=1 ZIG_PUBLISH_ENV=CMUX_VT_ZIG ./scripts/install-zig-ci.sh) >&2
  ZIG="$(sed -n 's/^CMUX_VT_ZIG=//p' "$vt_zig_env" | tail -1)"
  rm -f "$vt_zig_env"
  [[ -x "$ZIG" ]] || { echo "error: no ghostty-next Zig for libghostty-vt" >&2; exit 1; }
  export ZIG
fi
[[ -n "${ZIG:-}" ]] && echo "==> libghostty-vt zig: $ZIG ($("$ZIG" version 2>/dev/null || echo unknown))"

# A persistent target dir in the tree's own (ignored) cmux-tui/target: the
# next commit of a warm tree or fleet slot compiles incrementally instead of
# all 200+ crates (cx-t3e5). Cargo locks it against concurrent builds.
build_root="${CMUX_NEXT_ACPMUX_TARGET_DIR:-$source_root/cmux-tui/target/acpmux-app}$profile_suffix"
mkdir -p "$build_root" "$cache_dir"
arch_list=()
for arch in $archs; do
  arch_list+=("$arch")
done
built_slices=()
if [[ ${#arch_list[@]} -eq 1 ]]; then
  arch="${arch_list[0]}"
  target="$([[ "$arch" == arm64 ]] && printf aarch64 || printf x86_64)-apple-darwin"
  target_dir="$build_root"
  if [[ -n "$fleet_target_helper" ]]; then
    target_dir="$(fleet_rust_target_dir "acpmux$profile_suffix" "$target" "$source_root/cmux-tui")"
    mkdir -p "$target_dir"
  fi
  if [[ -f "$source_root/scripts/cmux-next/lib/rust-cache-env.sh" ]]; then
    # shellcheck source=lib/rust-cache-env.sh
    source "$source_root/scripts/cmux-next/lib/rust-cache-env.sh"
    cmux_next_rust_cache_env
  fi
  echo "==> building acpmux ($source_mode $source_commit, $target)"
  (cd "$source_root/cmux-tui" && CARGO_TARGET_DIR="$target_dir" cargo build \
    --locked --release --package "$acpmux_pkg" ${acpmux_bin_args[@]+"${acpmux_bin_args[@]}"} --target "$target" \
    ${acpmux_units_config[@]+"${acpmux_units_config[@]}"} $shipping_features)
  slice="$target_dir/$target/release/$acpmux_pkg"
  [[ -x "$slice" ]] || { echo "error: cargo did not produce $slice" >&2; exit 1; }
  built_slices+=("$slice")
else
  # Multi-arch universal build: compile each target slice concurrently with its
  # own Cargo target dir (avoiding .cargo-lock serialization) and isolated
  # ZIG_LOCAL_CACHE_DIR (preventing ghostty-vt-sys concurrent .zig-cache races).
  build_logs="$(mktemp -d "${TMPDIR:-/tmp}/cmux-acpmux-build.XXXXXX")"
  trap 'rm -rf "$build_logs"' EXIT
  pids=()
  for arch in "${arch_list[@]}"; do
    target="$([[ "$arch" == arm64 ]] && printf aarch64 || printf x86_64)-apple-darwin"
    if [[ -n "$fleet_target_helper" ]]; then
      target_dir="$(fleet_rust_target_dir "acpmux$profile_suffix" "$target" "$source_root/cmux-tui")"
    else
      target_dir="$build_root/$target"
    fi
    zig_cache="$target_dir/zig-cache"
    mkdir -p "$target_dir" "$zig_cache"
    slice="$target_dir/$target/release/$acpmux_pkg"
    built_slices+=("$slice")
    if [[ -f "$source_root/scripts/cmux-next/lib/rust-cache-env.sh" ]]; then
      # shellcheck source=lib/rust-cache-env.sh
      source "$source_root/scripts/cmux-next/lib/rust-cache-env.sh"
      cmux_next_rust_cache_env
    fi
    echo "==> building acpmux ($source_mode $source_commit, $target) [parallel]"
    (
      rc=0
      (cd "$source_root/cmux-tui" && CARGO_TARGET_DIR="$target_dir" ZIG_LOCAL_CACHE_DIR="$zig_cache" cargo build \
        --locked --release --package "$acpmux_pkg" ${acpmux_bin_args[@]+"${acpmux_bin_args[@]}"} --target "$target" \
        ${acpmux_units_config[@]+"${acpmux_units_config[@]}"} $shipping_features) \
        > "$build_logs/$arch.log" 2>&1 || rc=$?
      printf '%s\n' "$rc" > "$build_logs/$arch.rc"
    ) &
    pids+=("$!")
  done
  for pid in "${pids[@]}"; do
    wait "$pid" || true
  done
  build_failed=0
  for arch in "${arch_list[@]}"; do
    rc=1
    [[ -s "$build_logs/$arch.rc" ]] && read -r rc < "$build_logs/$arch.rc"
    [[ ! -s "$build_logs/$arch.log" ]] || cat "$build_logs/$arch.log"
    if [[ "$rc" -ne 0 ]]; then
      echo "error: acpmux $arch cargo build failed (exit $rc)" >&2
      build_failed="$rc"
    fi
  done
  if [[ "$build_failed" -ne 0 ]]; then
    exit "$build_failed"
  fi
  for slice in "${built_slices[@]}"; do
    [[ -x "$slice" ]] || { echo "error: cargo did not produce $slice" >&2; exit 1; }
  done
fi

staged="$cache_bin.tmp.$$"
rm -f "$staged"
if [[ ${#built_slices[@]} -eq 1 ]]; then
  copy_cow "${built_slices[0]}" "$staged"
else
  command -v lipo >/dev/null 2>&1 || { echo "error: lipo is required for a universal acpmux" >&2; exit 1; }
  lipo -create "${built_slices[@]}" -output "$staged"
fi
chmod 755 "$staged"
mv -f "$staged" "$cache_bin"
write_acpmux_ref "$cache_bin" "commit=$source_commit" "source=$source_mode" "profile=${profile_spec:-release}" "archs=$archs"
if [[ "${CMUX_ACPMUX_NO_PRISM_CACHE:-0}" != 1 && -f "$prism_hydrate" ]] && command -v python3 >/dev/null 2>&1; then
  prism_pub_dir="$(mktemp -d "${TMPDIR:-/tmp}/acpmux-prism-pub.XXXXXX")"
  copy_cow "$cache_bin" "$prism_pub_dir/acpmux" 2>/dev/null || cp -f "$cache_bin" "$prism_pub_dir/acpmux" || true
  chmod 755 "$prism_pub_dir/acpmux" 2>/dev/null || true
  python3 -I "$prism_hydrate" publish --artifact acpmux --repo "$repo_root" --key "$prism_acpmux_key" --src "$prism_pub_dir" --json >/dev/null 2>&1 || true
  rm -rf "$prism_pub_dir"
fi

if [[ -n "$output" && "$output" != "$cache_bin" ]]; then
  deliver_acpmux_output "$cache_bin" "$output"
  [[ "$print_path" -eq 1 ]] && printf '%s\n' "$output"
  echo "built acpmux at $output"
elif [[ "$print_path" -eq 1 ]]; then
  printf '%s\n' "$cache_bin"
else
  echo "built acpmux at $cache_bin"
fi
