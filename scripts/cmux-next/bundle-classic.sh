#!/usr/bin/env bash
# Puts cmux Classic inside a built cmux NEXT app as its own app, so both can be open at once
# (plans/cmux-next/classic-side-by-side.md):
#
#   Contents/Library/cmux Classic.app
#
# It is Classic's last release byte for byte (the pinned disk image ClassicRelease.swift also names), with a new
# identity: its own bundle id and name, no updater feed, no URL schemes, document types or Services, and no Cloud
# tunnel extension. Classic keys its preferences, sign-in, session, control socket and lifecycle files by bundle
# id, so the id alone keeps the two apps apart. NEXT keeps com.cmuxterm.app.
#
# The id is not free to choose. Classic (v0.65.2.2) gives an id it does not know the stable socket and lets it
# update itself from the public feed. An id under com.cmuxterm.app.staging. or com.cmuxterm.app.debug. gets a
# socket named after its suffix and never asks the feed; its backend stays production (only DEBUG builds differ).
#
#   bundle-classic.sh --app APP [--identity ID]   embed into the built APP, signed with ID (default: ad hoc)
#   bundle-classic.sh --sign APP --identity ID    re-stamp APP's embedded Classic for APP's final bundle id and sign it
#   bundle-classic.sh --id-for HOST_ID            the Classic id a host app of HOST_ID embeds
#
# Env: CMUX_NEXT_CLASSIC_DMG   a disk image already on disk (its SHA-256 is checked all the same)
#      CMUX_NEXT_CLASSIC_CACHE the download folder (default ~/Library/Caches/cmux-next-build/classic)
#      CMUX_TIMESTAMP=none     no signing time stamp (dev builds, tests)
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TAG=v0.65.2.2
BUILD=113
SHA256_ARM64=8773e44616fa4e2f0b22f3e6efb9a262817682027dc67b44dc61a3bb23107825
SHA256_X86_64=839ad9f0fc5450ab271f1ed7580e24a45484add18bb3a1710bbf0c109eb4b26d
SHA256_UNIVERSAL=18e8848e19d4e08ff0aefb30f180fdb3eafb3f32f0b361394351a58e505d397f
NAME="cmux Classic"
REL="Contents/Library/$NAME.app"
TEAM=7WLXT3NR37

die() { echo "error: bundle-classic: $*" >&2; exit 1; }
plist_get() { /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null || true; }

classic_id_for() {
  local host="$1" channel
  case "$host" in
    com.cmuxterm.app) echo com.cmuxterm.app.staging.classic ;;
    # A DEV build's Classic is that tag's own, so it never opens stable's Classic data.
    com.cmuxterm.app.debug.?*) echo "$host.classic" ;;
    com.cmuxterm.app.?*)
      channel="$(printf '%s' "${host#com.cmuxterm.app.}" | tr -c 'A-Za-z0-9' '-')"
      echo "com.cmuxterm.app.staging.classic-$channel" ;;
    *) die "no Classic id for the bundle id '$host'" ;;
  esac
}

disk_image() { # ARCHS: sets dmg to a checked image
  local arch="$1" sha name cache
  case "$arch" in
    arm64) sha=$SHA256_ARM64; name=cmux-macos-arm64.dmg ;;
    x86_64) sha=$SHA256_X86_64; name=cmux-macos-x86_64.dmg ;;
    "x86_64 arm64"|"arm64 x86_64") sha=$SHA256_UNIVERSAL; name=cmux-macos.dmg ;;
    *) die "no Classic release for the architectures '$arch'" ;;
  esac
  dmg="${CMUX_NEXT_CLASSIC_DMG:-}"
  if [[ -z "$dmg" ]]; then
    cache="${CMUX_NEXT_CLASSIC_CACHE:-$HOME/Library/Caches/cmux-next-build/classic}/$TAG"
    dmg="$cache/$name"
    if [[ ! -f "$dmg" ]] || ! matches "$dmg" "$sha"; then
      mkdir -p "$cache"
      curl --fail --location --silent --show-error --retry 3 --output "$dmg.$$" \
        "https://github.com/manaflow-ai/cmux/releases/download/$TAG/$name" || { rm -f "$dmg.$$"; die "could not download $name"; }
      mv -f "$dmg.$$" "$dmg"
    fi
  fi
  matches "$dmg" "$sha" || die "$dmg is not Classic $TAG's $name (SHA-256 differs)"
}
matches() { [[ "$(shasum -a 256 "$1" | awk '{print $1}')" == "$2" ]]; }

