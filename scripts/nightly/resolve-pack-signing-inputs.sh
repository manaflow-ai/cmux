#!/usr/bin/env bash
# resolve-nightly-cmux-tui-client "Pack signing inputs and license source facts" (step shell: bash).
# It checks out BUILD_SHA while it runs; Bash keeps reading this file from its open descriptor.
set -euo pipefail
d="$(mktemp -d "$RUNNER_TEMP/signing-inputs.XXXXXX")"
t="$d/inputs.tar"
depth=()
[[ "$(git rev-parse --is-shallow-repository)" == true ]] && depth=(--depth=1)
for rev in "$BUILD_SHA" "$GITHUB_SHA"; do
  git cat-file -e "$rev^{commit}" 2>/dev/null || bash scripts/ci/nightly-steps/net-retry.sh -- git fetch --no-tags --no-recurse-submodules ${depth[@]+"${depth[@]}"} origin "$rev"
done
# Why: docs/ci/nightly-workflow-notes.md#note-56
orig="$(git rev-parse HEAD)"
trap 'git checkout -f --detach "$orig" >/dev/null 2>&1 || true' EXIT
git checkout --detach "$BUILD_SHA"
if git config -f .gitmodules --get submodule.ghostty-next.path >/dev/null 2>&1; then
  bash scripts/ci/init-submodule.sh ghostty-next
fi
# Keep the workflow's controls separate even on a resume of an older build.
git archive --prefix=.nightly-signing-control/ "$GITHUB_SHA" scripts .github/workflows/nightly.yml | tar -xf - -C "$d"
git archive -o "$t" "$BUILD_SHA" LICENSE ':(top,glob)*.entitlements' cmux-tui/build-support/notices scripts \
  ':(exclude)scripts/verify-app-bundle-licenses.sh' ':(exclude)scripts/perf-bench' ':(exclude)scripts/bench' \
  ':(exclude)scripts/gallery-matrix' ':(exclude)scripts/fuzz' ':(exclude)scripts/nightly-sim' ':(exclude)scripts/journeys'
# An older build can predate --source-facts: run the current verifier against its pins.
cp "$d/.nightly-signing-control/scripts/verify-app-bundle-licenses.sh" scripts/
mkdir "$d/.signer"
bash scripts/verify-app-bundle-licenses.sh --source-facts "$d/.signer/license-source-facts.env"
tar -rf "$t" scripts/verify-app-bundle-licenses.sh -C "$d" .nightly-signing-control .signer/license-source-facts.env
echo "sha256=$({ sha256sum "$t" 2>/dev/null || shasum -a 256 "$t"; } | cut -d' ' -f1)" >> "$GITHUB_OUTPUT"
echo "path=$t" >> "$GITHUB_OUTPUT"
