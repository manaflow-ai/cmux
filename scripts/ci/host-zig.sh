#!/usr/bin/env bash
# Zig from this host's own copy instead of a public mirror on every job.
#   host-zig.sh find VERSION  -> puts a matching host zig on PATH, writes found=true|false
#   host-zig.sh keep VERSION  -> copies the zig setup-zig just installed into the host store
# The store is shared by every runner of the host user
# (CMUX_HOST_ZIG_DIR, default ~/.cache/cmux-ci/zig/VERSION). A miss costs one
# download per host and version; every later job on the host reads the copy.
set -euo pipefail

mode="${1:?usage: host-zig.sh find|keep VERSION}"
version="${2:?usage: host-zig.sh find|keep VERSION}"
store="${CMUX_HOST_ZIG_DIR:-$HOME/.cache/cmux-ci/zig}"
out="${GITHUB_OUTPUT:-/dev/null}"

case "$version" in
  *[!A-Za-z0-9.+-]*|'') echo "host-zig: refusing version '$version'" >&2; exit 2 ;;
esac

matches() { [ -x "$1" ] && [ "$("$1" version 2>/dev/null || true)" = "$version" ]; }

case "$mode" in
  find)
    for cand in "$store/$version/zig" "$(command -v zig 2>/dev/null || true)"; do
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
    echo "host-zig: no zig $version on this host; setup-zig downloads it once, then keep stores it"
    ;;
  keep)
    if [ "${RUNNER_ENVIRONMENT:-self-hosted}" = github-hosted ]; then
      echo "host-zig: GitHub-hosted runner, nothing kept"; exit 0
    fi
    zig="$(command -v zig 2>/dev/null || true)"
    if [ -z "$zig" ] || ! matches "$zig"; then
      echo "host-zig: no zig $version on PATH to keep" >&2; exit 0
    fi
    [ -d "$store/$version" ] && matches "$store/$version/zig" && exit 0
    src="$(cd "$(dirname "$zig")" && pwd)"
    mkdir -p "$store"
    tmp="$(mktemp -d "$store/.$version.XXXXXX")"
    cp -R "$src/." "$tmp/"
    if matches "$tmp/zig" && mv "$tmp" "$store/$version" 2>/dev/null; then
      echo "host-zig: kept $version at $store/$version"
    else
      rm -rf "$tmp"  # another job kept it first, or the copy is not runnable
    fi
    ;;
  *) echo "host-zig: unknown mode $mode" >&2; exit 2 ;;
esac
