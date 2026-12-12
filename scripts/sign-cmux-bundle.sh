#!/usr/bin/env bash
# Inside-out codesign a cmux .app bundle for Developer ID + notarization.
#
# Usage:
#   scripts/sign-cmux-bundle.sh <app-path> <app-entitlements> <signing-identity>
#
# Example:
#   scripts/sign-cmux-bundle.sh \
#     "build-universal/Build/Products/Release/cmux NIGHTLY.app" \
#     cmux.nightly.entitlements \
#     "Developer ID Application: Manaflow, Inc. (7WLXT3NR37)"
#
# Optional env:
#   CMUX_HELPER_ENTITLEMENTS  (default: cmux-helper.entitlements)
#   CMUX_TUNNEL_ENTITLEMENTS  entitlements for the Cloud tunnel system extension
#                              (default: TunnelExtension/cmuxTunnelExtension.<release|nightly|rc>.entitlements,
#                              picked from the app entitlements file name)
#   CMUX_TIMESTAMP             set to "none" for un-timestamped local sigs
#   CMUX_SIGN_SKIP_NUCLEO_FFI  set to "1" for an app that embeds no command palette
#                              Nucleo FFI (cmux NEXT DEV: cmux-next removed it)
#   CMUX_SIGNING_KEYCHAIN_TOOL default scripts/ci/signing-keychain.sh. While it
#                              reports a CI signing keychain, this script runs
#                              no code from the bundle: it defers the diff
#                              sidecar handshake, and the workflow runs
#                              scripts/verify-diff-sidecar-artifact.sh again
#                              after the keychain is deleted.
#   CMUX_SIGN_MODE             "all" (default), "all-except-computer-use", or
#                              "main-only". The split Computer Use notarization
#                              flow uses all-except-computer-use while Apple's
#                              service processes the helper, then main-only after
#                              stapling so the submitted helper CDHash survives.
#
# Signs in the Apple-documented inside-out order:
#   1. Helpers under Contents/Resources/bin/* and libexec/* with minimal
#      hardened-runtime entitlements (no application-identifier).
#      The macOS cmux-tui SSH payloads under Resources/bin/cmux-tui-ssh/ are
#      signed the same way (scripts/sign-cmux-tui-ssh-payloads.sh).
#   2. The nested cmux Computer Use app with the Developer ID identity.
#   3. Each nested plugin under Contents/PlugIns/* with --deep; cmux NEXT's
#      CmuxShare.appex with the App Sandbox (scripts/cmux-next/share-extension.entitlements),
#      without which macOS never loads it (the cmux NEXT DEV publisher signs with this copy).
#   2b. cmux NEXT's Screen Sharing helper ("<app> Helper.app" in Contents/Library, the
#      cmux-screen-sharing executable) as its own app, hardened runtime, no entitlements.
#   4. Each nested framework under Contents/Frameworks/* with --deep
#      (covers Sparkle's XPCServices and Updater.app). cmux NEXT's Chromium engine first,
#      with its per-helper entitlements (scripts/cmux-next/sign-cef.sh; --deep would drop
#      them), then the remote browser host under Contents/Helpers (rbh_sign).
#   4b. The Cloud tunnel system extension under
#      Contents/Library/SystemExtensions/* with its own entitlements and its
#      own embedded provisioning profile. The extension is signed with the
#      hardened runtime and without the two runtime relaxations that macOS
#      rejects when this extension is present. When the requested app entitlement is not granted by its
#      profile, signing stops. Nightly and Stable must not ship without the
#      browser tunnel.
#   5. The main app bundle with the effective app-level entitlements,
#      WITHOUT --deep. --deep here would overwrite helper/plugin
#      signatures and re-introduce the app-id mismatch that amfi on
#      notarized macOS 26 Tahoe rejects with errno 163.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SHARE_EXTENSION=CmuxShare.appex
CEF_FRAMEWORK_NAME="Chromium Embedded Framework.framework"
SHARE_EXTENSION_ENTITLEMENTS="$SCRIPT_DIR/cmux-next/share-extension.entitlements"

