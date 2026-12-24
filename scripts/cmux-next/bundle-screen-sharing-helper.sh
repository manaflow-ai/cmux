#!/usr/bin/env bash
# Xcode "Bundle Screen Sharing helper" phase of the cmux-next target
# (plans/cmux-next/screen-sharing-helper.md): wraps the cmux.rd/1 host executable
# (build-screen-sharing-helper.sh) in
#
#   Contents/Library/<app name> Helper.app       ("cmux NIGHTLY Helper.app")
#     Contents/MacOS/cmux-screen-sharing
#     Contents/Info.plist   <app bundle id>.screen-sharing (every DEV build: com.cmuxterm.app.debug.screen-sharing),
#                           LSUIElement, named "<app name> Helper"
#     Contents/Resources/<lang>.lproj/InfoPlist.strings
#                           the helper's usage strings (macOS's Location Services prompt for pages' location) in
#                           every language cmux ships, from Resources/ScreenSharingHelper/InfoPlist.xcstrings
#     Contents/Resources/AppIcon.icns   Computer Use's tile (Lucas's midnight cursor, ComputerUseIcon.icns from
#                           generate-computer-use-icon.sh), else the app's own (its CFBundleIconFile), so onboarding's
#                           drag row and System Settings show the same tile, not the generic blank app
#
# The name is what macOS permission alerts show ("cmux NIGHTLY Helper"). The bundle id keeps
# ".screen-sharing" (Screen Recording and Accessibility grants are keyed to it), and the executable
# keeps its name. Builds before the rename named it "<app name> Screen Sharing.app": this script
# finds and replaces that one too, so an incremental build or a --stamp of an older app migrates.
#
# Its own bundle id and signature make it its own app to macOS: the app starts it with
# responsibility disclaimed (MacScreenHelper.swift), so Screen Recording and Accessibility are
# asked for, listed and restarted under the helper's name, and a grant never relaunches cmux.
#
# Source: CMUX_NEXT_SCREEN_HELPER_BIN, else the cache build-screen-sharing-helper.sh fills on
# CI and fleet builds. It never runs Cargo. A build without it is still a valid build: the app
# then serves and checks permissions in its own process, as before the helper. Release builds
# carry it only when CMUX_NEXT_SCREEN_HELPER_BIN names it (the nightly bundles it after the
# build, app-bundle-chief-and-mobile-host.sh); CMUX_NEXT_REQUIRE_SCREEN_HELPER=1 turns a
# missing binary into an error.
#
# Signing: with the build's identity (EXPANDED_CODE_SIGN_IDENTITY; ad hoc when empty, hardened
# runtime and screen-sharing-helper.entitlements with a real one). Release signing re-signs it with Developer ID
# (sign-cmux-bundle.sh), after `--stamp <app>` renames it for the app's final bundle id and name
# (nightly and RC rename the app after the build).
#
#   bundle-screen-sharing-helper.sh             the Xcode phase (Xcode's variables)
#   bundle-screen-sharing-helper.sh --stamp APP re-stamps APP's helper from APP's Info.plist
#   bundle-screen-sharing-helper.sh --app APP   bundles into the built APP, named from its
#                                               Info.plist: reload.sh's fallback when the Xcode
#                                               phase did not run (writes no stamp)
set -euo pipefail

script_path="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
repo_root="${SRCROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
EXECUTABLE=cmux-screen-sharing
SUFFIX=" Helper"
# The name before 2026-11-22; still found (and replaced) in an app built before the rename.
LEGACY_SUFFIX=" Screen Sharing"

# PlistBuddy on a Mac; plistlib elsewhere (the Linux release signer stamps before it signs). Empty for a plist that
# is not there: PlistBuddy's Print then writes "File Doesn't Exist, Will Create: PATH" to stdout, which became the
# helper's name and an mv to that path failed the build (a launch-ready A/B's head build, 2026-11-17).
# CMUX_PLISTBUDDY: another PlistBuddy (tests).
PLISTBUDDY="${CMUX_PLISTBUDDY:-/usr/libexec/PlistBuddy}"
plist_get() {
  [[ -f "$1" ]] || return 0
  if [[ -x "$PLISTBUDDY" ]]; then
    "$PLISTBUDDY" -c "Print :$2" "$1" 2>/dev/null || true
  else
    python3 -I -c 'import plistlib, sys; v = plistlib.load(open(sys.argv[1], "rb")).get(sys.argv[2]); print("" if v is None else v)' \
      "$1" "$2" 2>/dev/null || true
  fi
}

