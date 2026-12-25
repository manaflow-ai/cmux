#!/usr/bin/env bash
# Derive a single-architecture unsigned release .app bundle (arm64 or x86_64)
# from a compiled, stripped, unsigned universal cmux.app bundle and fail closed
# unless every shipped binary, framework, helper, and CEF slice matches <arch>.
#
#   scripts/thin-universal-release-app.sh <path-to-cmux.app> <arm64|x86_64>
#
# Must run BEFORE Sparkle/provisioning metadata finalization and codesigning.
set -euo pipefail

if [ "$#" -ne 2 ]; then
  echo "usage: $0 <path-to-cmux.app> <arm64|x86_64>" >&2
  exit 2
fi

APP_PATH="$1"
ARCH="$2"
case "$ARCH" in
  arm64|x86_64) ;;
  *) echo "error: unsupported architecture '$ARCH' (expected arm64 or x86_64)" >&2; exit 2 ;;
esac

if [ ! -d "$APP_PATH/Contents" ]; then
  echo "error: app bundle not found: $APP_PATH" >&2
  exit 1
fi
if [ -e "$APP_PATH/Contents/_CodeSignature" ]; then
  echo "error: refusing to thin an already-signed app bundle: $APP_PATH" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
LIPO_TOOL="${CMUX_LIPO_TOOL:-/usr/bin/lipo}"
if [ ! -x "$LIPO_TOOL" ]; then
  LIPO_TOOL="$(command -v lipo)"
fi
PLUTIL_TOOL="${CMUX_PLUTIL_TOOL:-plutil}"

PLIST="$APP_PATH/Contents/Info.plist"
if [ ! -f "$PLIST" ]; then
  echo "error: missing Info.plist in $APP_PATH" >&2
  exit 1
fi
BUNDLE_ID="$("$PLUTIL_TOOL" -extract CFBundleIdentifier raw -o - "$PLIST" | tr -d '\r\n')"
if [ "$BUNDLE_ID" != "com.cmuxterm.app" ]; then
  echo "error: unexpected CFBundleIdentifier '$BUNDLE_ID' in $PLIST" >&2
  exit 1
fi

# Drop arch-incompatible optional components (e.g., arm64-only remote browser
# host on x86_64) before thinning every remaining fat Mach-O in the bundle.
"$REPO_ROOT/scripts/cmux-next/drop-cef-without-arch.sh" "$APP_PATH" "$ARCH"
if [ -x "$REPO_ROOT/scripts/cmux-next/drop-remote-browser-host-without-arch.sh" ]; then
  "$REPO_ROOT/scripts/cmux-next/drop-remote-browser-host-without-arch.sh" "$APP_PATH" "$ARCH"
fi

# Require the embedded Chromium engine to carry the target architecture slice
# (fail closed; drop-cef-without-arch.sh only warns when a slice is missing).
"$REPO_ROOT/scripts/cmux-next/require-cef-archs.sh" "$APP_PATH" "$ARCH"

# Thin every fat Mach-O file inside the bundle in place (<5s) and fail closed
# if any Mach-O lacks <arch> or is a single-arch binary for another arch.
"$REPO_ROOT/scripts/thin-app-bundle.sh" "$APP_PATH" "$ARCH"

verify_exact_arch() {
  local binary="$1"
  local label="$2"
  if [ ! -f "$binary" ]; then
    echo "error: missing $label at $binary" >&2
    exit 1
  fi
  local got
  got="$("$LIPO_TOOL" -archs "$binary" | tr -s ' ' | sed 's/^ //; s/ $//')"
  if [ "$got" != "$ARCH" ]; then
    echo "error: $label arch mismatch after thinning: got '$got', want '$ARCH' ($binary)" >&2
    exit 1
  fi
}

verify_exact_arch "$APP_PATH/Contents/MacOS/cmux" "app executable"
verify_exact_arch "$APP_PATH/Contents/Resources/bin/ghostty" "Ghostty CLI helper"
verify_exact_arch "$APP_PATH/Contents/Resources/bin/optchat-chief" "optchat-chief helper"
verify_exact_arch "$APP_PATH/Contents/Resources/bin/cmux-mobile-host" "cmux-mobile-host helper"
verify_exact_arch "$APP_PATH/Contents/Resources/bin/cmux-diff-sidecar" "cmux-diff-sidecar"
verify_exact_arch "$APP_PATH/Contents/Frameworks/Chromium Embedded Framework.framework/Versions/A/Chromium Embedded Framework" "CEF framework"

for optional_fw in \
  "$APP_PATH/Contents/Frameworks/CmuxNextApp.framework/Versions/A/CmuxNextApp" \
  "$APP_PATH/Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle"; do
  if [ -f "$optional_fw" ] && [ ! -L "$optional_fw" ]; then
    verify_exact_arch "$optional_fw" "$(basename "$optional_fw")"
  fi
done

screen_helpers=("$APP_PATH/Contents/Library/"*" Helper.app/Contents/MacOS/cmux-screen-sharing")
if [ ! -f "${screen_helpers[0]}" ]; then
  echo "error: Screen Sharing helper missing in $APP_PATH" >&2
  exit 1
fi
verify_exact_arch "${screen_helpers[0]}" "Screen Sharing helper"

if [ -f "$APP_PATH/Contents/Resources/bin/cmux" ] && [ ! -L "$APP_PATH/Contents/Resources/bin/cmux" ]; then
  verify_exact_arch "$APP_PATH/Contents/Resources/bin/cmux" "cmux CLI"
  for alias in cmux-tui acpmux; do
    if [ "$(readlink "$APP_PATH/Contents/Resources/bin/$alias" || true)" != "cmux" ]; then
      echo "error: bin/$alias is not a symlink to cmux" >&2
      exit 1
    fi
  done
fi

if [ -e "$APP_PATH/Contents/_CodeSignature" ]; then
  echo "error: unexpected _CodeSignature after thinning: $APP_PATH" >&2
  exit 1
fi

if [ "${CMUX_THIN_SKIP_EXTERNAL_VERIFIERS:-0}" != "1" ]; then
  "$REPO_ROOT/scripts/cmux-next/check-no-bench-hooks.sh" "$APP_PATH"
  "$REPO_ROOT/scripts/cmux-next/check-cef-credits.sh" "$APP_PATH"
  if [ -e "$APP_PATH/Contents/Resources/bin/cmux-tui" ]; then
    "$REPO_ROOT/scripts/cmux-next/check-daemon-capabilities.sh" \
      --static-only \
      --binary "$APP_PATH/Contents/Resources/bin/cmux-tui"
  fi
  sidecar_args=(--archs "$ARCH")
  if [ "$ARCH" = "x86_64" ] && [ "$(uname -m)" = "arm64" ]; then
    sidecar_args+=(--static-only)
  fi
  "$REPO_ROOT/scripts/verify-diff-sidecar-artifact.sh" \
    "$APP_PATH/Contents/Resources/bin/cmux-diff-sidecar" \
    "${sidecar_args[@]}"
fi

echo "Verified thinned unsigned release app for $ARCH: $APP_PATH"
