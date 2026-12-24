#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: ./scripts/build-ghostty-cli-helper.sh [--universal | --target <zig-target>] [--cache-only] --output <path>

Options:
  --universal      Build a universal macOS helper (arm64 + x86_64).
  --target <triple>
                   Build a single target, e.g. `aarch64-macos` or `x86_64-macos`.
  --output <path>  Destination path for the built helper.
  --cache-only     Use the validated local cache, with exit 2 on a miss.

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
CACHE_ONLY="false"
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

_CACHED_ZIG_SHA_PATH=""
_CACHED_ZIG_SHA_VAL=""
ensure_zig_fingerprint() {
  local zig_bin="$1"
  if [[ "$_CACHED_ZIG_SHA_PATH" != "$zig_bin" || -z "$_CACHED_ZIG_SHA_VAL" ]]; then
    _CACHED_ZIG_SHA_PATH="$zig_bin"
    _CACHED_ZIG_SHA_VAL="$(shasum -a 256 "$zig_bin" 2>/dev/null | awk '{print $1}')"
  fi
}

ghostty_cache_metadata() {
  local zig_bin="$1"
  local target="$2"
  local effective_target="$3"
  local zig_version zig_fingerprint ghostty_sha script_sha sdk_version host_version host_arch
  zig_version="$($zig_bin version 2>/dev/null || true)"
  if [[ "$_CACHED_ZIG_SHA_PATH" == "$zig_bin" && -n "$_CACHED_ZIG_SHA_VAL" ]]; then
    zig_fingerprint="$_CACHED_ZIG_SHA_VAL"
  else
    zig_fingerprint="$(shasum -a 256 "$zig_bin" 2>/dev/null | awk '{print $1}')"
  fi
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
  [[ -x "$cache_bin" && -f "$cache_manifest" ]] || return 1
  # Validate manifest, stream-copy bytes while hashing in one pass, then atomically publish.
  if ! python3 -I - "$cache_bin" "$cache_manifest" "$metadata" "$prefix" <<'PY'
import hashlib, os, sys, tempfile

cache_bin, cache_manifest, expected_meta, prefix = sys.argv[1:5]
try:
    with open(cache_manifest, "r", encoding="utf-8") as f:
        lines = f.read().splitlines()
except OSError:
    sys.exit(1)
meta_lines = []
cached_sha = ""
for line in lines:
    if line.startswith("binary_sha256="):
        cached_sha = line[len("binary_sha256="):]
    else:
        meta_lines.append(line)
if "\n".join(meta_lines) != expected_meta or not cached_sha:
    sys.exit(1)
bin_dir = os.path.join(prefix, "bin")
os.makedirs(bin_dir, exist_ok=True)
fd, tmp_path = tempfile.mkstemp(prefix=".ghostty.", dir=bin_dir)
try:
    h = hashlib.sha256()
    with open(cache_bin, "rb") as src, os.fdopen(fd, "wb") as dst:
        while True:
            chunk = src.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
            dst.write(chunk)
    if h.hexdigest() != cached_sha:
        os.unlink(tmp_path)
        sys.exit(1)
    os.chmod(tmp_path, 0o755)
    os.replace(tmp_path, os.path.join(bin_dir, "ghostty"))
except Exception:
    try:
        os.unlink(tmp_path)
    except OSError:
        pass
    sys.exit(1)
PY
  then
    return 1
  fi
  echo "Reusing cached Ghostty CLI helper"
  return 0
}

