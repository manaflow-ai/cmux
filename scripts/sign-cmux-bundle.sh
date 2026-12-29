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
#   CMUX_TIMESTAMP             set to "none" for un-timestamped local sigs
#   CMUX_SIGN_SKIP_NUCLEO_FFI  set to "1" for an app that embeds no command palette
#                              Nucleo FFI (cmux NEXT DEV: cmux-next removed it)
#   CMUX_SIGNING_KEYCHAIN_TOOL default scripts/ci/signing-keychain.sh. While it
#                              reports a CI signing keychain, this script runs
#                              no code from the bundle: it defers the diff
#                              sidecar handshake, and the workflow runs
#                              scripts/verify-diff-sidecar-artifact.sh again
#                              after the keychain is deleted.
#   CMUX_NEXT_CEF_ON_DEMAND    "1" moves the signed Chromium engine into a runtime
#                              pack (scripts/cmux-next/cef-runtime-pack.sh) written to
#                              CMUX_NEXT_CEF_RUNTIME_OUT, pinned to
#                              CMUX_NEXT_CEF_RUNTIME_BASE_URL, before the app is signed
#   CMUX_NEXT_LANGUAGE_PACKS   "1" moves every non-English .lproj of the CmuxNext_*.bundle
#                              resource bundles into language packs
#                              (scripts/cmux-next/language-packs.py) written to
#                              CMUX_NEXT_LANGUAGE_PACKS_OUT, pinned to
#                              CMUX_NEXT_LANGUAGE_PACKS_BASE_URL (default
#                              https://files-next.cmux.com/language-packs), before the app is sealed
#   CMUX_NEXT_TOOL_PACKS       "1" moves bin/cmux-mobile-host (the iPhone host, off unless
#                              Allow iPhone Connections is on) into a tool pack
#                              (scripts/cmux-next/tool-packs.py) written to
#                              CMUX_NEXT_LANGUAGE_PACKS_OUT/tools, pinned to
#                              CMUX_NEXT_TOOL_PACKS_BASE_URL (default
#                              https://files-next.cmux.com/tool-packs), before the app is sealed
#   CMUX_NEXT_TOOL_PACKS_TOOLS  space-separated tool names to split (default: tool-packs.py's
#                              DEFAULT_TOOLS); NIGHTLY passes cmux-cloud-v2-bridge so the iPhone
#                              host stays inside the app
#   CMUX_SIGN_MODE             "all" (default) or "main-only" (re-seal only the
#                              main bundle, keeping every nested signature).
#
# Signs in the Apple-documented inside-out order:
#   0. scripts/sign-cmux-bundle-helpers.sh stamps the cmux server's launchd
#      plists (Contents/Library/LaunchDaemons, LaunchAgents) from the final
#      bundle id; the app signature seals them.
#   1. Helpers under Contents/Resources/bin/* and libexec/* with minimal
#      hardened-runtime entitlements (no application-identifier), through
#      scripts/sign-cmux-bundle-helpers.sh; libexec/cmux-server-helper gets none.
#      The macOS cmux-tui SSH payloads under Resources/bin/cmux-tui-ssh/ are
#      signed the same way (scripts/sign-cmux-tui-ssh-payloads.sh).
#   2. The Screen Sharing helper app under Contents/Library, stamped for the
#      app's final bundle id and name, hardened runtime, no entitlements.
#   3. Each nested plugin under Contents/PlugIns/* with --deep.
#   4. The embedded Chromium engine (CEF framework, its libraries, the shim
#      and the five helper apps with their own entitlements) through
#      scripts/cmux-next/sign-cef.sh, the remote browser host under
#      Contents/Helpers (rbh_sign), then every other nested framework under
#      Contents/Frameworks/* with --deep (covers Sparkle's XPCServices and
#      Updater.app, and Iroh).
#   5. The main app bundle with the effective app-level entitlements,
#      WITHOUT --deep. --deep here would overwrite helper/plugin
#      signatures and re-introduce the app-id mismatch that amfi on
#      notarized macOS 26 Tahoe rejects with errno 163.
#
# cmux-next ships no Cloud tunnel system extension (the userspace
# `cmux-tui wg hub` replaced it). Signing fails when the bundle carries
# Contents/Library/SystemExtensions or the entitlements request the tunnel.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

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
  all|main-only) ;;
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

