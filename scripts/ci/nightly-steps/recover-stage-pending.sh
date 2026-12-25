#!/usr/bin/env bash
# nightly.yml find-nightly-next-recovery: "Stage the pending notarizations for the signer".
# RFD 0217 (Leo, 2026-12-11: "signer only signs, compile anywhere"): every GitHub call of the notarization
# recovery runs here, on the pool, so recover-nightly-next-notarization holds no GitHub token and sends no gh call.
#
# For each candidate in the finder's order: download its recovery artifact (gh run download), check its manifest
# and the build commit's lineage (gh api). A candidate that fails any of them is skipped with the same notice the
# signer gave; one that passes is kept, in order, under $STAGE_DIR/<run id>/. The signer downloads that directory
# as recovery/ and walks the staged list (output `staged`) exactly as it walked the candidates: the manifest again
# (it sources manifest.env from it), the feed check, then notarize-nightly-dmg.sh. publish-nightly checks the
# lineage of the build it publishes once more right before publishing (publish-final-gate.sh).
set -euo pipefail
: "${STAGE_DIR:?}" "${CANDIDATES:?}"
rm -rf "$STAGE_DIR" && mkdir -p "$STAGE_DIR"
keep=""
while IFS=$'\t' read -r run_id artifact; do
  [ -n "$run_id" ] || continue
  dir="$STAGE_DIR/$run_id"
  echo "::group::run $run_id ($artifact)"
  if ! gh run download "$run_id" --repo "$GITHUB_REPOSITORY" --name "$artifact" --dir "$dir"; then
    echo "::notice::run $run_id: could not download $artifact; skipping"
    rm -rf "$dir"; echo "::endgroup::"; continue
  fi
  if ! python3 scripts/ci/find-nightly-next-recovery.py check-manifest \
      "$dir/cmux-nightly-notarization-recovery.json" --run-id "$run_id" \
      --channel "$CHANNEL" --release-tag "$CHANNEL_RELEASE_TAG" --dmg-dir "$dir" > "$dir/manifest.env"; then
    echo "::notice::run $run_id: its recovery manifest cannot be continued; skipping"
    rm -rf "$dir"; echo "::endgroup::"; continue
  fi
  build="$(. "$dir/manifest.env"; printf '%s' "$BUILD")"
  build_sha="$(. "$dir/manifest.env"; printf '%s' "$BUILD_SHA")"
  if ! verdict="$(bash scripts/ci/nightly-next-recovery-lineage.sh "$GITHUB_REPOSITORY" "$CHANNEL_RELEASE_TAG" "$build_sha" </dev/null)"; then
    echo "::notice title=Recovery refused::run $run_id: build $build: $verdict; skipping"
    rm -rf "$dir"; echo "::endgroup::"; continue
  fi
  keep="$keep $run_id"
  echo "::endgroup::"
done < <(printf '%s\n' "$CANDIDATES" | python3 -I -c 'import json, sys; [print("%s\t%s" % (c["run_id"], c["artifact"])) for c in json.load(sys.stdin)]')
staged="$(KEEP="$keep" python3 -I -c 'import json, os, sys; keep = set(os.environ.get("KEEP", "").split()); print(json.dumps([c for c in json.load(sys.stdin) if str(c["run_id"]) in keep]))' < <(printf '%s\n' "$CANDIDATES"))"
printf '%s\n' "$staged" > "$STAGE_DIR/staged.json"
echo "staged=$staged" >> "$GITHUB_OUTPUT"
echo "Staged for the signer: $staged"
