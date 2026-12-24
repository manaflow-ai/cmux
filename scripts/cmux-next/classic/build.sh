#!/usr/bin/env bash
# Puts cmux Classic inside a built cmux app (plans/cmux-next/classic-side-by-side.md):
#
#   Contents/PlugIns/CmuxClassic.bundle
#
# The app loads it when someone opens a Classic window, so both run in one process under one bundle id. Classic's
# program is compiled from its pinned last release plus embed.patch. Everything else in the bundle (its CLI, web
# pages, themes, helpers) is copied from that release's disk image, whose SHA-256 is pinned below.
#
#   build.sh --app APP [--identity ID]    build and embed into the built APP, signed with ID (default: ad hoc)
#   build.sh --prepare ARCHS              build only, into the cache ("arm64", "x86_64" or "arm64 x86_64")
#   build.sh --sign APP --identity ID     stamp APP's Classic for APP's final bundle id and sign it
#
# Env: CMUX_NEXT_CLASSIC_CACHE  the cache folder (default ~/Library/Caches/cmux-next-build/classic)
#      CMUX_TIMESTAMP=none      no signing time stamp (dev builds, tests)
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TAG=v0.65.2.2
COMMIT=12023d89feb5
BUILD=113
GHOSTTY=cb1ef7091cdef0b581ee2cbd83742b653253523e
BONSPLIT=d67d1b114fd20edba7a19f76cc39e35bde43c2d8
SHA256_ARM64=8773e44616fa4e2f0b22f3e6efb9a262817682027dc67b44dc61a3bb23107825
SHA256_X86_64=839ad9f0fc5450ab271f1ed7580e24a45484add18bb3a1710bbf0c109eb4b26d
SHA256_UNIVERSAL=18e8848e19d4e08ff0aefb30f180fdb3eafb3f32f0b361394351a58e505d397f
TEAM=7WLXT3NR37
REL=Contents/PlugIns/CmuxClassic.bundle
cache="${CMUX_NEXT_CLASSIC_CACHE:-$HOME/Library/Caches/cmux-next-build/classic}"

die() { echo "error: classic/build: $*" >&2; exit 1; }
plist_get() {
  [[ -f "$1" ]] || return 0
  /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null || true
}
matches() { [[ "$(shasum -a 256 "$1" | awk '{print $1}')" == "$2" ]]; }

# What the compiled program depends on: another pin, patch or Xcode is another build.
key() { # ARCHS
  { cat "$here/build.sh" "$here/embed.patch" "$here/worker.c"; echo "$1"; xcodebuild -version; } |
    shasum -a 256 | cut -c1-16
}

disk_image() { # ARCHS: sets dmg to a checked image
  local sha name
  case "$1" in
    arm64) sha=$SHA256_ARM64; name=cmux-macos-arm64.dmg ;;
    x86_64) sha=$SHA256_X86_64; name=cmux-macos-x86_64.dmg ;;
    *) sha=$SHA256_UNIVERSAL; name=cmux-macos.dmg ;;
  esac
  dmg="$cache/$TAG/$name"
  if [[ ! -f "$dmg" ]] || ! matches "$dmg" "$sha"; then
    mkdir -p "$cache/$TAG"
    curl --fail --location --silent --show-error --retry 3 --output "$dmg.$$" \
      "https://github.com/manaflow-ai/cmux/releases/download/$TAG/$name" || { rm -f "$dmg.$$"; die "could not download $name"; }
    matches "$dmg.$$" "$sha" || { rm -f "$dmg.$$"; die "$name is not Classic $TAG's (SHA-256 differs)"; }
    mv -f "$dmg.$$" "$dmg"
  fi
}

checkout() { # DIR URL REV
  git init -q "$1"
  git -C "$1" fetch -q --depth 1 "$2" "$3"
  git -C "$1" checkout -q --detach FETCH_HEAD
}

