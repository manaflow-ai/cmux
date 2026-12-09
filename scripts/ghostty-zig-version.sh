#!/usr/bin/env bash

ghostty_minimum_zig_version() {
  local repo_root="${1:-}"
  if [[ -z "$repo_root" ]]; then
    repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  fi

  # GHOSTTY_ZIG_SOURCE names the Ghostty source submodule whose manifest sets
  # the Zig version: `ghostty` (the Mac app's GhosttyKit fork, default) or
  # `ghostty-next` (libghostty-vt for cmux-tui).
  local source="${GHOSTTY_ZIG_SOURCE:-ghostty}"
  case "$source" in
    ghostty|ghostty-next) ;;
    *)
      echo "error: unsupported GHOSTTY_ZIG_SOURCE: $source (expected ghostty or ghostty-next)" >&2
      return 1
      ;;
  esac
  local manifest="$repo_root/$source/build.zig.zon"
  if [[ ! -f "$manifest" ]]; then
    echo "error: Ghostty Zig manifest not found: $manifest" >&2
    return 1
  fi

  local version
  version="$(
    sed -nE 's/^[[:space:]]*\.minimum_zig_version[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' \
      "$manifest" | head -1
  )"
  if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "error: invalid Ghostty minimum_zig_version in $manifest" >&2
    return 1
  fi

  printf '%s\n' "$version"
}

ghostty_zig_version_is_compatible() {
  local actual="${1:-}"
  local required="${2:-}"
  local actual_core="${actual%%[-+]*}"
  local required_core="${required%%[-+]*}"
  local actual_major actual_minor actual_patch actual_extra
  local required_major required_minor required_patch required_extra

  IFS=. read -r actual_major actual_minor actual_patch actual_extra < <(printf '%s\n' "$actual_core")
  IFS=. read -r required_major required_minor required_patch required_extra < <(printf '%s\n' "$required_core")

  if [[ -n "${actual_extra:-}" || -n "${required_extra:-}" ]] ||
     [[ ! "$actual_major" =~ ^[0-9]+$ || ! "$actual_minor" =~ ^[0-9]+$ || ! "$actual_patch" =~ ^[0-9]+$ ]] ||
     [[ ! "$required_major" =~ ^[0-9]+$ || ! "$required_minor" =~ ^[0-9]+$ || ! "$required_patch" =~ ^[0-9]+$ ]]; then
    return 1
  fi

  (( 10#$actual_major == 10#$required_major &&
     10#$actual_minor == 10#$required_minor &&
     10#$actual_patch >= 10#$required_patch ))
}

# A zig compatible with `required` other than the one on PATH, or nothing (exit 1): $CMUX_ZIG, then installs named
# zig-MAJOR.MINOR.* beside the PATH zig's real location (the build fleet's tools/zig-X.Y.Z/zig), then Homebrew's
# versioned zig@MAJOR.MINOR (under GHOSTTY_ZIG_BREW_PREFIXES, default /opt/homebrew /usr/local).
ghostty_compatible_zig_near() {
  local zig_path="${1:-}" required="${2:-}"
  local series="${required%.*}"
  local -a candidates=()
  [[ -n "${CMUX_ZIG:-}" ]] && candidates+=("$CMUX_ZIG")
  if [[ -n "$zig_path" ]]; then
    local real="$zig_path" link
    while link="$(readlink "$real")" && [[ -n "$link" ]]; do
      [[ "$link" == /* ]] && real="$link" || real="$(dirname "$real")/$link"
    done
    local install_dir tools_dir
    install_dir="$(cd "$(dirname "$real")" 2>/dev/null && pwd)" || install_dir=""
    tools_dir="$(dirname "$install_dir")"
    local d
    for d in "$tools_dir"/zig-"$series".* "$tools_dir"/zig-*-"$series".*; do
      [[ -x "$d/zig" ]] && candidates+=("$d/zig")
    done
  fi
  local prefix
  for prefix in ${GHOSTTY_ZIG_BREW_PREFIXES-/opt/homebrew /usr/local}; do
    candidates+=("$prefix/opt/zig@$series/bin/zig")
  done
  local c v
  for c in ${candidates[@]+"${candidates[@]}"}; do
    [[ -x "$c" ]] || continue
    v="$("$c" version 2>/dev/null || true)"
    if ghostty_zig_version_is_compatible "$v" "$required"; then
      printf '%s\n' "$c"
      return 0
    fi
  done
  return 1
}

ghostty_require_compatible_zig() {
  local repo_root="${1:-}"
  if [[ -z "$repo_root" ]]; then
    repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  fi

  if ! command -v zig >/dev/null 2>&1; then
    echo "Error: zig is not installed." >&2
    echo "Install via: brew install zig" >&2
    return 1
  fi

  local required actual zig_path
  required="$(ghostty_minimum_zig_version "$repo_root")"
  actual="$(zig version 2>/dev/null || true)"
  zig_path="$(command -v zig)"

  if ! ghostty_zig_version_is_compatible "$actual" "$required"; then
    # The zig on PATH is another series, but a matching one is often installed beside it: the build fleet keeps
    # tools/zig-0.16.0 and tools/zig-0.17.0 with tools/bin/zig pointing at one (hosted#305: every fallback build of
    # GhosttyKit on a fleet Mac failed on 0.17 while 0.16 sat next to it). Use the first compatible one, first on PATH.
    local other
    if other="$(ghostty_compatible_zig_near "$zig_path" "$required")"; then
      export PATH="$(dirname "$other"):$PATH"
      zig_path="$other"
      actual="$("$other" version 2>/dev/null || true)"
      echo "zig ${actual} found at ${zig_path} (the zig on PATH is another series)"
      return 0
    fi
    echo "Error: Ghostty requires zig ${required} or a newer patch release in the same major/minor series, but ${zig_path} reports ${actual:-no version}." >&2
    echo "Install or upgrade via: brew install zig" >&2
    return 1
  fi

  echo "zig ${actual} found at ${zig_path}"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  ghostty_minimum_zig_version "${1:-}"
fi
