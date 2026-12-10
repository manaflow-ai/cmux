#!/usr/bin/env bash
# Recreate the glibc-named (-unknown-linux-gnu) copies of the Linux musl binaries in each DIR.
#
# The Linux build legs upload each musl binary once; its -unknown-linux-gnu name is the same bytes
# (the binaries are static), so uploading both doubled every Linux artifact. Each consumer that
# publishes or signs the gnu names runs this right after it downloads the build, so the published
# names, bytes and checksums stay what they were. cmux-tui-rd (glibc) is built under its gnu name
# only and is not a copy, so it is not listed here.
#
# usage: restore-linux-gnu-copies.sh DIR...
set -euo pipefail
names=(cmux-tui cmux-tui-hook cmux-tui-acpmux cmux-tui-app-host cmux-tui-cloud-server
  cmux-tui-browser-host cmux-tui-host cmux-tui-holder cmux-tui-agent-screen-detection cmux-relay)
for dir in "$@"; do
  [[ -d "$dir" ]] || continue
  for arch in x86_64 aarch64; do
    for name in "${names[@]}"; do
      musl="$dir/$name-$arch-unknown-linux-musl"
      gnu="$dir/$name-$arch-unknown-linux-gnu"
      if [[ -f "$musl" && ! -e "$gnu" ]]; then
        cp -p "$musl" "$gnu"
        echo "restored $gnu"
      fi
    done
  done
done