compile() { # ARCHS OUT: the bundle, unstamped and unsigned
  local archs="$1" out="$2" flag=() a
  work="$(mktemp -d "${TMPDIR:-/tmp}/cmux-classic.XXXXXX")"
  volume="$work/volume"
  trap 'hdiutil detach -quiet "$volume" 2>/dev/null || true; rm -rf "$work"' EXIT
  disk_image "$archs"

  echo "==> cmux Classic: source $COMMIT"
  checkout "$work/src" https://github.com/manaflow-ai/cmux.git "refs/tags/$TAG"
  [[ "$(git -C "$work/src" rev-parse HEAD)" == "$COMMIT"* ]] || die "$TAG is not $COMMIT"
  rm -rf "$work/src/vendor/bonsplit"
  checkout "$work/src/vendor/bonsplit" https://github.com/manaflow-ai/bonsplit.git "$BONSPLIT"
  git -C "$work/src" apply --whitespace=nowarn "$here/embed.patch"
  (cd "$work/src" && GHOSTTY_SHA="$GHOSTTY" ./scripts/download-prebuilt-ghosttykit.sh)

  echo "==> cmux Classic: compiling ($archs)"
  # The caller's xcodebuild settings (tag, product name, web bundle paths) are for the host app.
  if ! (cd "$work/src" && env -i HOME="$HOME" PATH="$PATH" USER="${USER:-}" TMPDIR="${TMPDIR:-/tmp}" \
    ${DEVELOPER_DIR:+DEVELOPER_DIR="$DEVELOPER_DIR"} CMUX_SKIP_ZIG_BUILD=1 \
    xcodebuild -scheme cmux -configuration Release -derivedDataPath "$work/build" \
    -destination 'generic/platform=macOS' -skipPackagePluginValidation -skipMacroValidation \
    ARCHS="$archs" ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO DEBUG_INFORMATION_FORMAT=dwarf \
    build) >"$work/build.log" 2>&1; then
    grep -E 'error:|Undefined symbols|ld: |referenced from' "$work/build.log" | sort -u | head -400 >&2
    tail -40 "$work/build.log" >&2
    die "Classic did not compile"
  fi

  echo "==> cmux Classic: assembling"
  local built="$work/build/Build/Products/Release/cmux.app/Contents" b="$work/CmuxClassic.bundle" release lproj
  mkdir "$volume"
  hdiutil attach -quiet -nobrowse -readonly -noautoopen -mountpoint "$volume" "$dmg" ||
    die "could not open $dmg (an image that is already mounted opens only once: hdiutil info)"
  release="$volume/cmux.app/Contents"
  [[ "$(plist_get "$release/Info.plist" CFBundleVersion)" == "$BUILD" ]] || die "the image does not hold build $BUILD"
  codesign --verify --deep --strict -R="anchor apple generic and certificate leaf[subject.OU] = \"$TEAM\"" \
    "$volume/cmux.app" || die "the image's app is not signed by team $TEAM"
  mkdir -p "$b/Contents/MacOS" "$b/Contents/Frameworks"
  ditto "$release/Resources" "$b/Contents/Resources"
  # The Computer Use helper app stays out, so its icon does too.
  rm -f "$b/Contents/Resources/ComputerUseHelperIcon.icns" "$b/Contents/Resources/cmux.sdef"
  # Classic's ghostty helper links GNU libintl; the host ships the same tool without it.
  cat >"$b/Contents/Resources/bin/ghostty" <<'SH'
#!/bin/sh
exec "$(dirname "$0")/../../../../../Resources/bin/ghostty" "$@"
SH
  chmod 755 "$b/Contents/Resources/bin/ghostty"
  cp "$release/Frameworks/libcmux_command_palette_nucleo_ffi.dylib" "$b/Contents/Frameworks/"
  cp "$release/Info.plist" "$b/Contents/Info.plist"
  for lproj in "$built/Resources/"*.lproj; do
    cp "$lproj/"* "$b/Contents/Resources/$(basename "$lproj")/"
  done
  xcrun strip -x -o "$b/Contents/MacOS/CmuxClassic" "$built/MacOS/cmux"
  # Both libghosttys name a class IOSurfaceLayer; with the system's function the second one's terminals stay blank.
  ! xcrun nm -u "$b/Contents/MacOS/CmuxClassic" | grep '_objc_allocateClassPair$' >/dev/null ||
    die "Classic makes its classes under cmux's names (classicAllocateClassPair is not linked)"
  for a in $archs; do flag+=(-arch "$a"); done
  xcrun --sdk macosx clang -O2 -Wall -Wextra -Werror -mmacosx-version-min=14.0 "${flag[@]}" \
    -sectcreate __TEXT __info_plist "$b/Contents/Info.plist" "$here/worker.c" -o "$b/Contents/MacOS/cmux-classic-worker"
  mkdir -p "$(dirname "$out")"
  rm -rf "$out"
  mv "$b" "$out"
  hdiutil detach -quiet "$volume" || true
  rm -rf "$work"
  trap - EXIT
}

prepare() { # ARCHS: sets bundle to the cached build
  local id
  id="$(key "$1")"
  bundle="$cache/built/$id/CmuxClassic.bundle"
  if [[ -x "$bundle/Contents/MacOS/cmux-classic-worker" ]]; then
    echo "==> cmux Classic: reusing $id"
  else
    compile "$1" "$bundle"
  fi
}

