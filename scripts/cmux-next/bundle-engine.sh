#!/usr/bin/env bash
# Xcode "Bundle engine" phase for cmux-next: copies the cmux engine bundle (the
# agent pane's sidecar) into Contents/Resources/engine/. The bundle is what
# engine/scripts/build-bundle.sh writes on a fleet Mac or a Linux node VM:
#
#   <dir>/node              the pinned Node binary (Mach-O)
#   <dir>/server/bin.mjs    the bundled server and its native node_modules
#   <dir>/web/index.html    the built web client the agent pane loads
#
# Source: CMUX_NEXT_ENGINE_BUNDLE_DIR, else the commit-addressed cache
# <cache>/<commit>/<archs> (cache root CMUX_NEXT_ENGINE_CACHE, default
# ~/Library/Caches/cmux-build/engine) that CI and fleet builds fill. This phase
# never builds the engine.
#
# A Debug build without a bundle is still a valid build: the agent pane says
# the engine is not in this build. A Release build, or any build with
# CMUX_NEXT_REQUIRE_ENGINE=1, fails without one. The sign step signs every
# Mach-O under Resources/engine with cmux-helper.entitlements
# (scripts/sign-cmux-bundle-helpers.sh, scripts/ci/release-signer/sign-app.sh).
set -euo pipefail

repo_root="${SRCROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
dest="${TARGET_BUILD_DIR:?}/${UNLOCALIZED_RESOURCES_FOLDER_PATH:?}/engine"
stamp="${TARGET_TEMP_DIR:-$TARGET_BUILD_DIR}/bundle-engine.stamp"
on_exit() {
  status=$?
  if (( status == 0 )); then
    mkdir -p "$(dirname "$stamp")"
    printf 'completed\n' > "$stamp"
  fi
  exit "$status"
}
trap on_exit EXIT
rm -f "$stamp"
rm -rf "$dest"

release=0
[[ "${CONFIGURATION:-Debug}" == Release* ]] && release=1
required=0
[[ "$release" == 1 || "${CMUX_NEXT_REQUIRE_ENGINE:-}" == 1 ]] && required=1

missing() {
  if [[ "$required" == 1 ]]; then
    echo "error: $1; build it with engine/scripts/build-bundle.sh on the fleet and set CMUX_NEXT_ENGINE_BUNDLE_DIR" >&2
    exit 1
  fi
  echo "warning: the cmux engine is not bundled ($1); the agent pane will say the engine is not in this build" >&2
  exit 0
}

src="${CMUX_NEXT_ENGINE_BUNDLE_DIR:-}"
commit=""
if [[ -z "$src" ]]; then
  commit="$(git -C "$repo_root" rev-parse HEAD 2>/dev/null || true)"
  archs="${ARCHS:-$(uname -m)}"
  cache_root="${CMUX_NEXT_ENGINE_CACHE:-$HOME/Library/Caches/cmux-build/engine}"
  [[ -n "$commit" ]] && src="$cache_root/$commit/${archs// /-}"
fi
[[ -n "$src" && -d "$src" ]] || missing "no engine bundle at '${src:-<unset>}'"
for part in node server/bin.mjs web/index.html; do
  [[ -e "$src/$part" ]] || missing "the engine bundle at $src has no $part"
done

/usr/bin/file -b "$src/node" | grep -q 'Mach-O' || missing "$src/node is not a Mach-O executable"
if command -v lipo >/dev/null 2>&1 && [[ -n "${ARCHS:-}" ]]; then
  actual="$(lipo -archs "$src/node" 2>/dev/null || true)"
  for expected in $ARCHS; do
    if [[ " $actual " != *" $expected "* ]]; then
      if [[ "$release" == 1 ]]; then
        echo "error: the engine's node has '$actual', the app needs '$ARCHS'" >&2
        exit 1
      fi
      echo "warning: the engine's node has '$actual', the app builds '$ARCHS'; it runs only on matching Macs" >&2
    fi
  done
fi

mkdir -p "$dest"
# -R keeps the tree, -P keeps symlinks inside node_modules as links.
cp -RP "$src/." "$dest/"
chmod 755 "$dest/node"
{
  if [[ -f "$src/engine.version" ]]; then
    cat "$src/engine.version"
  else
    printf 'source=%s\n' "$src"
    [[ -n "$commit" ]] && printf 'commit=%s\n' "$commit"
  fi
} > "$dest/engine.version"
echo "bundled the cmux engine from $src"
