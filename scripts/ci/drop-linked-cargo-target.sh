#!/usr/bin/env bash
# drop-linked-cargo-target.sh DIR: after a build-cache restore, a DIR that came back as a symlink is removed, so
# cargo builds in a real directory.
#
# A cmux-runner-pool slot links cmux-tui/target to its own warm tree under ~/.cache (machine-channel-warm-target.sh
# restore). rust-cache's post step archives the path with tar -P, so a feat-cmux-next run on a pool slot saved that
# symlink as the cmux-tui-pr-clippy entry (v0-rust-cmux-tui-pr-clippy-10310c98...-Linux-x64, 2026-11-29 21:20Z).
# Every reader on another slot restored a link to a tree it doesn't have, and cargo failed in ~25 s with
# "failed to create directory `.../cmux-tui/target`: Not a directory" (fast gates job 141504680447 and ~20 more
# by 21:45Z), a red with no compile behind it. A link that resolves to a directory stays: that is a warm tree this
# runner linked itself.
set -uo pipefail
dir="${1:?usage: drop-linked-cargo-target.sh DIR}"
[[ -L "$dir" ]] || exit 0
if [[ -d "$dir" ]]; then
  echo "cargo target: $dir links to $(readlink "$dir"), a directory here; kept"
  exit 0
fi
echo "::warning::cargo target: $dir came back as a link to $(readlink "$dir"), which this runner does not have (a cache saved through a pool slot's warm link); removed, cargo builds cold"
rm -f -- "$dir"
