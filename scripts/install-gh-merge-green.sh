#!/usr/bin/env bash
# Pin the gh-merge-green that every session runs to a tested origin/main commit.
#
# ~/.local/bin/gh-merge-green used to be a symlink into a live cmux working
# checkout. On 2026-10-19 an agent switched that checkout's branch and edited
# the script in place; the half-edited file broke every session's merges.
#
# This installs one origin/main commit as a read-only, locked, sparse git
# worktree under $GH_MERGE_GREEN_HOME/snapshots/<sha>, runs the gh-merge-green
# tests inside it, and only then points $GH_MERGE_GREEN_HOME/current at it.
# ~/.local/bin/gh-merge-green links to current/scripts/gh-merge-green-pinned,
# which runs that snapshot and refreshes it in the background. Edits, branch
# switches or a dirty tree in the source checkout never reach the snapshot:
# it is built from git objects, not from anyone's working tree.
#
# A Mac that runs no test suites (build role submitter-only, Leo's Macs) uses no
# git at all: it downloads the release bundle gh-merge-green-bundle.yml publishes for a
# main commit that passed "CI fast guards" (release $RELEASE_TAG: release.json
# and gh-merge-green.tar.gz), requires the archive's size and SHA-256 and every
# file's SHA-256 from release.json, and unpacks it into a plain directory
# (scripts/ci/gh_merge_green_bundle.py), the way glaeda-update installs a
# release. The release is not trusted alone: every file must also match
# GitHub's git tree of the commit release.json names, which must be on main
# (cmux#81933 F1), so rewriting both release files is refused. `git worktree add` is refused on a person's Mac, so the git route
# never updated there (12-12: "source's origin is not github.com/manaflow-ai/cmux"
# every ten minutes). GH_MERGE_GREEN_TESTS=local|ci overrides the choice;
# GH_MERGE_GREEN_INSTALL_FROM=git|bundle overrides the route.
#
# usage:
#   install-gh-merge-green.sh install [--repo DIR] [--ref REF] [--bin DIR] [--skip-tests] [--force]
#   install-gh-merge-green.sh update [--background] [--if-stale SECONDS]
#   install-gh-merge-green.sh repair SNAPSHOT
#   install-gh-merge-green.sh status
#
# --repo is any cmux clone whose origin is GitHub (first install only; it is
# remembered). REF must be origin/main or one of its ancestors.
set -euo pipefail

GMG_HOME="${GH_MERGE_GREEN_HOME:-$HOME/.local/share/gh-merge-green}"
SELF="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/$(basename -- "${BASH_SOURCE[0]}")"
# What the installed command runs. A new origin/main commit that leaves these
# unchanged needs no new snapshot.
PINNED_PATHS=(scripts/gh-merge-green scripts/ci scripts/gh-merge-green-pinned scripts/install-gh-merge-green.sh)
SPARSE_PATTERNS=(/scripts/ /tests/ /.github/)
DEFAULT_TESTS="tests.test_gh_merge_green tests.test_gh_merge_green_revert tests.test_base_red_excuse tests.test_merge_fast_gate tests.test_merge_check_paths tests.test_review_receipt tests.test_merge_freeze tests.test_pr_proof_section tests.test_install_gh_merge_green tests.test_gh_merge_green_bundle"
KEEP_SNAPSHOTS=3
# Leo's Macs run no test suites (their local build guards give them the
# submitter-only build role). There a main commit is installed once its main
# push passed this check, the job that runs the gh-merge-green tests in CI.
CI_TESTS_CHECK="CI fast guards / CI fast guards"
# glaeda-gh answers only for heads some daemon reads. From 2026-11-04 to 11-18
# it said "not read yet" for every main tip on one of Leo's Macs, so the tip never
# "passed", the install stayed 14 days old, and the old snapshot's
# `gh api --paginate` reads were refused by the gh-quota guard on every PR.
# When the tip is not judged, the newest main commit whose main-push run of
# this workflow passed is installed instead: one REST read, never paginated.
CI_TESTS_WORKFLOW="ci-fast-guards.yml"
CI_TESTS_REPO="manaflow-ai/cmux"
# The release gh-merge-green-bundle.yml keeps current (scripts/ci/gh_merge_green_bundle.py).
RELEASE_TAG="${GH_MERGE_GREEN_RELEASE_TAG:-gh-merge-green-bundle}"
BUNDLE_TOOL="$(dirname -- "$SELF")/ci/gh_merge_green_bundle.py"
BUNDLE_MANIFEST=".gh-merge-green-release.json"

