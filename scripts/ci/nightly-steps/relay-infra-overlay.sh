#!/usr/bin/env bash
# Called by warm-checkout.sh after its `git reset --hard`: lay cmux-infra's scripts/ci back over the workspace.
#
# Nightly run 48388771012 (a fleet Mac, 12-09) failed on "artifact of binary target 'CCmuxAppFFI' has changed checksum"
# although cmux-infra#3673 (the checksum preflight) and #3676 (--prepare-app-ffi) were merged. The job laid cmux-infra's
# scripts/ci over the workspace (the "Run cmux-infra's CI scripts" step), then the warm checkout ran
# `checkout --force` + `git clean` + `reset --hard` to the build sha and put cmux's pinned copy of scripts/ci back. Every
# later step (app-build-release.sh, the preflight, the clone into the build root) ran the pre-fix copies.
# .publish-tooling survives the clean and holds the workflow commit's scripts with the overlay on top: each file there
# that differs from the workflow commit's tree is cmux-infra's, and goes over the workspace's scripts/ci.
#
# The workflow commit's tree is read by blob hash, never by `git status` in .publish-tooling: the host-mirror checkout
# serves it with no .git (keep-git: false), so a `git -C .publish-tooling status` read the workspace's repository, which
# lists nothing under .publish-tooling. Every warm checkout then warned "infra overlay lost ... differs in no file"
# (nightly runs 48514857455, 48537218588 and others, 12-10) though the overlay was there to lay.
set -euo pipefail
ws=${GITHUB_WORKSPACE:?}
tool=$ws/.publish-tooling
work=$(mktemp -d "${RUNNER_TEMP:-/tmp}/relay-infra.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
if [ -z "${CI_INFRA_SHA:-}" ]; then
  run_ref=${CI_INFRA_RUN_REF:-}
  if [ -z "$run_ref" ]; then
    echo "infra overlay: this job laid none (CI_INFRA_SHA unset); nothing to re-lay after the warm checkout"
    exit 0
  fi
  if [[ ! "$run_ref" =~ ^[0-9a-f]{40}$ ]]; then
    echo "::warning title=infra overlay lost::CI_INFRA_RUN_REF is not a 40-hex commit (${run_ref:0:12}); later steps run pinned CI scripts"
    exit 0
  fi
  mirror=
  for g in /var/lib/cmux-git/cmux.git "${GLAEDA_GIT_MIRROR_DIR:-/Users/Shared/cmux-build-fleet/git}/cmux.git" "$ws/.git"; do
    [ -e "$g" ] || continue
    if git -c safe.directory='*' --git-dir="$g" cat-file -e "${run_ref}^{tree}" 2>/dev/null; then mirror=$g; break; fi
  done
  if [ -z "$mirror" ]; then
    echo "::warning title=infra overlay lost::no local repository has CI_INFRA_RUN_REF ${run_ref:0:12}; later steps run pinned CI scripts"
    exit 0
  fi
  mkdir -p "$work/run-ref"
  if ! git -c safe.directory='*' --git-dir="$mirror" archive "$run_ref" scripts/ci 2>/dev/null | tar -x -C "$work/run-ref" \
      || [ ! -d "$work/run-ref/scripts/ci" ]; then
    echo "::warning title=infra overlay lost::could not extract scripts/ci from CI_INFRA_RUN_REF ${run_ref:0:12}; later steps run pinned CI scripts"
    exit 0
  fi
  laid=0
  for target in "$tool/scripts/ci" "$ws/scripts/ci"; do
    [ -d "$target" ] || continue
    cp -R "$work/run-ref/scripts/ci/." "$target/"
    laid=$((laid + 1))
  done
  if [ "$laid" -eq 0 ]; then
    echo "::warning title=infra overlay lost::no scripts/ci target directory to overlay from CI_INFRA_RUN_REF ${run_ref:0:12}"
    exit 0
  fi
  infra_sha=$(git -c safe.directory='*' --git-dir="$mirror" show "$run_ref:.cmux-infra-sha" 2>/dev/null | tr -d '[:space:]' || true)
  [[ "$infra_sha" =~ ^[0-9a-f]{40}$ ]] || infra_sha=$run_ref
  [ -n "${GITHUB_ENV:-}" ] && echo "CI_INFRA_SHA=$infra_sha" >> "$GITHUB_ENV"
  echo "infra overlay laid from CI_INFRA_RUN_REF (${run_ref:0:12}, cmux-infra ${infra_sha:0:12}, zero network): overlaid $laid scripts/ci dir(s)"
  exit 0
fi
lost() { echo "::warning title=infra overlay lost::the warm checkout put the build sha's pinned scripts/ci back over cmux-infra ${CI_INFRA_SHA:0:12} and it could not be laid again ($1): later steps run stale CI scripts"; exit 0; }
[ -d "$tool/scripts/ci" ] || lost "no .publish-tooling/scripts/ci"
[ -d "$ws/scripts/ci" ] || lost "no workspace scripts/ci"
# The workflow commit: .publish-tooling's own HEAD when it is a git checkout, else GITHUB_SHA read from the workspace's
# repository or the host mirror.
repo= sha=
if [ -e "$tool/.git" ] && sha=$(git -c safe.directory='*' -C "$tool" rev-parse --verify -q 'HEAD^{commit}' 2>/dev/null) \
  && [ "$(git -c safe.directory='*' -C "$tool" rev-parse --show-toplevel 2>/dev/null)" = "$(cd "$tool" && pwd -P)" ]; then
  repo=$(git -c safe.directory='*' -C "$tool" rev-parse --absolute-git-dir)
else
  sha=${GITHUB_SHA:-}
  [ -n "$sha" ] || lost ".publish-tooling is not a git checkout and GITHUB_SHA is unset"
  for g in "$ws/.git" /var/lib/cmux-git/cmux.git "${GLAEDA_GIT_MIRROR_DIR:-/Users/Shared/cmux-build-fleet/git}/cmux.git"; do
    [ -e "$g" ] || continue
    if git -c safe.directory='*' --git-dir="$g" cat-file -e "$sha^{tree}" 2>/dev/null; then repo=$g; break; fi
  done
fi
[ -n "$repo" ] || lost "no repository here has the workflow commit ${sha:0:12}"
git -c safe.directory='*' --git-dir="$repo" ls-tree -r "$sha" -- scripts/ci > "$work/base" \
  || lost "could not read the workflow commit's scripts/ci"
(cd "$tool" && find scripts/ci -type f ! -path '*__pycache__*' ! -name '*.pyc' | LC_ALL=C sort) > "$work/files"
[ -s "$work/files" ] || lost "empty .publish-tooling/scripts/ci"
sed "s|^|$tool/|" "$work/files" | git hash-object --no-filters --stdin-paths > "$work/hashes" \
  || lost "could not hash .publish-tooling/scripts/ci"
paste "$work/hashes" "$work/files" \
  | awk -F'\t' 'NR==FNR { split($1, a, " "); base[$2] = a[3]; next } base[$2] != $1 { print $2 }' "$work/base" - \
  > "$work/changed"
n=0
while IFS= read -r rel; do
  [ -f "$tool/$rel" ] && [ ! -L "$tool/$rel" ] || continue
  mkdir -p "$ws/$(dirname "$rel")"
  cp -p "$tool/$rel" "$ws/$rel"
  n=$((n + 1))
done < "$work/changed"
if [ "$n" -eq 0 ]; then lost "cmux-infra's tree differs from the workflow commit's in no file"; fi
echo "infra overlay re-laid after the warm checkout: $n file(s) of cmux-infra ${CI_INFRA_SHA:0:12} scripts/ci over the workspace"