ghostty_cache_publish() {
  local cache_dir="$1"
  local metadata="$2"
  local binary="$3"
  # Single-pass streaming copy + SHA-256 + atomic publish (no double read of the helper binary).
  python3 -I - "$cache_dir" "$metadata" "$binary" <<'PY'
import hashlib, os, sys, tempfile

cache_dir, metadata, binary = sys.argv[1:4]
try:
    os.makedirs(cache_dir, exist_ok=True)
except OSError:
    sys.exit(1)
tmp_bin = None
tmp_man = None
try:
    fd, tmp_bin = tempfile.mkstemp(prefix=".ghostty.", dir=cache_dir)
    h = hashlib.sha256()
    with open(binary, "rb") as src, os.fdopen(fd, "wb") as dst:
        while True:
            chunk = src.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
            dst.write(chunk)
    digest = h.hexdigest()
    os.chmod(tmp_bin, 0o755)
    mfd, tmp_man = tempfile.mkstemp(prefix=".manifest.", dir=cache_dir)
    with os.fdopen(mfd, "w", encoding="utf-8") as mf:
        mf.write(f"{metadata}\nbinary_sha256={digest}")
    os.replace(tmp_bin, os.path.join(cache_dir, "ghostty"))
    tmp_bin = None
    os.replace(tmp_man, os.path.join(cache_dir, "manifest"))
    tmp_man = None
except Exception:
    for p in (tmp_bin, tmp_man):
        if p:
            try:
                os.unlink(p)
            except OSError:
                pass
    sys.exit(1)
PY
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
    if zig_has_required_version "$CMUX_ZIG"; then
      echo "$CMUX_ZIG"
      return 0
    fi
    # CMUX_ZIG also names ghostty-next's pin for ghostty-vt-sys (media_pinned_zig.sh; the live code seed
    # exports 0.17 for its cmux-tui client build), while this helper builds ghostty/ with its own series.
    # Look for that series instead of failing the whole reload (seed job 150954081744).
    echo "warning: CMUX_ZIG is zig $("$CMUX_ZIG" version 2>/dev/null || echo '?'), not ${ZIG_REQUIRED}: looking for zig ${ZIG_REQUIRED} on PATH" >&2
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
    --cache-only)
      CACHE_ONLY="true"
      shift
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
  [[ "$CACHE_ONLY" == "false" ]] || exit 2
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