say() { printf 'install-gh-merge-green: %s\n' "$*" >&2; }
die() { say "error: $*"; exit 1; }

replace_link() { # TARGET LINK: atomically point LINK at TARGET
  local tmp="$2.tmp.$$"
  rm -f "$tmp"
  ln -s "$1" "$tmp"
  python3 -c 'import os, sys; os.replace(sys.argv[1], sys.argv[2])' "$tmp" "$2"
}

age_seconds() { # PATH: seconds since mtime, or a huge number when missing
  python3 -c 'import os, sys, time
try: print(int(time.time() - os.stat(sys.argv[1]).st_mtime))
except OSError: print(10**9)' "$1"
}

fingerprint() { # REPO REV: the object ids of the pinned paths at REV
  local repo="$1" rev="$2" path out=""
  for path in "${PINNED_PATHS[@]}"; do
    out+="$(git -C "$repo" rev-parse --verify --quiet "$rev:$path" || echo -) "
  done
  printf '%s\n' "$out"
}

# The lock is a directory that already holds its owner's pid when it appears:
# it is built under a private name and renamed into place, which fails while
# another lock exists. A lock whose owner has exited is renamed away (only one
# contender wins that rename) and removed. Only the owner releases its lock.
rename_dir() { python3 -c 'import os, sys; os.rename(sys.argv[1], sys.argv[2])' "$1" "$2" 2>/dev/null; }

acquire_lock() { # exit 0 when held, 1 when another live installer holds it
  local lock="$GMG_HOME/lock" mine="$GMG_HOME/lock.new.$$" stale="$GMG_HOME/lock.stale.$$" pid _
  mkdir -p "$GMG_HOME"
  rm -rf "$mine"
  mkdir "$mine" && echo "$$" > "$mine/pid"
  for _ in 1 2; do
    if [ ! -e "$lock" ] && rename_dir "$mine" "$lock"; then
      trap 'release_lock' EXIT
      return 0
    fi
    pid="$(cat "$lock/pid" 2>/dev/null || true)"
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      break
    fi
    [ -n "$pid" ] || break  # the lock is mid-rename by another installer
    rename_dir "$lock" "$stale" && rm -rf "$stale"
  done
  rm -rf "$mine"
  return 1
}

release_lock() {
  [ "$(cat "$GMG_HOME/lock/pid" 2>/dev/null)" = "$$" ] || return 0
  rename_dir "$GMG_HOME/lock" "$GMG_HOME/lock.done.$$" && rm -rf "$GMG_HOME/lock.done.$$"
}

saved() { cat "$GMG_HOME/$1" 2>/dev/null || true; }

exclude_spotlight_marker() { # REPO: Spotlight's marker is not a change, in any worktree of REPO
  local exclude
  exclude="$(git -C "$1" rev-parse --path-format=absolute --git-common-dir)/info/exclude"
  mkdir -p "${exclude%/*}"
  grep -qxF .metadata_never_index "$exclude" 2>/dev/null && return 0
  # A last line without its newline would swallow the new pattern.
  if [ -s "$exclude" ] && [ -n "$(tail -c 1 "$exclude")" ]; then printf '\n' >> "$exclude"; fi
  printf '.metadata_never_index\n' >> "$exclude"
}

set_files_writable() { # SNAPSHOT MODE(+w|-w)
  local snap="$1" mode="$2" path
  for path in "${PINNED_PATHS[@]}"; do
    [ -e "$snap/$path" ] || continue
    if [ "$mode" = +w ]; then
      find "$snap/$path" -type f -exec chmod u+w {} + 2>/dev/null || true
    else
      find "$snap/$path" -type f -exec chmod a-w {} + 2>/dev/null || true
    fi
  done
}

remove_snapshot() { # REPO SNAPSHOT
  local repo="$1" snap="$2"
  [ -d "$snap" ] || return 0
  # An unpacked bundle, a leftover *.part of a failed unpack, or any snapshot on a Mac that installs bundles:
  # a plain rm, never git (a person's Mac refuses `git worktree`; cmux#81933 F3).
  if [ -f "$snap/$BUNDLE_MANIFEST" ] || [ "${snap%.part}" != "$snap" ] || [ -z "$repo" ] ||
     [ "$(install_from)" = bundle ]; then
    chmod -R u+w "$snap" 2>/dev/null || true
    rm -rf "$snap"
    return 0
  fi
  set_files_writable "$snap" +w
  git -C "$repo" worktree unlock "$snap" 2>/dev/null || true
  git -C "$repo" worktree remove --force "$snap" 2>/dev/null || rm -rf "$snap"
  git -C "$repo" worktree prune 2>/dev/null || true
}

