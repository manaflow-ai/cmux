#!/usr/bin/env bash
# nightly.yml publish-nightly: "Choose variants that passed this run". Moved out of the workflow to keep
# nightly.yml under GitHub's workflow file size limit; the step's env: still sets every input. It lives outside
# scripts/ci (cmux-infra's copy) in cmux's own scripts/nightly, which the publication tooling checkout holds.
set -euo pipefail
variant_words="$(python3 -c 'import json,sys; print(" ".join(json.loads(sys.argv[1])))' "$VARIANTS")"
read -ra variants < <(printf '%s\n' "$variant_words")
publish=() feeds=" $NIGHTLY_FEEDS "
for variant in "${variants[@]}"; do
  if [[ " $OPTIONAL_VARIANTS " != *" $variant "* ]]; then
    publish+=("$variant")
    continue
  fi
  if [ "$SOURCE" = own ] \
    && [ -f "tested/tested-${variant}.sha256" ] \
    && [ "$(cat "signed-verified/signed-verified-${variant}" 2>/dev/null)" = "$NIGHTLY_BUILD" ] \
    && [ -f "nightly-out/${CHANNEL_DMG_PREFIX}-${variant}-${NIGHTLY_BUILD}.dmg" ] \
    && [ -f "nightly-out/appcast-${variant}.xml" ]; then
    publish+=("$variant")
    continue
  fi
  echo "::warning title=Optional variant not published::${variant} did not pass every leg of build $NIGHTLY_BUILD; its downloads and feed keep their last build"
  rm -f "nightly-out/${CHANNEL_DMG_PREFIX}-${variant}"-*.dmg "nightly-out/${CHANNEL_DMG_PREFIX}-${variant}.dmg" \
    "nightly-out/${CHANNEL_DMG_PREFIX}-${variant}"-*.delta "nightly-out/appcast-${variant}.xml"
  feeds="${feeds// appcast-${variant}.xml / }"
done
read -ra feeds < <(printf '%s\n' "$feeds")
echo "Publishing variants: ${publish[*]}; feeds: ${feeds[*]}"
{
  echo "NIGHTLY_PUBLISH_VARIANTS=${publish[*]}"
  echo "NIGHTLY_PUBLISH_FEEDS=${feeds[*]}"
  echo "NIGHTLY_FEEDS=${feeds[*]}"
} >> "$GITHUB_ENV"
echo "variants=${publish[*]}" >> "$GITHUB_OUTPUT"
