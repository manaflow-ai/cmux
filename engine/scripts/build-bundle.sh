#!/usr/bin/env bash
# Copyright 2026 Manaflow, Inc.
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Builds the cmux engine bundle (PLAN.md "Engine bundle"):
#
#   <out>/node                pinned Node binary for the target
#   <out>/node.LICENSE
#   <out>/server/bin.mjs      bundled server (+ claude-history-worker.mjs and chunks)
#   <out>/server/node_modules runtime externals (native addons) for the target, hoisted
#   <out>/server/client/      built web client; the server serves it
#   <out>/web -> server/client
#   <out>/BUNDLE.json         target, Node version, engine version, source commit
#
# Usage:
#   engine/scripts/build-bundle.sh [--target darwin-arm64|darwin-x64|linux-x64|linux-arm64]
#                                  [--skip-build] [--update-lockfile] <out>
#
# Never run this on a developer laptop: it installs and builds the whole workspace. Run it on a
# Freestyle node VM (scripts/freestyle-run.sh --snapshot node) or a fleet Mac (cmux-ci run).
#
# The JavaScript build is the same for every target, so one host can build several bundles
# (--skip-build after the first). Native addons differ per target:
#   - darwin targets use prebuilt addons, so any host can stage them;
#   - linux targets compile node-pty, so the host must be Linux with the target's CPU.
#
# Launch (lane D): <out>/node <out>/server/bin.mjs --bootstrap-fd 3   (see engine/UPSTREAM.md)
set -euo pipefail

NODE_VERSION="22.23.5"
# sha256 of node-v$NODE_VERSION-<target>.tar.gz from https://nodejs.org/dist/v$NODE_VERSION/SHASUMS256.txt
node_sha256() {
  case "$1" in
    darwin-arm64) echo "e7131995759b61a0170b646010d2ad35a5d37b4cb0d471f3e8317eac6f742f3d" ;;
    darwin-x64) echo "c53383238206b9ae4db23c5d8a63645e2e753bec8ab51a49cc81939aa64e9422" ;;
    linux-arm64) echo "8bd3dc69eee8f3f226315a80d7d1d4faccf217a4c8fae500168ac2e38f3bdba3" ;;
    linux-x64) echo "c54118104acc524633b5abe106bbf44a53126ec8b4e5fa105cb92b5d7de8a1a1" ;;
    *) return 1 ;;
  esac
}

die() {
  echo "build-bundle: $*" >&2
  exit 1
}

ENGINE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

host_target() {
  local os arch
  case "$(uname -s)" in
    Darwin) os=darwin ;;
    Linux) os=linux ;;
    *) die "unsupported build host $(uname -s)" ;;
  esac
  case "$(uname -m)" in
    arm64 | aarch64) arch=arm64 ;;
    x86_64 | amd64) arch=x64 ;;
    *) die "unsupported build host CPU $(uname -m)" ;;
  esac
  echo "$os-$arch"
}

TARGET=""
SKIP_BUILD=0
UPDATE_LOCKFILE=0
OUT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --target)
      TARGET="${2:-}"
      shift 2
      ;;
    --target=*)
      TARGET="${1#--target=}"
      shift
      ;;
    --skip-build)
      SKIP_BUILD=1
      shift
      ;;
    --update-lockfile)
      UPDATE_LOCKFILE=1
      shift
      ;;
    -h | --help)
      sed -n '4,27p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    -*) die "unknown option $1" ;;
    *)
      [ -z "$OUT" ] || die "one output directory only"
      OUT="$1"
      shift
      ;;
  esac
done
[ -n "$OUT" ] || die "usage: build-bundle.sh [--target <os-arch>] [--skip-build] <out>"

HOST="$(host_target)"
TARGET="${TARGET:-$HOST}"
node_sha256 "$TARGET" >/dev/null || die "unknown target $TARGET (darwin-arm64, darwin-x64, linux-x64, linux-arm64)"
TARGET_OS="${TARGET%-*}"
TARGET_CPU="${TARGET#*-}"
if [ "$TARGET_OS" = linux ] && [ "$TARGET" != "$HOST" ]; then
  die "$TARGET compiles node-pty from source; build it on a $TARGET host (this host is $HOST)"
fi

CACHE="${CMUX_ENGINE_BUNDLE_CACHE:-$ENGINE_DIR/.bundle-cache}"
mkdir -p "$CACHE" "$OUT"
OUT="$(cd "$OUT" && pwd)"

