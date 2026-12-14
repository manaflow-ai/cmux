#!/usr/bin/env bash
set -euo pipefail
export GIT_TERMINAL_PROMPT=0 GIT_CONFIG_COUNT=0
ref=refs/heads/ci-infra/stable how=ci-infra/stable
if [ -n "${CI_INFRA_PIN:-}" ]; then
  if [[ "$CI_INFRA_PIN" =~ ^[0-9a-f]{40}$ ]]; then ref=$CI_INFRA_PIN how="frozen by vars.CI_INFRA_PIN"
  else echo "::warning::vars.CI_INFRA_PIN is not a full commit sha: this job runs its in-tree scripts/ci"; exit 0; fi
fi
# Why: 2026-12-11-one-ci-infra-ref-per-run.md
if [ "$how" = ci-infra/stable ] && [[ "${CI_INFRA_RUN_REF:-}" =~ ^[0-9a-f]{40}$ ]]; then
  ref=$CI_INFRA_RUN_REF how="ci-infra/stable as decide resolved it for this run"
fi
# Why: fail-echo-warning-1-this-job-runs-its-in-tree-sc.md
fail() { echo "::warning::$1: this job runs its in-tree scripts/ci"; exit 0; }
work=$(mktemp -d "$RUNNER_TEMP/ci-infra.XXXXXXXX") || fail "no room for the cmux-infra tree"
# Why: 2026-12-11-ci-infra-overlay-cleanup-waits.md
cleanup() {
  local rc=$? i
  for i in 1 2 3 4 5 6 7 8 9 10; do rm -rf "$work" 2>/dev/null && exit "$rc"; sleep 1; done
  echo "::warning::cmux-infra overlay: $work still written to 10 s after the step; the runner's temp sweep removes it"
  exit "$rc"
}
trap cleanup EXIT
# Why: find-github-workspace-maxdepth-4-type-d-path-scr.md
find "$GITHUB_WORKSPACE" -maxdepth 4 -type d -path '*/scripts/ci' -not -path '*/node_modules/*' -prune \
  > "$work/checkouts" || fail "could not find cmux checkouts for the CI script overlay"
if [ ! -s "$work/checkouts" ]; then
  echo "cmux-infra overlay: no scripts/ci checkout yet"
  exit 0
fi
# Why: t-work-tree.md
t="$work/tree"
g() { git -C "$t" -c http.extraheader= -c gc.auto=0 -c maintenance.auto=false -c http.lowSpeedLimit=1 -c http.lowSpeedTime=40 "$@"; }
git init -q "$t" && g remote add origin https://github.com/manaflow-ai/cmux.git \
  && g sparse-checkout set --no-cone /scripts/ci/ /.cmux-infra-sha || fail "no room for the cmux-infra tree"
