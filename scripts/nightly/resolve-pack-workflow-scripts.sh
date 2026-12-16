#!/usr/bin/env bash
# resolve-nightly-cmux-tui-client "Pack this workflow commit's scripts": tar this run's scripts for the signer.
set -e
# Why: 2026-12-14-signer-scripts-by-digest.md
t="$RUNNER_TEMP/nightly-scripts/scripts-ci.tar" && mkdir -p "${t%/*}"
# Why: docs/ci/nightly-workflow-notes.md#note-56
attrs=()
if [[ "$(git config --bool core.sparseCheckout || :)" == true && "$(git rev-parse HEAD)" == "$GITHUB_SHA" ]]; then
  attrs=(--worktree-attributes)
fi
GIT_NO_LAZY_FETCH=1 git archive "${attrs[@]}" -o "$t" "$GITHUB_SHA" scripts/ci scripts/prune_nightly_release_assets.py scripts/cmux-next/pkg scripts/import-apple-developer-id-intermediates.sh scripts/apple-developer-id-certs scripts/sparkle_generate_appcast.sh scripts/prebuild_sparkle_deltas.sh scripts/derive_sparkle_public_key.swift
echo "sha256=$({ sha256sum "$t" 2>/dev/null || shasum -a 256 "$t"; } | cut -d' ' -f1)" >> "$GITHUB_OUTPUT"
