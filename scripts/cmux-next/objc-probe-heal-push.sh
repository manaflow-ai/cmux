#!/usr/bin/env bash
# The objc probe heal's push (cmux-next-objc-probe-heal.yml): records a Mac's answers (check-objc-selectors.py
# --probe --answers-out FILE) on the newest feat-cmux-next tip and fast-forwards feat-cmux-next by one commit
# that changes only the selector table.
#
# Why feat-cmux-next itself and not a table branch: GitHub refuses a ref update by an App token without the
# `workflows` permission when the update changes .github/workflows. A new branch is compared with main, whose
# workflows differ from feat-cmux-next's in some 470 files, and an old branch with its stale tip (246 workflow
# files moved between two feat-cmux-next tips 4.7 h apart on 2026-12-10). Both refusals hit the old step's
# lane/objc-probes-auto-<sha> branches ("Unable to determine if workflow can be created or updated due to
# timeout; `workflows` scope may be required", runs 48511170390 and 48560756030). A one-commit fast-forward of
# feat-cmux-next changes only the table, so a contents-only token pushes it; App token scopes stay as they are.
#
# Usage: objc-probe-heal-push.sh ANSWERS_JSON, from the repository root. Environment: HEAL_REMOTE (the remote,
# default origin), HEAL_BRANCH (default feat-cmux-next), PYTHON (default python3), HEAL_NOTE (commit message
# line). Authentication comes from the caller's git config (GIT_CONFIG_* in the environment).
set -euo pipefail
answers="${1:?usage: objc-probe-heal-push.sh ANSWERS_JSON}"
remote="${HEAL_REMOTE:-origin}"
branch="${HEAL_BRANCH:-feat-cmux-next}"
python="${PYTHON:-python3}"
table=scripts/cmux-next/objc-selector-table.json
macos="$("$python" -I -c 'import json, sys; print(json.load(open(sys.argv[1])).get("macos") or "unknown")' "$answers")"

# A shallow checkout (the workflow's) fetches one commit; a full clone (the tests' fixtures) fetches normally,
# so it never turns shallow (tests/test_ci_no_shallow_dev_fetch.py).
depth=()
[[ "$(git rev-parse --is-shallow-repository)" == true ]] && depth=(--depth=1)
for attempt in 1 2 3 4 5; do
  git fetch --no-recurse-submodules --quiet --no-tags ${depth[@]+"${depth[@]}"} "$remote" "$branch"
  git reset --quiet --hard FETCH_HEAD
  tip="$(git rev-parse HEAD)"
  "$python" -I scripts/cmux-next/check-objc-selectors.py --merge-answers "$answers"
  if git diff --quiet; then
    echo "objc-probe-heal-push: $branch ${tip:0:12} already has every row these answers give; nothing to push."
    exit 0
  fi
  # The whole point: the ref update changes the table and nothing else (never a workflow file).
  changed="$(git diff --name-only)"
  if [[ "$changed" != "$table" ]]; then
    echo "objc-probe-heal-push: the merge changed more than $table:" >&2
    echo "$changed" >&2
    exit 1
  fi
  git add -- "$table"
  git -c user.name="cmux-bot" -c user.email="cmux-bot@users.noreply.github.com" commit --quiet \
    -m "cmux-next: record macOS $macos objc selector probes the feat-cmux-next tip lacks" \
    -m "${HEAL_NOTE:-check-objc-selectors.py --probe --answers-out, then --merge-answers on ${tip:0:12} (objc-probe-heal-push.sh).}" \
    -m "Base-red-sig: probe needed; run scripts/cmux-next/check-objc-selectors.py --probe --write" \
    -m "Base-red-job: cmux-next crash-class rules"
  # A plain push (no --force): it fails rather than overwrite a commit that landed meanwhile; then re-apply.
  if git push --quiet "$remote" "HEAD:refs/heads/$branch"; then
    echo "objc-probe-heal-push: pushed $(git rev-parse --short=12 HEAD) onto $branch ${tip:0:12} (changes only $table)."
    exit 0
  fi
  echo "objc-probe-heal-push: $branch moved or refused the push (attempt $attempt); re-applying on the new tip."
done
echo "objc-probe-heal-push: no push landed in 5 attempts" >&2
exit 1