COMMON=(--force --options runtime "${TS_FLAG[@]}" --sign "$IDENTITY")
SYSTEM_EXTENSIONS_DIR="$APP_PATH/Contents/Library/SystemExtensions"
CEF_FRAMEWORK_NAME="Chromium Embedded Framework.framework"
SHARE_EXTENSION=CmuxShare.appex
SHARE_EXTENSION_ENTITLEMENTS="$SCRIPT_DIR/cmux-next/share-extension.entitlements"

# Effective app entitlements: the desired file reconciled against the embedded
# provisioning profile. Deterministic, so every CMUX_SIGN_MODE pass agrees.
# shellcheck source=codesign-parallel.sh
source "$SCRIPT_DIR/codesign-parallel.sh"
EFFECTIVE_APP_ENTITLEMENTS=""
RECONCILE_SUMMARY=""
SIGNED_ENTITLEMENTS=""
TOOL_PACKS_STAGE_ROOT=""
sign_cmux_bundle_cleanup() {
  cmux_codesign_parallel_cleanup
  [[ -z "${EFFECTIVE_APP_ENTITLEMENTS:-}" ]] || rm -f "$EFFECTIVE_APP_ENTITLEMENTS"
  [[ -z "${RECONCILE_SUMMARY:-}" ]] || rm -f "$RECONCILE_SUMMARY"
  [[ -z "${SIGNED_ENTITLEMENTS:-}" ]] || rm -f "$SIGNED_ENTITLEMENTS"
  [[ -z "${TOOL_PACKS_STAGE_ROOT:-}" || ! -d "$TOOL_PACKS_STAGE_ROOT" ]] || rm -rf "$TOOL_PACKS_STAGE_ROOT"
}
trap sign_cmux_bundle_cleanup EXIT
EFFECTIVE_APP_ENTITLEMENTS="$(mktemp "${TMPDIR:-/tmp}/cmux-effective-entitlements.XXXXXX")"
RECONCILE_SUMMARY="$(mktemp "${TMPDIR:-/tmp}/cmux-entitlements-summary.XXXXXX")"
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
TUNNEL_REQUESTED="$(python3 -c 'import json,sys; print("1" if json.load(open(sys.argv[1]))["tunnel_requested"] else "0")' "$RECONCILE_SUMMARY")"

if [[ "$TUNNEL_REQUESTED" == "1" ]]; then
  echo "error: $(basename "$APP_ENTITLEMENTS") requests the Cloud tunnel system extension, which cmux-next does not ship; remove the NetworkExtension and system-extension entitlements" >&2
  exit 1
fi
if [[ -d "$SYSTEM_EXTENSIONS_DIR" ]]; then
  echo "error: $SYSTEM_EXTENSIONS_DIR exists; cmux-next ships no system extension" >&2
  exit 1
fi

