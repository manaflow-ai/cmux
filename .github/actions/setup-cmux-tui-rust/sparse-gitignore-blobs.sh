#!/usr/bin/env bash
# Fetch the .gitignore blobs a sparse, blobless checkout left out, so Cargo can list a package's files.
#
# Cargo (gix) walks a package to fingerprint a build script. In a sparse checkout made with
# `filter: blob:none`, a .gitignore outside the sparse set (the root one) is in the index with
# skip-worktree, absent on disk, and its blob was never fetched. When the walk meets an untracked
# directory (Cargo's own in-tree target/), gix reads that .gitignore from the object store, finds no
# blob, and Cargo stops: "failed to determine package fingerprint for build script ... Failed to
# update the excludes stack to see if a path is excluded". A fresh checkout fails every time (every
# CI VM in the nightly rust helpers job, 2026-12-11..13); a reused workspace that already
# had the blob passed, so it looked runner-specific.
#
# Usage: sparse-gitignore-blobs.sh [REPO_DIR]. Does nothing outside a sparse partial clone or when
# nothing is missing; never fails the job (a failed fetch leaves the old behaviour).
set -uo pipefail
repo="${1:-.}"
git -C "$repo" rev-parse --is-inside-work-tree >/dev/null 2>&1 || exit 0
[[ "$(git -C "$repo" config --bool core.sparseCheckout 2>/dev/null)" == true ]] || exit 0
remote="$(git -C "$repo" config --get extensions.partialClone 2>/dev/null)" || remote=""
if [[ -z "$remote" ]]; then
  remote="$(git -C "$repo" config --get-regexp '^remote\..*\.promisor$' 2>/dev/null | awk '$2=="true"{sub(/^remote\./,"",$1); sub(/\.promisor$/,"",$1); print $1; exit}')"
fi
[[ -n "$remote" ]] || exit 0
# `ls-files -s -t`: "S <mode> <oid> <stage>\t<path>" for skip-worktree entries. No mapfile: Macs run bash 3.2.
oids="$(git -C "$repo" ls-files -s -t 2>/dev/null \
  | awk -F'\t' '$2 ~ /(^|\/)\.gitignore$/ { split($1, f, " "); if (f[1] == "S") print f[3] }' | sort -u)"
[[ -n "$oids" ]] || exit 0
n_oids="$(printf '%s\n' "$oids" | wc -l | tr -d ' ')"
missing="$(printf '%s\n' "$oids" \
  | GIT_NO_LAZY_FETCH=1 git -C "$repo" cat-file --batch-check='%(objectname) %(objecttype)' 2>/dev/null \
  | awk '$2 == "missing" { print $1 }')"
[[ -n "$missing" ]] || { echo "sparse checkout: all $n_oids skipped .gitignore blobs present"; exit 0; }
n_missing="$(printf '%s\n' "$missing" | wc -l | tr -d ' ')"
if printf '%s\n' "$missing" | git -C "$repo" -c protocol.version=2 fetch --quiet --no-tags \
     --no-write-fetch-head --recurse-submodules=no --filter=blob:none --stdin "$remote" 2>/dev/null; then
  echo "sparse checkout: fetched $n_missing skipped .gitignore blob(s) so Cargo can walk packages"
else
  echo "::warning::sparse checkout: could not fetch $n_missing skipped .gitignore blob(s); Cargo may fail with 'Failed to update the excludes stack'"
fi
exit 0
