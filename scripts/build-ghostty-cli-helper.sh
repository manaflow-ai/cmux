#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: ./scripts/build-ghostty-cli-helper.sh [--universal | --target <zig-target>] --output <path>

Options:
  --universal      Build a universal macOS helper (arm64 + x86_64).
  --target <triple>
                   Build a single target, e.g. `aarch64-macos` or `x86_64-macos`.
  --output <path>  Destination path for the built helper.

Environment:
  CMUX_GHOSTTY_HELPER_CACHE_DIR
                   Override the local helper cache directory.
  CMUX_DISABLE_GHOSTTY_HELPER_CACHE=1
                   Disable cache reads and writes for this invocation.
EOF
}

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
GHOSTTY_DIR="$REPO_ROOT/ghostty"
# shellcheck source=ghostty-zig-version.sh
source "$SCRIPT_DIR/ghostty-zig-version.sh"

ZIG_REQUIRED="${ZIG_REQUIRED:-$(ghostty_minimum_zig_version "$REPO_ROOT")}"

OUTPUT_PATH=""
TARGET_TRIPLE=""
UNIVERSAL="false"
if [[ -n "${CMUX_GHOSTTY_HELPER_CACHE_DIR:-}" ]]; then
  CACHE_ROOT="$CMUX_GHOSTTY_HELPER_CACHE_DIR"
elif [[ -n "${HOME:-}" ]]; then
  CACHE_ROOT="$HOME/Library/Caches/cmux/ghostty-cli-helper"
else
  CACHE_ROOT=""
fi
CACHE_SCHEMA="ghostty-cli-helper-cache-v1"

zig_binary_arch() {
  local zig_path="$1"
  file "$zig_path" 2>/dev/null | grep -oE '(arm64|x86_64)' | head -1 || true
}

target_arch_for_triple() {
  case "${1:-}" in
    aarch64-macos) echo "arm64" ;;
    x86_64-macos) echo "x86_64" ;;
  esac
}

ghostty_cache_is_safe() {
  [[ -n "$CACHE_ROOT" ]] || return 1
  [[ "${CMUX_DISABLE_GHOSTTY_HELPER_CACHE:-0}" != "1" ]] || return 1
  [[ -d "$GHOSTTY_DIR/.git" || -f "$GHOSTTY_DIR/.git" ]] || return 1
  # A dirty or caller-owned Ghostty tree must never be substituted by a
  # revision-only cache entry. Ignored Zig build output is intentionally fine.
  git -C "$GHOSTTY_DIR" diff --quiet HEAD -- . || return 1
  [[ -z "$(git -C "$GHOSTTY_DIR" ls-files --others --exclude-standard)" ]] || return 1
  return 0
}

ghostty_cache_metadata() {
  local zig_bin="$1"
  local target="$2"
  local effective_target="$3"
  local zig_version zig_fingerprint ghostty_sha script_sha sdk_version host_version host_arch
  zig_version="$($zig_bin version 2>/dev/null || true)"
  zig_fingerprint="$(shasum -a 256 "$zig_bin" 2>/dev/null | awk '{print $1}')"
  ghostty_sha="$(git -C "$GHOSTTY_DIR" rev-parse HEAD)"
  script_sha="$(shasum -a 256 "$SCRIPT_DIR/build-ghostty-cli-helper.sh" | awk '{print $1}')"
  sdk_version="$(xcrun --sdk macosx --show-sdk-version 2>/dev/null || echo unknown)"
  host_version="$(sw_vers -productVersion 2>/dev/null || echo unknown)"
  host_arch="$(uname -m)"
  cat <<EOF
$CACHE_SCHEMA
ghostty=$ghostty_sha
script=$script_sha
zig_version=$zig_version
zig_sha256=$zig_fingerprint
requested_target=${target:-native}
effective_target=${effective_target:-native}
sdk=$sdk_version
macos=$host_version
host_arch=$host_arch
EOF
}