if [[ "$SIGN_MODE" == "all" ]]; then
  # Stamp independent inner bundle metadata and prune Sparkle XPCs up front so
  # the disjoint inner signing stages below only touch their own trees.
  "$SCRIPT_DIR/cmux-next/bundle-screen-sharing-helper.sh" --stamp "$APP_PATH"
  if [[ -d "$APP_PATH/Contents/PlugIns" ]]; then
    "$SCRIPT_DIR/cmux-next/bundle-share-extension.sh" --stamp "$APP_PATH"
  fi
  other_frameworks=()
  if [[ -d "$APP_PATH/Contents/Frameworks" ]]; then
    "$SCRIPT_DIR/remove-sparkle-sandbox-xpc-services.sh" "$APP_PATH"
    # Collect non-CEF frameworks before sign-cef.sh creates any temporary reuse staging dir.
    while IFS= read -r -d '' framework; do
      case "$(basename "$framework")" in
        .*|"$CEF_FRAMEWORK_NAME"|libcmux_cef_shim.dylib|*" Helper.app"|*" Helper ("*").app") continue ;;
      esac
      other_frameworks+=("$framework")
    done < <(find "$APP_PATH/Contents/Frameworks" -mindepth 1 -maxdepth 1 -print0)
  fi

  # Cap nested helper/CEF worker fan-out when top-level stages run in parallel so
  # concurrent Apple timestamp requests stay bounded.
  stage_jobs="${CMUX_CODESIGN_JOBS:-6}"
  case "$stage_jobs" in
    ""|*[!0-9]*) stage_jobs=6 ;;
    0) stage_jobs=1 ;;
  esac
  nested_jobs="$stage_jobs"
  if [[ "$stage_jobs" -gt 1 && "$nested_jobs" -gt 4 ]]; then
    nested_jobs=4
  fi

  cmux_codesign_parallel_init "$stage_jobs"

  # Pre-stage tool-packs output in a disjoint temp directory while inner signing + language-packs run,
  # then move it into $CMUX_NEXT_LANGUAGE_PACKS_OUT/tools after parallel_wait so language-packs.py sees
  # an empty output root when it starts.
  tool_packs_stage=""
  tool_packs_dest=""
  if [[ "${CMUX_NEXT_TOOL_PACKS:-}" == 1 && ! -f "$APP_PATH/Contents/Resources/tool-packs.json" ]]; then
    tool_packs_dest="${CMUX_NEXT_LANGUAGE_PACKS_OUT:?CMUX_NEXT_TOOL_PACKS=1 needs CMUX_NEXT_LANGUAGE_PACKS_OUT}/tools"
    TOOL_PACKS_STAGE_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cmux-tool-packs-stage.XXXXXX")"
    tool_packs_stage="$TOOL_PACKS_STAGE_ROOT/tool-packs-out"
  fi

  # 0-1. The cmux server launchd plists, then the CLI, private helpers, SSH payloads, and tool packs.
  # Tool packs pack the freshly signed helpers (bin/cmux-cloud-v2-bridge, bin/cmux-mobile-host) and only
  # write bin/<name> symlinks + Contents/Resources/tool-packs.json, disjoint from CEF, frameworks, and
  # language packs — overlapping their zstd compression with CEF signing takes them off the critical path.
  sign_stage_helpers() {
    CMUX_CODESIGN_JOBS="$nested_jobs" "$SCRIPT_DIR/sign-cmux-bundle-helpers.sh" "$APP_PATH" "$HELPER_ENTITLEMENTS" "$IDENTITY"
    # cmux-tui builds for SSH hosts. Notarization requires the macOS ones to be
    # Developer ID signed; the script re-pins them in the bundled manifest.
    "$SCRIPT_DIR/sign-cmux-tui-ssh-payloads.sh" "$APP_PATH" "$HELPER_ENTITLEMENTS" "$IDENTITY"
    if [[ -n "$tool_packs_stage" ]]; then
      echo "==> moving tools few people use into tool packs"
      python3 -I "$SCRIPT_DIR/cmux-next/tool-packs.py" split "$APP_PATH" \
        "$tool_packs_stage" \
        --base-url "${CMUX_NEXT_TOOL_PACKS_BASE_URL:-https://files-next.cmux.com/tool-packs}" \
        ${CMUX_NEXT_TOOL_PACKS_TOOLS:+--tool $CMUX_NEXT_TOOL_PACKS_TOOLS}
    fi
  }
  cmux_codesign_parallel_run "helpers" sign_stage_helpers

  # 2. The Screen Sharing helper app ("<app> Helper.app" in Contents/Library, bundle-screen-sharing-helper.sh;
  # plans/cmux-next/screen-sharing-helper.md): stamped above for this app's final bundle id and name,
  # then signed as its own app with the hardened runtime and no entitlements. Its bundle id and team are what
  # macOS keeps its Screen Recording and Accessibility grants under, so a grant survives every update.
  for screen_helper in "$APP_PATH/Contents/Library/"*" Helper.app"; do
    [[ -e "$screen_helper/Contents/MacOS/cmux-screen-sharing" ]] || continue
    echo "==> signing the Screen Sharing helper $(basename "$screen_helper")"
    cmux_codesign_parallel_run "screen-helper:$(basename "$screen_helper")" \
      "$SCRIPT_DIR/codesign-retry.sh" "${COMMON[@]}" "$screen_helper"
  done

  # 3. Plugins. The Share extension (bundle-share-extension.sh) was stamped above for this app's
  # final bundle id, name and version, then signed with the App Sandbox, without which macOS does
  # not load an app extension.
  if [[ -d "$APP_PATH/Contents/PlugIns" ]]; then
    while IFS= read -r -d '' plugin; do
      echo "==> signing plugin $(basename "$plugin")"
      if [[ "$(basename "$plugin")" == "$SHARE_EXTENSION" ]]; then
        cmux_codesign_parallel_run "plugin:$(basename "$plugin")" \
          "$SCRIPT_DIR/codesign-retry.sh" "${COMMON[@]}" --entitlements "$SHARE_EXTENSION_ENTITLEMENTS" "$plugin"
      else
        cmux_codesign_parallel_run "plugin:$(basename "$plugin")" \
          "$SCRIPT_DIR/codesign-retry.sh" "${COMMON[@]}" --deep "$plugin"
      fi
    done < <(find "$APP_PATH/Contents/PlugIns" -mindepth 1 -maxdepth 1 -print0)
  fi

  # 4a. Embedded Chromium engine (CEF framework, shim, helpers) and remote browser host.
  # The remote browser host links the app's CEF framework through a symlink, so it runs
  # right after sign-cef.sh inside this stage.
  if [[ -d "$APP_PATH/Contents/Frameworks" ]]; then
    sign_stage_cef_and_rbh() {
      local rb_host
      if [[ -d "$APP_PATH/Contents/Frameworks/$CEF_FRAMEWORK_NAME" ]]; then
        echo "==> signing the Chromium engine (CEF framework, shim, helpers)"
        CMUX_CODESIGN_JOBS="$nested_jobs" "$SCRIPT_DIR/cmux-next/sign-cef.sh" "$APP_PATH" "$IDENTITY"
        # Chromium on demand (plans/cmux-next/bundle-size-DESIGN.md 6.6): the
        # signed engine leaves the app for a runtime pack, and the app gets its
        # pin (Contents/Resources/cef-runtime.json) before step 5 seals it.
        if [[ "${CMUX_NEXT_CEF_ON_DEMAND:-}" == 1 ]]; then
          echo "==> moving the Chromium engine into its on-demand runtime pack"
          "$SCRIPT_DIR/cmux-next/cef-runtime-pack.sh" split "$APP_PATH" \
            "${CMUX_NEXT_CEF_RUNTIME_OUT:?CMUX_NEXT_CEF_ON_DEMAND=1 needs CMUX_NEXT_CEF_RUNTIME_OUT}" \
            --base-url "${CMUX_NEXT_CEF_RUNTIME_BASE_URL:?CMUX_NEXT_CEF_ON_DEMAND=1 needs CMUX_NEXT_CEF_RUNTIME_BASE_URL}" \
            --reuse-published
        fi
      fi
      for rb_host in "$APP_PATH/Contents/Helpers/"*.app; do
        [[ -d "$rb_host" ]] || continue
        echo "==> signing the remote browser host $(basename "$rb_host")"
        ( CMUX_CODESIGN_JOBS="$nested_jobs" && export CMUX_CODESIGN_JOBS && source "$SCRIPT_DIR/cmux-next/remote-browser-host-layout.sh" && rbh_sign "$rb_host" "$IDENTITY" )
      done
    }
    cmux_codesign_parallel_run "cef-and-rbh" sign_stage_cef_and_rbh

    # 4b-pre. All other sibling frameworks under Contents/Frameworks/*.
    for framework in ${other_frameworks[@]+"${other_frameworks[@]}"}; do
      echo "==> signing framework $(basename "$framework")"
      cmux_codesign_parallel_run "framework:$(basename "$framework")" \
        "$SCRIPT_DIR/codesign-retry.sh" "${COMMON[@]}" --deep "$framework"
    done
  fi

  # 4b. Languages download on first use (CMUX-570). The resource bundles carry no signature of
  # their own (no _CodeSignature; language-packs.py refuses one that does), and .strings are not
  # code; steps 0-4a never write Contents/Info.plist, ChromiumLocales, or these resource bundles,
  # so language-packs.py runs concurrently with inner signing before step 5 seals what is left.
  # A re-sign of an app already split (it has the pin) keeps its pin and packs.
  if [[ "${CMUX_NEXT_LANGUAGE_PACKS:-}" == 1 ]]; then
    if [[ -f "$APP_PATH/Contents/Resources/language-packs.json" ]]; then
      echo "==> language packs: already split (Contents/Resources/language-packs.json)"
    else
      lang_packs_out="${CMUX_NEXT_LANGUAGE_PACKS_OUT:?CMUX_NEXT_LANGUAGE_PACKS=1 needs CMUX_NEXT_LANGUAGE_PACKS_OUT}"
      lang_packs_base_url="${CMUX_NEXT_LANGUAGE_PACKS_BASE_URL:-https://files-next.cmux.com/language-packs}"
      echo "==> moving non-English strings into language packs"
      cmux_codesign_parallel_run "language-packs" \
        python3 -I "$SCRIPT_DIR/cmux-next/language-packs.py" split "$APP_PATH" \
        "$lang_packs_out" --base-url "$lang_packs_base_url"
    fi
  fi

  cmux_codesign_parallel_wait

  # 4c. Place the overlapped tool packs output into $CMUX_NEXT_LANGUAGE_PACKS_OUT/tools now that
  # language-packs.py has finished (and log if the app was already split before this run).
  if [[ "${CMUX_NEXT_TOOL_PACKS:-}" == 1 ]]; then
    if [[ -n "$tool_packs_stage" ]]; then
      if [[ ! -d "$tool_packs_stage" ]]; then
        echo "error: tool packs stage directory missing: $tool_packs_stage" >&2
        exit 1
      fi
      mkdir -p "$(dirname "$tool_packs_dest")"
      if [[ -e "$tool_packs_dest" ]]; then
        echo "error: tool packs destination already exists: $tool_packs_dest" >&2
        exit 1
      fi
      mv "$tool_packs_stage" "$tool_packs_dest"
      rmdir "$TOOL_PACKS_STAGE_ROOT" 2>/dev/null || true
      TOOL_PACKS_STAGE_ROOT=""
    elif [[ -f "$APP_PATH/Contents/Resources/tool-packs.json" ]]; then
      echo "==> tool packs: already split (Contents/Resources/tool-packs.json)"
    fi
  fi
