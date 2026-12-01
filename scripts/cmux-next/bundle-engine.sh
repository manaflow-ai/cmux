#!/usr/bin/env bash
# Xcode "Bundle engine" phase for cmux-next: copies the cmux engine bundle (the
# agent pane's sidecar) into Contents/Resources/engine/, and the engine the Mac
# copies to Linux x64 SSH hosts into Contents/Resources/engine-remotes/linux-x64.tar.gz.
#
#   engine/node              the pinned Node binary (Mach-O)
#   engine/server/bin.mjs    the bundled server and its native node_modules
#   engine/web/index.html    the built web client the agent pane loads
#   engine-remotes/linux-x64.tar.gz   a Linux bundle, not signed (one data file)
#
# Source: CMUX_NEXT_ENGINE_BUNDLE_DIR (and CMUX_NEXT_ENGINE_REMOTES_DIR with
# linux-x64.tar.gz), else the cache entry of this source that
# scripts/cmux-next/build-engine-bundles.sh wrote on the build host (reload.sh
# and the Linux build pool run it before this phase). This phase never builds the
# engine.
#
# A Debug build without a bundle is still a valid build: the agent pane says
# the engine is not in this build, and SSH remotes say which engine is missing.
# A Release build, or any build with CMUX_NEXT_REQUIRE_ENGINE=1, fails without
# the Mac bundle; CMUX_NEXT_REQUIRE_ENGINE_REMOTES=1 also requires linux-x64.
# The sign step signs every Mach-O under Resources/engine with
# cmux-helper.entitlements (scripts/sign-cmux-bundle-helpers.sh,
# scripts/ci/release-signer/sign-app.sh); engine-remotes is data.
set -euo pipefail

repo_root="${SRCROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
resources="${TARGET_BUILD_DIR:?}/${UNLOCALIZED_RESOURCES_FOLDER_PATH:?}"
dest="$resources/engine"
remotes_dest="$resources/engine-remotes"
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

release=0
[[ "${CONFIGURATION:-Debug}" == Release* ]] && release=1
required=0
[[ "$release" == 1 || "${CMUX_NEXT_REQUIRE_ENGINE:-}" == 1 ]] && required=1

missing() {
  rm -rf "$dest" "$remotes_dest"
  if [[ "$required" == 1 ]]; then
    echo "error: $1; build it with engine/scripts/build-bundle.sh on the fleet and set CMUX_NEXT_ENGINE_BUNDLE_DIR" >&2
    exit 1
  fi
  echo "warning: the cmux engine is not bundled ($1); the agent pane will say the engine is not in this build" >&2
  exit 0
}

src="${CMUX_NEXT_ENGINE_BUNDLE_DIR:-}"
remotes="${CMUX_NEXT_ENGINE_REMOTES_DIR:-}"
commit="$(git -C "$repo_root" rev-parse HEAD 2>/dev/null || true)"
if [[ -z "$src" && -x "$repo_root/scripts/cmux-next/build-engine-bundles.sh" ]]; then
  if entry="$("$repo_root/scripts/cmux-next/build-engine-bundles.sh" --cached-only --print-path 2>/dev/null)"; then
    src="$entry/darwin-arm64"
    remotes="${remotes:-$entry/engine-remotes}"
  fi
fi
[[ -n "$src" && -d "$src" ]] || missing "no engine bundle at '${src:-<unset>}'"
for part in node server/bin.mjs web/index.html; do
  [[ -e "$src/$part" ]] || missing "the engine bundle at $src has no $part"
done

if command -v file >/dev/null 2>&1; then
  file -b "$src/node" | grep -q 'Mach-O' || missing "$src/node is not a Mach-O executable"
fi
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
# Incremental when rsync is there (the phase runs on every build): -a keeps
# symlinks inside node_modules as links, --delete drops files of an older bundle.
if command -v rsync >/dev/null 2>&1; then
  rsync -a --delete --exclude engine.version "$src/" "$dest/"
else
  rm -rf "$dest"; mkdir -p "$dest"
  cp -RP "$src/." "$dest/"
fi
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

# Linux x64 SSH hosts: the archive as it is (its sha256 is the id the remote caches by).
rm -rf "$remotes_dest"
if [[ -n "$remotes" && -s "$remotes/linux-x64.tar.gz" ]]; then
  mkdir -p "$remotes_dest"
  cp "$remotes/linux-x64.tar.gz" "$remotes_dest/linux-x64.tar.gz"
  echo "bundled the linux-x64 remote engine from $remotes"
elif [[ "${CMUX_NEXT_REQUIRE_ENGINE_REMOTES:-}" == 1 ]]; then
  echo "error: no linux-x64 remote engine at '${remotes:-<unset>}'; build it on a Linux x64 host with scripts/cmux-next/build-engine-bundles.sh" >&2
  exit 1
else
  echo "warning: no linux-x64 remote engine ('${remotes:-<unset>}'); SSH remotes on Linux x64 hosts will say the engine is missing" >&2
fi
