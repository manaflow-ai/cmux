#!/usr/bin/env bash
# Compiles a base autofix candidate that changes Swift before base-autofix-push.sh pushes it.
#
# 8f33d7030 (2026-11-17) was a base autofix commit that turned an enum into a struct
# (lint_swift_namespaces.py --fix) while another file still imported it with `import enum`.
# The push went straight to feat-cmux-next, and every compile of the base was red for hours.
# A repair that changes a Swift file therefore lands only after the build fleet compiles the
# exact candidate commit: fleet-compile-check.yml (the app executable, Debug) posts
# fleet/compile-check on it.
#
# Usage: scripts/cmux-next/base-autofix-compile-gate.sh REMOTE SHA
#   REMOTE: the push remote (its credentials come from the caller's GIT_CONFIG_* extraheader).
#   SHA: the candidate commit. The fleet fetches it from GitHub by sha, so the gate first pushes it to a
#   staging ref, refs/autofix-compile/<sha12> (not a branch), else the branch autofix-compile/<sha12>
#   (no workflow runs on that name), and deletes it when it has a verdict.
# Environment: COMPILE_GATE_TOKEN, a token with actions: write (the dispatch) and statuses: read;
#   GITHUB_REPOSITORY. COMPILE_GATE_PUSH_TOKEN, when set, makes and removes the staging ref instead of the
#   caller's push credentials: a token with workflows (base-autofix-land.sh passes the sources-branch token,
#   cmux-bot). CMUX_BASE_AUTOFIX_COMPILE_WAIT is the wait in seconds (default 2400).
#   The wait reads the status once a minute with the workflow token: at most 40 reads, and only in a run
#   whose repair changes Swift (rare: the namespace rewrite), against the budget every workflow shares
#   (tests/test_ci_no_github_token_polling.py).
# Exit: 0 the candidate compiled; 1 it did not compile; 2 no verdict (no token, refused push or
#   dispatch, an error status, or the wait ran out). The caller lands Swift changes only on 0.
set -uo pipefail
remote="${1:?usage: $0 REMOTE SHA}"
sha="${2:?usage: $0 REMOTE SHA}"
[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || { echo "::error::compile gate: '$sha' is not a full commit sha" >&2; exit 2; }
repo="${GITHUB_REPOSITORY:-}"
token="${COMPILE_GATE_TOKEN:-}"
if [[ -z "$repo" || -z "$token" ]]; then
  echo "::error::compile gate: no COMPILE_GATE_TOKEN or GITHUB_REPOSITORY; no verdict for ${sha:0:12}" >&2
  exit 2
fi
# The staging ref is not a branch first. A new branch is checked against main for workflow files the push
# token may not write (the push App has no workflows permission), and feat-cmux-next is so far from main that
# GitHub gives up: "Unable to determine if workflow can be created or updated due to timeout" refused every
# staging push from run 46113326457 on, retried or not (46141599379 tried 3 times, 2026-11-28). A ref outside
# refs/heads starts no workflow. The branch stays the fallback for a remote that refuses other refs.
# CMUX_BASE_AUTOFIX_COMPILE_REFS overrides the list (space separated; <sha12> is replaced).
refs_tpl="${CMUX_BASE_AUTOFIX_COMPILE_REFS:-refs/autofix-compile/<sha12> refs/heads/autofix-compile/<sha12>}"
read -r -a refs < <(printf '%s\n' "${refs_tpl//<sha12>/${sha:0:12}}")
((${#refs[@]})) || { echo "::error::compile gate: CMUX_BASE_AUTOFIX_COMPILE_REFS names no ref; no verdict" >&2; exit 2; }
# A refusal can also be one-off, so every ref is tried again before the gate gives up.
push_attempts="${CMUX_BASE_AUTOFIX_COMPILE_PUSH_ATTEMPTS:-3}"
# From 2026-12-05 GitHub refused refs/autofix-compile/<sha12> the same way (runs 47537462867, 47563267226,
# 47577107850: every attempt of both refs, so no Swift repair could land). The pushing App has no workflows
# permission, so GitHub works out every new ref's workflow files against main, and that times out. Two changes
# take that work away, as cloud-devbox-image-rebake.yml and the sources branch (base-autofix-land.sh) do:
# - the staging push uses COMPILE_GATE_PUSH_TOKEN (cmux-bot, which holds workflows) when the caller has one;
# - the ref is made at the candidate's parent first (the base tip, already on GitHub, so the push adds no
#   commit), and only then moved to the candidate, a one-commit update.
stage_push() { # <git push args...>: with COMPILE_GATE_PUSH_TOKEN's credentials when set, else the caller's
  if [[ -n "${COMPILE_GATE_PUSH_TOKEN:-}" ]]; then
    local auth
    auth="$(printf 'x-access-token:%s' "$COMPILE_GATE_PUSH_TOKEN" | base64 | tr -d '\n')"
    env -u GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="http.https://github.com/.extraheader" \
      GIT_CONFIG_VALUE_0="AUTHORIZATION: basic $auth" git push --quiet "$@"
  else
    git push --quiet "$@"
  fi
}
parent="$(git rev-parse -q --verify "$sha^" 2>/dev/null)" || parent=""
stage() { # <ref>: the ref at the candidate, through its parent when it has one
  if [[ -n "$parent" ]]; then
    stage_push --force "$remote" "$parent:$1" && stage_push "$remote" "$sha:$1" && return 0
    stage_push "$remote" ":$1" >/dev/null 2>&1 || true  # a ref left at the parent is no candidate
    return 1
  fi
  stage_push "$remote" "$sha:$1"
}
ref=""
for ((attempt = 1; attempt <= push_attempts; attempt++)); do
  for candidate in "${refs[@]}"; do
    if stage "$candidate"; then ref="$candidate"; break 2; fi
    echo "::warning::compile gate: push of ${sha:0:12} to $candidate refused (attempt $attempt of $push_attempts)"
  done
  ((attempt < push_attempts)) && sleep "${CMUX_BASE_AUTOFIX_COMPILE_PUSH_DELAY:-15}"
done
if [[ -z "$ref" ]]; then
  echo "::error::compile gate: could not push ${sha:0:12} to ${refs[*]} for the fleet to fetch ($push_attempts attempts); no verdict" >&2
  exit 2
fi
echo "Compile gate: staged ${sha:0:12} at $ref."
trap 'stage_push "$remote" ":$ref" >/dev/null 2>&1 || true' EXIT
if ! GH_TOKEN="$token" gh workflow run fleet-compile-check.yml -R "$repo" --ref feat-cmux-next -f sha="$sha" >/dev/null; then
  echo "::error::compile gate: could not dispatch fleet-compile-check.yml for ${sha:0:12}; no verdict" >&2
  exit 2
fi
echo "Compile gate: the build fleet compiles ${sha:0:12} (fleet-compile-check.yml); waiting for fleet/compile-check."
deadline=$((SECONDS + ${CMUX_BASE_AUTOFIX_COMPILE_WAIT:-2400}))
while ((SECONDS < deadline)); do
  # The newest fleet/compile-check status on the candidate (GitHub lists statuses newest first).
  state="$(GH_TOKEN="$token" gh api "repos/$repo/commits/$sha/statuses?per_page=100" \
    --jq '[.[] | select(.context == "fleet/compile-check")][0].state // ""' 2>/dev/null)" || state=""
  case "$state" in
    success) echo "Compile gate: ${sha:0:12} compiled."; exit 0 ;;
    failure) echo "::error::compile gate: ${sha:0:12} does not compile (fleet/compile-check failure); its Swift changes are not pushed" >&2; exit 1 ;;
    error) echo "::error::compile gate: the build fleet gave no verdict for ${sha:0:12} (fleet/compile-check error)" >&2; exit 2 ;;
  esac
  sleep "${CMUX_BASE_AUTOFIX_COMPILE_POLL:-60}"
done
echo "::error::compile gate: no fleet/compile-check verdict for ${sha:0:12} within ${CMUX_BASE_AUTOFIX_COMPILE_WAIT:-2400} s" >&2
exit 2
