//! The fixed script that makes a moved chat's worktree on the target (`Folder::Worktree`), split
//! from `session_move.rs`. With no `wt` there it clones into a folder of its own under
//! `~/Projects/checkouts`, seeded from an earlier clone of the same origin (hard-linked objects,
//! not a whole clone each move), and a failed move removes the folder it made.

/// With a `ref` and `at` line (a snapshot of a shared branch), a detached checkout of the commit
/// `at`, fetched from origin's `ref`; never a checkout of the branch itself.
pub(crate) const WORKTREE_SCRIPT: &str = r#"read -r repo; read -r branch; read -r url; read -r sub
read -r ref || true; read -r at || true
PATH="$HOME/.local/bin:$PATH"
dir=
# A folder this script made, removed again if it fails: a failed move leaves no copy behind.
fresh=
trap 'if [ -n "$fresh" ]; then rm -rf -- "$fresh"; fi' EXIT
# `clone_into DIR`: $url cloned, unchecked out, into the empty DIR. An earlier clone of the same
# origin under $base seeds it (git hard-links its objects, so only what origin has new is
# fetched and stored). Else a whole clone. No local branch is left: the caller checks one out.
clone_into() {
  seed=
  for c in "$base"/*; do
    if [ "$c" != "$1" ] && [ -d "$c/.git" ] &&
      [ "$(git -C "$c" config --get remote.origin.url 2>/dev/null)" = "$url" ]; then
      seed=$c
      break
    fi
  done
  if [ -n "$seed" ] && git clone -q --local --no-checkout -- "$seed" "$1" >/dev/null 2>&1; then
    git -C "$1" remote set-url origin "$url" || return 1
    git -C "$1" for-each-ref --format='%(refname)' refs/heads refs/remotes | while read -r r; do
      git -C "$1" update-ref -d "$r"
    done
    git -C "$1" fetch -q origin || return 1
    echo "acpmux move: seeded the clone of $url from $seed: its objects are shared by hard link" >&2
    return 0
  fi
  git clone -q --no-checkout -- "$url" "$1" || return 1
  git -C "$1" for-each-ref --format='%(refname)' refs/heads | while read -r r; do
    git -C "$1" update-ref -d "$r"
  done
}
if [ -n "$at" ]; then
  short=$(printf '%.12s' "$at")
  if command -v wt >/dev/null 2>&1; then
    out=$(wt new "$repo" --at "$at" --name "move-$short" 2>/dev/null) && dir=$(printf '%s\n' "$out" | tail -n 1)
    if [ -z "$dir" ] || [ ! -d "$dir" ]; then
      dir=
      echo "acpmux move: wt new --at $short failed (wt's mirror has no commit that is on no branch); cloning $url and fetching $ref instead" >&2
    fi
  else
    echo "acpmux move: no wt on PATH; cloning $url and fetching $ref instead" >&2
  fi
  if [ -z "$dir" ]; then
    base="$HOME/Projects/checkouts/$(printf '%s' "$repo" | tr / -)"
    mkdir -p -- "$base" || exit 1
    dir=$(mktemp -d "$base/move-$(printf '%.12s' "$at").XXXXXX") || exit 1
    fresh=$dir
    clone_into "$dir" || exit 1
    git -C "$dir" fetch -q origin "$ref" || exit 1
    git -C "$dir" -c advice.detachedHead=false checkout -q --detach "$at" || exit 1
  fi
elif command -v wt >/dev/null 2>&1; then
  out=$(wt new "$repo" "$branch") || exit 1
  dir=$(printf '%s\n' "$out" | tail -n 1)
else
  # A fresh clone of its own, never one another chat or lane may be writing in.
  base="$HOME/Projects/checkouts/$(printf '%s' "$repo" | tr / -)"
  mkdir -p -- "$base" || exit 1
  dir=$(mktemp -d "$base/$(printf '%s' "$branch" | tr / -).XXXXXX") || exit 1
  fresh=$dir
  clone_into "$dir" || exit 1
  git -C "$dir" checkout -q -B "$branch" --track "origin/$branch" || exit 1
fi
# A sparse checkout may leave the chat's subfolder out: check it out too.
if [ -n "$sub" ] && [ ! -d "$dir/$sub" ]; then
  git -C "$dir" sparse-checkout add -- "$sub" >/dev/null 2>&1 || true
fi
cd -- "$dir/$sub" && pwd -P || exit 1
fresh="#;