fi

# 5. Main app bundle (no --deep), with the effective entitlements.
echo "==> signing main bundle ($SIGN_MODE)"
"$SCRIPT_DIR/codesign-retry.sh" "${COMMON[@]}" --entitlements "$EFFECTIVE_APP_ENTITLEMENTS" "$APP_PATH"

echo "==> verifying"
/usr/bin/codesign --verify --deep --strict --verbose=2 "$APP_PATH"
# The cmux CLI is one Mach-O: bin/cmux-tui and bin/acpmux must stay links to it.
for alias in cmux-tui acpmux; do
  alias_path="$APP_PATH/Contents/Resources/bin/$alias"
  if [[ -e "$alias_path" || -L "$alias_path" ]] && [[ "$(readlink "$alias_path" || true)" != cmux ]]; then
    echo "error: bin/$alias is not a symlink to cmux" >&2
    exit 1
  fi
done
for screen_helper in "$APP_PATH/Contents/Library/"*" Helper.app"; do
  [[ -e "$screen_helper/Contents/MacOS/cmux-screen-sharing" ]] || continue
  /usr/bin/codesign --verify --strict --verbose=2 "$screen_helper"
done
# One Screen Recording holder whose bundle id and requirement stay the same between builds, so a
# grant survives every update (an ad-hoc signing's requirement is a cdhash by design).
if [[ "$SIGN_MODE" == "all" && "$IDENTITY" != "-" ]]; then
  "$SCRIPT_DIR/ci/check-screen-share-identity.sh" "$APP_PATH"
