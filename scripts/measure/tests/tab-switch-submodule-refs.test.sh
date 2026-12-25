#!/usr/bin/env bash
# tab-switch.sh checks that each submodule commit its build checks out can be fetched before it builds: a step hit
# "cannot fetch" on a ghostty pointer only after it had taken the host (a fleet Mac, 2026-11-16). Here the script runs in a
# scratch superproject whose ghostty pointer and remotes are local file:// repositories (no network), with a stub
# GhosttyKit download that stops it right after the check: a fetchable pointer passes; a pointer the fork lacks, a
# host mirror older than the pointer, and an unreachable remote each exit 3 with a TSW line naming which.
set -euo pipefail
# shellcheck source=scripts/cmux-next/tests/lib/git-fixture.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../cmux-next/tests/lib/git-fixture.sh"  # drops inherited GIT_DIR/GIT_CONFIG redirects; turns off background maintenance
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../tab-switch.sh"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/tab-switch-submodule-refs.XXXXXX")"
git_fixture_trap_exit 'rm -rf -- "$tmp"'

home="$tmp/home"
mkdir -p "$home"
# The global config is this fake HOME's own file: a runner that exports GIT_CONFIG_GLOBAL=/dev/null (the fleet
# pool) would otherwise send `git config --global` to /dev/null ("could not lock config file /dev/null").
export HOME="$home" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$home/.gitconfig"
git config --global user.email t@example.invalid
git config --global user.name t
git config --global protocol.file.allow always
git config --global init.defaultBranch main

# The fork: serves any commit by id (as GitHub does) and partial clones.
fork="$tmp/fork.git"
git_fixture_init "$tmp/fork-work"
git -C "$tmp/fork-work" commit -q --allow-empty -m one
pushed="$(git -C "$tmp/fork-work" rev-parse HEAD)"
git -C "$tmp/fork-work" commit -q --allow-empty -m two
newer="$(git -C "$tmp/fork-work" rev-parse HEAD)"
git_fixture_clone --bare "$tmp/fork-work" "$fork"
git -C "$fork" config uploadpack.allowAnySHA1InWant true
git -C "$fork" config uploadpack.allowFilter true
unpushed=0123456789abcdef0123456789abcdef01234567
# A mirror that stopped before the newer commit.
mirror="$tmp/mirror.git"
git_fixture_clone --bare "$tmp/fork-work" "$mirror"
git -C "$mirror" update-ref refs/heads/main "$pushed"
git -C "$mirror" reflog expire --expire=now --all
git -C "$mirror" gc -q --prune=now
git -C "$mirror" config uploadpack.allowAnySHA1InWant true
git -C "$mirror" config uploadpack.allowFilter true

superproject() { # NAME POINTER URL: a repository whose HEAD records ghostty and ghostty-next at POINTER from URL
  local repo="$tmp/$1"
  mkdir -p "$repo/scripts/measure"
  cp "$script" "$repo/scripts/measure/tab-switch.sh"
  cp "$(dirname "$script")/remove-scratch.sh" "$repo/scripts/measure/"  # tab-switch.sh sources it
  printf '#!/usr/bin/env bash\necho PAST_CHECK >&2\nexit 97\n' >"$repo/scripts/download-prebuilt-ghosttykit.sh"
  chmod +x "$repo/scripts/download-prebuilt-ghosttykit.sh"
  git -C "$repo" init -q
  local sub
  for sub in ghostty ghostty-next; do
    printf '[submodule "%s"]\n\tpath = %s\n\turl = %s\n' "$sub" "$sub" "$3" >>"$repo/.gitmodules"
  done
  git -C "$repo" add .gitmodules scripts
  for sub in ghostty ghostty-next; do
    git -C "$repo" update-index --add --cacheinfo "160000,$2,$sub"
  done
  git -C "$repo" commit -q -m fixture
  echo "$repo"
}

