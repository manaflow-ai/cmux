#!/usr/bin/env bash
# The parts of the published cmux NEXT DEV app (com.cmuxterm.app.debug.next, the DEV daily) that the
# app scheme's compile leaves out, added the way the NIGHTLY adds them, so DEV ships what NIGHTLY ships.
#
# Leo, 2026-12-10: "speaking of dev builds and stuff, i want to make sure it's at near enough full
# parity with the existing nightly/release candidate stuff and there's no odd funky bugs with it.
# generally that's the case."
#
# The DEV daily is the app check-cmux-scheme-compile.sh compiles: no Chromium engine
# (CMUX_NEXT_SKIP_CEF=1), no submodules checked out, and none of the helpers the NIGHTLY builds beside
# its Release compile. A DEV app compared file by file with the NIGHTLY of a near commit (2026-12-10)
# had no Chromium Embedded Framework, no cmux Helper apps, no remote browser host, no Screen Sharing
# helper, no optchat-chief, no cmux-mobile-host (and its LaunchAgent), and no Ghostty shell integration.
# compile-dev-release.sh runs this (every caller builds the published DEV app; CMUX_NEXT_DEV_PRODUCT=0
# opts out); the plain app scheme compile check never does.
#
#   dev-product-components.sh start STATE_DIR       before the compile, from the checkout: the
#       ghostty-next submodule (shell integration), the pinned Chromium engine and remote browser
#       host fetched into STATE_DIR/cef-cache (CMUX_CEF_CACHE_DIR, which the caller exports for the
#       compile's embed phases), and the Chief, iPhone host and Screen Sharing helper builds started
#       in the background (scripts/ci/background_build.py), as nightly.yml's build-nightly-app does
#   dev-product-components.sh bundle STATE_DIR APP  after the compile: joins each build and runs the
#       Xcode phase script that bundles it on APP, with the variables NIGHTLY gives it
#       (scripts/ci/nightly-steps/app-bundle-chief-and-mobile-host.sh)
#   dev-product-components.sh verify APP            fails when APP lacks a part NIGHTLY ships
#   dev-product-components.sh stop STATE_DIR        kills unfinished background builds (cleanup)
#
# Like the NIGHTLY, a failed iPhone host or Screen Sharing helper build does not hold the app (Leo,
# 2026-11-25: "are we able to decouple"): it ships without that part, with a warning, and verify
# accepts its absence only when STATE_DIR records that failure. The Chief, the Chromium engine, the
# remote browser host and the shell integration are required.
#
# Not here (the NIGHTLY adds them in its packaging jobs, which the DEV daily does not run): the Ghostty
# CLI helper (bin/ghostty), the Ghostty license trees, the symbol maps, the language packs and the
# thinning and stripping of the bundle.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
root="$(cd "$here/../.." && pwd -P)"

# The parts every DEV app must carry (paths under the .app), one per line.
required_parts() {
  cat <<'EOF'
Contents/Frameworks/Chromium Embedded Framework.framework
Contents/Frameworks/libcmux_cef_shim.dylib
Contents/Frameworks/cmux Helper.app
Contents/Frameworks/cmux Helper (GPU).app
Contents/Frameworks/cmux Helper (Renderer).app
Contents/Frameworks/cmux Helper (Plugin).app
Contents/Frameworks/cmux Helper (Alerts).app
Contents/Helpers/cmux-remote-browser-host.app
Contents/Resources/bin/optchat-chief
Contents/Resources/ghostty/shell-integration
EOF
}