fi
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

# The browser host, when the bundle carries one, sits beside bin/cmux (the
# daemon runs its sibling) and is signed like it: Developer ID, hardened runtime.
"$SCRIPT_DIR/cmux-next/check-bundled-browser-host.sh" "$APP_PATH" --hardened
# The Chromium helpers that start pages, extensions and the GPU process can JIT.
"$SCRIPT_DIR/cmux-next/check-cef-helper-jit.sh" "$APP_PATH"

# Read signed app entitlements ONCE (was 3x codesign -d + plutil + 5x PlistBuddy + grep).
SIGNED_ENTITLEMENTS="$(mktemp "${TMPDIR:-/tmp}/cmux-signed-entitlements.XXXXXX")"
/usr/bin/codesign -d --entitlements :- "$APP_PATH" 2>/dev/null > "$SIGNED_ENTITLEMENTS" || {
  echo "error: unable to read signed app entitlements" >&2
  exit 1
}

# Verify application-identifier, WebAuthn web-browser entitlement (when requested),
# personal-information entitlements, and absence of NetworkExtension in one python3 -I pass.
python3 -I - "$APP_ENTITLEMENTS" "$SIGNED_ENTITLEMENTS" <<'PY'
import os
import plistlib
import sys

req_path, signed_path = sys.argv[1], sys.argv[2]