run_tests() { # SNAPSHOT
  local snap="$1" modules=() module
  for module in ${GH_MERGE_GREEN_INSTALL_TESTS:-$DEFAULT_TESTS}; do
    [ -f "$snap/${module//.//}.py" ] && modules+=("$module")
  done
  [ "${#modules[@]}" -gt 0 ] || { say "no gh-merge-green tests found in $snap"; return 1; }
  say "running ${#modules[@]} test modules in $snap"
  (cd "$snap" && PYTHONPATH="$snap/tests${PYTHONPATH:+:$PYTHONPATH}" GH_MERGE_GREEN_NO_AUTO_UPDATE=1 python3 -m unittest "${modules[@]}")
}

no_build_host() { # this host runs no builds or test suites: host-baseline's CMUX_LOCAL_HEAVY_CHECKS=0, or ws-sync's
  # host_policy saying no-build (exit 3). Agent hosts have no build-role file, so only these name them.
  [ "${CMUX_LOCAL_HEAVY_CHECKS:-}" = 0 ] && return 0
  local policy="${CMUX_HOST_POLICY:-$HOME/.local/share/ws-sync/deploy/tools/host_policy.py}" rc=0
  [ -f "$policy" ] || return 1
  python3 "$policy" heavy-local-ok >/dev/null 2>&1 || rc=$?
  [ "$rc" = 3 ]
}

tests_where() { # local, or ci on a Mac or host that runs no test suites
  case "${GH_MERGE_GREEN_TESTS:-}" in local|ci) echo "$GH_MERGE_GREEN_TESTS"; return 0 ;; esac
  local role="${CMUX_LOCAL_BUILD_GUARDS_DIR:-$HOME/.local/lib/cmux-local-build-guards}/build-role"
  if [ -f "$role" ] && [ "$(cat "$role")" = submitter-only ]; then echo ci
  elif no_build_host; then echo ci
  else echo local; fi
}

install_from() { # bundle on a Mac that runs no test suites, else git
  case "${GH_MERGE_GREEN_INSTALL_FROM:-}" in git|bundle) echo "$GH_MERGE_GREEN_INSTALL_FROM"; return 0 ;; esac
  if [ "$(tests_where)" = ci ]; then echo bundle; else echo git; fi
}

bundle_sha() { # SNAPSHOT: the commit an unpacked bundle came from, or nothing
  [ -f "$1/$BUNDLE_MANIFEST" ] || return 0
  python3 -I "$BUNDLE_TOOL" sha "$1" 2>/dev/null || true
}

cmd_install_bundle() { # [--bin DIR] [--force]: download, check and unpack the release bundle; no git
  local bin="" force=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --bin) bin="$2"; shift 2 ;;
      --force) force=1; shift ;;
      --repo) shift 2 ;;  # the bundle names its own commit
      --skip-tests) shift ;;  # a bundle is published only after main's "CI fast guards" passed
      --ref) die "--ref installs from git; a bundle installs the commit its release names (GH_MERGE_GREEN_INSTALL_FROM=git for a ref)" ;;
      *) die "unknown install argument: $1" ;;
    esac
  done
  bin="${bin:-$(saved bin)}"
  bin="${bin:-$HOME/.local/bin}"
  [ -f "$BUNDLE_TOOL" ] || die "no $BUNDLE_TOOL next to this installer"
  acquire_lock || { say "another install is running; leaving it to finish"; return "${GMG_LOCK_HELD_STATUS:-0}"; }
  mkdir -p "$GMG_HOME/snapshots"
  printf '%s\n' "$bin" > "$GMG_HOME/bin"
  touch "$GMG_HOME/last-check"
  local tmp sha snap current err
  tmp="$(mktemp -d "$GMG_HOME/download.XXXXXX")"
  # gh's own reason (no login, a rate limit, a missing release) goes into the refusal, not /dev/null.
  if ! err="$("${GH_MERGE_GREEN_GH:-gh}" release download "$RELEASE_TAG" -R "$CI_TESTS_REPO" \
       -p release.json -p gh-merge-green.tar.gz -D "$tmp" 2>&1 >/dev/null)"; then
    rm -rf "$tmp"
    err="$(printf '%s\n' "$err" | tail -n 3 | tr '\n' ' ')"
    die "cannot download release $RELEASE_TAG of $CI_TESTS_REPO (gh: ${err% }); kept the current install"
  fi
  sha="$(python3 -I -c 'import json, re, sys
