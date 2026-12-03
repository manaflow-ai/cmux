//! Remote worktree creation script for `acpmux session move` (`WORKTREE_SCRIPT`).
//!
//! Uses `wt new` when available; otherwise (Cloud VMs, standard Macs, or shared-branch snapshots
//! where `wt new --at` lacks the snapshot ref) borrows a host bare mirror (`CMUX_MOVE_MIRRORS`,
//! `/opt/cmux/mirrors`, `~/Projects/.wt-mirrors`, `~/.cache/cmux/move-mirrors`, or
//! `/var/cache/cmux/git-cache/*/github.com/<repo>.git`) via `objects/info/alternates`, fetches
//! only the single wanted ref from the regional `fleet-git` mirror (`CMUX_FLEET_GIT_URL` or
//! loopback `127.0.0.1:18432`) before falling back to `origin`, and checks out in parallel
//! (`checkout.workers=0`) — never a full `git clone` when a mirror or partial clone works.

/// With a `ref` and `at` line (a snapshot of a shared branch), a detached checkout of the commit
/// `at`, fetched from origin's `ref`; never a checkout of the branch itself.
pub(crate) const WORKTREE_SCRIPT: &str = r#"read -r repo; read -r branch; read -r url; read -r sub
read -r ref || true; read -r at || true
PATH="$HOME/.local/bin:$PATH"
dir=

is_github_url() {
  case "$1" in
    https://github.com/*|http://github.com/*|git@github.com:*|ssh://git@github.com/*) return 0 ;;
    *) return 1 ;;
  esac
}