def load_plist(path: str) -> tuple[dict, bytes]:
    with open(path, "rb") as f:
        raw = f.read()
    data = raw
    idx = data.find(b"<?xml")
    if idx > 0:
        data = data[idx:]
    if not data.strip():
        return {}, raw
    return plistlib.loads(data), raw


req_dict, _ = load_plist(req_path)
signed_dict, signed_raw = load_plist(signed_path)

app_id = req_dict.get("com.apple.application-identifier")
if isinstance(app_id, str) and app_id:
    if signed_dict.get("com.apple.application-identifier") != app_id and app_id.encode("utf-8") not in signed_raw:
        print(f"error: signed app missing application-identifier {app_id}", file=sys.stderr)
        sys.exit(1)

web_browser_key = "com.apple.developer.web-browser.public-key-credential"
if web_browser_key in req_dict:
    if web_browser_key not in signed_dict and web_browser_key.encode("utf-8") not in signed_raw:
        print("error: signed app missing web-browser entitlement", file=sys.stderr)
        sys.exit(1)
else:
    print(f"note: {os.path.basename(req_path)} does not request the web-browser entitlement; skipping that check")

for ent in (
    "com.apple.security.personal-information.addressbook",
    "com.apple.security.personal-information.calendars",
    "com.apple.security.personal-information.location",
    "com.apple.security.personal-information.photos-library",
):
    if signed_dict.get(ent) is not True:
        print(f"error: signed app missing enabled {ent}", file=sys.stderr)
        sys.exit(1)

ne_key = "com.apple.developer.networking.networkextension"
if ne_key in signed_dict or ne_key.encode("utf-8") in signed_raw:
    print("error: signed app carries a NetworkExtension entitlement; cmux-next ships no Cloud tunnel system extension", file=sys.stderr)
    sys.exit(1)
PY

# Every keychain access group the channel requests must reach the signature.
# cmux, RC and NIGHTLY keep the sign-in session in 7WLXT3NR37.com.cmuxterm.app.shared:
# a signature without it cannot read the shared item, and each update signs the person out.
python3 "$SCRIPT_DIR/check-signed-keychain-groups.py" "$APP_ENTITLEMENTS" "$SIGNED_ENTITLEMENTS"

# Helpers must NOT carry the main app's application-identifier.
# Pre-filter Mach-O executables via 4-byte magic in one python3 -I pass instead of
# spawning /usr/bin/file + grep per entry across Resources/{bin,libexec}.
while IFS= read -r helper; do
  [[ -n "$helper" ]] || continue
  if /usr/bin/codesign -d --entitlements :- "$helper" 2>&1 \
       | grep -q "application-identifier"; then
    echo "error: helper $(basename "$helper") unexpectedly carries application-identifier" >&2
    exit 1
  fi
done < <(
  python3 -I - "$APP_PATH/Contents/Resources" <<'PY'
import os
import sys

res = sys.argv[1]
MACHO_MAGICS = {
    b"\xfe\xed\xfa\xce", b"\xce\xfa\xed\xfe",
    b"\xfe\xed\xfa\xcf", b"\xcf\xfa\xed\xfe",
    b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca",
    b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca",
}
for sub in ("bin", "libexec"):
    d = os.path.join(res, sub)
    if not os.path.isdir(d):
        continue
    for name in sorted(os.listdir(d)):
        fp = os.path.join(d, name)
        if os.path.islink(fp) or not os.path.isfile(fp) or not os.access(fp, os.X_OK):
            continue
        try:
            with open(fp, "rb") as f:
                magic = f.read(4)
        except OSError:
            continue
        if magic in MACHO_MAGICS:
            print(fp)
PY
)

echo "==> signing OK: $APP_PATH"
