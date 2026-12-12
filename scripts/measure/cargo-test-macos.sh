#!/usr/bin/env bash
# One or more cmux-tui crates' `cargo test` on a fleet Mac, at any commit. `cmux-ci test --os macos` serves only the
# HQ repository, and ci/steps.toml has no macOS step for most cmux-tui crates, so a crate with macOS-only code paths
# (cmux-git-cache's ioreg idle read and taskpolicy disk tier, cmux#79247) had no way to get a macOS verdict before
# it landed. This is that way:
#
#   cmux-ci run --class light --os macos --measurement --label measure \
#     --script scripts/measure/cargo-test-macos.sh --ref SCRIPT_SHA \
#     --arg=package=cmux-git-cache [--arg=package=...] [--arg=ref=SHA_UNDER_TEST] --timeout 3600
#
# ref= (a 40-hex commit, default this checkout's HEAD) is checked out into a temp worktree, so a PR head that
# predates this script still gets a verdict. Output: the cargo output, then CTM lines (one per package: its
# `test result:` sums and exit status). Exit: the first failing package's status, 0 when all pass, 3 when a
# package ran no test, 2 on a bad argument, 4 when ref= could not be checked out.
set -uo pipefail
ref=""
packages=""
for arg in "$@"; do
  case "$arg" in
    ref=*|--arg=ref=*) ref="${arg#--arg=}"; ref="${ref#ref=}" ;;
    package=*|--arg=package=*) p="${arg#--arg=}"; packages="$packages ${p#package=}" ;;
    *) echo "cargo-test-macos.sh: unknown argument $arg" >&2; exit 2 ;;
  esac
done
[[ -n "${packages// /}" ]] || { echo "cargo-test-macos.sh: give at least one package=NAME" >&2; exit 2; }
root="$(git rev-parse --show-toplevel)"
cd "$root" || exit 4
[[ -n "$ref" ]] || ref="$(git rev-parse HEAD)"
[[ "$ref" =~ ^[0-9a-f]{40}$ ]] || { echo "cargo-test-macos.sh: ref= must be a 40-hex commit SHA" >&2; exit 2; }
tree="$root"
if [[ "$ref" != "$(git rev-parse HEAD)" ]]; then
  # A warm slot's checkout has no origin remote: measure_fetch_commit tries origin, the fleet mirror, then GitHub.
  source "$(dirname "${BASH_SOURCE[0]}")/fetch-commit.sh"
  measure_fetch_commit "$root" "$ref" || { echo "CTM ref $ref: fetch failed"; exit 4; }
  tree="$(mktemp -d "${TMPDIR:-/tmp}/cargo-test-macos.XXXXXX")"
  trap 'git -C "$root" worktree remove --force "$tree" >/dev/null 2>&1' EXIT
  git worktree add -q --detach "$tree" "$ref" || { echo "CTM ref $ref: checkout failed"; exit 4; }
fi
echo "CTM ref $ref on $(uname -sm) $(sw_vers -productVersion 2>/dev/null || true)"
status=0
lines=""
for p in $packages; do
  log="$(mktemp "${TMPDIR:-/tmp}/ctm-$p.XXXXXX")"
  (cd "$tree/cmux-tui" && cargo test -p "$p") 2>&1 | tee "$log"
  rc=${PIPESTATUS[0]}
  passed=$(awk '/^test result:/{for(i=1;i<=NF;i++) if($(i)=="passed;") s+=$(i-1)} END{print s+0}' "$log")
  failed=$(awk '/^test result:/{for(i=1;i<=NF;i++) if($(i)=="failed;") s+=$(i-1)} END{print s+0}' "$log")
  rm -f "$log"
  if (( rc == 0 && passed + failed == 0 )); then rc=3; fi
  lines="$lines
CTM package $p passed=$passed failed=$failed exit=$rc"
  (( status == 0 && rc != 0 )) && status=$rc
done
echo "$lines"
echo "CTM exit=$status"
exit "$status"