ghostty_cache_install_if_valid() {
  local cache_bin="$1"
  local cache_manifest="$2"
  local metadata="$3"
  local prefix="$4"
  local cached_metadata cached_sha expected_sha tmp_binary
  [[ -x "$cache_bin" && -f "$cache_manifest" ]] || return 1
  cached_metadata="$(sed '/^binary_sha256=/d' "$cache_manifest" 2>/dev/null || true)"
  [[ "$cached_metadata" == "$metadata" ]] || return 1
  cached_sha="$(sed -n 's/^binary_sha256=//p' "$cache_manifest" 2>/dev/null || true)"
  [[ -n "$cached_sha" ]] || return 1
  mkdir -p "$prefix/bin" || return 1
  tmp_binary="$(mktemp "$prefix/bin/.ghostty.XXXXXX")" || return 1
  # Validate the copied bytes, then publish that exact file. A concurrent
  # cache writer must not replace the bytes between validation and install.
  if ! install -m 755 "$cache_bin" "$tmp_binary" ||
     ! expected_sha="$(shasum -a 256 "$tmp_binary" 2>/dev/null | awk '{print $1}')" ||
     [[ "$cached_sha" != "$expected_sha" ]] ||
     ! mv -f "$tmp_binary" "$prefix/bin/ghostty"; then
    rm -f "$tmp_binary"
    return 1
  fi
  echo "Reusing cached Ghostty CLI helper"
  return 0
}

ghostty_cache_publish() {
  local cache_dir="$1"
  local metadata="$2"
  local binary="$3"
  local cache_bin="$cache_dir/ghostty"
  local cache_manifest="$cache_dir/manifest"
  local tmp_binary tmp_manifest binary_sha
  mkdir -p "$cache_dir" || return 1
  tmp_binary="$(mktemp "$cache_dir/.ghostty.XXXXXX")" || return 1
  tmp_manifest="$(mktemp "$cache_dir/.manifest.XXXXXX")" || {
    rm -f "$tmp_binary"
    return 1
  }
  # These functions are called in conditionals, which disable Bash errexit.
  # Check every operation explicitly; publication remains best effort.
  if ! install -m 755 "$binary" "$tmp_binary" ||
     ! binary_sha="$(shasum -a 256 "$tmp_binary" | awk '{print $1}')" ||
     [[ -z "$binary_sha" ]] ||
     ! printf '%s\nbinary_sha256=%s' "$metadata" "$binary_sha" > "$tmp_manifest" ||
     ! mv -f "$tmp_binary" "$cache_bin" ||
     ! mv -f "$tmp_manifest" "$cache_manifest"; then
    rm -f "$tmp_binary" "$tmp_manifest"
    return 1
  fi
}

# Real host arch, accounting for Rosetta where `uname -m` reports x86_64 on
# Apple Silicon. Used so the default single-arch stub targets the true host.
detected_host_arch() {
  local host_arch=""
  case "$(uname -m)" in
    arm64 | aarch64) host_arch="arm64" ;;
    x86_64) host_arch="x86_64" ;;
  esac
  if [[ "$host_arch" == "x86_64" && "$(sysctl -in hw.optional.arm64 2>/dev/null || echo 0)" == "1" ]]; then
    host_arch="arm64"
  fi
  echo "$host_arch"
}

zig_has_required_version() {
  local zig_path="$1"
  [[ -x "$zig_path" ]] || return 1
  [[ "$("$zig_path" version 2>/dev/null || true)" == "$ZIG_REQUIRED" ]]
}

