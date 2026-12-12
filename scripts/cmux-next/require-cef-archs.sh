#!/usr/bin/env bash
# Fails unless the app bundle embeds the Chromium engine with a slice for every
# architecture it ships, so a cmux NEXT RC or stable release never quietly
# ships an Intel (or Apple silicon) app whose browser is unavailable.
#
#   scripts/cmux-next/require-cef-archs.sh <app> "<arch> [<arch> ...]"
#
# Why: ensure-cef.sh --optional and drop-cef-without-arch.sh only warn when the
# engine or one of its slices is missing; that is right for nightly-next
# (arm64, best effort) but an RC or release that offers an x86_64 build must
# carry an x86_64 engine. Runs on the universal app before any thinning.
# Architectures may be space or comma separated; aarch64 is an alias of arm64.
set -euo pipefail
app="${1:?usage: require-cef-archs.sh <app> <archs>}"
archs="${2:?usage: require-cef-archs.sh <app> <archs>}"
binary="$app/Contents/Frameworks/Chromium Embedded Framework.framework/Versions/A/Chromium Embedded Framework"
if [[ ! -f "$binary" ]]; then
  echo "::error title=No Chromium engine::$app embeds no Chromium engine; the CEF artifact was not fetched (secrets CMUX_CEF_R2_*), so this build would ship the browser as unavailable" >&2
  exit 1
fi
have="$(lipo -archs "$binary")"
missing=()
for arch in ${archs//,/ }; do
  [[ "$arch" == aarch64 ]] && arch=arm64
  [[ " $have " == *" $arch "* ]] || missing+=("$arch")
done
if (( ${#missing[@]} )); then
  echo "::error title=Chromium engine slice missing::the embedded Chromium engine has slices [$have] but this build ships [${archs//,/ }]; missing: ${missing[*]} (ensure-cef.sh --arch ${missing[0]})" >&2
  exit 1
fi
echo "Chromium engine slices: $have (required: ${archs//,/ })"