# Decoupled parts: NAME|PATH under the .app (a glob), required unless STATE_DIR/NAME.failed exists.
decoupled_parts() {
  cat <<'EOF'
mobile-host|Contents/Resources/bin/cmux-mobile-host
screen-sharing-helper|Contents/Library/* Helper.app/Contents/MacOS/cmux-screen-sharing
EOF
}

# Up to 4 tries of a fetch that can fail on a transient network error.
retry() {
  local n
  for n in 1 2 3 4; do
    "$@" && return 0
    echo "warning: attempt $n of: $* failed; retrying" >&2
    sleep $((n * ${CMUX_DEV_PRODUCT_RETRY_UNIT:-10}))
  done
  return 1
}

fetch_component() (
  unset GH_TOKEN GITHUB_TOKEN
  export CMUX_CEF_R2_ACCOUNT_ID CMUX_CEF_R2_ACCESS_KEY_ID CMUX_CEF_R2_SECRET_ACCESS_KEY
  "$@"
)

cmd_start() {
  local state="${1:?usage: start STATE_DIR}"
  # Only the engine downloads need these. Keep them out of git and helper builds.
  export -n CMUX_CEF_R2_ACCOUNT_ID CMUX_CEF_R2_ACCESS_KEY_ID CMUX_CEF_R2_SECRET_ACCESS_KEY
  mkdir -p "$state"
  cd "$root"
  # Ghostty's shell integration (bundle-ghostty-resources.sh reads ghostty-next/src/shell-integration;
  # without it the phase warns and the app starts shells without it). Shallow, this submodule only.
  if [[ ! -d ghostty-next/src/shell-integration ]]; then
    retry git -c protocol.version=2 submodule update --init --depth 1 -- ghostty-next >&2
  fi
  [[ -d ghostty-next/src/shell-integration ]] || {
    echo "error: ghostty-next/src/shell-integration is missing after the submodule update" >&2
    return 1
  }
  # The pinned Chromium engine and remote browser host, into a cache of this build's own (seeded from
  # the host's as APFS clones): a full mini's disk reclaim may empty the host cache mid-build
  # (app-fetch-chromium-engine.sh). The compile's embed phases read CMUX_CEF_CACHE_DIR and have no
  # credentials, so the fetch happens here. GH_TOKEN is the job's own token, which cannot read the
  # private release, so the fetch goes without it (release-compile-fetch-the-chromium-engine.sh).
  local cache="$state/cef-cache" host_cache entry
  mkdir -p "$cache"
  host_cache="$(env -u CMUX_CEF_CACHE_DIR "$here/cef-cache-root.sh" 2>/dev/null || true)"
  if [[ -n "$host_cache" && -d "$host_cache" ]]; then
    for entry in "$host_cache"/*; do
      [[ -e "$entry" && ! -e "$cache/${entry##*/}" ]] || continue
      cp -cRp "$entry" "$cache/" 2>/dev/null || cp -Rp "$entry" "$cache/" || rm -rf "${cache:?}/${entry##*/}"
    done
  fi
  export CMUX_CEF_CACHE_DIR="$cache"
  retry fetch_component "$here/ensure-cef.sh" >/dev/null || {
    echo "error: the pinned Chromium engine is not readable here (no fleet artifact store, no R2 read credentials); the DEV app does not ship without its browser" >&2
    return 1
  }
  retry fetch_component "$here/ensure-remote-browser-host.sh" >/dev/null || {
    echo "error: the pinned remote browser host is not readable here" >&2
    return 1
  }
  unset CMUX_CEF_R2_ACCOUNT_ID CMUX_CEF_R2_ACCESS_KEY_ID CMUX_CEF_R2_SECRET_ACCESS_KEY
  # The helpers the NIGHTLY builds beside its Release compile (chief-build.sh, app-build-mobile-host.sh):
  # each script runs Cargo only on a build host, and keeps an input-keyed cache, so an app-only commit
  # reuses the last build. One toolchain install first, so no two builds install into it at once.
  local toolchain
  toolchain="$(sed -n 's/^channel *= *"\(.*\)"/\1/p' cmux-tui/rust-toolchain.toml)"
  # shellcheck source=scripts/lib/rust-targets.sh
  source scripts/lib/rust-targets.sh
  ensure_rust_toolchain "$toolchain" --profile minimal >/dev/null
  ensure_rust_targets --toolchain "$toolchain" aarch64-apple-darwin >/dev/null
  (cd cmux-next-ios/rust && ensure_rust_targets aarch64-apple-darwin >/dev/null)
  if [[ -f "$root/scripts/lib/helper-caches.sh" ]]; then
    # shellcheck source=scripts/lib/helper-caches.sh
    source "$root/scripts/lib/helper-caches.sh"
    cmux_export_shared_helper_caches
  fi
  local builds="$state/builds"
  mkdir -p "$builds"
  python3 scripts/ci/background_build.py start --state "$builds" optchat-chief -- \
    nice -n 10 env CMUX_NEXT_OPTCHAT_CHIEF_INPUT_KEYED=1 CMUX_NEXT_OPTCHAT_CHIEF_ARCHS=arm64 \
    "$here/build-optchat-chief.sh" --output "$state/out/optchat-chief"
  python3 scripts/ci/background_build.py start --state "$builds" mobile-host -- \
    nice -n 10 env CMUX_NEXT_MOBILE_HOST_ARCHS=arm64 "$here/build-mobile-host.sh" --output "$state/out/cmux-mobile-host"
  python3 scripts/ci/background_build.py start --state "$builds" screen-sharing-helper -- \
    nice -n 10 env CMUX_NEXT_SCREEN_HELPER_ARCHS=arm64 \
    "$here/build-screen-sharing-helper.sh" --output "$state/out/cmux-screen-sharing"
}