find_host_mirror() {
  for r in "$CMUX_MOVE_MIRRORS" "/opt/cmux/mirrors" "$HOME/Projects/.wt-mirrors" "$HOME/.cache/cmux/move-mirrors"; do
    [ -n "$r" ] || continue
    cand="$r/$repo.git"
    if [ -f "$cand/HEAD" ] && [ -d "$cand/objects" ]; then
      murl=$(git -C "$cand" config --local --get remote.origin.url 2>/dev/null || true)
      if [ -z "$murl" ] || [ "$murl" = "$url" ]; then
        printf '%s\n' "$cand"
        return 0
      fi
      case "$murl" in
        *"$repo"|*"$repo.git")
          printf '%s\n' "$cand"
          return 0
          ;;
      esac
    fi
  done
  if is_github_url "$url" && [ -d /var/cache/cmux/git-cache ]; then
    for td in /var/cache/cmux/git-cache/*; do
      cand="$td/github.com/$repo.git"
      if [ -f "$cand/HEAD" ] && [ -d "$cand/objects" ]; then
        printf '%s\n' "$cand"
        return 0
      fi
    done
  fi
  return 1
}

find_fleet_url() {
  case "${CMUX_FLEET_GIT_URL:-}" in
    off|OFF|0) return 1 ;;
    "")
      is_github_url "$url" || return 1
      if command -v curl >/dev/null 2>&1; then
        curl -s -o /dev/null --noproxy '*' --connect-timeout 1 --max-time 1 "http://127.0.0.1:18432/" >/dev/null 2>&1 || [ $? -eq 22 ] || return 1
        printf 'http://127.0.0.1:18432/%s.git\n' "$repo"
        return 0
      fi
      return 1
      ;;
    *)
      printf '%s/%s.git\n' "${CMUX_FLEET_GIT_URL%/}" "$repo"
      return 0
      ;;
  esac
}

fetch_ref_fast() {
  d="$1"; fspec="$2"; want="$3"; fleet="$4"
  if [ -n "$fleet" ]; then
    case "$fleet" in
      http://*|https://*)
        if git -C "$d" -c http.proxy= -c "http.extraHeader=X-Fleet-Git-Want: $want" fetch -q --no-tags --filter=blob:none "$fleet" "$fspec" 2>/dev/null; then
          return 0
        fi
        ;;
      *)
        if git -C "$d" fetch -q --no-tags --filter=blob:none "$fleet" "$fspec" 2>/dev/null; then
          return 0
        fi
        ;;
    esac
  fi
  git -C "$d" fetch -q --no-tags --filter=blob:none origin "$fspec" 2>/dev/null && return 0
  git -C "$d" fetch -q --no-tags origin "$fspec"
}

init_mirror_checkout() {
  d="$1"; mode="$2"
  mirror=$(find_host_mirror 2>/dev/null || true)
  fleet=$(find_fleet_url 2>/dev/null || true)
  if [ -z "$mirror" ] && [ -z "$fleet" ]; then
    return 1
  fi
  git init -q -- "$d" >/dev/null 2>&1 || return 1
  git -C "$d" remote add origin "$url" || return 1
  if [ -n "$mirror" ]; then
    mkdir -p -- "$d/.git/objects/info" || return 1
    {
      printf '%s/objects\n' "$mirror"
      if [ -f "$mirror/objects/info/alternates" ]; then
        cat "$mirror/objects/info/alternates"
      fi
    } >"$d/.git/objects/info/alternates"
  fi
  git -C "$d" config core.repositoryformatversion 1 || return 1
  git -C "$d" config extensions.partialClone origin || return 1
  git -C "$d" config remote.origin.promisor true || return 1
  git -C "$d" config remote.origin.partialclonefilter blob:none || return 1
  if [ "$mode" = "snapshot" ]; then
    if ! git -C "$d" cat-file -e "$at^{commit}" 2>/dev/null; then
      fetch_ref_fast "$d" "$ref" "$at" "$fleet" || return 1
    fi
    git -C "$d" -c checkout.workers=0 -c advice.detachedHead=false checkout -q --detach "$at" || return 1
  else
    fspec="+refs/heads/$branch:refs/remotes/origin/$branch"
    fetch_ref_fast "$d" "$fspec" "$branch" "$fleet" || return 1
    git -C "$d" -c checkout.workers=0 checkout -q -B "$branch" "refs/remotes/origin/$branch" || return 1
    git -C "$d" branch -q "--set-upstream-to=origin/$branch" "$branch" >/dev/null 2>&1 || true
  fi
  return 0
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
    if ! init_mirror_checkout "$dir" snapshot; then
      rm -rf -- "$dir" && mkdir -p -- "$dir" || exit 1
      git clone -q --filter=blob:none --no-checkout -- "$url" "$dir" 2>/dev/null || git clone -q --no-checkout -- "$url" "$dir" || exit 1
      git -C "$dir" fetch -q --no-tags origin "$ref" || exit 1
      git -C "$dir" -c checkout.workers=0 -c advice.detachedHead=false checkout -q --detach "$at" || exit 1
    fi
  fi
elif command -v wt >/dev/null 2>&1; then
  out=$(wt new "$repo" "$branch") || exit 1
  dir=$(printf '%s\n' "$out" | tail -n 1)
else
  # A fresh checkout of its own, never one another chat or lane may be writing in.
  base="$HOME/Projects/checkouts/$(printf '%s' "$repo" | tr / -)"
  mkdir -p -- "$base" || exit 1
  dir=$(mktemp -d "$base/$(printf '%s' "$branch" | tr / -).XXXXXX") || exit 1
  if ! init_mirror_checkout "$dir" branch; then
    rm -rf -- "$dir" && mkdir -p -- "$dir" || exit 1
    git clone -q --filter=blob:none --single-branch --branch "$branch" -- "$url" "$dir" 2>/dev/null \
      || git clone -q --branch "$branch" -- "$url" "$dir" || exit 1
  fi
fi
# A sparse checkout may leave the chat's subfolder out: check it out too.
if [ -n "$sub" ] && [ ! -d "$dir/$sub" ]; then
  git -C "$dir" sparse-checkout add -- "$sub" >/dev/null 2>&1 || true
fi
cd -- "$dir/$sub" && pwd -P"#;

#[cfg(all(test, acpmux_tests_cli, unix))]
#[path = "session_move_worktree_tests.rs"]
mod tests;
