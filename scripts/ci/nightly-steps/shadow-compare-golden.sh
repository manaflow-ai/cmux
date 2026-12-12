#!/usr/bin/env bash
# nightly.yml build-nightly-app compares inline; nightly-next-one captures before bundling and
# compares after the feed write. A capture does no network I/O.
# The golden compile (nightly-golden-compile.yml) already compiled this exact commit in Release; before any
# stage reuses its output, this records whether this fresh build's unsigned cmux.app is byte-identical to the
# golden one, and which files are not (scripts/ci/release_product_manifest.py). It changes no decision and the
# nightly signs and ships its own fresh build either way. Two GitHub API calls (one run list, one artifact
# download), and never fails the job: every miss or error ends in golden_match=unknown and exit 0.
set -uo pipefail
# A measurement never waits out a spent GitHub budget: give up on it within a minute (the step has 15).
export GH_BUDGET_WAIT_MAX_SECONDS="${GH_BUDGET_WAIT_MAX_SECONDS:-60}"
ci_dir="$(dirname "${BASH_SOURCE[0]}")/.."
sha="${BUILD_SHA:-$(git rev-parse HEAD 2>/dev/null)}"
app="${SHADOW_APP:-build-universal/Build/Products/Release/cmux.app}"
work="${RUNNER_TEMP:-/tmp}/golden-shadow"
out="${GITHUB_OUTPUT:-/dev/null}"
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"
finish() { echo "golden_match=$1" >>"$out"; [[ -n "${2:-}" ]] && echo "golden shadow: $2" | tee -a "$summary"; exit 0; }
digest_app() {
  bash "$ci_dir/timeout.sh" "$1" python3 -I "$ci_dir/release_product_manifest.py" write "$app" "$2" \
    --sha "$sha" --recipe nightly-app-build-release
}
[[ -n "$sha" ]] || finish unknown "no commit"
if [[ "${1:-}" == capture ]]; then
  [[ -d "$app" ]] || finish unknown "no built app ($app)"
  fresh="$(mktemp "${RUNNER_TEMP:-/tmp}/golden-fresh.XXXXXX")" || finish unknown "could not create the fresh manifest"
  digest_app 30 "$fresh" || finish unknown "could not digest $app"
  printf 'manifest=%s\n' "$fresh" >>"$out"
  exit 0
fi
fresh="${SHADOW_FRESH_MANIFEST:-$work/fresh.json}"
if [[ -n "${SHADOW_FRESH_MANIFEST:-}" ]]; then
  [[ -s "$fresh" ]] || finish unknown "no captured manifest"
else
  [[ -d "$app" ]] || finish unknown "no built app ($app)"
fi
rm -rf "$work"; mkdir -p "$work"
run_id="$(bash "$ci_dir/timeout.sh" 60 gh api \
  "repos/${GITHUB_REPOSITORY:-manaflow-ai/cmux}/actions/workflows/nightly-golden-compile.yml/runs?head_sha=$sha&status=success&per_page=1" \
  --jq '.workflow_runs[0].id // empty' 2>/dev/null)" || run_id=
[[ -n "$run_id" ]] || finish unknown "no green golden compile of $sha to compare with"
bash "$ci_dir/timeout.sh" 120 gh run download "$run_id" -R "${GITHUB_REPOSITORY:-manaflow-ai/cmux}" \
  -n golden-release-manifest -D "$work/golden" >/dev/null 2>&1 \
  || finish unknown "golden run $run_id has no golden-release-manifest artifact"
golden="$work/golden/golden-release-manifest.json"
[[ -f "$golden" ]] || finish unknown "golden run $run_id artifact has no manifest"
if [[ -z "${SHADOW_FRESH_MANIFEST:-}" ]]; then
  digest_app 600 "$fresh" || finish unknown "could not digest $app"
fi
python3 -I "$ci_dir/release_product_manifest.py" compare "$golden" "$fresh" --sha "$sha" \
  --summary "$summary" --json "$work/compare.json" >/dev/null || finish unknown "compare failed"
identical="$(python3 -I -c 'import json,sys; print(str(json.load(open(sys.argv[1]))["identical"]).lower())' "$work/compare.json" 2>/dev/null)" || identical=unknown
echo "golden_run=$run_id" >>"$out"
finish "${identical:-unknown}"