# The identity: <classic app> <host app>.
stamp() {
  local app="$1" host_id host_name
  host_id="$(plist_get "$2/Contents/Info.plist" CFBundleIdentifier)"
  host_name="$(plist_get "$2/Contents/Info.plist" CFBundleName)"
  python3 -I - "$app/Contents/Info.plist" "$(classic_id_for "$host_id")" "$NAME" "$host_id" "$host_name" <<'PY'
import plistlib, sys
path, bundle_id, name, host_id, host_name = sys.argv[1:]
with open(path, "rb") as handle:
    info = plistlib.load(handle)
# "cmux DEV my-tag" embeds "cmux Classic my-tag": two dev builds' Classics are told apart in the Dock.
if host_id.startswith("com.cmuxterm.app.debug.") and host_name.startswith("cmux DEV "):
    name = f"{name} {host_name[len('cmux DEV '):]}"
info.update({
    "CFBundleIdentifier": bundle_id,
    "CFBundleName": name,
    "CFBundleDisplayName": name,
    "CMUXClassicHostBundleIdentifier": host_id,
    # NEXT is what updates; Classic is frozen. The id already stops Classic's own checks; without a feed there is
    # nothing to ask either.
    "SUEnableAutomaticChecks": False,
    "SUAutomaticallyUpdate": False,
})
# NEXT answers these for the Mac. Declared twice, Finder and links would pick one of the two apps at random.
for key in ("SUFeedURL", "SUPublicEDKey", "CFBundleURLTypes", "CFBundleDocumentTypes", "NSServices",
            "NSDockTilePlugIn", "NSSystemExtensionUsageDescription",
            # The asset catalog's icon; without it the .icns is the app's.
            "CFBundleIconName"):
    info.pop(key, None)
with open(path, "wb") as handle:
    plistlib.dump(info, handle)
PY
  # The tunnel extension's id must start with the app's, and its entitlement needs a profile for this id.
  # The dock tile plugin only redraws a custom icon of the app Classic was.
  rm -rf "$app/Contents/Library/SystemExtensions" "$app/Contents/PlugIns/CmuxDockTilePlugin.plugin" \
    "$app/Contents/embedded.provisionprofile"
  # The icon Finder and the Dock show, banded CLASSIC: the two apps' own icons are nearly the same. Classic draws its
  # Dock icon again at launch from its asset catalog by these two names; a file of that name in Resources wins.
  cp "$here/classic-side-by-side.icns" "$app/Contents/Resources/AppIcon.icns"
  local name
  for name in AppIconLight AppIconDark; do
    /usr/bin/sips -s format png "$here/classic-side-by-side.icns" --out "$app/Contents/Resources/$name.png" >/dev/null
  done
  rmdir "$app/Contents/PlugIns" 2>/dev/null || true
}