if [[ $# -lt 3 ]]; then
  echo "usage: $0 <app-path> <app-entitlements> <signing-identity>" >&2
  exit 2
fi

APP_PATH="$1"
APP_ENTITLEMENTS="$2"
IDENTITY="$3"
HELPER_ENTITLEMENTS="${CMUX_HELPER_ENTITLEMENTS:-cmux-helper.entitlements}"
SIGN_MODE="${CMUX_SIGN_MODE:-all}"
SIGNING_KEYCHAIN_TOOL="${CMUX_SIGNING_KEYCHAIN_TOOL:-$SCRIPT_DIR/ci/signing-keychain.sh}"

if [[ ! -d "$APP_PATH" ]]; then
  echo "error: app bundle not found at $APP_PATH" >&2
  exit 1
fi
if [[ ! -f "$APP_ENTITLEMENTS" ]]; then
  echo "error: app entitlements not found at $APP_ENTITLEMENTS" >&2
  exit 1
fi
if [[ ! -f "$HELPER_ENTITLEMENTS" ]]; then
  echo "error: helper entitlements not found at $HELPER_ENTITLEMENTS" >&2
  exit 1
fi
case "$SIGN_MODE" in
  all|all-except-computer-use|main-only) ;;
  *)
    echo "error: unsupported CMUX_SIGN_MODE: $SIGN_MODE" >&2
    exit 2
    ;;
esac

# A long notarization wait can pass the CI keychain's short idle lock.
"$SIGNING_KEYCHAIN_TOOL" unlock

if [[ "${CMUX_TIMESTAMP:-}" == "none" ]]; then
  TS_FLAG=(--timestamp=none)
else
  TS_FLAG=(--timestamp)
fi

# The app and its normal nested code use the hardened runtime. A packet-tunnel
# system extension is a separate launch domain. macOS requires its hardened
# runtime, but rejects the two runtime-relaxation entitlements below. It gets
# its own signing argument set so the extension has runtime without those keys.
COMMON=(--force --options runtime "${TS_FLAG[@]}" --sign "$IDENTITY")
SYSTEM_EXTENSION_COMMON=(--force --options runtime "${TS_FLAG[@]}" --sign "$IDENTITY")
COMPUTER_USE_HELPER="$APP_PATH/Contents/Library/cmux Computer Use.app"
SYSTEM_EXTENSIONS_DIR="$APP_PATH/Contents/Library/SystemExtensions"

case "$(basename "$APP_ENTITLEMENTS")" in
  *nightly*) DEFAULT_TUNNEL_ENTITLEMENTS="TunnelExtension/cmuxTunnelExtension.nightly.entitlements" ;;
  *.rc.*) DEFAULT_TUNNEL_ENTITLEMENTS="TunnelExtension/cmuxTunnelExtension.rc.entitlements" ;;
  *) DEFAULT_TUNNEL_ENTITLEMENTS="TunnelExtension/cmuxTunnelExtension.release.entitlements" ;;
esac
TUNNEL_ENTITLEMENTS="${CMUX_TUNNEL_ENTITLEMENTS:-$DEFAULT_TUNNEL_ENTITLEMENTS}"

# Effective app entitlements: the desired file reconciled against the embedded
# provisioning profile. Deterministic, so every CMUX_SIGN_MODE pass agrees.
EFFECTIVE_APP_ENTITLEMENTS="$(mktemp "${TMPDIR:-/tmp}/cmux-effective-entitlements.XXXXXX")"
RECONCILE_SUMMARY="$(mktemp "${TMPDIR:-/tmp}/cmux-entitlements-summary.XXXXXX")"
trap 'rm -f "$EFFECTIVE_APP_ENTITLEMENTS" "$RECONCILE_SUMMARY"' EXIT
APP_PROFILE="$APP_PATH/Contents/embedded.provisionprofile"
if [[ -f "$APP_PROFILE" ]]; then
  python3 "$SCRIPT_DIR/reconcile-entitlements-with-profile.py" \
    --entitlements "$APP_ENTITLEMENTS" --profile "$APP_PROFILE" \
    --output "$EFFECTIVE_APP_ENTITLEMENTS" --json > "$RECONCILE_SUMMARY"
else
  python3 "$SCRIPT_DIR/reconcile-entitlements-with-profile.py" \
    --entitlements "$APP_ENTITLEMENTS" --no-profile \
    --output "$EFFECTIVE_APP_ENTITLEMENTS" --json > "$RECONCILE_SUMMARY"