cmd_bundle() {
  local state="${1:?usage: bundle STATE_DIR APP}" app="${2:?usage: bundle STATE_DIR APP}"
  [[ -d "$app/Contents/Resources" ]] || { echo "error: no app at $app" >&2; return 1; }
  app="$(cd "$app" && pwd -P)"
  local builds="$state/builds"
  local phase_env=(SRCROOT="$root" CONFIGURATION=Release ARCHS=arm64
    TARGET_BUILD_DIR="$(dirname "$app")"
    UNLOCALIZED_RESOURCES_FOLDER_PATH="$(basename "$app")/Contents/Resources"
    TARGET_TEMP_DIR="$state/bundle-temp")
  cd "$root"
  python3 scripts/ci/background_build.py join --state "$builds" optchat-chief
  env "${phase_env[@]}" CMUX_NEXT_OPTCHAT_CHIEF_BIN="$state/out/optchat-chief" \
    CMUX_NEXT_REQUIRE_OPTCHAT_CHIEF=1 "$here/bundle-optchat-chief.sh"
  if python3 scripts/ci/background_build.py join --state "$builds" mobile-host; then
    env "${phase_env[@]}" CMUX_NEXT_MOBILE_HOST_BIN="$state/out/cmux-mobile-host" \
      CMUX_NEXT_REQUIRE_MOBILE_HOST=1 "$here/bundle-mobile-host.sh"
  else
    : > "$state/mobile-host.failed"
    echo "::warning title=cmux NEXT DEV::the iPhone host failed to build; this DEV app ships without iPhone connections"
  fi
  if python3 scripts/ci/background_build.py join --state "$builds" screen-sharing-helper; then
    env "${phase_env[@]}" CMUX_NEXT_SCREEN_HELPER_BIN="$state/out/cmux-screen-sharing" \
      CMUX_NEXT_REQUIRE_SCREEN_HELPER=1 "$here/bundle-screen-sharing-helper.sh"
  else
    : > "$state/screen-sharing-helper.failed"
    echo "::warning title=cmux NEXT DEV::the Screen Sharing helper failed to build; this DEV app uses the in-process fallback"
  fi
  # The launchd plists follow the bundled parts: with cmux-mobile-host in the app, its
  # com.cmux.mobile-standby agent (bundle-server-helper.sh stamp_standby), as on NIGHTLY.
  "$here/bundle-server-helper.sh" --stamp "$app"
}

cmd_verify() {
  local app="${1:?usage: verify APP [STATE_DIR]}" state="${2:-}" part name pattern missing=0 matches
  # Expand the helper glob without splitting " Helper.app" into a separate word.
  local IFS=
  while IFS= read -r part; do
    [[ -e "$app/$part" ]] || { echo "error: the DEV app lacks $part (NIGHTLY ships it)" >&2; missing=1; }
  done < <(required_parts)
  while IFS='|' read -r name pattern; do
    # shellcheck disable=SC2206 # the glob is the point
    matches=("$app"/$pattern)
    [[ -e "${matches[0]}" ]] && continue
    if [[ -n "$state" && -e "$state/$name.failed" ]]; then
      echo "warning: the DEV app lacks $pattern: its build failed (decoupled, as on NIGHTLY)" >&2
    else
      echo "error: the DEV app lacks $pattern (NIGHTLY ships it)" >&2
      missing=1
    fi
  done < <(decoupled_parts)
  (( missing == 0 )) || return 1
  echo "dev-product-components: $app carries every part NIGHTLY ships that this script adds"
}

cmd_stop() {
  local state="${1:?usage: stop STATE_DIR}"
  [[ -d "$state/builds" ]] || return 0
  python3 "$root/scripts/ci/background_build.py" stop --state "$state/builds" || true
}

case "${1:-}" in
  start) shift; cmd_start "$@" ;;
  bundle) shift; cmd_bundle "$@" ;;
  verify) shift; cmd_verify "$@" ;;
  stop) shift; cmd_stop "$@" ;;
  required-parts) required_parts; decoupled_parts | cut -d'|' -f2 ;;
  *) echo "usage: ${0##*/} start STATE_DIR | bundle STATE_DIR APP | verify APP [STATE_DIR] | stop STATE_DIR | required-parts" >&2; exit 2 ;;
esac