s = json.load(open(sys.argv[1])).get("sha", "")
print(s if re.fullmatch("[0-9a-f]{40}", str(s)) else "")' "$tmp/release.json" 2>/dev/null || true)"
  [ -n "$sha" ] || { rm -rf "$tmp"; die "release $RELEASE_TAG has no readable release.json; kept the current install"; }
  current="$(bundle_sha "$GMG_HOME/current")"
  if [ "$force" = 0 ] && [ "$current" = "$sha" ]; then
    rm -rf "$tmp"
    printf '%s\n' "$sha" > "$GMG_HOME/checked"
    link_bin "$bin"
    say "already current: ${sha:0:10}, the commit release $RELEASE_TAG names"
    return 0
  fi
  snap="$GMG_HOME/snapshots/$sha-$(date +%Y%m%d%H%M%S)-$$"
  if ! GH_MERGE_GREEN_GH="${GH_MERGE_GREEN_GH:-gh}" python3 -I "$BUNDLE_TOOL" unpack --release-json "$tmp/release.json" \
       --archive "$tmp/gh-merge-green.tar.gz" --dest "$snap" --repo "$CI_TESTS_REPO" >/dev/null; then
    rm -rf "$tmp" "$snap.part"
    die "release $RELEASE_TAG at ${sha:0:10} failed its hash check; kept the current install"
  fi
  rm -rf "$tmp"
  replace_link "snapshots/${snap##*/}" "$GMG_HOME/current"
  printf 'bundle\n' > "$GMG_HOME/from"
  printf '%s\n' "$sha" > "$GMG_HOME/checked"
  rm -f "$GMG_HOME/failed"
  link_bin "$bin"
  prune_snapshots "$(saved repo)"
  say "installed gh-merge-green from release $RELEASE_TAG, main ${sha:0:10} ($bin/gh-merge-green)"
}

ci_tests_verdict() { # SHA: success, failure or pending, read once through glaeda-gh
  local out
  out="$("${GH_MERGE_GREEN_GLAEDA:-glaeda-gh}" checks manaflow-ai/cmux "$1" \
    --consumer gh-merge-green-install --json 2>/dev/null)" || { echo pending; return 0; }
  printf '%s' "$out" | python3 -c 'import json, sys
try:
    state = json.load(sys.stdin)["heads"][sys.argv[1]]["found"][sys.argv[2]]
except (ValueError, KeyError, TypeError):
    state = None
if state and state[0] == "completed" and state[1] == "success":
    print("success")
elif state and state[0] == "completed" and state[1] in ("failure", "timed_out"):
    print("failure")
else:
    print("pending")' "$1" "$CI_TESTS_CHECK"
}

newest_green_main() { # the newest main commit whose main-push CI_TESTS_WORKFLOW run passed, or nothing
  "${GH_MERGE_GREEN_GH:-gh}" api \
    "repos/$CI_TESTS_REPO/actions/workflows/$CI_TESTS_WORKFLOW/runs?branch=main&event=push&status=success&per_page=1" \
    --jq '.workflow_runs[0].head_sha // empty' 2>/dev/null | head -n 1 || true
}

prune_snapshots() { # REPO: keep current and the newest others, never one younger than an hour
  local repo="$1" current snap kept=0
  current="$(cd "$GMG_HOME/current" 2>/dev/null && pwd -P || true)"
  [ -d "$GMG_HOME/snapshots" ] || return 0
  # shellcheck disable=SC2045 # snapshot names are hex SHAs, newest first
  for snap in $(ls -1t "$GMG_HOME/snapshots"); do
    snap="$GMG_HOME/snapshots/$snap"
    [ "$(cd "$snap" && pwd -P)" = "$current" ] && continue
    kept=$((kept + 1))
    [ "$kept" -lt "$KEEP_SNAPSHOTS" ] && continue
    [ "$(age_seconds "$snap")" -lt 3600 ] && continue
    remove_snapshot "$repo" "$snap"
  done
}

