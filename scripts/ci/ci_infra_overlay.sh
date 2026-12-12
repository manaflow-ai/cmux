set -euo pipefail
# Read anonymously from cmux's public ci-infra/stable, which cmux-infra's publish_stable.py fills with this tree's
# scripts/ci and stamps with .cmux-infra-sha (RFD 0284): no secret in any job (cmux#79085). The trusted ref only:
# ci-infra/stable, or the full sha of one of its commits vars.CI_INFRA_PIN freezes. Nothing a pull request sends picks it.
ref=refs/heads/ci-infra/stable how=ci-infra/stable
if [ -n "${CI_INFRA_PIN:-}" ]; then
  if [[ "$CI_INFRA_PIN" =~ ^[0-9a-f]{40}$ ]]; then ref=$CI_INFRA_PIN how="frozen by vars.CI_INFRA_PIN"
  else echo "::error::vars.CI_INFRA_PIN is not a full commit sha"; exit 1; fi
fi
fail() { echo "::error::$1"; exit 1; }
# OVERLAY_DEADLINE: the step's timeout-minutes (3) killed run 48387601083's resolve job with no word of what hung: its
# second overlay sat 193 s in a network git call 6 s after the first had taken 6 s (220 overlay steps of 12 nightlies:
# p50 4 s, p99 45 s). Every network call runs under one deadline that ends before the step's, so a stalled call is
# cut by name, its next try still runs, and the log says how long each call took.
budget=${CI_INFRA_OVERLAY_BUDGET_S:-160}
deadline=$((SECONDS + budget))
bounded() {  # bounded CAP WHAT CMD...: CMD for at most CAP seconds, never past the deadline
  local cap=$1 what=$2 left t0=$SECONDS rc=0
  shift 2
  left=$((deadline - ${reserve:-0} - SECONDS))
  [ "$left" -lt "$cap" ] && cap=$left
  if [ "$cap" -le 0 ]; then echo "cmux-infra overlay: no time left for $what" >&2; return 124; fi
  if command -v perl >/dev/null 2>&1; then perl -e '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' "$cap" "$@" || rc=$?
  else "$@" || rc=$?; fi
  if [ "$rc" = 142 ]; then echo "cmux-infra overlay: $what stalled past its $cap s bound, cut" >&2
  else echo "cmux-infra overlay: $what took $((SECONDS - t0)) s (exit $rc)" >&2; fi
  return "$rc"
}
work=$(mktemp -d "$RUNNER_TEMP/ci-infra.XXXXXXXX") || fail "no room for the cmux-infra tree"
# A process still writing in the scratch tree (git's auto-maintenance) must not fail the job: under set -e a failed
# EXIT trap turns a finished overlay red (nightly run 48865806823, "rm: cannot remove .../tree: Directory not empty").
trap 'rm -rf "$work" 2>/dev/null || rm -rf "$work" 2>/dev/null || echo "::warning::cmux-infra overlay: could not remove $work (a process still writes in it); left for the runner hook"' EXIT
# A skipped mirror checkout has no scripts to replace yet; its fallback checkout has its own overlay step.
find "$GITHUB_WORKSPACE" -maxdepth 4 -type d -path '*/scripts/ci' -not -path '*/node_modules/*' -prune \
  > "$work/checkouts" || fail "could not find cmux checkouts for the CI script overlay"
if [ ! -s "$work/checkouts" ]; then
  echo "cmux-infra overlay: no scripts/ci checkout yet"
  exit 0
fi
# Never a git prompt (nightly run 48409134344). The Mac token step puts the job token on every github.com fetch through
# GIT_CONFIG_COUNT; the -c below drops any header, since an expired one fails even a public read.
export GIT_TERMINAL_PROMPT=0
job=${GITHUB_JOB:-this job}
# Blobs come in one batch before checkout, and checkout never fetches lazily: run 48429980608's checkout stalled on a
# promisor blob fetch ("curl 28 Operation too slow ... could not fetch 2f1b8e15 from promisor remote") and nothing
# retried it. Each fetch is cut at CAP and tried 3 times, so one dropped connection ("Proxy CONNECT aborted", nightly
# run 48300974528) or one stall never fails the job.
cap=${CI_INFRA_FETCH_CAP_S:-40}
u=https://github.com/manaflow-ai/cmux.git
eager() {  # eager REF PATH...: REF's trees, PATH's blobs in one batch, then a checkout with no lazy fetch
  local r=$1 h oids i gx; shift
  for i in 1 2 3; do
    # A timed-out shallow fetch can leave shallow.lock. Retry in a fresh repository under this step's private temp dir.
    t="$work/tree-$i"
    git init -q "$t" || fail "no room for the cmux-infra tree"
    gx=(git -C "$t" -c gc.auto=0 -c maintenance.auto=false -c http.https://github.com/.extraheader= -c http.lowSpeedLimit=1 -c http.lowSpeedTime=20)
    bounded "$cap" "fetch try $i" "${gx[@]}" fetch -q --no-tags --depth=1 --filter=blob:none "$u" "$r" && break
    [ "$i" = 3 ] && return 1; sleep 3
  done
  h=$("${gx[@]}" rev-parse FETCH_HEAD) && oids=$("${gx[@]}" ls-tree -r "$h" -- "$@" | awk '$2 == "blob" {print $3}') \
    && [ -n "$oids" ] || return 1
  for i in 1 2 3; do
    # shellcheck disable=SC2086 # one want per blob
    bounded "$cap" "blobs try $i" "${gx[@]}" fetch -q --no-tags --no-write-fetch-head --filter=blob:none --refetch "$u" $oids && break
    [ "$i" = 3 ] && return 1; sleep 3
  done
  git -C "$t" sparse-checkout set --no-cone /scripts/ci/ /.cmux-infra-sha \
    || fail "no room for the cmux-infra tree"
  GIT_NO_LAZY_FETCH=1 "${gx[@]}" -c remote.origin.promisor=false checkout -q --detach "$h"
}
eager "$ref" scripts/ci/ .cmux-infra-sha || fail "$job could not fetch cmux's ci-infra $ref (public, no token)"
src="$t/scripts/ci" && [ -d "$src" ] || fail "$job: cmux's ci-infra $ref has no scripts/ci"
sha=$(tr -dc '0-9a-f' < "$t/.cmux-infra-sha") || sha=
[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || fail "$job: cmux's ci-infra $ref has no .cmux-infra-sha stamp"
echo "CI_INFRA_SHA=$sha" >> "$GITHUB_ENV"
echo "cmux-infra scripts/ci: [${sha:0:12}](https://github.com/manaflow-ai/cmux-infra/commit/$sha) ($how)" >> "$GITHUB_STEP_SUMMARY"
n=0
# Every cmux checkout in the workspace (the root, .publish-tooling and the like): a scripts/ci dir holding a name
# cmux-infra's has. Each gets cmux-infra's bytes over its copy.
while IFS= read -r d; do
  hit=
  for f in "$d"/*; do [ -e "$src/${f##*/}" ] && { hit=1; break; }; done
  [ -n "$hit" ] || continue
  cp -R "$src/." "$d/" || fail "could not overlay cmux-infra scripts into $d"
  n=$((n + 1))
done < "$work/checkouts"
[ "$n" -gt 0 ] || fail "no cmux checkout accepted the trusted CI script overlay"
echo "cmux-infra ${sha:0:12} scripts/ci laid over $n checkout(s)"
