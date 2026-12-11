#!/usr/bin/env bash
# cargo-delta-age.sh APPLY_LOG [WORKSPACE]
#
# Prints how old the restored workspace delta is (the "built from <sha>" line of
# `cargo-target-delta.sh apply`), against this checkout's HEAD, and warns past
# CARGO_DELTA_STALE_HOURS (6): such a delta matches almost no workspace crate,
# so the leg builds cold while its log says "cargo delta: hit". The usual cause
# is a cache namespace no feat-cmux-next push writes: the key hashes
# $GITHUB_WORKSPACE, so a runner kind with another home reads its own, older
# entries (cmux-tui-build-package.yml, "Apply the workspace delta").
# Reads one commit object (a blobless depth-1 fetch); never fails the step.
set -uo pipefail
log=${1:?apply log}
workspace=${2:-${GITHUB_WORKSPACE:-$PWD}}
limit_h=${CARGO_DELTA_STALE_HOURS:-6}
sha="$(grep -o 'built from [0-9a-f]\{40\}' "$log" 2>/dev/null | head -1 | awk '{print $3}')"
if [[ -z "$sha" ]]; then
  echo "cargo delta age: no delta source commit in $log"
  exit 0
fi
if ! git cat-file -e "$sha^{commit}" 2>/dev/null; then
  depth=()
  [[ "$(git rev-parse --is-shallow-repository 2>/dev/null)" == true ]] && depth=(--depth=1)
  bash "$(dirname "${BASH_SOURCE[0]}")/timeout.sh" 60 git fetch --no-recurse-submodules -q ${depth[@]+"${depth[@]}"} --filter=blob:none --no-tags origin "$sha" 2>/dev/null || true
fi
head_t="$(git show -s --format=%ct HEAD 2>/dev/null)"
src_t="$(git show -s --format=%ct "$sha" 2>/dev/null)"
if [[ -z "$head_t" || -z "$src_t" ]]; then
  echo "cargo delta age: could not read commit $sha; age unknown"
  exit 0
fi
age_h=$(( (head_t - src_t) / 3600 ))
echo "cargo delta age: built from ${sha:0:12}, ${age_h} h before HEAD (workspace $workspace)"
if (( head_t - src_t > limit_h * 3600 )); then
  echo "::warning title=stale cargo delta::the workspace delta is ${age_h} h older than HEAD (${sha:0:12}); expect a cold workspace build. Its namespace (workspace $workspace) gets no fresh feat-cmux-next save: check which runner kind wrote it."
fi
