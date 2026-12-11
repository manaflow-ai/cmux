#!/usr/bin/env bash
# Called by warm-checkout.sh after its `git reset --hard`: lay cmux-infra's scripts/ci back over the workspace.
#
# Nightly run 48388771012 (a fleet Mac, 12-09) failed on "artifact of binary target 'CCmuxAppFFI' has changed checksum"
# although cmux-infra#3673 (the checksum preflight) and #3676 (--prepare-app-ffi) were merged. The job laid cmux-infra's
# scripts/ci over the workspace (the "Run cmux-infra's CI scripts" step), then the warm checkout ran
# `checkout --force` + `git clean` + `reset --hard` to the build sha and put cmux's pinned copy of scripts/ci back. Every
# later step (app-build-release.sh, the preflight, the clone into the build root) ran the pre-fix copies.
# cmux's nightly.yml has no overlay step after the warm checkout (its step text is inlined, so a change to
# ci_infra_overlay.sh cannot reach it), so the checkout restores the overlay itself. .publish-tooling survives the
# clean and holds the workflow commit's scripts with the overlay on top: what git sees there as modified or new under
# scripts/ci is cmux-infra's, and goes over the workspace's scripts/ci.
set -euo pipefail
ws=${GITHUB_WORKSPACE:?}
tool=$ws/.publish-tooling
if [ -z "${CI_INFRA_SHA:-}" ]; then
  echo "infra overlay: this job laid none (CI_INFRA_SHA unset); nothing to re-lay after the warm checkout"
  exit 0
fi
lost() { echo "::error title=infra overlay lost::the warm checkout put the build sha's pinned scripts/ci back over cmux-infra ${CI_INFRA_SHA:0:12} and it could not be laid again ($1): refusing to run stale CI scripts"; exit 1; }
[ -d "$tool/scripts/ci" ] || lost "no .publish-tooling/scripts/ci"
[ -d "$ws/scripts/ci" ] || lost "no workspace scripts/ci"
list=$(mktemp "${RUNNER_TEMP:-/tmp}/relay-infra.XXXXXXXX")
trap 'rm -f "$list"' EXIT
provenance="$tool/.cmux-infra-scripts.list"
if [ -s "$provenance" ]; then
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    printf '  %s\0' "$rel"
  done < "$provenance" > "$list"
else
  git -c safe.directory="$tool" -C "$tool" status --porcelain=v1 -z --untracked-files=all -- scripts/ci > "$list" 2>/dev/null \
    || lost ".publish-tooling is neither a git checkout nor a trusted provenance list"
fi
n=0
while IFS= read -r -d '' entry; do
  if [[ "$entry" == '  '* ]]; then
    rel=${entry:2}
  else
    code=${entry:0:2} rel=${entry:3}
    case $code in *D*) continue ;; esac
  fi
  case $rel in *__pycache__*|*.pyc) continue ;; esac
  case $rel in scripts/ci/*) ;; *) lost "invalid trusted script path in provenance list: $rel" ;; esac
  if [ ! -f "$tool/$rel" ] || [ -L "$tool/$rel" ]; then
    lost "trusted script provenance list names missing files: $rel"
  fi
  mkdir -p "$ws/$(dirname "$rel")"
  cp -p "$tool/$rel" "$ws/$rel"
  n=$((n + 1))
done < "$list"
if [ "$n" -eq 0 ]; then lost "cmux-infra script list is empty"; fi
echo "infra overlay re-laid after the warm checkout: $n file(s) of cmux-infra ${CI_INFRA_SHA:0:12} scripts/ci over the workspace"