# Why: what-manaflow-ai-cmux-ref-credential-none-an-ano.md
what="manaflow-ai/cmux $ref (credential: none, an anonymous read of the public repo with the job header cleared)"
missing="$what is missing on GitHub: ci-infra/stable renamed or deleted, or vars.CI_INFRA_PIN not on it"
# Why: 2026-12-11-ci-infra-pin-missing-takes-stable.md
unpin() {
  echo "::warning::$missing: taking ci-infra/stable instead (clear vars.CI_INFRA_PIN)"
  ref=refs/heads/ci-infra/stable how="ci-infra/stable (vars.CI_INFRA_PIN missing on GitHub)" want=
  what="manaflow-ai/cmux $ref (credential: none, an anonymous read of the public repo with the job header cleared)"
  missing="$what is missing on GitHub: ci-infra/stable renamed or deleted"
}
# Why: 2026-12-11-ci-infra-overlay-bound-and-cache.md
cache="${RUNNER_TOOL_CACHE:-${HOME:-/nonexistent}/.cache}/cmux-ci-infra" want=
if [[ "$ref" =~ ^[0-9a-f]{40}$ ]]; then want=$ref
else
  want=$(perl -e '$t=shift; defined($p=fork) or die "fork $!"; if(!$p){setpgrp; exec @ARGV or die "exec $ARGV[0] $!\n"} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' 20 git -c http.extraheader= ls-remote \
    https://github.com/manaflow-ai/cmux.git "$ref" 2>/dev/null | awk 'NR == 1 { print $1 }') || want=
fi
got= try=0
if [[ "$want" =~ ^[0-9a-f]{40}$ ]] && [ -f "$cache/$want/.complete" ] && [ -d "$cache/$want/scripts/ci" ]; then
  t="$cache/$want" got=cache
  touch "$t/.complete" 2>/dev/null || true
fi
while [ -z "$got" ] && [ "$try" -lt 2 ]; do
  try=$((try + 1))
  if perl -e '$t=shift; defined($p=fork) or die "fork $!"; if(!$p){setpgrp; exec @ARGV or die "exec $ARGV[0] $!\n"} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' 50 git -C "$t" -c http.extraheader= -c gc.auto=0 -c maintenance.auto=false fetch -q --no-tags --depth=1 \
    --filter=blob:none origin "$ref" 2> "$work/fetch.err" && g checkout -q --detach FETCH_HEAD; then
    got=git; break
  fi
  sed 's/^/  git: /' "$work/fetch.err" >&2 || true
  if grep -qiE "couldn't find remote ref|not our ref|unadvertised object" "$work/fetch.err"; then
    [ "$ref" != refs/heads/ci-infra/stable ] || fail "$missing"
    unpin; try=0; continue
  fi
  sleep 5
done
if [ -z "$got" ]; then
  echo "both git tries of $what failed; trying codeload.github.com"
  code=$(curl -q -sS -L --max-time 60 --speed-limit 1 --speed-time 30 -o "$work/stable.tgz" -w '%{http_code}' \
    "https://codeload.github.com/manaflow-ai/cmux/tar.gz/$ref") || code=000
  if [ "$code" = 404 ] && [ "$ref" != refs/heads/ci-infra/stable ]; then
    unpin
    code=$(curl -q -sS -L --max-time 60 --speed-limit 1 --speed-time 30 -o "$work/stable.tgz" -w '%{http_code}' \
      "https://codeload.github.com/manaflow-ai/cmux/tar.gz/$ref") || code=000
  fi
  [ "$code" = 404 ] && fail "$missing (codeload HTTP 404)"
  [ "$code" = 200 ] || fail "fetching $what failed: git twice (stalled or refused), then codeload HTTP $code"
  rm -rf "$t" && mkdir -p "$t" && tar -xzf "$work/stable.tgz" -C "$t" --strip-components=1 \
    || fail "codeload's tarball of $what did not unpack"
  got=codeload
fi
if [ "$got" = git ] && [[ "$want" =~ ^[0-9a-f]{40}$ ]] && [ "$(g rev-parse HEAD 2>/dev/null)" = "$want" ] \
  && [ -d "$t/scripts/ci" ] && mkdir -p "$cache" && part=$(mktemp -d "$cache/.part.XXXXXXXX"); then
  if cp -R "$t/scripts" "$t/.cmux-infra-sha" "$part/" && touch "$part/.complete" \
    && rm -rf "${cache:?}/$want" && mv "$part" "$cache/$want"; then
    # Keep the five most recently used commits.
    ls -1t "$cache" | grep -E '^[0-9a-f]{40}$' | tail -n +6 | while IFS= read -r old; do rm -rf "${cache:?}/$old"; done
  else rm -rf "$part"; fi
fi
src="$t/scripts/ci" && [ -d "$src" ] || fail "ci-infra/stable has no scripts/ci"
sha=$(cat "$t/.cmux-infra-sha") && [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || fail "ci-infra/stable has no .cmux-infra-sha"
echo "CI_INFRA_SHA=$sha" >> "$GITHUB_ENV"
ref_sha=$want; [ -n "$ref_sha" ] || [ "$got" != git ] || ref_sha=$(g rev-parse HEAD 2>/dev/null) || ref_sha=
echo "CI_INFRA_REF_SHA=$ref_sha" >> "$GITHUB_ENV"
echo "cmux-infra scripts/ci: [${sha:0:12}](https://github.com/manaflow-ai/cmux-infra/commit/$sha) ($how, via $got)" >> "$GITHUB_STEP_SUMMARY"
n=0
# Why: 2026-12-10-every-cmux-checkout-in-the-workspace-the-l360.md
while IFS= read -r d; do
  hit=
  # This checker stays tracked in cmux after the other scripts move.
  [ ! -f "$d/language_boundaries.py" ] || hit=1
  for f in "$d"/*; do [ -e "$src/${f##*/}" ] && { hit=1; break; }; done
  [ -n "$hit" ] || continue
  cp -R "$src/." "$d/" || fail "could not overlay cmux-infra scripts into $d"
  n=$((n + 1))
done < "$work/checkouts"
[ "$n" -gt 0 ] || fail "no cmux checkout accepted the trusted CI script overlay"
echo "cmux-infra ${sha:0:12} scripts/ci laid over $n checkout(s)"