# The helper's icon file in its Resources (CFBundleIconFile), Computer Use's or the app's own: without one macOS draws
# the generic blank app icon for the helper in the Computer Use onboarding's drag row and in System Settings'
# Privacy & Security lists (Austin: "We need to show the icon instead of the blank white icon").
HELPER_ICON=AppIcon

# Computer Use's tile as an icns, the one the setup's drag row and the agent permission card draw (CmuxNextDesign's
# ComputerUseAppIcon; generate-computer-use-icon.sh writes it from webviews' computerUseTile.png). CMUX_NEXT_COMPUTER_USE_ICON: another file (tests; empty: none).
COMPUTER_USE_ICON="${CMUX_NEXT_COMPUTER_USE_ICON-$repo_root/Packages/macOS/CmuxNext/Sources/CmuxNextDesign/Resources/ComputerUseIcon.icns}"

# Copies the helper's icon in: <app> <helper bundle> [icon name...]. Computer Use's icon when it is there; else
# each name (the build's ASSETCATALOG_COMPILER_APPICON_NAME first: in the Xcode phase the processed Info.plist may
# not be written yet), then the app's CFBundleIconFile, names Resources/<name>.icns; the first that is there is
# copied. Prints $HELPER_ICON when it copied one, nothing when there is none (the helper keeps the generic icon).
# Single-process cache evaluation: replaces 11x sha256_file (shasum+awk),
# 2x outer sha256_stdin, and find/sort/tr forks (~30+ execve per warm build)
# with one python3 -I call.
screen_helper_cache_eval() {
  python3 -I - "$@" <<'PY'
import hashlib
import os
import sys

CHUNK = 65536


def sha256_file(path: str) -> str:
    if not path or not os.path.isfile(path):
        return "missing"
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            buf = f.read(CHUNK)
            if not buf:
                break
            h.update(buf)
    return h.hexdigest()


def output_sig(bundle: str, executable: str, helper_icon: str) -> str:
    h = hashlib.sha256()
    h.update(
        (
            f"bin={sha256_file(os.path.join(bundle, 'Contents', 'MacOS', executable))}\n"
            f"plist={sha256_file(os.path.join(bundle, 'Contents', 'Info.plist'))}\n"
            f"pkginfo={sha256_file(os.path.join(bundle, 'Contents', 'PkgInfo'))}\n"
            f"icon={sha256_file(os.path.join(bundle, 'Contents', 'Resources', helper_icon + '.icns'))}\n"
            f"sig={sha256_file(os.path.join(bundle, 'Contents', '_CodeSignature', 'CodeResources'))}\n"
        ).encode("utf-8", "surrogateescape")
    )
    res_dir = os.path.join(bundle, "Contents", "Resources")
    if os.path.isdir(res_dir):
        h.update(b"lproj:\n")
        found = []
        if os.path.exists(os.path.join(res_dir, "InfoPlist.strings")):
            found.append("./InfoPlist.strings")
        with os.scandir(res_dir) as it:
            for entry in it:
                if entry.is_dir(follow_symlinks=False):
                    cand = os.path.join(entry.path, "InfoPlist.strings")
                    if os.path.exists(cand):
                        found.append(f"./{entry.name}/InfoPlist.strings")
        for item in sorted(found):
            h.update(f"{item}\n".encode("utf-8", "surrogateescape"))
    else:
        h.update(b"lproj=absent\n")
    return h.hexdigest()


mode = sys.argv[1]
if mode == "check":
    (
        key_file,
        dest,
        script_path,
        codesign_retry,
        src_bin,
        helper_id,
        bundle_name,
        version,
        minimum,
        icon_src,
        usage_catalog,
        identity,
        timestamp,
        ent_path,
        codesign_tool,
        executable,
        helper_icon,
    ) = sys.argv[2:19]
    icon_sha = sha256_file(icon_src) if icon_src else "none"
    ent_sha = sha256_file(ent_path) if identity != "-" else "none"
    ih = hashlib.sha256()
    ih.update(
        (
            f"v=1\n"
            f"dest={dest}\n"
            f"script={sha256_file(script_path)}\n"
            f"codesign_retry={sha256_file(codesign_retry)}\n"
            f"src={sha256_file(src_bin)}\n"
            f"helper_id={helper_id}\n"
            f"bundle_name={bundle_name}\n"
            f"version={version}\n"
            f"minimum={minimum}\n"
            f"icon_src={icon_src}\n"
            f"icon_sha={icon_sha}\n"
            f"usage_catalog={sha256_file(usage_catalog)}\n"
            f"identity={identity}\n"
            f"timestamp={timestamp}\n"
            f"entitlements={ent_sha}\n"
            f"codesign_tool={codesign_tool}\n"
        ).encode("utf-8", "surrogateescape")
    )
    in_key = ih.hexdigest()
    ready = (
        os.path.isfile(key_file)
        and os.access(os.path.join(dest, "Contents", "MacOS", executable), os.X_OK)
        and os.path.isfile(os.path.join(dest, "Contents", "Info.plist"))
        and os.path.isfile(os.path.join(dest, "Contents", "PkgInfo"))
    )
    if ready:
        try:
            cached = open(key_file, "r", encoding="utf-8", errors="replace").read().strip()
        except OSError:
            cached = ""
        if cached.startswith(in_key + " ") and cached == f"{in_key} {output_sig(dest, executable, helper_icon)}":
            print("MATCH")
            raise SystemExit(0)
    print(f"MISS {in_key}")
elif mode == "write":
    key_file, in_key, dest, executable, helper_icon = sys.argv[2:7]
    parent = os.path.dirname(key_file)
    if parent:
        os.makedirs(parent, exist_ok=True)
    tmp_path = f"{key_file}.tmp.{os.getpid()}"
    with open(tmp_path, "w", encoding="utf-8") as f:
        f.write(f"{in_key} {output_sig(dest, executable, helper_icon)}\n")
    os.replace(tmp_path, key_file)
else:
    raise SystemExit(f"unknown mode: {mode}")
PY
}

