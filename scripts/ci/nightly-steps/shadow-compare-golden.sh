#!/usr/bin/env bash
# nightly.yml build-nightly-app: "Shadow: compare with the golden Release compile". Measurement only.
# The golden compile (nightly-golden-compile.yml) already compiled this exact commit in Release; before any
# stage reuses its output, this records whether this fresh build's unsigned cmux.app is byte-identical to the
# golden one, and which files are not (scripts/ci/release_product_manifest.py). It changes no decision and the
# nightly signs and ships its own fresh build either way. Two GitHub API calls (one run list, one artifact
# download), and never fails the job: every miss or error ends in golden_match=unknown and exit 0.
set -uo pipefail
sha="${BUILD_SHA:-$(git rev-parse HEAD 2>/dev/null)}"
app="${SHADOW_APP:-build-universal/Build/Products/Release/cmux.app}"
work="${RUNNER_TEMP:-/tmp}/golden-shadow"
out="${GITHUB_OUTPUT:-/dev/null}"
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"
rm -rf "$work"; mkdir -p "$work"
finish() { echo "golden_match=$1" >>"$out"; [[ -n "${2:-}" ]] && echo "golden shadow: $2" | tee -a "$summary"; exit 0; }
[[ -n "$sha" && -d "$app" ]] || finish unknown "no commit or no built app ($app)"
run_id="$(bash scripts/ci/timeout.sh 60 gh api \
  "repos/${GITHUB_REPOSITORY:-manaflow-ai/cmux}/actions/workflows/nightly-golden-compile.yml/runs?head_sha=$sha&status=success&per_page=1" \
  --jq '.workflow_runs[0].id // empty' 2>/dev/null)" || run_id=
[[ -n "$run_id" ]] || finish unknown "no green golden compile of $sha to compare with"
bash scripts/ci/timeout.sh 120 gh run download "$run_id" -R "${GITHUB_REPOSITORY:-manaflow-ai/cmux}" \
  -n golden-release-manifest -D "$work/golden" >/dev/null 2>&1 \
  || finish unknown "golden run $run_id has no golden-release-manifest artifact"
golden="$work/golden/golden-release-manifest.json"
[[ -f "$golden" ]] || finish unknown "golden run $run_id artifact has no manifest"
bash scripts/ci/timeout.sh 600 python3 -I scripts/ci/release_product_manifest.py write "$app" "$work/fresh.json" \
  --sha "$sha" --recipe nightly-app-build-release || finish unknown "could not digest $app"
python3 -I scripts/ci/release_product_manifest.py compare "$golden" "$work/fresh.json" \
  --summary "$summary" --json "$work/compare.json" >/dev/null || finish unknown "compare failed"
identical="$(python3 -I -c 'import json,sys; print(str(json.load(open(sys.argv[1]))["identical"]).lower())' "$work/compare.json" 2>/dev/null)" || identical=unknown
echo "golden_run=$run_id" >>"$out"
finish "${identical:-unknown}"
