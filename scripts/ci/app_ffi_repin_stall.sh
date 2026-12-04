#!/bin/bash
# Re-dispatch app-ffi-repin.yml on feat-cmux-next when the open app FFI re-pin pull request has sat on one head
# past STALL_MIN with no re-pin run in the last COOLDOWN_MIN.
#
# publish-app-ffi-repin.sh already decides a stalled re-pin head: it keeps a young head with no failed check and
# rebuilds an older or failing one on the current tip, with the same release. But it runs only when an FFI release
# publishes or the pin moves on feat-cmux-next, and app-ffi-repin.yml cannot carry a schedule (a scheduled run
# starts from main). With no FFI change for hours, nothing ever asks it again. 2026-12-03: #73342 (pin 333200df,
# head dfe47a45 staged 04:48Z) failed `pr router` on two base reds fixed on feat-cmux-next by 05:57Z; no release
# followed, the head was never moved, every nightly-next build failed app-ffi-op-pin against the stale pin
# 03991e99a9, and the NEXT nightly feed fell 304 min behind main (bound 30). This tick asks the re-pin again;
# the re-pin's own rules decide whether the head moves, so a held head costs one short run per COOLDOWN_MIN.
#
# Usage: app_ffi_repin_stall.sh OWNER/REPO. Every read failure exits 0 (the next tick asks again).
set -uo pipefail

repo="${1:?usage: app_ffi_repin_stall.sh OWNER/REPO}"
stall_min="${APP_FFI_REPIN_STALL_MIN:-30}"
cooldown_min="${APP_FFI_REPIN_COOLDOWN_MIN:-30}"
branch=app-ffi-repin
base=feat-cmux-next

pr="$(gh api "repos/$repo/pulls?state=open&base=$base&head=${repo%/*}:$branch" \
  --jq '.[0] | select(.) | "\(.number) \(.head.sha)"' 2>/dev/null)" || { echo "app-ffi-repin stall: could not read the open re-pin PR"; exit 0; }
if [[ -z "$pr" ]]; then
  echo "app-ffi-repin stall: no open re-pin pull request"
  exit 0
fi
read -r number head <<<"$pr"

age="$(gh api "repos/$repo/commits/$head" --jq '(now - (.commit.committer.date | fromdateiso8601)) / 60 | floor' 2>/dev/null)"
if ! [[ "$age" =~ ^[0-9]+$ ]]; then
  echo "app-ffi-repin stall: could not read #$number's head ${head:0:12} date"
  exit 0
fi
if (( age < stall_min )); then
  echo "app-ffi-repin stall: #$number's head ${head:0:12} is $age min old (bound $stall_min min): left alone"
  exit 0
fi

# A release run in flight re-pins on its own; a recent or running re-pin run already asked.
for wf in app-ffi-release.yml app-ffi-repin.yml; do
  busy="$(gh api "repos/$repo/actions/workflows/$wf/runs?branch=$base&per_page=5" --jq \
    "[.workflow_runs[] | select(.status != \"completed\" or ((now - (.created_at | fromdateiso8601)) / 60 < $cooldown_min))] | length" 2>/dev/null)"
  if ! [[ "$busy" =~ ^[0-9]+$ ]]; then
    echo "app-ffi-repin stall: could not read $wf runs"
    exit 0
  fi
  if (( busy > 0 )); then
    echo "app-ffi-repin stall: #$number's head ${head:0:12} is $age min old, but $wf has a run in flight or within $cooldown_min min: left alone"
    exit 0
  fi
done

if gh workflow run app-ffi-repin.yml --repo "$repo" --ref "$base" >/dev/null 2>&1; then
  echo "app-ffi-repin stall: #$number's head ${head:0:12} is $age min old with no re-pin run in $cooldown_min min: dispatched app-ffi-repin.yml on $base"
else
  echo "::warning title=Re-pin stall::#$number's head ${head:0:12} is $age min old; could not dispatch app-ffi-repin.yml on $base"
fi
exit 0