resolve_icon_src() {
  local app="$1" name
  shift
  if [[ -n "$COMPUTER_USE_ICON" && -f "$COMPUTER_USE_ICON" ]]; then
    printf '%s\n' "$COMPUTER_USE_ICON"
    return 0
  fi
  for name in ${@+"$@"} "$(plist_get "$app/Contents/Info.plist" CFBundleIconFile)"; do
    name="${name%.icns}"
    [[ -n "$name" && "$name" != */* && -f "$app/Contents/Resources/$name.icns" ]] || continue
    printf '%s\n' "$app/Contents/Resources/$name.icns"
    return 0
  done
  return 0
}

copy_icon() {
  local app="$1" helper="$2" src=""
  shift 2
  rm -f "$helper/Contents/Resources/$HELPER_ICON.icns"
  src="$(resolve_icon_src "$app" ${@+"$@"})"
  if [[ -z "$src" ]]; then
    echo "warning: Screen Sharing helper: $app has no icon .icns in Contents/Resources; the helper shows the generic app icon" >&2
    return 0
  fi
  mkdir -p "$helper/Contents/Resources"
  cp -c "$src" "$helper/Contents/Resources/$HELPER_ICON.icns" 2>/dev/null || cp "$src" "$helper/Contents/Resources/$HELPER_ICON.icns"
  echo "$HELPER_ICON"
}

# The helper's usage strings (plans/cmux-next/browser-permissions-shared-helper.md §7.2): the helper, not cmux, runs
# CoreLocation for web pages the person allowed, so macOS's Location Services prompt shows this text under the
# helper's name. English here (the Info.plist; a --stamp on the Linux release signer needs no catalog), every other
# language from the catalog, whose English scripts/cmux-next/tests/bundle-screen-sharing-helper.test.sh holds to this one.
LOCATION_USAGE="Web pages you allow in cmux can use your location."
USAGE_CATALOG="${CMUX_NEXT_SCREEN_HELPER_USAGE_CATALOG:-$repo_root/Resources/ScreenSharingHelper/InfoPlist.xcstrings}"

# Writes <helper>/Contents/Resources/<lang>.lproj/InfoPlist.strings for each language of the catalog but English.
write_usage_strings() {
  [[ -f "$USAGE_CATALOG" ]] || { echo "error: Screen Sharing helper: no usage string catalog at $USAGE_CATALOG" >&2; exit 1; }
  python3 -I -c '
import json, os, plistlib, sys
strings = json.load(open(sys.argv[1], encoding="utf-8"))["strings"]
languages = {}
for key, entry in strings.items():
    for language, localization in entry.get("localizations", {}).items():
        if language != "en":
            languages.setdefault(language, {})[key] = localization["stringUnit"]["value"]
for language, values in sorted(languages.items()):
    folder = os.path.join(sys.argv[2], language + ".lproj")
    os.makedirs(folder, exist_ok=True)
    with open(os.path.join(folder, "InfoPlist.strings"), "wb") as handle:
        plistlib.dump(values, handle)
' "$USAGE_CATALOG" "$1/Contents/Resources"
}

# The helper's Info.plist: <path> <bundle id> <name> <version> <minimum macOS> [icon file].
write_plist() {
  local path="$1" id="$2" name="$3" version="$4" minimum="$5" icon="${6:-}" icon_key=""
  [[ -z "$icon" ]] || icon_key="<key>CFBundleIconFile</key><string>$icon</string>"
  cat > "$path" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>$EXECUTABLE</string>
  <key>CFBundleIdentifier</key><string>$id</string>
  $icon_key
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>$name</string>
  <key>CFBundleDisplayName</key><string>$name</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$version</string>
  <key>LSMinimumSystemVersion</key><string>$minimum</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSLocationUsageDescription</key><string>$LOCATION_USAGE</string>
  <key>NSLocationWhenInUseUsageDescription</key><string>$LOCATION_USAGE</string>
</dict>
</plist>
PLIST
}

# Refuses a bundle id or app name that is not one: a value read from a tool's output can carry the tool's own
# message (the PlistBuddy line above), and the helper's path is built from the name. <id> <name>.
check_identity() {
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*[A-Za-z0-9]$ ]] \
    || { echo "error: Screen Sharing helper: bundle id '$1' is not a plain reverse-DNS name" >&2; exit 1; }
  [[ -n "$2" && "$2" != *[/:[:cntrl:]]* ]] \
    || { echo "error: Screen Sharing helper: app name '$2' is empty or holds a slash, colon or control character" >&2; exit 1; }
}

# Prints every helper bundle in <app>/Contents/Library, one per line: legacy "* Screen Sharing.app" first, then
# "* Helper.app" bundles that carry the helper executable (another app may end in " Helper.app"), so the last one is
# the preferred, new-name one.
helper_bundles() {
  local helper
  for helper in "$1/Contents/Library/"*"$LEGACY_SUFFIX.app"; do
    [[ -d "$helper" ]] && printf '%s\n' "$helper"
  done
  for helper in "$1/Contents/Library/"*"$SUFFIX.app"; do
    [[ -d "$helper" && -e "$helper/Contents/MacOS/$EXECUTABLE" ]] && printf '%s\n' "$helper"
  done
  return 0
}

# The helper's bundle id for app id <id>: one per channel. Every DEV build (com.cmuxterm.app.debug and each
# com.cmuxterm.app.debug.<tag>) shares com.cmuxterm.app.debug.screen-sharing, so System Settings lists one
# "cmux DEV Helper" row and one copy (SignedHelperStaging.swift), not one per tag; any other app is
# <id>.screen-sharing (NIGHTLY's and stable's grants live there: check-screen-share-identity.sh pins them).
helper_id_for() {
  case "$1" in
    com.cmuxterm.app.debug|com.cmuxterm.app.debug.*) echo com.cmuxterm.app.debug.screen-sharing ;;
    *) echo "$1.screen-sharing" ;;
  esac
}

# Removes every helper bundle in <app>/Contents/Library except <keep> (a renamed app's old one, or one named
# before the rename).
remove_other_helpers() {
  local app="$1" keep="${2:-}" helper
  while IFS= read -r helper; do
    [[ -n "$helper" && "$helper" != "$keep" ]] || continue
    rm -rf "$helper"
  done < <(helper_bundles "$app")
}

# --stamp APP: the final app's id and name (after a nightly or RC rename), before Release signing.
if [[ "${1:-}" == "--stamp" ]]; then
  app="${2:?usage: $0 --stamp <app>}"
  found=""
  while IFS= read -r helper; do [[ -n "$helper" ]] && found="$helper"; done < <(helper_bundles "$app")
  if [[ -z "$found" ]]; then
    echo "note: $app carries no Screen Sharing helper"
    exit 0
  fi
  id="$(plist_get "$app/Contents/Info.plist" CFBundleIdentifier)"
  name="$(plist_get "$app/Contents/Info.plist" CFBundleName)"
  [[ -n "$id" && -n "$name" ]] || { echo "error: $app/Contents/Info.plist has no CFBundleIdentifier or CFBundleName" >&2; exit 1; }
  check_identity "$id" "$name"
  version="$(plist_get "$app/Contents/Info.plist" CFBundleVersion)"
  minimum="$(plist_get "$app/Contents/Info.plist" LSMinimumSystemVersion)"
  dest="$app/Contents/Library/$name$SUFFIX.app"
  [[ "$found" == "$dest" ]] || { rm -rf "$dest"; mv "$found" "$dest"; }
  remove_other_helpers "$app" "$dest"
  helper_id="$(helper_id_for "$id")"
  icon="$(copy_icon "$app" "$dest")"
  write_plist "$dest/Contents/Info.plist" "$helper_id" "$name$SUFFIX" "${version:-1}" "${minimum:-14.0}" "$icon"
  echo "stamped the Screen Sharing helper: $(basename "$dest") ($helper_id)"
  exit 0
fi

# The Xcode phase, or --app APP after the build (reload.sh), which writes no stamp.
if [[ "${1:-}" == "--app" ]]; then
  app="${2:?usage: $0 --app <app>}"
  app="${app%/}"
  [[ "$app" == *.app && -d "$app/Contents" ]] || { echo "error: no app bundle at $app" >&2; exit 1; }
  stamp=""
else
  resources="${UNLOCALIZED_RESOURCES_FOLDER_PATH:?}"
  app="${TARGET_BUILD_DIR:?}/${resources%/Contents/Resources}"
  [[ "$app" == *.app ]] || { echo "error: cannot find the app bundle from UNLOCALIZED_RESOURCES_FOLDER_PATH=$resources" >&2; exit 1; }
  stamp="${TARGET_TEMP_DIR:-$TARGET_BUILD_DIR}/bundle-screen-sharing-helper.stamp"
fi
key_file=""
if [[ -n "$stamp" ]]; then
  key_file="${TARGET_TEMP_DIR:-$TARGET_BUILD_DIR}/bundle-screen-sharing-helper.input-key"
fi
on_exit() {
  status=$?
  if (( status == 0 )); then
    if [[ -n "$stamp" ]]; then
      mkdir -p "$(dirname "$stamp")"
      printf 'completed\n' > "$stamp"
    fi
  fi
  exit "$status"
}
trap on_exit EXIT
[[ -z "$stamp" ]] || rm -f "$stamp"

src="${CMUX_NEXT_SCREEN_HELPER_BIN:-}"
if [[ "${CONFIGURATION:-Debug}" == Release* && -z "$src" && "${CMUX_NEXT_REQUIRE_SCREEN_HELPER:-}" != 1 ]]; then
  echo "Screen Sharing helper: not bundled in this ${CONFIGURATION} build (CMUX_NEXT_SCREEN_HELPER_BIN is unset)"
  remove_other_helpers "$app"
  [[ -z "$key_file" ]] || rm -f "$key_file"
  exit 0
fi
if [[ -z "$src" ]]; then
  src="$({ "$repo_root/scripts/cmux-next/build-screen-sharing-helper.sh" --cached-only --print-path; } 2>/dev/null || true)"
fi
if [[ -z "$src" || ! -f "$src" ]]; then
  remove_other_helpers "$app"
  [[ -z "$key_file" ]] || rm -f "$key_file"
  if [[ "${CMUX_NEXT_REQUIRE_SCREEN_HELPER:-}" == 1 ]]; then
    echo "error: no Screen Sharing helper binary for this build; run scripts/cmux-next/build-screen-sharing-helper.sh on CI or the fleet" >&2
    exit 1
  fi
  echo "warning: Screen Sharing helper not bundled (no cached build of this source); screen sharing runs in the app and its permissions are the app's" >&2
  exit 0
fi
/usr/bin/file -b "$src" | grep -q 'Mach-O' || { echo "error: the Screen Sharing helper source is not a Mach-O executable: $src" >&2; exit 1; }
if command -v lipo >/dev/null 2>&1 && [[ -n "${ARCHS:-}" ]]; then
  actual="$(lipo -archs "$src")"
  for expected in $ARCHS; do
    [[ " $actual " == *" $expected "* ]] || { echo "error: the Screen Sharing helper has '$actual', the app needs '$ARCHS'" >&2; exit 1; }
  done
fi

# The Xcode phase takes the id, name and version from the build's own settings, as bundle-server-helper.sh and
# build-cmux-cua.sh do: Xcode may write the processed Info.plist after the script phases, so a rebuild in the same
# DerivedData finds none, or the previous build's (Resources/Info.plist's CFBundleName is $(PRODUCT_NAME)). --app
# reads the built app's Info.plist. Each falls back to the other, then to the bundle's file name.
info="$app/Contents/Info.plist"
if [[ -n "$stamp" ]]; then
  id="${PRODUCT_BUNDLE_IDENTIFIER:-$(plist_get "$info" CFBundleIdentifier)}"
  name="${PRODUCT_NAME:-$(plist_get "$info" CFBundleName)}"
  version="${CURRENT_PROJECT_VERSION:-$(plist_get "$info" CFBundleVersion)}"
else
  id="$(plist_get "$info" CFBundleIdentifier)"; id="${id:-${PRODUCT_BUNDLE_IDENTIFIER:-}}"
  name="$(plist_get "$info" CFBundleName)"; name="${name:-${PRODUCT_NAME:-}}"
  version="$(plist_get "$info" CFBundleVersion)"; version="${version:-${CURRENT_PROJECT_VERSION:-}}"
fi
id="${id:-com.cmuxterm.app.next}"
name="${name:-$(basename "$app" .app)}"
version="${version:-1}"
minimum="${MACOSX_DEPLOYMENT_TARGET:-$(plist_get "$info" LSMinimumSystemVersion)}"; minimum="${minimum:-14.0}"
check_identity "$id" "$name"
dest="$app/Contents/Library/$name$SUFFIX.app"
remove_other_helpers "$app" "$dest"
helper_id="$(helper_id_for "$id")"
identity="${EXPANDED_CODE_SIGN_IDENTITY:-}"
[[ -n "$identity" ]] || identity="-"

input_key=""
if [[ -n "$key_file" ]]; then
  resolved_icon="$(resolve_icon_src "$app" "${ASSETCATALOG_COMPILER_APPICON_NAME:-}")"
  cache_status="$(screen_helper_cache_eval check "$key_file" "$dest" "$script_path" \
    "$repo_root/scripts/codesign-retry.sh" "$src" "$helper_id" "$name$SUFFIX" \
    "$version" "$minimum" "$resolved_icon" "$USAGE_CATALOG" "$identity" \
    "${CMUX_TIMESTAMP:-}" "$repo_root/scripts/cmux-next/screen-sharing-helper.entitlements" \
    "${CMUX_CODESIGN_TOOL:-}" "$EXECUTABLE" "$HELPER_ICON")"
  if [[ "$cache_status" == "MATCH" ]]; then
    echo "Screen Sharing helper $(basename "$dest") ($helper_id, signed by $identity): unchanged"
    exit 0
  fi
  input_key="${cache_status#MISS }"
  rm -f "$key_file"
fi

mkdir -p "$app/Contents/Library"
tmp="$(mktemp -d "$app/Contents/Library/.screen-sharing.XXXXXX")"
trap 'status=$?; rm -rf "$tmp"; (exit "$status"); on_exit' EXIT
staged="$tmp/$name$SUFFIX.app"
mkdir -p "$staged/Contents/MacOS"
cp -c "$src" "$staged/Contents/MacOS/$EXECUTABLE" 2>/dev/null || cp "$src" "$staged/Contents/MacOS/$EXECUTABLE"
chmod 755 "$staged/Contents/MacOS/$EXECUTABLE"
icon="$(copy_icon "$app" "$staged" "${ASSETCATALOG_COMPILER_APPICON_NAME:-}")"
write_plist "$staged/Contents/Info.plist" "$helper_id" "$name$SUFFIX" "$version" "$minimum" "$icon"
write_usage_strings "$staged"
printf 'APPL????' > "$staged/Contents/PkgInfo"

flags=(--force --sign "$identity")
if [[ "$identity" != "-" ]]; then
  # The hardened runtime, with the resource access pages' location needs (an ad hoc signature has no runtime to refuse it).
  flags+=(--options runtime --entitlements "$repo_root/scripts/cmux-next/screen-sharing-helper.entitlements")
  if [[ "${CMUX_TIMESTAMP:-}" == "none" ]]; then flags+=(--timestamp=none); else flags+=(--timestamp); fi
fi
"$repo_root/scripts/codesign-retry.sh" "${flags[@]}" "$staged"
rm -rf "$dest"
mv "$staged" "$dest"
if [[ -n "$key_file" ]]; then
  screen_helper_cache_eval write "$key_file" "$input_key" "$dest" "$EXECUTABLE" "$HELPER_ICON"
fi
echo "bundled the Screen Sharing helper $(basename "$dest") ($helper_id, signed by $identity) from $src"
