#!/usr/bin/env bash
# Sourced by a measure script before it changes directory. A measure script took its output folder as
# out="$(mkdir -p "${1:?usage: ...}" && cd "$1" && pwd)": without set -e, the ${1:?} exits only the $(...), so out
# was empty and every path became /result.txt, /warm.log (Read-only file system). The builds never ran and the step
# failed without a single number (swift-rebuild-delta.sh and live-code-seed-delta.sh submitted without
# `cmux-ci run --arg OUT`, 2026-12-08).
#
#   out="$(measure_out_dir NAME "${1:-}")" || exit 2
# prints OUT's absolute path, made if missing. With no OUT it says so on stderr and uses a new mktemp folder, so the
# run still prints its numbers; a folder it cannot make fails the script before any build.
measure_out_dir() {
  local name="$1" dir="${2:-}"
  if [[ -z "$dir" ]]; then
    dir="$(mktemp -d "${TMPDIR:-/tmp}/${name%.sh}.XXXXXX")" || { echo "$name: no OUT argument and no temp folder" >&2; return 2; }
    echo "$name: no OUT argument (usage: $name OUT; cmux-ci run --arg OUT); writing to $dir" >&2
  fi
  mkdir -p "$dir" && (cd "$dir" && pwd) || { echo "$name: cannot use OUT folder '$dir'" >&2; return 2; }
}