select_zig_for_target() {
  local target="${1:-}"
  local desired_arch
  desired_arch="$(target_arch_for_triple "$target")"
  local host_arch
  host_arch="$(detected_host_arch)"

  if [[ -n "${CMUX_ZIG:-}" ]]; then
    if [[ ! -x "$CMUX_ZIG" ]]; then
      echo "error: CMUX_ZIG is not executable: $CMUX_ZIG" >&2
      return 1
    fi
    if ! zig_has_required_version "$CMUX_ZIG"; then
      echo "error: CMUX_ZIG must be zig ${ZIG_REQUIRED}: $CMUX_ZIG" >&2
      return 1
    fi
    echo "$CMUX_ZIG"
    return 0
  fi

  local -a candidates=()
  # Prefer Apple Silicon Homebrew Zig on macOS runners. Some CI shells expose
  # /usr/local/bin first or run under Rosetta, but the x86_64 Zig link path can
  # fail against newer macOS SDKs while arm64 Zig cross-compiles both slices.
  candidates+=("/opt/homebrew/bin/zig")
  local path_zig=""
  path_zig="$(command -v zig 2>/dev/null || true)"
  [[ -n "$path_zig" ]] && candidates+=("$path_zig")
  candidates+=("/usr/local/bin/zig")
  # The build fleet keeps each pinned Zig side by side in its tools directory
  # (tools/bin/zig is the newest). A fleet Mac without Homebrew's Zig of this
  # version still has it there; without this a pair-e2e stopped with
  # "zig 0.16.0 is required" while tools/zig-0.16.0/zig was on disk (2026-12-04).
  candidates+=("${CMUX_FLEET_TOOLS:-/Users/Shared/cmux-build-fleet/tools}/zig-${ZIG_REQUIRED}/zig")

  local fallback=""
  local host_match=""
  local desired_match=""
  local apple_silicon_match=""
  local seen=" "
  local candidate=""
  local canonical=""
  local arch=""
  for candidate in ${candidates[@]+"${candidates[@]}"}; do
    [[ -x "$candidate" ]] || continue
    canonical="$(cd "$(dirname "$candidate")" && pwd)/$(basename "$candidate")"
    [[ "$seen" == *" $canonical "* ]] && continue
    seen="${seen}${canonical} "
    zig_has_required_version "$canonical" || continue
    [[ -z "$fallback" ]] && fallback="$canonical"
    arch="$(zig_binary_arch "$canonical")"
    if [[ -z "$apple_silicon_match" && "$arch" == "arm64" ]]; then
      apple_silicon_match="$canonical"
    fi
    if [[ -n "$host_arch" && -z "$host_match" && "$arch" == "$host_arch" ]]; then
      host_match="$canonical"
    fi
    if [[ -n "$desired_arch" && -z "$desired_match" && "$arch" == "$desired_arch" ]]; then
      desired_match="$canonical"
    fi
  done

  # Prefer the arm64 Zig when it exists because it can cross-compile the x86_64
  # helper slice and avoids Rosetta linker failures on macOS CI runners.
  if [[ -n "$apple_silicon_match" ]]; then
    echo "$apple_silicon_match"
    return 0
  fi

  if [[ -n "$desired_match" ]]; then
    echo "$desired_match"
    return 0
  fi

  if [[ -n "$host_match" ]]; then
    echo "$host_match"
    return 0
  fi

  if [[ -n "$fallback" ]]; then
    echo "$fallback"
    return 0
  fi

  echo "error: zig ${ZIG_REQUIRED} is required to build the Ghostty CLI helper" >&2
  return 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --universal)
      UNIVERSAL="true"
      shift
      ;;
    --target)
      TARGET_TRIPLE="${2:-}"
      shift 2
      ;;
    --output)
      OUTPUT_PATH="${2:-}"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [[ -z "$OUTPUT_PATH" ]]; then
  echo "Missing required --output path" >&2
  usage >&2
  exit 1
fi

if [[ "$UNIVERSAL" == "true" && -n "$TARGET_TRIPLE" ]]; then
  echo "--universal and --target are mutually exclusive" >&2
  usage >&2
  exit 1
fi

if [[ -n "$TARGET_TRIPLE" ]]; then
  case "$TARGET_TRIPLE" in
    aarch64-macos|x86_64-macos)
      ;;
    *)
      echo "Unsupported --target value: $TARGET_TRIPLE" >&2
      exit 1
      ;;
  esac
fi

write_macho_stub() {
  local output="$1"
  local clang_target="$2"
  local tmp_dir="$3"
  local source="$tmp_dir/ghostty-stub.c"
  cat > "$source" <<'EOF'
#include <stdio.h>

int main(int argc, char **argv) {
  (void)argc;
  (void)argv;
  fputs("ghostty CLI helper stub (zig build skipped)\n", stderr);
  return 1;
}
EOF
  xcrun clang -target "$clang_target" -mmacosx-version-min=14.0 "$source" -o "$output"
}

