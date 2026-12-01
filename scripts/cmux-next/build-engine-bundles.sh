#!/usr/bin/env bash
# Copyright 2026 Manaflow, Inc.
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Builds the cmux engine bundles a cmux-next app ships, keyed by the engine's
# source, into one cache entry:
#
#   <entry>/darwin-arm64/                  the Mac's own engine (Resources/engine)
#   <entry>/engine-remotes/linux-x64.tar.gz  the engine the Mac copies to Linux x64
#                                          SSH hosts (Resources/engine-remotes)
#
# scripts/cmux-next/bundle-engine.sh copies the entry into the app. Each part is
# built by engine/scripts/build-bundle.sh. The JavaScript build is shared, so the
# second target reuses it (--skip-build). darwin-arm64 builds on any host;
# linux-x64 compiles node-pty, so it builds only on a Linux x64 host (the Linux
# build pool). On another host that part is skipped with a note, and the app's
# SSH remotes then say which engine is missing.
#
# Usage: build-engine-bundles.sh [--targets LIST] [--cached-only] [--print-path]
#                                [--check-build-allowed]
#   --targets LIST         comma-separated: darwin-arm64, linux-x64
#                          (default: darwin-arm64, and linux-x64 on a Linux x64 host)
#   --cached-only          build nothing; exit 1 when the entry has no darwin-arm64 bundle
#   --print-path           print only the entry directory on stdout
#   --check-build-allowed  exit 0 when this host may build on a miss
# Environment:
#   CMUX_NEXT_ENGINE_CACHE  cache root (default: ~/Library/Caches/cmux-build/engine
#                           on a Mac, ${XDG_CACHE_HOME:-~/.cache}/cmux-build/engine on Linux)
#   CMUX_ENGINE_BUNDLE_CACHE  build-bundle.sh's own download and pnpm cache
#                           (default: <cache root>/tools)
#
# Never on a developer laptop: it installs and builds the engine workspace. A
# build host may (CI, a fleet build with CMUX_FLEET_BUILD_TAG, an nx-remote job).
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
engine_dir="$repo_root/engine"
self="$repo_root/scripts/cmux-next/build-engine-bundles.sh"

build_allowed() { [[ -n "${CI:-}${GITHUB_ACTIONS:-}${CMUX_FLEET_BUILD_TAG:-}${NX_JOB_ID:-}" ]]; }
die() { echo "build-engine-bundles: $*" >&2; exit 1; }
say() { [[ "$print_path" == 1 ]] && echo "$*" >&2 || echo "$*"; }

targets="" cached_only=0 print_path=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --targets) targets="${2:-}"; shift 2 ;;
    --targets=*) targets="${1#--targets=}"; shift ;;
    --cached-only) cached_only=1; shift ;;
    --print-path) print_path=1; shift ;;
    --check-build-allowed) build_allowed; exit $? ;;
    -h|--help) sed -n '4,32p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown argument $1" ;;
  esac
done

[[ -x "$engine_dir/scripts/build-bundle.sh" ]] || die "this source has no engine ($engine_dir/scripts/build-bundle.sh)"

host="$(uname -s)-$(uname -m)"
if [[ -z "$targets" ]]; then
  targets=darwin-arm64
  [[ "$host" == Linux-x86_64 ]] && targets+=",linux-x64"
fi

if [[ -n "${CMUX_NEXT_ENGINE_CACHE:-}" ]]; then
  cache_root="$CMUX_NEXT_ENGINE_CACHE"
elif [[ "$(uname -s)" == Darwin ]]; then
  cache_root="$HOME/Library/Caches/cmux-build/engine"
else
  cache_root="${XDG_CACHE_HOME:-$HOME/.cache}/cmux-build/engine"
fi

# The key: the engine tree and this script. A checkout with engine edits that are
# not committed (a --working-tree build) adds the hash of those edits.
tree="$(git -C "$repo_root" rev-parse HEAD:engine 2>/dev/null)" || die "cannot read the engine tree of HEAD"
dirty="$(git -C "$repo_root" status --porcelain --untracked-files=all -- engine)"
key_input="engine=$tree script=$(git -C "$repo_root" hash-object "$self")"
if [[ -n "$dirty" ]]; then
  key_input+=" dirty=$( { git -C "$repo_root" diff HEAD -- engine
    git -C "$repo_root" ls-files --others --exclude-standard -z -- engine |
      (cd "$repo_root" && xargs -0 -r git hash-object --) ; } | git hash-object --stdin)"