link_bin() { # BIN_DIR
  local bin="$1" link="$1/gh-merge-green"
  mkdir -p "$bin"
  if [ -e "$link" ] && [ ! -L "$link" ]; then
    mv "$link" "$link.pre-pinned.$(date +%Y%m%d%H%M%S)"
    say "moved the existing $link aside"
  fi
  replace_link "$GMG_HOME/current/scripts/gh-merge-green-pinned" "$link"
}

cmd_install() {
  if [ "$(install_from)" = bundle ]; then cmd_install_bundle "$@"; return; fi
  local repo="" ref="" bin="" skip_tests=0 force=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --repo) repo="$2"; shift 2 ;;
      --ref) ref="$2"; shift 2 ;;
      --bin) bin="$2"; shift 2 ;;
      --skip-tests) skip_tests=1; shift ;;
      --force) force=1; shift ;;
      *) die "unknown install argument: $1" ;;
    esac
  done
  repo="${repo:-$(saved repo)}"
  bin="${bin:-$(saved bin)}"
  bin="${bin:-$HOME/.local/bin}"
  [ -n "$repo" ] || die "pass --repo DIR (a cmux clone whose origin is GitHub) on the first install"
  repo="$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" ||
    die "--repo is not a git checkout"
  # Worktrees are added from the main checkout of that repository. A bare mirror (wt lanes are its worktrees) has
  # no main checkout: add them from the mirror itself, not from the folder it sits in.
  if [ "$(git -C "$repo" config --bool core.bare 2>/dev/null)" != true ]; then
    repo="$(git -C "$repo/.." rev-parse --show-toplevel 2>/dev/null || dirname "$repo")"
  fi
  # Exact URLs only: a lookalike host (evilgithub.com) must not be fetched and tested. The configured URL, not
  # `remote get-url`: a git cache's url.<mirror>.insteadOf rewrites what that prints, and the updater refused
  # every GitHub clone behind one (cmux#79536, 2026-12-10).
  case "$(git -C "$repo" config --get remote.origin.url 2>/dev/null)" in
    https://github.com/manaflow-ai/cmux|https://github.com/manaflow-ai/cmux.git) ;;
    git@github.com:manaflow-ai/cmux|git@github.com:manaflow-ai/cmux.git) ;;
    ssh://git@github.com/manaflow-ai/cmux|ssh://git@github.com/manaflow-ai/cmux.git) ;;
    *) [ "${GH_MERGE_GREEN_INSTALL_ANY_ORIGIN:-0}" = 1 ] || die "$repo's origin is not github.com/manaflow-ai/cmux" ;;
  esac
  acquire_lock || { say "another install is running; leaving it to finish"; return 0; }
  mkdir -p "$GMG_HOME/snapshots"
  printf '%s\n' "$repo" > "$GMG_HOME/repo"
  printf '%s\n' "$bin" > "$GMG_HOME/bin"
  exclude_spotlight_marker "$repo"

  git -C "$repo" fetch --quiet origin main || die "cannot fetch origin main in $repo"
  touch "$GMG_HOME/last-check"
  local sha main snap
  sha="$(git -C "$repo" rev-parse --verify --quiet "${ref:-refs/remotes/origin/main}^{commit}")" ||
    die "unknown ref ${ref:-origin/main}"
  main="$(git -C "$repo" rev-parse refs/remotes/origin/main)"
  git -C "$repo" merge-base --is-ancestor "$sha" "$main" ||
    die "$sha is not on origin/main; only reviewed main commits are installed"
  local entry
  for entry in scripts/gh-merge-green scripts/gh-merge-green-pinned scripts/install-gh-merge-green.sh; do
    git -C "$repo" cat-file -e "$sha:$entry" 2>/dev/null ||
      die "${sha:0:10} has no $entry, so it cannot be installed this way"
  done

  if [ "$force" = 0 ] && [ -d "$GMG_HOME/current" ] &&
     [ "$(fingerprint "$repo" "$sha")" = "$(fingerprint "$GMG_HOME/current" HEAD)" ]; then
    printf '%s\n' "$sha" > "$GMG_HOME/checked"
    rm -f "$GMG_HOME/failed"
    link_bin "$bin"
    say "already current: $(git -C "$GMG_HOME/current" rev-parse --short HEAD) runs the same gh-merge-green as ${sha:0:10}"
    return 0
  fi

  local where=skip
  [ "$skip_tests" = 1 ] || where="$(tests_where)"
  if [ "$where" = ci ]; then
    case "$(ci_tests_verdict "$sha")" in
      success) say "${sha:0:10} passed \"$CI_TESTS_CHECK\" on main, which runs the gh-merge-green tests; this Mac runs no test suites" ;;
      failure)
        printf '%s\n' "$sha" > "$GMG_HOME/failed"
        die "\"$CI_TESTS_CHECK\" failed at ${sha:0:10}; kept the current install" ;;
      *)
        local green=""
        [ "$sha" != "$main" ] || green="$(newest_green_main)"
        # The tip itself may be the green one: glaeda-gh had not read it, the REST read did.
        if [ -z "$green" ] || [ "$green" = "$(saved failed)" ] ||
           ! git -C "$repo" merge-base --is-ancestor "$green" "$main" 2>/dev/null; then
          say "\"$CI_TESTS_CHECK\" has not passed at ${sha:0:10} yet; kept the current install, the next update checks again"
          return 0
        fi
        say "\"$CI_TESTS_CHECK\" is not judged at ${sha:0:10} yet; installing ${green:0:10}, the newest main commit it passed on"
        sha="$green"
        if [ "$force" = 0 ] && [ -d "$GMG_HOME/current" ] &&
           [ "$(fingerprint "$repo" "$sha")" = "$(fingerprint "$GMG_HOME/current" HEAD)" ]; then
          printf '%s\n' "$sha" > "$GMG_HOME/checked"
          link_bin "$bin"
          say "already current: $(git -C "$GMG_HOME/current" rev-parse --short HEAD) runs the same gh-merge-green as ${sha:0:10}"
          return 0
        fi ;;
    esac
  fi

  # A fresh directory every time: the live snapshot is never removed or rebuilt
  # in place, so a failed or forced install leaves the working command alone.
  snap="$GMG_HOME/snapshots/$sha-$(date +%Y%m%d%H%M%S)-$$"
  git -C "$repo" worktree add --quiet --detach --no-checkout "$snap" "$sha"
  git -C "$snap" sparse-checkout set --no-cone "${SPARSE_PATTERNS[@]}"
  git -C "$snap" checkout --quiet --detach "$sha"
  if [ "$where" = local ] && ! run_tests "$snap"; then
    remove_snapshot "$repo" "$snap"
    printf '%s\n' "$sha" > "$GMG_HOME/failed"
    die "gh-merge-green tests failed at ${sha:0:10}; kept the current install"
  fi
  # Tests may leave caches behind; the snapshot must match its commit exactly.
  git -C "$snap" clean -fdxq
  if ! git -C "$snap" diff --quiet HEAD; then
    remove_snapshot "$repo" "$snap"
    die "snapshot for ${sha:0:10} differs from its commit after its tests; kept the current install"
  fi
  set_files_writable "$snap" -w
  git -C "$repo" worktree lock --reason "gh-merge-green pinned install (scripts/install-gh-merge-green.sh)" "$snap"
  replace_link "snapshots/${snap##*/}" "$GMG_HOME/current"
  printf '%s\n' "$sha" > "$GMG_HOME/checked"
  rm -f "$GMG_HOME/failed"
  link_bin "$bin"
  prune_snapshots "$repo"
  say "installed gh-merge-green from origin/main ${sha:0:10} ($bin/gh-merge-green)"
}