# Allow CI to skip the Zig helper build where only a valid app bundle shape is
# required. The stub is a Mach-O binary so architecture validation still checks
# the bundle layout and slices instead of accepting a shell script placeholder.
if [[ "${CMUX_SKIP_ZIG_BUILD:-}" == "1" ]]; then
  echo "Skipping zig CLI helper build (CMUX_SKIP_ZIG_BUILD=1)"
  mkdir -p "$(dirname "$OUTPUT_PATH")"
  STUB_TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cmux-ghostty-helper-stub.XXXXXX")"
  trap 'rm -rf "$STUB_TMP_DIR"' EXIT
  if [[ "$UNIVERSAL" == "true" ]]; then
    write_macho_stub "$STUB_TMP_DIR/ghostty-arm64" "arm64-apple-macos14" "$STUB_TMP_DIR"
    write_macho_stub "$STUB_TMP_DIR/ghostty-x86_64" "x86_64-apple-macos14" "$STUB_TMP_DIR"
    /usr/bin/lipo -create "$STUB_TMP_DIR/ghostty-arm64" "$STUB_TMP_DIR/ghostty-x86_64" -output "$OUTPUT_PATH"
  else
    case "$TARGET_TRIPLE" in
      aarch64-macos) write_macho_stub "$OUTPUT_PATH" "arm64-apple-macos14" "$STUB_TMP_DIR" ;;
      x86_64-macos) write_macho_stub "$OUTPUT_PATH" "x86_64-apple-macos14" "$STUB_TMP_DIR" ;;
      *) write_macho_stub "$OUTPUT_PATH" "$(detected_host_arch)-apple-macos14" "$STUB_TMP_DIR" ;;
    esac
  fi
  chmod +x "$OUTPUT_PATH"
  exit 0
fi

if [[ ! -f "$GHOSTTY_DIR/build.zig" ]]; then
  echo "error: Ghostty submodule is missing at $GHOSTTY_DIR" >&2
  exit 1
fi

# Every Ghostty package comes from our mirror before Zig builds, under
# zig-fetch-all.sh's bounded retries, never from a live fetch inside the build.
# The nightly-next run 45594076083 built the helper on a cold package cache
# (its "Cache Zig packages" restore missed), and Zig's own fetch of glslang from
# deps.files.ghostty.org failed once with TlsInitializationFailed: no retry, a
# red nightly. In CI (CI=true) the seed is mirror-only and a failure stops here,
# named; on a dev Mac a failed prefetch leaves the build to fetch on its own.
# CMUX_GHOSTTY_HELPER_PREFETCH=0 skips it. Once per run: every slice reads the
# same packages.
GHOSTTY_PACKAGES_PREFETCHED=0
prefetch_ghostty_packages() {
  local zig_bin="$1"
  [[ "$GHOSTTY_PACKAGES_PREFETCHED" == 0 ]] || return 0
  GHOSTTY_PACKAGES_PREFETCHED=1
  [[ "${CMUX_GHOSTTY_HELPER_PREFETCH:-1}" != 0 ]] || return 0
  if env -u SDKROOT ZIG="$zig_bin" "$SCRIPT_DIR/cmux-next/zig-fetch-all.sh" "$GHOSTTY_DIR"; then
    return 0
  fi
  if [[ "${CI:-}" == true ]]; then
    echo "error: could not put Ghostty's Zig packages in the cache from the mirror" >&2
    exit 1
  fi
  echo "warning: Ghostty Zig package prefetch failed; the build fetches what it lacks" >&2
}

# PATH with only the directories this user can search. Zig looks up every
# program a build step runs through PATH, and an entry it may not search makes
# the lookup end in AccessDenied instead of "not found". zig-objc links the
# system library "objc", so the ghostty exe's compile runs `pkg-config
# --list-all`; no fleet Mac has pkg-config, and Zig 0.16 falls back to -lobjc
# only when that lookup says FileNotFound. With an unsearchable entry the
# compile fails with a bare "error: AccessDenied". A CI step that runs as
# another account than the one whose home directories are on its PATH hits
# exactly that: every such pair-e2e that built the helper failed this way
# (2026-12-03/04). An entry this user may not search holds no program it can
# run, so dropping it changes nothing else.
searchable_path() {
  local entry kept=""
  local -a entries=()
  IFS=: read -r -a entries <<< "${PATH:-}"
  for entry in ${entries[@]+"${entries[@]}"}; do
    [[ -n "$entry" && -d "$entry" && -x "$entry" ]] || continue
    kept="${kept:+$kept:}$entry"
  done
  printf '%s\n' "$kept"
}