fi
TUNNEL_SUPPORTED="$(python3 -c 'import json,sys; print("1" if json.load(open(sys.argv[1]))["tunnel_supported"] else "0")' "$RECONCILE_SUMMARY")"
TUNNEL_REQUESTED="$(python3 -c 'import json,sys; print("1" if json.load(open(sys.argv[1]))["tunnel_requested"] else "0")' "$RECONCILE_SUMMARY")"

if [[ "$TUNNEL_REQUESTED" == "1" && "$TUNNEL_SUPPORTED" != "1" ]]; then
  echo "error: app entitlements require the Cloud tunnel, but the embedded app profile does not grant it" >&2
  exit 1
fi

if [[ "$TUNNEL_SUPPORTED" != "1" && -d "$SYSTEM_EXTENSIONS_DIR" ]]; then
  echo "==> removing Contents/Library/SystemExtensions: this entitlement set does not request the Cloud tunnel"
  rm -rf "$SYSTEM_EXTENSIONS_DIR"
fi

if [[ "$SIGN_MODE" == "all" || "$SIGN_MODE" == "all-except-computer-use" ]]; then
  # 1. CLI and private helpers
  for helper_dir in bin libexec; do
    for helper in "$APP_PATH/Contents/Resources/$helper_dir"/*; do
      [[ -f "$helper" && -x "$helper" ]] || continue
      # Scripts are sealed by the bundle signature. Code-signing them directly
      # stores the signature in an extended attribute, which Sparkle's
      # BinaryDelta refuses to diff, so it would block delta updates.
      if ! /usr/bin/file -b "$helper" | grep -q 'Mach-O'; then
        echo "==> leaving non-Mach-O helper $(basename "$helper") to the bundle seal"
        continue
      fi
      echo "==> signing helper $(basename "$helper")"
      /usr/bin/codesign "${COMMON[@]}" --entitlements "$HELPER_ENTITLEMENTS" "$helper"
    done
  done
  # cmux-tui builds for SSH hosts. Notarization requires the macOS ones to be
  # Developer ID signed; the script re-pins them in the bundled manifest.
  "$SCRIPT_DIR/sign-cmux-tui-ssh-payloads.sh" "$APP_PATH" "$HELPER_ENTITLEMENTS" "$IDENTITY"

  # 2. Computer Use helper app. An early notarization submission owns this
  # signature in all-except-computer-use mode; changing it would invalidate the
  # ticket that finish is waiting to staple.
  if [[ "$SIGN_MODE" == "all" && -d "$COMPUTER_USE_HELPER" ]]; then
    echo "==> signing nested helper $(basename "$COMPUTER_USE_HELPER")"
    /usr/bin/codesign \
      "${COMMON[@]}" \
      --entitlements "$HELPER_ENTITLEMENTS" \
      "$COMPUTER_USE_HELPER"
  fi

  # 2b. cmux NEXT's Screen Sharing helper. Its bundle id and team are what macOS keeps its Screen
  # Recording and Accessibility grants under. The cmux NEXT DEV app is not renamed after its build,
  # so the build's stamp (bundle-screen-sharing-helper.sh on feat-cmux-next) is already final.
  if [[ "$SIGN_MODE" == "all" ]]; then
    for screen_helper in "$APP_PATH/Contents/Library/"*" Helper.app"; do
      [[ -e "$screen_helper/Contents/MacOS/cmux-screen-sharing" ]] || continue
      echo "==> signing the Screen Sharing helper $(basename "$screen_helper")"
      "$SCRIPT_DIR/codesign-retry.sh" "${COMMON[@]}" "$screen_helper"
    done
  fi

  # 3. Plugins
  if [[ -d "$APP_PATH/Contents/PlugIns" ]]; then
    while IFS= read -r -d '' plugin; do
      echo "==> signing plugin $(basename "$plugin")"
      if [[ "$(basename "$plugin")" == "$SHARE_EXTENSION" ]]; then
        /usr/bin/codesign "${COMMON[@]}" --entitlements "$SHARE_EXTENSION_ENTITLEMENTS" "$plugin"
      else
        /usr/bin/codesign "${COMMON[@]}" --deep "$plugin"
      fi
    done < <(find "$APP_PATH/Contents/PlugIns" -mindepth 1 -maxdepth 1 -print0)
  fi

  # 4. Frameworks
  if [[ -d "$APP_PATH/Contents/Frameworks" ]]; then
    "$SCRIPT_DIR/remove-sparkle-sandbox-xpc-services.sh" "$APP_PATH"
    # cmux NEXT's Chromium engine (CEF framework, its libraries, the shim, the helper apps): the
    # plain, GPU and Renderer helpers need allow-jit under the hardened runtime, or every page
    # process dies with SIGTRAP (sign-cef.sh, the copy feat-cmux-next's signer runs).
    if [[ -d "$APP_PATH/Contents/Frameworks/$CEF_FRAMEWORK_NAME" ]]; then
      echo "==> signing the Chromium engine (CEF framework, shim, helpers)"
      "$SCRIPT_DIR/cmux-next/sign-cef.sh" "$APP_PATH" "$IDENTITY"
    fi
    # The remote browser host (Contents/Helpers), after the CEF framework it links through a symlink.
    for rb_host in "$APP_PATH/Contents/Helpers/"*.app; do
      [[ -d "$rb_host" ]] || continue
      echo "==> signing the remote browser host $(basename "$rb_host")"
      ( source "$SCRIPT_DIR/cmux-next/remote-browser-host-layout.sh" && rbh_sign "$rb_host" "$IDENTITY" )
    done
    while IFS= read -r -d '' framework; do
      case "$(basename "$framework")" in
        "$CEF_FRAMEWORK_NAME"|libcmux_cef_shim.dylib|*" Helper.app"|*" Helper ("*").app") continue ;;
      esac
      echo "==> signing framework $(basename "$framework")"
      /usr/bin/codesign "${COMMON[@]}" --deep "$framework"
    done < <(find "$APP_PATH/Contents/Frameworks" -mindepth 1 -maxdepth 1 -print0)
  fi

  # 4b. Cloud tunnel system extension (only reaches here when the profile
  # grants the capability; see the reconciliation above).
  if [[ "$TUNNEL_SUPPORTED" == "1" && -d "$SYSTEM_EXTENSIONS_DIR" ]]; then
    if [[ ! -f "$TUNNEL_ENTITLEMENTS" ]]; then
      echo "error: tunnel extension entitlements not found at $TUNNEL_ENTITLEMENTS" >&2
      exit 1
    fi
    while IFS= read -r -d '' sysext; do
      name="$(basename "$sysext")"
      binary="$sysext/Contents/MacOS/$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$sysext/Contents/Info.plist")"
      if [[ ! -f "$sysext/Contents/embedded.provisionprofile" ]]; then
        echo "error: $name has no embedded.provisionprofile. Embed its Developer ID Network Extension profile before signing." >&2
        exit 1
      fi
      # Real engine or nothing: the stub cannot carry traffic (see the verifier
      # for why a section check beats a marker symbol after stripping).
      "$SCRIPT_DIR/verify-tunnel-extension-engine.sh" "$binary"
      echo "==> signing system extension $name"
      /usr/bin/codesign "${SYSTEM_EXTENSION_COMMON[@]}" --entitlements "$TUNNEL_ENTITLEMENTS" "$sysext"
    done < <(find "$SYSTEM_EXTENSIONS_DIR" -mindepth 1 -maxdepth 1 -name '*.systemextension' -print0)
  fi
fi

# 5. Main app bundle (no --deep), with the effective entitlements.
echo "==> signing main bundle ($SIGN_MODE; Cloud tunnel capability: $([[ "$TUNNEL_SUPPORTED" == "1" ]] && echo granted || echo not requested))"
/usr/bin/codesign "${COMMON[@]}" --entitlements "$EFFECTIVE_APP_ENTITLEMENTS" "$APP_PATH"

echo "==> verifying"
/usr/bin/codesign --verify --deep --strict --verbose=2 "$APP_PATH"
# An unsandboxed app extension is one macOS never lists in the Share menu.
share_extension="$APP_PATH/Contents/PlugIns/$SHARE_EXTENSION"
if [[ -d "$share_extension" ]]; then
  /usr/bin/codesign --verify --strict --verbose=2 "$share_extension"
  # Read whole, then match: `codesign | grep -q` under pipefail fails when grep's early exit SIGPIPEs codesign.
  [[ "$(/usr/bin/codesign -d --entitlements :- "$share_extension" 2>/dev/null || true)" == *com.apple.security.app-sandbox* ]] || {
    echo "error: $SHARE_EXTENSION is not signed with the App Sandbox; macOS would not load it" >&2
    exit 1
  }
fi
if [[ -d "$COMPUTER_USE_HELPER" ]]; then
  /usr/bin/codesign --verify --strict --verbose=2 "$COMPUTER_USE_HELPER"
fi
for screen_helper in "$APP_PATH/Contents/Library/"*" Helper.app"; do
  [[ -e "$screen_helper/Contents/MacOS/cmux-screen-sharing" ]] || continue
  /usr/bin/codesign --verify --strict --verbose=2 "$screen_helper"
done
# The Chromium helpers that run V8 can JIT (a no-op note for an app without the engine).
"$SCRIPT_DIR/cmux-next/check-cef-helper-jit.sh" "$APP_PATH"
if [[ "${CMUX_SIGN_SKIP_NUCLEO_FFI:-}" != 1 ]]; then
  "$SCRIPT_DIR/verify-command-palette-nucleo-ffi-artifact.sh" "$APP_PATH"
fi
# The sidecar must carry exactly the slices the app does: universal for stable
# and the transitional nightly, one architecture for thinned nightlies.
SIDECAR_CHECK=(--archs "$(lipo -archs "$APP_PATH/Contents/MacOS/cmux")" --require-signed)
if "$SIGNING_KEYCHAIN_TOOL" is-present; then
  # Run no bundle code while the signing identity is usable. The workflow
  # repeats this check with the handshake after it deletes the keychain.
  echo "==> CI signing keychain present: deferring the diff sidecar handshake"
  SIDECAR_CHECK+=(--static-only)
fi
"$SCRIPT_DIR/verify-diff-sidecar-artifact.sh" \
  "$APP_PATH/Contents/Resources/bin/cmux-diff-sidecar" \
  "${SIDECAR_CHECK[@]}"

APP_ID="$(/usr/libexec/PlistBuddy -c "Print :com.apple.application-identifier" \
  /dev/stdin <<<"$(plutil -convert xml1 -o - "$APP_ENTITLEMENTS")" 2>/dev/null || true)"

if [[ -n "$APP_ID" ]]; then
  /usr/bin/codesign -d --entitlements :- "$APP_PATH" 2>&1 | grep -q "$APP_ID" || {
    echo "error: signed app missing application-identifier $APP_ID" >&2
    exit 1
  }
fi
# The WebAuthn browser entitlement is an Apple-approved capability request.
# Stable and nightly request it; the RC App ID's request is still pending, so
# cmux.rc.entitlements omits it. Assert it only when the channel asks for it,
# so a channel that requests it can never ship without it.
if plutil -convert xml1 -o - "$APP_ENTITLEMENTS" 2>/dev/null \
  | grep -q "com.apple.developer.web-browser.public-key-credential"; then
  /usr/bin/codesign -d --entitlements :- "$APP_PATH" 2>&1 \
    | grep -q "com.apple.developer.web-browser.public-key-credential" || {
      echo "error: signed app missing web-browser entitlement" >&2
      exit 1
    }
else
  echo "note: $(basename "$APP_ENTITLEMENTS") does not request the web-browser entitlement; skipping that check"
fi

# These capabilities identify cmux as the responsible app for child-process
# requests to macOS personal-information services. Keep this check next to the
# signing step so a release cannot silently regress to the old denial behavior.
SIGNED_ENTITLEMENTS="$(mktemp "${TMPDIR:-/tmp}/cmux-signed-entitlements.XXXXXX")"
trap 'rm -f "$SIGNED_ENTITLEMENTS" "$EFFECTIVE_APP_ENTITLEMENTS" "$RECONCILE_SUMMARY"' EXIT
/usr/bin/codesign -d --entitlements :- "$APP_PATH" 2>/dev/null > "$SIGNED_ENTITLEMENTS" || {
  echo "error: unable to read signed app entitlements" >&2
  exit 1
}

for entitlement in \
  com.apple.security.personal-information.addressbook \
  com.apple.security.personal-information.calendars \
  com.apple.security.personal-information.location \
  com.apple.security.personal-information.photos-library; do
  value="$(/usr/libexec/PlistBuddy -c "Print :$entitlement" "$SIGNED_ENTITLEMENTS" 2>/dev/null || true)"
  if [[ "$value" != "true" ]]; then
    echo "error: signed app missing enabled $entitlement" >&2
    exit 1
  fi
done

# The signed app and the bundled extension must agree about the Cloud tunnel:
# either both carry the capability, or neither exists in the bundle.
if [[ "$TUNNEL_SUPPORTED" == "1" ]]; then
  if ! grep -q "packet-tunnel-provider-systemextension" "$SIGNED_ENTITLEMENTS"; then
    echo "error: profile grants the Cloud tunnel but the signed app lacks packet-tunnel-provider-systemextension" >&2
    exit 1
  fi
  # These two entitlements are valid for the ordinary app, but macOS rejects
  # them when the app bundle carries a packet-tunnel system extension. The
  # reconciler removes them before signing; keep this check at the artifact
  # boundary so a future signing change cannot recreate the launch failure.
  for entitlement in \
    com.apple.security.cs.allow-unsigned-executable-memory \
    com.apple.security.cs.disable-library-validation; do
    if grep "$entitlement" "$SIGNED_ENTITLEMENTS" >/dev/null; then
      echo "error: signed app carries incompatible system-extension entitlement $entitlement" >&2
      exit 1
    fi
  done
  if [[ -z "$(find "$SYSTEM_EXTENSIONS_DIR" -mindepth 1 -maxdepth 1 -name '*.systemextension' 2>/dev/null)" ]]; then
    echo "error: profile grants the Cloud tunnel but no system extension is bundled under Contents/Library/SystemExtensions" >&2
    exit 1
  fi
  while IFS= read -r -d '' sysext; do
    /usr/bin/codesign --verify --strict --verbose=2 "$sysext"
    sysext_details="$(/usr/bin/codesign -d --verbose=4 "$sysext" 2>&1)"
    if [[ "$sysext_details" != *"flags="*"runtime"* ]]; then
      echo "error: system extension $(basename "$sysext") is missing the hardened runtime required for notarization" >&2
      exit 1
    fi
    sysext_entitlements="$(/usr/bin/codesign -d --entitlements :- "$sysext" 2>&1)"
    for entitlement in \
      com.apple.security.cs.allow-unsigned-executable-memory \
      com.apple.security.cs.disable-library-validation; do
      if grep "$entitlement" <<<"$sysext_entitlements" >/dev/null; then
        echo "error: system extension $(basename "$sysext") carries incompatible entitlement $entitlement" >&2
        exit 1
      fi
    done
  done < <(find "$SYSTEM_EXTENSIONS_DIR" -mindepth 1 -maxdepth 1 -name '*.systemextension' -print0)
else
  if grep -q "com.apple.developer.networking.networkextension" "$SIGNED_ENTITLEMENTS"; then
    echo "error: signed app carries a NetworkExtension entitlement its provisioning profile does not grant; it would not launch" >&2
    exit 1
  fi
  if [[ -d "$SYSTEM_EXTENSIONS_DIR" ]]; then
    echo "error: Contents/Library/SystemExtensions is still present without the tunnel capability" >&2
    exit 1
  fi
fi

# Helpers must NOT carry the main app's application-identifier.
for helper_dir in bin libexec; do
  for helper in "$APP_PATH/Contents/Resources/$helper_dir"/*; do
    [[ -f "$helper" && -x "$helper" ]] || continue
    /usr/bin/file -b "$helper" | grep -q 'Mach-O' || continue
    if /usr/bin/codesign -d --entitlements :- "$helper" 2>&1 \
         | grep -q "application-identifier"; then
      echo "error: helper $(basename "$helper") unexpectedly carries application-identifier" >&2
      exit 1
    fi
  done
done

if [[ -d "$COMPUTER_USE_HELPER" ]] \
   && /usr/bin/codesign -d --entitlements :- "$COMPUTER_USE_HELPER" 2>&1 \
        | grep -q "application-identifier"; then
  echo "error: nested Computer Use helper unexpectedly carries application-identifier" >&2
  exit 1
fi

echo "==> signing OK: $APP_PATH"