# Classic's Info.plist becomes a plug-in's of this host: <bundle> <host app>.
stamp() {
  python3 -I - "$1/Contents/Info.plist" "$(plist_get "$2/Contents/Info.plist" CFBundleIdentifier)" <<'PY'
import plistlib, sys
path, host_id = sys.argv[1:]
with open(path, "rb") as handle:
    info = plistlib.load(handle)
info.update({
    "CFBundlePackageType": "BNDL",
    "CFBundleExecutable": "CmuxClassic",
    "NSPrincipalClass": "CmuxClassicEntry",
    # Classic's CLI names its app by the bundle around it: the host's id, like Classic's own code reads.
    "CFBundleIdentifier": host_id,
})
# What only an app declares; the host answers for all of it.
for key in ("SUFeedURL", "SUPublicEDKey", "SUEnableAutomaticChecks", "SUAutomaticallyUpdate", "CFBundleURLTypes",
            "CFBundleDocumentTypes", "NSServices", "NSDockTilePlugIn", "NSSystemExtensionUsageDescription",
            "OSAScriptingDefinition", "NSAppleScriptEnabled", "UTExportedTypeDeclarations", "NSMainNibFile"):
    info.pop(key, None)
with open(path, "wb") as handle:
    plistlib.dump(info, handle)
PY
}

sign() { # BUNDLE IDENTITY, inside out
  local b="$1" identity="$2" common item helper="$here/../../../cmux-helper.entitlements"
  common=(--force --sign "$identity")
  # Ad hoc code has no team, so the hardened runtime's library validation would refuse the frameworks beside it.
  [[ "$identity" == - ]] || common+=(--options runtime)
  if [[ "$identity" == - || "${CMUX_TIMESTAMP:-}" == none ]]; then common+=(--timestamp=none); else common+=(--timestamp); fi
  local codesign=("$here/../../codesign-retry.sh")
  while IFS= read -r -d '' item; do
    [[ "$(/usr/bin/file -b "$item")" == *Mach-O* ]] || continue
    "${codesign[@]}" "${common[@]}" --entitlements "$helper" "$item"
  done < <(find "$b/Contents/Resources" "$b/Contents/Frameworks" -type f -perm -100 -print0)
  "${codesign[@]}" "${common[@]}" --entitlements "$helper" "$b/Contents/MacOS/cmux-classic-worker"
  "${codesign[@]}" "${common[@]}" "$b"
  /usr/bin/codesign --verify --deep --strict "$b"
}

embed() { # APP IDENTITY
  local app="$1" identity="$2" archs lproj name
  archs="$(/usr/bin/lipo -archs "$app/Contents/MacOS/$(plist_get "$app/Contents/Info.plist" CFBundleExecutable)")"
  [[ "$archs" == "x86_64 arm64" ]] && archs="arm64 x86_64"
  prepare "$archs"
  rm -rf "${app:?}/$REL"
  mkdir -p "$app/Contents/PlugIns"
  ditto "$bundle" "$app/$REL"
  # Classic's window text is looked up in the main bundle, where the host keeps no strings of its own.
  for lproj in "$app/$REL/Contents/Resources/"*.lproj; do
    name="$app/Contents/Resources/$(basename "$lproj")"
    [[ ! -e "$name/Localizable.strings" ]] || die "$name already has strings"
    mkdir -p "$name"
    mv "$lproj/Localizable.strings"* "$name/"
    [[ ! -e "$lproj/ConfigPackErrors.strings" ]] || mv "$lproj/ConfigPackErrors.strings" "$name/"
    rm -f "$lproj/InfoPlist.strings"
  done
  stamp "$app/$REL" "$app"
  sign "$app/$REL" "$identity"
  echo "==> cmux Classic $TAG ($archs) in $app, $(du -sh "$app/$REL" | cut -f1)"
}

mode="" app="" identity="-"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --app|--sign|--prepare) mode="${1#--}"; app="${2:?$1 needs a value}"; shift 2 ;;
    --identity) identity="${2:?--identity needs a value}"; shift 2 ;;
    *) die "unknown argument $1" ;;
  esac
done
[[ "$(uname -s)" == Darwin ]] || die "needs a Mac"
case "$mode" in
  prepare) prepare "$app" ;;
  app)
    app="${app%/}"
    [[ -d "$app/Contents" ]] || die "no app at $app"
    embed "$app" "$identity" ;;
  sign)
    app="${app%/}"
    [[ -d "$app/$REL" ]] || { echo "note: $app carries no cmux Classic"; exit 0; }
    stamp "$app/$REL" "$app"
    sign "$app/$REL" "$identity" ;;
  *) die "usage: --app APP [--identity ID] | --prepare ARCHS | --sign APP --identity ID" ;;
esac