build_helper() {
  local prefix="$1"
  local target="${2:-}"
  local zig_bin
  if ! zig_bin="$(select_zig_for_target "$target")"; then
    exit 1
  fi
  local zig_arch
  zig_arch="$(zig_binary_arch "$zig_bin")"
  local desired_arch
  desired_arch="$(target_arch_for_triple "$target")"
  local effective_target="$target"
  if [[ -n "$desired_arch" && "$zig_arch" == "$desired_arch" ]]; then
    # Native compilation avoids Zig 0.15.x cross-linker failures against newer
    # macOS SDKs while still producing the requested helper architecture.
    effective_target=""
  fi

  local cache_enabled=0
  local cache_dir=""
  local cache_metadata=""
  if ghostty_cache_is_safe; then
    cache_enabled=1
    cache_metadata="$(ghostty_cache_metadata "$zig_bin" "$target" "$effective_target")"
    local cache_key
    cache_key="$(printf '%s' "$cache_metadata" | shasum -a 256 | awk '{print $1}')"
    cache_dir="$CACHE_ROOT/$cache_key"
    if ghostty_cache_install_if_valid \
      "$cache_dir/ghostty" "$cache_dir/manifest" "$cache_metadata" "$prefix"; then
      return 0
    fi
  fi

  local args=(
    "$zig_bin"
    build
    cli-helper
    -Dapp-runtime=none
    -Dcrash-report-subdir=cmux/crash
    # -Di18n=false: cmux ships no Ghostty .mo catalogs, and with i18n on the
    # helper statically links GNU libintl (LGPL-2.1-or-later). The release
    # check scripts/verify_app_libintl.py fails if libintl is shipped.
    -Di18n=false
    -Demit-macos-app=false
    -Demit-xcframework=false
    # No build fetches packages it does not use, so each source archive equals
    # the real fetch list: the helper never installs the iTerm2 theme set
    # (the app ships its own checked-in themes, Resources/ghostty/themes).
    -Demit-themes=false
    -Doptimize=ReleaseFast
    --prefix
    "$prefix"
  )

  if [[ -n "$effective_target" ]]; then
    args+=("-Dtarget=$effective_target")
  fi

  prefetch_ghostty_packages "$zig_bin"
  echo "Building Ghostty CLI helper with $zig_bin${target:+ for $target}"
  (
    cd "$GHOSTTY_DIR"
    # Zig 0.15.x treats SDKROOT as a sysroot override. Xcode exports SDKROOT to
    # the macOS SDK, which makes Zig look for SDK paths under that SDK again and
    # leaves build-runner binaries unlinked against libSystem on a cold cache.
    # searchable_path: see there.
    env -u SDKROOT PATH="$(searchable_path)" "${args[@]}"
  )

  [[ -x "$prefix/bin/ghostty" ]] || {
    echo "error: Zig did not produce a Ghostty CLI helper at $prefix/bin/ghostty" >&2
    return 1
  }
  if [[ "$cache_enabled" -eq 1 ]]; then
    if ! ghostty_cache_publish "$cache_dir" "$cache_metadata" "$prefix/bin/ghostty"; then
      echo "warning: unable to publish Ghostty CLI helper cache; continuing with built helper" >&2
    fi
  fi
}

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cmux-ghostty-helper.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

mkdir -p "$(dirname "$OUTPUT_PATH")"

if [[ "$UNIVERSAL" == "true" ]]; then
  ARM64_PREFIX="$TMP_DIR/arm64"
  X86_PREFIX="$TMP_DIR/x86_64"
  NATIVE_ZIG="$(select_zig_for_target "")"
  ZIG_ARCH="$(zig_binary_arch "$NATIVE_ZIG")"
  if [[ "$ZIG_ARCH" == "arm64" ]]; then
    build_helper "$ARM64_PREFIX" ""
    build_helper "$X86_PREFIX" "x86_64-macos"
  elif [[ "$ZIG_ARCH" == "x86_64" ]]; then
    build_helper "$ARM64_PREFIX" "aarch64-macos"
    build_helper "$X86_PREFIX" ""
  else
    build_helper "$ARM64_PREFIX" "aarch64-macos"
    build_helper "$X86_PREFIX" "x86_64-macos"
  fi
  /usr/bin/lipo -create \
    "$ARM64_PREFIX/bin/ghostty" \
    "$X86_PREFIX/bin/ghostty" \
    -output "$OUTPUT_PATH"
else
  SINGLE_PREFIX="$TMP_DIR/single"
  build_helper "$SINGLE_PREFIX" "$TARGET_TRIPLE"
  install -m 755 "$SINGLE_PREFIX/bin/ghostty" "$OUTPUT_PATH"
fi

chmod +x "$OUTPUT_PATH"
