#!/usr/bin/env bash
# Zig from this host's own copy instead of a public mirror on every job.
#   host-zig.sh find VERSION  -> puts a matching host zig on PATH, writes found=true|false
#   host-zig.sh keep VERSION  -> copies the zig setup-zig just installed into the host store
# The store is shared by every runner of the host user, but its entries are
# separated by the host platform: a version alone is not enough to identify a
# runnable Zig executable when x86_64 and aarch64 runners share a store.
# (CMUX_HOST_ZIG_DIR, default ~/.cache/cmux-ci/zig/OS/ARCH/VERSION). A miss
# costs one download per host, platform and version; every later job on that
# platform reads the copy.
set -euo pipefail

mode="${1:?usage: host-zig.sh find|keep VERSION}"
version="${2:?usage: host-zig.sh find|keep VERSION}"
store="${CMUX_HOST_ZIG_DIR:-$HOME/.cache/cmux-ci/zig}"
out="${GITHUB_OUTPUT:-/dev/null}"

case "$(uname -s)" in
  Darwin) host_os=macos ;;
  Linux) host_os=linux ;;
  *) echo "host-zig: unsupported host OS $(uname -s)" >&2; exit 1 ;;
esac
case "$(uname -m)" in
  arm64|aarch64) host_arch=aarch64 ;;
  x86_64) host_arch=x86_64 ;;
  *) echo "host-zig: unsupported host architecture $(uname -m)" >&2; exit 1 ;;
esac
platform_store="$store/$host_os/$host_arch"

case "$version" in
  *[!A-Za-z0-9.+-]*|'') echo "host-zig: refusing version '$version'" >&2; exit 2 ;;
esac

matches() { [ -x "$1" ] && [ "$("$1" version 2>/dev/null || true)" = "$version" ]; }

case "$mode" in
  find)
    for cand in "$platform_store/$version/zig" "$(command -v zig 2>/dev/null || true)"; do
      [ -n "$cand" ] || continue
      if matches "$cand"; then
        dir="$(cd "$(dirname "$cand")" && pwd)"
        [ -n "${GITHUB_PATH:-}" ] && echo "$dir" >> "$GITHUB_PATH"
        echo "found=true" >> "$out"
        echo "host-zig: using $cand ($version); no download"
        exit 0
      fi
    done
    echo "found=false" >> "$out"
    echo "host-zig: no $host_os/$host_arch zig $version on this host; setup-zig downloads it once, then keep stores it"
    ;;
  keep)
    if [ "${RUNNER_ENVIRONMENT:-self-hosted}" = github-hosted ]; then
      echo "host-zig: GitHub-hosted runner, nothing kept"; exit 0
    fi
    zig="$(command -v zig 2>/dev/null || true)"
    if [ -z "$zig" ] || ! matches "$zig"; then
      echo "host-zig: no zig $version on PATH to keep" >&2; exit 0
    fi
    [ -d "$platform_store/$version" ] && matches "$platform_store/$version/zig" && exit 0
    src="$(cd "$(dirname "$zig")" && pwd)"
    mkdir -p "$platform_store"
    tmp="$(mktemp -d "$platform_store/.$version.XXXXXX")"
    cp -R "$src/." "$tmp/"
    if matches "$tmp/zig" && mv "$tmp" "$platform_store/$version" 2>/dev/null; then
      echo "host-zig: kept $version at $platform_store/$version"
    else
      rm -rf "$tmp"  # another job kept it first, or the copy is not runnable
    fi
    ;;
  *) echo "host-zig: unknown mode $mode" >&2; exit 2 ;;
esac