cmd_update() {
  local background=0 if_stale=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --background) background=1; shift ;;
      --if-stale) if_stale="$2"; shift 2 ;;
      *) die "unknown update argument: $1" ;;
    esac
  done
  local repo
  repo="$(saved repo)"
  [ -n "$repo" ] || [ "$(install_from)" = bundle ] || die "not installed; run: $SELF install --repo DIR"
  if [ -n "$if_stale" ] && [ "$(age_seconds "$GMG_HOME/last-check")" -lt "$if_stale" ]; then
    return 0
  fi
  touch "$GMG_HOME/last-check"
  if [ "$background" = 1 ]; then
    nohup "$SELF" update >>"$GMG_HOME/update.log" 2>&1 </dev/null &
    return 0
  fi
  if [ "$(install_from)" = bundle ]; then cmd_install_bundle; return; fi
  git -C "$repo" fetch --quiet origin main || die "cannot fetch origin main in $repo"
  local main
  main="$(git -C "$repo" rev-parse refs/remotes/origin/main)"
  [ "$main" = "$(saved checked)" ] && return 0
  if [ "$main" = "$(saved failed)" ]; then
    say "origin/main ${main:0:10} already failed the gh-merge-green tests; waiting for a newer commit"
    return 1
  fi
  # Install with main's own installer, not this snapshot's, so an installer bug fixed on main reaches a host
  # whose installed copy has it. 2026-12-10 to 12-13: a snapshot's origin check (it read the insteadOf
  # rewrite) refused every update, and update ran that same copy, so the fix on main never installed and the
  # pin stayed on a Dec 10 snapshot. Main's installer is reviewed code; its tests gate still decides.
  if [ "${GH_MERGE_GREEN_UPDATE_FROM_MAIN:-}" != 1 ]; then
    local fresh status=0
    fresh="$(mktemp "${TMPDIR:-/tmp}/install-gh-merge-green.XXXXXX")"
    if git -C "$repo" show "$main:scripts/install-gh-merge-green.sh" >"$fresh" 2>/dev/null &&
       ! cmp -s "$fresh" "$SELF"; then
      GH_MERGE_GREEN_UPDATE_FROM_MAIN=1 bash "$fresh" install --ref "$main" || status=$?
      rm -f "$fresh"
      return "$status"
    fi
    rm -f "$fresh"
  fi
  cmd_install --ref "$main"
}

