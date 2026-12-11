#!/usr/bin/env bash
# Moved out of .github/workflows/nightly.yml to keep the workflow under the size line.
# Step: decide / Skip purely redundant RC build (id rc-redundant). Env: GH_TOKEN, HEAD_SHA.
# Why: docs/ci/nightly-workflow-notes/2026-12-11-rc-no-cancel-zero-network-early-gates.md
raw=$(curl -fsS --max-time 15 -G -H "Authorization: Bearer $GH_TOKEN" -H "Accept: application/vnd.github+json" \
  --data-urlencode "branch=$GITHUB_REF_NAME" --data-urlencode "head_sha=$HEAD_SHA" --data-urlencode "per_page=20" \
  "$GITHUB_API_URL/repos/$GITHUB_REPOSITORY/actions/workflows/nightly.yml/runs") || { echo "::warning::RC redundant-run check unread; building"; exit 0; }
printf '%s' "$raw" | python3 -c '
import json, os, sys
runs = (json.load(sys.stdin) or {}).get("workflow_runs") or []
me, sha, br = int(os.environ.get("GITHUB_RUN_ID") or 0), os.environ["HEAD_SHA"], os.environ["GITHUB_REF_NAME"]
m = next((r for r in runs if int(r.get("id") or 0) != me and r.get("head_branch") == br and r.get("head_sha") == sha
          and r.get("event") == "push"
          and ((r.get("status") == "completed" and r.get("conclusion") == "success")
               or (r.get("status") in ("in_progress", "queued", "waiting") and int(r.get("id") or 0) < me))), None)
if m:
    rid, st, co = m["id"], m.get("status"), m.get("conclusion")
    print(f"::notice::Skipping purely redundant RC run for {br}@{sha[:12]}: run {rid} ({st}/{co}) already covers this exact SHA")
    if os.environ.get("GITHUB_OUTPUT"): open(os.environ["GITHUB_OUTPUT"], "a").write("redundant=true\n")
else:
    print(f"RC redundant-run check: no active or green push run for {br}@{sha[:12]}; building")
'
