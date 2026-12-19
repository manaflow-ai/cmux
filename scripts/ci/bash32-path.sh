#!/usr/bin/env bash
# Print the path of a GNU bash 3.2.57 (the release macOS /bin/bash is) for a parse check, building it once into a
# cache. A Mac's own /bin/bash is used as is; CMUX_PARSE_BASH, when it is a 3.2.57, wins.
#
# Usage: scripts/ci/bash32-path.sh
# Prints the path and exits 0, or exits 1 when no bash 3.2 can be had here (no download, no compiler); a caller that
# must not stop on that falls back with a warning (the nightly-next promotion's parse gate, the step table's
# bash32-scripts step).
#
# Why: the step table's bash32-scripts step parsed nothing (--no-parse: "a Linux runner has no bash 3.2"), and the
# bash 3.2 parse job skips a feat-cmux-next pull request, so cmux#75676 landed resolve-leave-build-slot.sh with an
# apostrophe in "${var:-...}" that bash 3.2 reads as an open quote. The nightly-next tick then promoted it, and
# nightly-next run 47690952596 failed on "line 232: syntax error: unexpected end of file".
# The build (scripts/ci/build-bash32.sh) is pinned by SHA-256 and takes well under a minute; the cache
# (CMUX_BASH32_CACHE, else ~/.cache/cmux-bash32) keeps it for the next call on the same host. The binary is
# renamed into place, so two jobs on one host never run a half-written file.
set -euo pipefail

version="3.2.57"
is_32() { [[ -x "$1" ]] && [[ "$("$1" -c 'echo "$BASH_VERSION"' 2>/dev/null)" == "$version"* ]]; }

if [[ -n "${CMUX_PARSE_BASH:-}" ]] && is_32 "$CMUX_PARSE_BASH"; then echo "$CMUX_PARSE_BASH"; exit 0; fi
if [[ "$(uname -s)" == Darwin ]] && is_32 /bin/bash; then echo /bin/bash; exit 0; fi

here="$(cd "$(dirname "$0")" && pwd)"
cache="${CMUX_BASH32_CACHE:-${XDG_CACHE_HOME:-${HOME:-/tmp}/.cache}/cmux-bash32}"
if ! mkdir -p "$cache" 2>/dev/null || [[ ! -w "$cache" ]]; then
  cache="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/cmux-bash32"
  mkdir -p "$cache"
fi
bin="$cache/bash-$version"
if is_32 "$bin"; then echo "$bin"; exit 0; fi

build="$(mktemp -d "$cache/build.XXXXXX")"
trap 'rm -rf "$build"' EXIT
if ! bash "$here/build-bash32.sh" "$build" >&2; then
  echo "bash32-path: could not build bash $version (scripts/ci/build-bash32.sh above)" >&2
  exit 1
fi
cp "$build/bin/bash" "$bin.$$"
mv -f "$bin.$$" "$bin"
is_32 "$bin" || { echo "bash32-path: $bin is not bash $version" >&2; exit 1; }
echo "$bin"
