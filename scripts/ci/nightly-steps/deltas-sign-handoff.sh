#!/usr/bin/env bash
# nightly.yml nightly-next-deltas: "Build the nightly-next deltas after the feed", on the signer.
# RFD 0217 (the signer only signs): nightly-next-deltas-prebuild built the deltas with no key on the build pool and
# handed over the DMG, its bases and the deltas (HANDOFF). Only the DMG nightly-next-one tested (DMG_SHA256) is
# staged, and nothing in the handoff is run: the bases and deltas are bytes generate_appcast signs. With the
# prebuild's receipt matching that DMG, appcast-with-nearest-deltas.sh after-feed only signs. The step's output
# `signed=true` hands nightly-deltas/ to nightly-next-deltas-publish, which uploads it off the signer.
# Every failure only warns: a delta is never worth failing a published build.
# Env: the job's, HANDOFF, DMG_SHA256, the Sparkle key selector's inputs, GITHUB_OUTPUT. Runs in the build ref's checkout.
set -euo pipefail
{ set +x; } 2>/dev/null  # signing secrets: never in an xtrace (tests/test_secret_scripts_never_trace.py)
case "$NIGHTLY_DMG_IMMUTABLE" in */*|.*|-*) exit 1;; *.dmg) ;; *) exit 1;; esac
handed="$HANDOFF/$NIGHTLY_DMG_IMMUTABLE"
if [ ! -f "$handed" ] || [ -L "$handed" ] || [ -n "$(find "$HANDOFF" -type l)" ] \
    || [ "$(shasum -a 256 "$handed" | awk '{print $1}')" != "$DMG_SHA256" ]; then
  echo "::warning::the handed DMG is missing or is not the tested DMG; build $NIGHTLY_BUILD keeps its full-only item"
  exit 0
fi
cp "$handed" "$NIGHTLY_DMG_IMMUTABLE"
[ -e "$NIGHTLY_DMG_RELEASE" ] || ln "$NIGHTLY_DMG_IMMUTABLE" "$NIGHTLY_DMG_RELEASE"
NIGHTLY_NEXT_PREBUILT="$HANDOFF/prebuilt" bash scripts/ci/nightly-steps/appcast-with-nearest-deltas.sh after-feed
if compgen -G 'nightly-deltas/*.delta' >/dev/null; then
  echo "signed=true" >> "$GITHUB_OUTPUT"
fi
