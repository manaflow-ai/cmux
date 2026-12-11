#!/usr/bin/env bash
# nightly.yml prepare-nightly-variant-primary: "Verify nightly binary architectures". Moved out of the workflow to keep nightly.yml under
# its size budget (tests/test_workflow_file_size.py); the step's env: still sets every input.
set -euo pipefail
APP="build-universal/Build/Products/Release/cmux.app"
# cmux NEXT's code is CmuxNextApp.framework behind the stub Contents/MacOS/cmux (CMUX-629): its slices
# are the app's. Classic and a static build have no such framework.
app_code=()
[ -f "$APP/Contents/Frameworks/CmuxNextApp.framework/Versions/A/CmuxNextApp" ] &&
  app_code=("$APP/Contents/Frameworks/CmuxNextApp.framework/Versions/A/CmuxNextApp")
for binary in \
  "$APP/Contents/MacOS/cmux" \
  ${app_code[@]+"${app_code[@]}"} \
  "$APP/Contents/Resources/bin/cmux" \
  "$APP/Contents/Resources/bin/ghostty" \
  "$APP/Contents/Resources/bin/cmux-diff-sidecar"
do
  archs="$(lipo -archs "$binary")"
  echo "$binary: $archs"
  if [ "$NIGHTLY_VARIANT" = "universal" ]; then
    [[ "$archs" == *arm64* && "$archs" == *x86_64* ]]
  else
    [ "$archs" = "$NIGHTLY_VARIANT" ]
  fi
done
# The cmux-next nightly and RC carry the OptChat Chief with the app's slices.
if [[ "$CHANNEL_RELEASE_TAG" == "nightly-next" || "$CHANNEL_RELEASE_TAG" == "rc" ]]; then
  for helper in optchat-chief cmux-mobile-host; do
    binary="$APP/Contents/Resources/bin/$helper"
    # The iPhone host is a stale part, not a hold (app-bundle-chief-and-mobile-host.sh noted it), unless
    # vars.NIGHTLY_COMPONENT_GATES is block.
    if [ ! -e "$binary" ] && [ "$helper" = cmux-mobile-host ] && [ "${NIGHTLY_COMPONENT_GATES:-}" != block ]; then
      echo "::warning title=Nightly stale part::cmux-mobile-host: this nightly carries no iPhone host"
      continue
    fi
    [ -x "$binary" ] || { echo "nightly-next is missing bin/$helper" >&2; exit 1; }
    archs="$(lipo -archs "$binary")"
    echo "$binary: $archs"
    if [ "$NIGHTLY_VARIANT" = "universal" ]; then
      [[ "$archs" == *arm64* && "$archs" == *x86_64* ]]
    else
      [ "$archs" = "$NIGHTLY_VARIANT" ]
    fi
  done
  # Cloud v2 bridge (bun --compile, universal on RC/release, arm64 on nightly-next).
  bridge="$APP/Contents/Resources/bin/cmux-cloud-v2-bridge"
  if [ -e "$bridge" ]; then
    [ -x "$bridge" ] || { echo "$CHANNEL_RELEASE_TAG bin/cmux-cloud-v2-bridge is not executable" >&2; exit 1; }
    archs="$(lipo -archs "$bridge")"
    echo "$bridge: $archs"
    if [ "$NIGHTLY_VARIANT" = "universal" ]; then
      [[ "$archs" == *arm64* && "$archs" == *x86_64* ]]
    else
      [ "$archs" = "$NIGHTLY_VARIANT" ]
    fi
  fi
  # And the Screen Sharing helper (plans/cmux-next/screen-sharing-helper.md), named per channel.
  # A helper that failed to build is a stale part (app-bundle-chief-and-mobile-host.sh noted it), not a hold,
  # unless vars.NIGHTLY_COMPONENT_GATES is block.
  helpers=("$APP/Contents/Library/"*" Helper.app/Contents/MacOS/cmux-screen-sharing")
  if [ ! -e "${helpers[0]}" ] && [ "${NIGHTLY_COMPONENT_GATES:-}" != block ]; then
    echo "::warning title=Nightly stale part::cmux-screen-sharing: this nightly carries no Screen Sharing helper"
    helpers=()
  fi
  [ "${#helpers[@]}" -eq 0 ] || [ -x "${helpers[0]}" ] || { echo "nightly-next is missing Contents/Library/<app> Helper.app" >&2; exit 1; }
  for binary in ${helpers[@]+"${helpers[@]}"}; do
    archs="$(lipo -archs "$binary")"
    echo "$binary: $archs"
    if [ "$NIGHTLY_VARIANT" = "universal" ]; then
      [[ "$archs" == *arm64* && "$archs" == *x86_64* ]]
    else
      [ "$archs" = "$NIGHTLY_VARIANT" ]
    fi
  done
fi
# bin/cmux is the cmux-tui binary; cmux-tui and acpmux are symlinks to it.
for alias in cmux-tui acpmux; do
  [ "$(readlink "$APP/Contents/Resources/bin/$alias")" = cmux ] || {
    echo "bin/$alias is not a symlink to cmux" >&2; exit 1; }
done
if [ "$NIGHTLY_VARIANT" != "universal" ]; then
  # No fat Mach-O may survive thinning anywhere in the bundle.
  # Only files with a Mach-O or fat magic reach `file` (one process
  # each); the per-file scan of the whole bundle took 90 s. A missing or failing
  # `file` fails the check rather than reading as "no fat file".
  command -v file >/dev/null || { [ "$RUNNER_OS" = Linux ] && sudo apt-get install -y -qq file >/dev/null; } || true
  command -v file >/dev/null || { echo "file(1) is missing; cannot check for fat Mach-O" >&2; exit 1; }
  fat="$(find "$APP" -type f -print0 | python3 scripts/list-macho-candidates.py \
    | xargs -0 sh -c 'for f do k="$(file -b "$f")" || exit 255; case "$k" in *"Mach-O universal"*) echo "$f";; esac; done' sh)"
  if [ -n "$fat" ]; then
    echo "Fat Mach-O files remain after thinning:" >&2
    echo "$fat" >&2
    exit 1
  fi
fi
# The diff sidecar's static Mach-O checks and its
# handshake run on the signed app in verify-signed-nightly.
