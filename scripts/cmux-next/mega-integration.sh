#!/usr/bin/env bash
# Build (or refresh) one integration branch that merges the current head of
# every PR in a list, on top of feat-cmux-next. It is for one dev build that
# holds many open PRs at once. The branch never merges.
#
# Usage:
#   scripts/cmux-next/mega-integration.sh [options] LIST
#
# LIST has one PR per line, in merge order: "NUMBER [# note]". Blank lines and
# lines that start with "#" are skipped. Put infra and guards first.
#
# Options:
#   --branch NAME     integration branch (default: integ/mega-<today>)
#   --base BRANCH     base branch (default: feat-cmux-next)
#   --remote NAME     remote for manaflow-ai/cmux (default: origin)
#   --no-reset        refresh in place: merge the base's new commits, then each
#                     PR's new head; keeps every earlier resolution (use this to
#                     go on after a conflict, and to refresh after PRs move)
#   --learn-from REF  first teach git rerere the conflict resolutions in the
#                     merge commits of REF (an earlier integration branch), so
#                     a refresh replays them without asking again
#   --manifest FILE   write "NUMBER<TAB>SHA<TAB>TITLE" for each merged PR
#
# The branch keeps its own tooling: a reset run copies this script, its LIST
# (scripts/cmux-next/mega-integration.prs) and VERIFY-mega.md from the old tip
# into one last commit. Run it from a copy outside the worktree
# (git show BRANCH:scripts/cmux-next/mega-integration.sh >/tmp/mega.sh).
#
# A conflict that rerere cannot resolve stops the run with exit 2. Resolve it,
# commit the merge, and run again with --no-reset. To leave a PR out, comment
# its line in LIST and say why.
set -euo pipefail

branch="integ/mega-$(date -u +%Y-%m-%d)"
base="feat-cmux-next"
remote="origin"
reset=1
learn_from=""
manifest=""
list=""

while (($#)); do
  case "$1" in
    --branch) branch="$2"; shift 2 ;;
    --base) base="$2"; shift 2 ;;
    --remote) remote="$2"; shift 2 ;;
    --no-reset) reset=0; shift ;;
    --learn-from) learn_from="$2"; shift 2 ;;
    --manifest) manifest="$2"; shift 2 ;;
    -h|--help) sed -n '2,33p' "$0"; exit 0 ;;
    -*) echo "unknown option: $1" >&2; exit 64 ;;
    *) list="$1"; shift ;;
  esac
done
[[ -n "$list" && -f "$list" ]] || { echo "usage: $0 [options] LIST" >&2; exit 64; }

if [[ -n "$(git status --porcelain --untracked-files=no)" ]]; then
  echo "the worktree has changes; commit or remove them first" >&2
  exit 1
fi

git config rerere.enabled true
git config rerere.autoupdate true

prs=()
while IFS= read -r line; do
  line="${line%%#*}"
  line="${line//[[:space:]]/}"
  [[ -n "$line" ]] && prs+=("$line")
done <"$list"
((${#prs[@]})) || { echo "no PRs in $list" >&2; exit 64; }

# One fetch for the base and every PR head.
refspecs=("+refs/heads/$base:refs/integ/base/$base")
base_ref="refs/integ/base/$base"
for n in "${prs[@]}"; do refspecs+=("+refs/pull/$n/head:refs/integ/pr/$n"); done
git fetch --no-tags "$remote" "${refspecs[@]}"

if [[ -n "$learn_from" ]]; then
  # rerere-train: replay each merge of REF and record how it was resolved.
  tmp="$(mktemp -d)"
  git worktree add --detach "$tmp/w" "$learn_from" >/dev/null
  while read -r merge p1 p2; do
    [[ -n "$p2" ]] || continue
    if ! git -C "$tmp/w" checkout -q --detach "$p1" 2>/dev/null; then continue; fi
    if ! git -C "$tmp/w" merge -q --no-edit "$p2" >/dev/null 2>&1; then
      if [[ -n "$(git -C "$tmp/w" ls-files -u)" ]]; then
        git -C "$tmp/w" checkout -q "$merge" -- .
        git -C "$tmp/w" rerere >/dev/null 2>&1 || true
      fi
      git -C "$tmp/w" reset -q --hard
    fi
  done < <(git rev-list --parents --merges "$base_ref..$learn_from")
  git worktree remove --force "$tmp/w"
  rm -rf "$tmp"
fi

tooling=(scripts/cmux-next/mega-integration.sh scripts/cmux-next/mega-integration.prs VERIFY-mega.md)
old_tip="$(git rev-parse -q --verify "refs/heads/$branch" || true)"
if ((reset)); then
  git checkout -q -B "$branch" "$base_ref"
else
  [[ "$(git rev-parse --abbrev-ref HEAD)" == "$branch" ]] || git checkout -q "$branch"
  # Refresh in place: the base's new commits first, then each PR's new head (a PR already in is
  # skipped; a moved head merges only what it added). Earlier resolutions stay in the history.
  if ! git merge-base --is-ancestor "$base_ref" HEAD; then
    echo "merging $base $(git rev-parse --short=12 "$base_ref")"
    if ! git merge -q --no-ff --no-edit -m "integ: merge $base at $(git rev-parse --short=12 "$base_ref")" "$base_ref"; then
      if [[ -n "$(git diff --name-only --diff-filter=U)" ]]; then
        echo "conflict with $base; resolve it, commit, then run again with --no-reset" >&2
        exit 2
      fi
      git commit -q --no-edit
    fi
  fi
fi

[[ -z "$manifest" ]] || : >"$manifest"
for n in "${prs[@]}"; do
  sha="$(git rev-parse "refs/integ/pr/$n")"
  title="$(git log -1 --format=%s "$sha")"
  if git merge-base --is-ancestor "$sha" HEAD; then
    echo "#$n already in ($sha)"
  else
    echo "merging #$n $sha"
    if ! git merge -q --no-ff --no-edit -m "integ: merge #$n at ${sha:0:12}" "$sha"; then
      if [[ -n "$(git diff --name-only --diff-filter=U)" ]]; then
        echo "conflict in #$n; resolve it, commit, then run again with --no-reset:" >&2
        git diff --name-only --diff-filter=U >&2
        exit 2
      fi
      git commit -q --no-edit
      echo "#$n merged with recorded resolutions"
    fi
  fi
  [[ -z "$manifest" ]] || printf '%s\t%s\t%s\n' "$n" "$sha" "$title" >>"$manifest"
done
if ((reset)) && [[ -n "$old_tip" ]]; then
  carried=()
  for f in "${tooling[@]}"; do
    git cat-file -e "$old_tip:$f" 2>/dev/null && carried+=("$f")
  done
  if ((${#carried[@]})); then
    git checkout "$old_tip" -- "${carried[@]}"
    git commit -q -m "integ: integration tooling and verify list" -- "${carried[@]}"
  fi
fi
echo "done: $(git rev-parse HEAD) on $branch"