# On an upstream RC push the private seed is the only reusable release input.
# A capable host builds both slices afresh on drift. Other nightlies, old hosts
# and local builds retain the original helper cache and its contents.
if [[ "$UNIVERSAL" == true && "$CACHE_ONLY" == false && "$OUTPUT_PATH" == nightly-helper/ghostty &&
      "${GITHUB_JOB:-}" == build-nightly-ghostty-cli-helper && "${GITHUB_EVENT_NAME:-}" == push &&
      "${GITHUB_REPOSITORY:-}" == manaflow-ai/cmux && "${GITHUB_REF:-}" == refs/heads/rc/* ]]; then
  if python3 -I "$SCRIPT_DIR/cmux-next/release_ghostty_stage.py" nightly; then
    chmod +x "$OUTPUT_PATH"
    exit 0
  elif [[ "$?" == 1 ]]; then
    CMUX_DISABLE_GHOSTTY_HELPER_CACHE=1
  fi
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

USED_CACHED_SLICE=false
_PREP_NEED_BUILD=0
_PREP_ZIG_BIN=""
_PREP_EFFECTIVE_TARGET=""
_PREP_CACHE_ENABLED=0
_PREP_CACHE_DIR=""
_PREP_CACHE_METADATA=""

prepare_helper_slice() {
  local prefix="$1"
  local target="${2:-}"
  _PREP_NEED_BUILD=0
  _PREP_ZIG_BIN=""
  _PREP_EFFECTIVE_TARGET=""
  _PREP_CACHE_ENABLED=0
  _PREP_CACHE_DIR=""
  _PREP_CACHE_METADATA=""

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
    ensure_zig_fingerprint "$zig_bin"
    cache_metadata="$(ghostty_cache_metadata "$zig_bin" "$target" "$effective_target")"
    local cache_key
    cache_key="$(printf '%s' "$cache_metadata" | shasum -a 256 | awk '{print $1}')"
    cache_dir="$CACHE_ROOT/$cache_key"
    if ghostty_cache_install_if_valid \
      "$cache_dir/ghostty" "$cache_dir/manifest" "$cache_metadata" "$prefix"; then
      USED_CACHED_SLICE=true
      return 0
    fi
  fi
  [[ "$CACHE_ONLY" == "false" ]] || return 2

  _PREP_NEED_BUILD=1
  _PREP_ZIG_BIN="$zig_bin"
  _PREP_EFFECTIVE_TARGET="$effective_target"
  _PREP_CACHE_ENABLED="$cache_enabled"
  _PREP_CACHE_DIR="$cache_dir"
  _PREP_CACHE_METADATA="$cache_metadata"
}

run_helper_zig_build() {
  local prefix="$1"
  local target="$2"
  local zig_bin="$3"
  local effective_target="$4"
  local cache_enabled="$5"
  local cache_dir="$6"
  local cache_metadata="$7"
  local zig_local_cache="${8:-}"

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

  echo "Building Ghostty CLI helper with $zig_bin${target:+ for $target}"
  (
    cd "$GHOSTTY_DIR"
    # Zig 0.15.x treats SDKROOT as a sysroot override. Xcode exports SDKROOT to
    # the macOS SDK, which makes Zig look for SDK paths under that SDK again and
    # leaves build-runner binaries unlinked against libSystem on a cold cache.
    if [[ -n "$zig_local_cache" ]]; then
      mkdir -p "$zig_local_cache"
      env -u SDKROOT ZIG_LOCAL_CACHE_DIR="$zig_local_cache" "${args[@]}"
    else
      env -u SDKROOT "${args[@]}"
    fi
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

build_helper() {
  local prefix="$1"
  local target="${2:-}"
  prepare_helper_slice "$prefix" "$target"
  if [[ "$_PREP_NEED_BUILD" -eq 0 ]]; then
    return 0
  fi
  prefetch_ghostty_packages "$_PREP_ZIG_BIN"
  run_helper_zig_build "$prefix" "$target" "$_PREP_ZIG_BIN" "$_PREP_EFFECTIVE_TARGET" \
    "$_PREP_CACHE_ENABLED" "$_PREP_CACHE_DIR" "$_PREP_CACHE_METADATA"
}

deliver_ghostty_output() {
  local staged="$1" dst="$2"
  if [[ -f "$dst" && ! -L "$dst" && -x "$dst" ]] && cmp -s "$staged" "$dst"; then
    return 0
  fi
  local tmp_dst="$dst.tmp.$$"
  install -m 755 "$staged" "$tmp_dst"
  mv -f "$tmp_dst" "$dst"
}

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cmux-ghostty-helper.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

mkdir -p "$(dirname "$OUTPUT_PATH")"
STAGED_OUT="$TMP_DIR/out"

if [[ "$UNIVERSAL" == "true" ]]; then
  ARM64_PREFIX="$TMP_DIR/arm64"
  X86_PREFIX="$TMP_DIR/x86_64"
  NATIVE_ZIG="$(select_zig_for_target "")"
  ZIG_ARCH="$(zig_binary_arch "$NATIVE_ZIG")"
  if [[ "$ZIG_ARCH" == "arm64" ]]; then
    ARM64_TARGET=""
    X86_TARGET="x86_64-macos"
  elif [[ "$ZIG_ARCH" == "x86_64" ]]; then
    ARM64_TARGET="aarch64-macos"
    X86_TARGET=""
  else
    ARM64_TARGET="aarch64-macos"
    X86_TARGET="x86_64-macos"
  fi

  prepare_helper_slice "$ARM64_PREFIX" "$ARM64_TARGET"
  arm64_need="$_PREP_NEED_BUILD"
  arm64_zig="$_PREP_ZIG_BIN"
  arm64_eff="$_PREP_EFFECTIVE_TARGET"
  arm64_ce="$_PREP_CACHE_ENABLED"
  arm64_cd="$_PREP_CACHE_DIR"
  arm64_cm="$_PREP_CACHE_METADATA"

  prepare_helper_slice "$X86_PREFIX" "$X86_TARGET"
  x86_need="$_PREP_NEED_BUILD"
  x86_zig="$_PREP_ZIG_BIN"
  x86_eff="$_PREP_EFFECTIVE_TARGET"
  x86_ce="$_PREP_CACHE_ENABLED"
  x86_cd="$_PREP_CACHE_DIR"
  x86_cm="$_PREP_CACHE_METADATA"

  if [[ "$arm64_need" -eq 1 && "$x86_need" -eq 1 ]]; then
    prefetch_ghostty_packages "$arm64_zig"
    if [[ "$x86_zig" != "$arm64_zig" ]]; then
      GHOSTTY_PACKAGES_PREFETCHED=0
      prefetch_ghostty_packages "$x86_zig"
    fi
    (
      rc=0
      run_helper_zig_build "$ARM64_PREFIX" "$ARM64_TARGET" "$arm64_zig" "$arm64_eff" \
        "$arm64_ce" "$arm64_cd" "$arm64_cm" "$ARM64_PREFIX/.zig-cache" \
        > "$TMP_DIR/arm64.log" 2>&1 || rc=$?
      printf '%s\n' "$rc" > "$TMP_DIR/arm64.rc"
    ) &
    arm64_pid=$!
    (
      rc=0
      run_helper_zig_build "$X86_PREFIX" "$X86_TARGET" "$x86_zig" "$x86_eff" \
        "$x86_ce" "$x86_cd" "$x86_cm" "$X86_PREFIX/.zig-cache" \
        > "$TMP_DIR/x86_64.log" 2>&1 || rc=$?
      printf '%s\n' "$rc" > "$TMP_DIR/x86_64.rc"
    ) &
    x86_pid=$!
    wait "$arm64_pid" || true
    wait "$x86_pid" || true
    arm64_rc=1; [[ -s "$TMP_DIR/arm64.rc" ]] && read -r arm64_rc < "$TMP_DIR/arm64.rc"
    x86_rc=1; [[ -s "$TMP_DIR/x86_64.rc" ]] && read -r x86_rc < "$TMP_DIR/x86_64.rc"
    [[ ! -s "$TMP_DIR/arm64.log" ]] || cat "$TMP_DIR/arm64.log"
    [[ ! -s "$TMP_DIR/x86_64.log" ]] || cat "$TMP_DIR/x86_64.log"
    if [[ "$arm64_rc" -ne 0 ]]; then exit "$arm64_rc"; fi
    if [[ "$x86_rc" -ne 0 ]]; then exit "$x86_rc"; fi
  elif [[ "$arm64_need" -eq 1 ]]; then
    prefetch_ghostty_packages "$arm64_zig"
    run_helper_zig_build "$ARM64_PREFIX" "$ARM64_TARGET" "$arm64_zig" "$arm64_eff" \
      "$arm64_ce" "$arm64_cd" "$arm64_cm"
  elif [[ "$x86_need" -eq 1 ]]; then
    prefetch_ghostty_packages "$x86_zig"
    run_helper_zig_build "$X86_PREFIX" "$X86_TARGET" "$x86_zig" "$x86_eff" \
      "$x86_ce" "$x86_cd" "$x86_cm"
  fi

  /usr/bin/lipo -create \
    "$ARM64_PREFIX/bin/ghostty" \
    "$X86_PREFIX/bin/ghostty" \
    -output "$STAGED_OUT"
  deliver_ghostty_output "$STAGED_OUT" "$OUTPUT_PATH"
else
  SINGLE_PREFIX="$TMP_DIR/single"
  build_helper "$SINGLE_PREFIX" "$TARGET_TRIPLE"
  deliver_ghostty_output "$SINGLE_PREFIX/bin/ghostty" "$OUTPUT_PATH"
fi

# A local cache manifest is not provenance for a stable release. Only the exact
# fresh universal build may be attested by the RC job before its strip step.
if [[ "$UNIVERSAL" == true && "$USED_CACHED_SLICE" == false && "$OUTPUT_PATH" == nightly-helper/ghostty &&
      "${GITHUB_JOB:-}" == build-nightly-ghostty-cli-helper && -n "${GITHUB_OUTPUT:-}" ]]; then
  echo "fresh_universal=true" >> "$GITHUB_OUTPUT"
fi