# Downloads and verifies the pinned Node for one target; prints the extracted directory.
fetch_node() {
  local target="$1" name archive dir expected actual
  name="node-v$NODE_VERSION-$target"
  archive="$CACHE/$name.tar.gz"
  dir="$CACHE/$name"
  expected="$(node_sha256 "$target")"
  if [ ! -x "$dir/bin/node" ]; then
    if [ ! -f "$archive" ]; then
      curl -fsSL --retry 3 -o "$archive.part" "https://nodejs.org/dist/v$NODE_VERSION/$name.tar.gz"
      mv "$archive.part" "$archive"
    fi
    if command -v sha256sum >/dev/null 2>&1; then
      actual="$(sha256sum "$archive" | cut -d' ' -f1)"
    else
      actual="$(shasum -a 256 "$archive" | cut -d' ' -f1)"
    fi
    if [ "$actual" != "$expected" ]; then
      rm -f "$archive"
      die "checksum mismatch for $name.tar.gz: expected $expected, got $actual"
    fi
    rm -rf "$dir"
    tar -xzf "$archive" -C "$CACHE"
  fi
  echo "$dir"
}

# The build runs on the pinned Node of the host, so node-pty's Linux build matches the bundled ABI.
HOST_NODE_DIR="$(fetch_node "$HOST")"
export PATH="$HOST_NODE_DIR/bin:$PATH"
export COREPACK_ENABLE_DOWNLOAD_PROMPT=0
export COREPACK_HOME="$CACHE/corepack"
mkdir -p "$CACHE/bin"
corepack enable --install-directory "$CACHE/bin" pnpm >/dev/null
export PATH="$CACHE/bin:$PATH"
# No browser download, no telemetry from build tools.
export PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1
export DO_NOT_TRACK=1
echo "[build-bundle] host $HOST, target $TARGET, node $(node --version), pnpm $(pnpm --version)"

cd "$ENGINE_DIR"
if [ "$SKIP_BUILD" = 0 ]; then
  if [ "$UPDATE_LOCKFILE" = 1 ]; then
    pnpm install --no-frozen-lockfile
  else
    pnpm install --frozen-lockfile
  fi
  pnpm run build
fi
SERVER_DIST="$ENGINE_DIR/apps/server/dist"
[ -f "$SERVER_DIST/bin.mjs" ] || die "missing $SERVER_DIST/bin.mjs; run without --skip-build"
[ -f "$SERVER_DIST/client/index.html" ] || die "missing $SERVER_DIST/client/index.html; the web build did not run"

# Fresh output: a stale addon of another target must not survive.
rm -rf "$OUT/node" "$OUT/node.LICENSE" "$OUT/server" "$OUT/web" "$OUT/BUNDLE.json"
TARGET_NODE_DIR="$(fetch_node "$TARGET")"
cp "$TARGET_NODE_DIR/bin/node" "$OUT/node"
cp "$TARGET_NODE_DIR/LICENSE" "$OUT/node.LICENSE"
chmod 755 "$OUT/node"

mkdir -p "$OUT/server"
# The bundle and its chunks, without source maps.
(cd "$SERVER_DIST" && tar -cf - --exclude='./client' --exclude='*.map' .) | (cd "$OUT/server" && tar -xf -)
(cd "$SERVER_DIST" && tar -cf - --exclude='*.map' client) | (cd "$OUT/server" && tar -xf -)
ln -s server/client "$OUT/web"

# Runtime externals for the target.
STAGE="$CACHE/stage-$TARGET"
rm -rf "$STAGE"
node "$ENGINE_DIR/scripts/stage-runtime.ts" "$STAGE" "$TARGET_OS" "$TARGET_CPU"
(cd "$STAGE" && pnpm install --prod --no-frozen-lockfile)
for entry in package.json pnpm-workspace.yaml pnpm-lock.yaml patches node_modules/.pnpm \
  node_modules/.modules.yaml node_modules/.pnpm-workspace-state-v1.json node_modules/.bin; do
  rm -rf "${STAGE:?}/$entry"
done
find "$STAGE/node_modules" -type d -name .bin -prune -exec rm -rf {} +
if [ -d "$STAGE/node_modules/node-pty/prebuilds" ]; then
  find "$STAGE/node_modules/node-pty/prebuilds" -mindepth 1 -maxdepth 1 -type d ! -name "$TARGET" \
    -exec rm -rf {} +
fi
# Windows ConPTY helpers never load on macOS or Linux.
rm -rf "$STAGE/node_modules/node-pty/third_party/conpty"
mv "$STAGE/node_modules" "$OUT/server/node_modules"
rm -rf "$STAGE"

ENGINE_VERSION="$(node -p 'require("./apps/server/package.json").version')"
SOURCE_COMMIT="$(git -C "$ENGINE_DIR" rev-parse HEAD 2>/dev/null || echo unknown)"
cat >"$OUT/BUNDLE.json" <<EOF
{
  "target": "$TARGET",
  "node": "$NODE_VERSION",
  "engineVersion": "$ENGINE_VERSION",
  "sourceCommit": "$SOURCE_COMMIT",
  "launch": ["node", "server/bin.mjs", "--bootstrap-fd", "3"]
}
EOF
echo "[build-bundle] wrote $OUT ($(du -sh "$OUT" | cut -f1))"