cmd_repair() { # SNAPSHOT: restore an in-place edit from the snapshot's own commit
  local snap="$1"
  [ -d "$snap" ] || die "no snapshot at $snap"
  if [ -f "$snap/$BUNDLE_MANIFEST" ]; then  # a bundle has no git to restore from: install it again
    python3 -I "$BUNDLE_TOOL" verify "$snap" 2>/dev/null && return 0
    # Repaired means current is now another snapshot that verifies; a held lock installs nothing (F2).
    GMG_LOCK_HELD_STATUS=1 cmd_install_bundle --force || return 1
    local fresh
    fresh="$(cd "$GMG_HOME/current" 2>/dev/null && pwd -P || true)"
    if [ -z "$fresh" ] || [ "$fresh" = "$(cd "$snap" && pwd -P)" ] ||
       ! python3 -I "$BUNDLE_TOOL" verify "$fresh" 2>/dev/null; then
      say "could not restore $snap: current is not a fresh, verified bundle"
      return 1
    fi
    return 0
  fi
  set_files_writable "$snap" +w
  git -C "$snap" checkout --quiet HEAD -- "${PINNED_PATHS[@]}" 2>/dev/null ||
    git -C "$snap" checkout --quiet HEAD -- scripts/gh-merge-green scripts/ci
  set_files_writable "$snap" -w
  git -C "$snap" diff --quiet HEAD -- "${PINNED_PATHS[@]}"
}

cmd_status() {
  local current
  printf 'home     %s\n' "$GMG_HOME"
  printf 'repo     %s\n' "$(saved repo)"
  if current="$(bundle_sha "$GMG_HOME/current")" && [ -n "$current" ]; then
    printf 'current  %s (release %s)\n' "$current" "$RELEASE_TAG"
  elif current="$(git -C "$GMG_HOME/current" rev-parse HEAD 2>/dev/null)"; then
    printf 'current  %s\n' "$current"
  else
    printf 'current  (none)\n'
  fi
  printf 'checked  %s (%s days ago)\n' "$(saved checked)" "$(( $(age_seconds "$GMG_HOME/checked") / 86400 ))"
  [ -f "$GMG_HOME/failed" ] && printf 'failed   %s (origin/main commit whose tests failed)\n' "$(saved failed)"
  printf 'command  %s -> %s\n' "$(saved bin)/gh-merge-green" "$(readlink "$(saved bin)/gh-merge-green" 2>/dev/null || echo '(missing)')"
}

case "${1:-}" in
  install) shift; cmd_install "$@" ;;
  update) shift; cmd_update "$@" ;;
  repair) shift; cmd_repair "$@" ;;
  status) shift; cmd_status ;;
  *) sed -n '2,24p' "$SELF" | sed 's/^# \{0,1\}//' >&2; exit 2 ;;
esac