# Inside out: <classic app> <identity>.
sign() {
  local app="$1" identity="$2" common item entitlements="$here/classic-side-by-side.entitlements"
  common=(--force --sign "$identity")
  # Ad hoc code has no team, so the hardened runtime's library validation would refuse Classic's own frameworks.
  [[ "$identity" == - ]] || common+=(--options runtime)
  if [[ "$identity" == - || "${CMUX_TIMESTAMP:-}" == none ]]; then common+=(--timestamp=none); else common+=(--timestamp); fi
  local codesign=("$here/../codesign-retry.sh")
  for item in "$app/Contents/Resources/bin/"*; do
    [[ -f "$item" && ! -L "$item" && "$(/usr/bin/file -b "$item")" == *Mach-O* ]] || continue
    "${codesign[@]}" "${common[@]}" --entitlements "$here/../../cmux-helper.entitlements" "$item"
  done
  while IFS= read -r -d '' item; do
    "${codesign[@]}" "${common[@]}" --entitlements "$here/../../cmux-helper.entitlements" "$item"
  done < <(macho_payloads "$app")
  for item in "$app/Contents/Library/"*.app; do
    # Computer Use keeps its own id: its Screen Recording and Accessibility grants belong to it.
    [[ -d "$item" ]] && "${codesign[@]}" "${common[@]}" --deep --preserve-metadata=entitlements "$item"
  done
  for item in "$app/Contents/Frameworks/"*; do
    [[ -e "$item" ]] && "${codesign[@]}" "${common[@]}" --deep "$item"
  done
  "${codesign[@]}" "${common[@]}" --entitlements "$entitlements" "$app"
  /usr/bin/codesign --verify --deep --strict "$app"
}
# Mach-O files under Resources in folders codesign seals as data (the SSH payloads).
macho_payloads() {
  find "$1/Contents/Resources" -mindepth 2 -type f -perm -100 -not -path "$1/Contents/Resources/bin/cmux" -print0 |
    while IFS= read -r -d '' file; do
      [[ "$(dirname "$file")" == "$1/Contents/Resources/bin" ]] && continue
      [[ "$(/usr/bin/file -b "$file")" == *Mach-O* ]] && printf '%s\0' "$file"
    done
  return 0
}

embed() {
  local app="$1" identity="$2" arch volume work source
  [[ "$(uname -s)" == Darwin ]] || die "embedding needs a Mac (hdiutil, codesign)"
  arch="$(/usr/bin/lipo -archs "$app/Contents/MacOS/$(plist_get "$app/Contents/Info.plist" CFBundleExecutable)")"
  disk_image "$arch"
  work="$(mktemp -d "${TMPDIR:-/tmp}/bundle-classic.XXXXXX")"
  volume="$work/volume"
  mkdir "$volume"
  # shellcheck disable=SC2064
  trap "hdiutil detach -quiet '$volume' 2>/dev/null || true; rm -rf '$work'" EXIT
  hdiutil attach -quiet -nobrowse -readonly -noautoopen -mountpoint "$volume" "$dmg" ||
    die "could not open $dmg (an image that is already mounted opens only once: hdiutil info)"
  source="$volume/cmux.app"
  [[ "$(plist_get "$source/Contents/Info.plist" CFBundleVersion)" == "$BUILD" ]] || die "the image does not hold build $BUILD"
  /usr/bin/codesign --verify --deep --strict -R="anchor apple generic and certificate leaf[subject.OU] = \"$TEAM\"" "$source" ||
    die "the image's app is not signed by team $TEAM"
  mkdir -p "$app/Contents/Library"
  ditto "$source" "$work/$NAME.app"
  stamp "$work/$NAME.app" "$app"
  sign "$work/$NAME.app" "$identity"
  rm -rf "${app:?}/$REL"
  mv "$work/$NAME.app" "$app/$REL"
  echo "==> cmux Classic $TAG ($arch) in $app as $(plist_get "$app/$REL/Contents/Info.plist" CFBundleIdentifier)"
}

mode="" app="" identity="-"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --app|--sign) mode="${1#--}"; app="${2:?$1 needs an app}"; shift 2 ;;
    --identity) identity="${2:?--identity needs a value}"; shift 2 ;;
    --id-for) classic_id_for "${2:?--id-for needs a bundle id}"; exit 0 ;;
    *) die "unknown argument $1" ;;
  esac
done
[[ -n "$mode" ]] || die "usage: --app APP [--identity ID] | --sign APP --identity ID | --id-for HOST_ID"
app="${app%/}"
[[ -d "$app/Contents" ]] || die "no app at $app"
if [[ "$mode" == app ]]; then
  embed "$app" "$identity"
else
  [[ -d "$app/$REL" ]] || { echo "note: $app carries no cmux Classic"; exit 0; }
  stamp "$app/$REL" "$app"
  sign "$app/$REL" "$identity"
fi