fails=0
run() { # NAME EXPECT_EXIT EXPECT_TEXT REPO
  local name="$1" want="$2" text="$3" repo="$4" out rc start
  start=$SECONDS
  set +e
  out="$(cd "$repo" && CMUX_CEF_R2_ACCOUNT_ID=a CMUX_CEF_R2_ACCESS_KEY_ID=b CMUX_CEF_R2_SECRET_ACCESS_KEY=c \
    bash scripts/measure/tab-switch.sh --rounds=1 2>&1)"
  rc=$?
  set -e
  if [[ "$rc" != "$want" || "$out" != *"$text"* || $((SECONDS - start)) -gt 10 ]]; then
    echo "FAIL $name: exit $rc (want $want), $((SECONDS - start)) s; output:"
    echo "$out" | head -n 20
    fails=$((fails + 1))
  else
    echo "ok   $name"
  fi
}

mirror_cfg="$home/.gitconfig.mirror"
cp "$home/.gitconfig" "$mirror_cfg"
GIT_CONFIG_GLOBAL="$mirror_cfg" git config --global "url.file://$mirror.insteadOf" "file://$fork"

run_case() { # IDX USE_MIRROR NAME EXPECT_EXIT EXPECT_TEXT REPO_NAME POINTER URL
  local idx="$1" use_mirror="$2" name="$3" want="$4" text="$5" rname="$6" ptr="$7" url="$8"
  local cfg="$home/.gitconfig"
  [[ "$use_mirror" == 1 ]] && cfg="$mirror_cfg"
  local repo
  repo="$(GIT_CONFIG_GLOBAL="$cfg" superproject "$rname" "$ptr" "$url")"
  GIT_CONFIG_GLOBAL="$cfg" run "$name" "$want" "$text" "$repo"
  return "$fails"
}

if [[ "${TAB_SWITCH_SUBMODULE_REFS_SERIAL:-0}" == "1" ]]; then
  run_case 1 0 "a pointer the fork has passes" 97 PAST_CHECK ok "$newer" "file://$fork" || fails=$((fails + 1))
  run_case 2 0 "a pointer the fork lacks fails before building" 3 "was never pushed to the fork" unpushed "$unpushed" "file://$fork" || fails=$((fails + 1))
  run_case 3 0 "an unreachable remote fails before building" 3 "cannot be reached from this host" gone "$newer" "file://$tmp/no-such.git" || fails=$((fails + 1))
  run_case 4 1 "a stale mirror fails before building and names it" 3 "mirror file://$mirror lacks it" stale "$newer" "file://$fork" || fails=$((fails + 1))
  run_case 5 1 "a mirror that has the pointer passes" 97 PAST_CHECK fresh "$pushed" "file://$fork" || fails=$((fails + 1))
else
  pids=()
  ( run_case 1 0 "a pointer the fork has passes" 97 PAST_CHECK ok "$newer" "file://$fork" ) >"$tmp/c1.out" 2>"$tmp/c1.err" & pids+=("$!")
  ( run_case 2 0 "a pointer the fork lacks fails before building" 3 "was never pushed to the fork" unpushed "$unpushed" "file://$fork" ) >"$tmp/c2.out" 2>"$tmp/c2.err" & pids+=("$!")
  ( run_case 3 0 "an unreachable remote fails before building" 3 "cannot be reached from this host" gone "$newer" "file://$tmp/no-such.git" ) >"$tmp/c3.out" 2>"$tmp/c3.err" & pids+=("$!")
  ( run_case 4 1 "a stale mirror fails before building and names it" 3 "mirror file://$mirror lacks it" stale "$newer" "file://$fork" ) >"$tmp/c4.out" 2>"$tmp/c4.err" & pids+=("$!")
  ( run_case 5 1 "a mirror that has the pointer passes" 97 PAST_CHECK fresh "$pushed" "file://$fork" ) >"$tmp/c5.out" 2>"$tmp/c5.err" & pids+=("$!")
  for pid in "${pids[@]}"; do
    set +e
    wait "$pid"
    rc=$?
    set -e
    (( rc != 0 )) && fails=$((fails + 1))
  done
  for i in 1 2 3 4 5; do
    [[ -f "$tmp/c$i.out" ]] && cat "$tmp/c$i.out"
    [[ -s "$tmp/c$i.err" ]] && cat "$tmp/c$i.err" >&2
  done
fi

if [[ "$fails" -gt 0 ]]; then
  echo "$fails case(s) failed"
  exit 1
fi
echo "tab-switch submodule ref check: all cases passed"
