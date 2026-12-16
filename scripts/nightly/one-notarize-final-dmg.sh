#!/usr/bin/env bash
# nightly-next-one "Notarize app ticket through final DMG": runs from .publish-tooling, in the build tree.
set -eo pipefail
./scripts/ci/notarize-nightly-dmg.sh "$CHANNEL_APP_PATH" "$NIGHTLY_DMG_RELEASE" "$NIGHTLY_DMG_IMMUTABLE" |
  while IFS= read -r line; do
    printf '%s\n' "$line"
    if [[ "$line" =~ ^Apple\ accepted\ the\ DMG\ around\ the\ stapled\ app\ \(submission\ ([a-fA-F0-9-]+)\)$ ]]; then
      printf '%s\n' "${BASH_REMATCH[1]}" > "$RUNNER_TEMP/accepted-dmg-$NIGHTLY_BUILD" || true
    fi
  done