fi
key="$(printf '%s' "$key_input" | git hash-object --stdin)"
entry="$cache_root/$key"

complete() { # <target>
  case "$1" in
    darwin-arm64) [[ -x "$entry/darwin-arm64/node" && -f "$entry/darwin-arm64/server/bin.mjs" && -f "$entry/darwin-arm64/BUNDLE.json" ]] ;;
    linux-x64) [[ -s "$entry/engine-remotes/linux-x64.tar.gz" ]] ;;
    *) die "unknown target $1 (darwin-arm64, linux-x64)" ;;
  esac
}

if [[ "$cached_only" == 1 ]]; then
  complete darwin-arm64 || exit 1
  [[ "$print_path" == 1 ]] && echo "$entry" || echo "engine bundles for $tree: $entry"
  exit 0
fi

missing=()
IFS=, read -r -a wanted <<<"$targets"
for t in "${wanted[@]}"; do
  complete "$t" || missing+=("$t")
done
if [[ ${#missing[@]} -eq 0 ]]; then
  say "engine bundles for $tree are cached: $entry"
  [[ "$print_path" == 1 ]] && echo "$entry"
  exit 0
fi
build_allowed || die "no cached engine bundle (${missing[*]}) and this host may not build it (not CI or a fleet build)"

mkdir -p "$cache_root"
# Two builds of one key on a host each build into their own stage and move it in;
# the second move replaces the first with the same content. No lock to wait on.
export CMUX_ENGINE_BUNDLE_CACHE="${CMUX_ENGINE_BUNDLE_CACHE:-$cache_root/tools}"
skip=()
for t in "${missing[@]}"; do
  complete "$t" && continue
  if [[ "$t" == linux-x64 && "$host" != Linux-x86_64 ]]; then
    say "note: linux-x64 builds only on a Linux x64 host (this is $host); the app ships no linux-x64 remote engine"
    continue
  fi
  stage="$cache_root/.stage-$key-$t-$$"
  rm -rf "$stage"
  say "==> engine bundle $t (engine tree $tree)"
  if [[ "$print_path" == 1 ]]; then
    "$engine_dir/scripts/build-bundle.sh" --target "$t" ${skip[@]+"${skip[@]}"} "$stage" >&2
  else
    "$engine_dir/scripts/build-bundle.sh" --target "$t" ${skip[@]+"${skip[@]}"} "$stage"
  fi
  skip=(--skip-build)
  case "$t" in
    darwin-arm64)
      mkdir -p "$entry"
      rm -rf "$entry/darwin-arm64.old-$$"
      [[ -e "$entry/darwin-arm64" ]] && mv "$entry/darwin-arm64" "$entry/darwin-arm64.old-$$"
      mv "$stage" "$entry/darwin-arm64"
      rm -rf "$entry/darwin-arm64.old-$$"
      ;;
    linux-x64)
      mkdir -p "$entry/engine-remotes"
      # GNU tar here (Linux host): no AppleDouble files. The archive root is the bundle root.
      tar -czf "$entry/engine-remotes/linux-x64.tar.gz.part-$$" -C "$stage" .
      mv "$entry/engine-remotes/linux-x64.tar.gz.part-$$" "$entry/engine-remotes/linux-x64.tar.gz"
      rm -rf "$stage"
      ;;
  esac
done
printf 'tree=%s\nkey=%s\n' "$tree" "$key" > "$entry/engine.key"

# Keep the 4 newest entries.
find "$cache_root" -mindepth 1 -maxdepth 1 -type d ! -name tools ! -name '.*' -print0 |
  xargs -0 -r ls -dt 2>/dev/null | tail -n +5 | while IFS= read -r old; do rm -rf "$old"; done

complete darwin-arm64 || die "no darwin-arm64 bundle was built"
say "engine bundles for $tree: $entry"
[[ "$print_path" == 1 ]] && echo "$entry"
exit 0
