#!/usr/bin/env bash
# Makes the cmux-next web bundles current in this checkout before a fleet Swift run
# (scripts/ci/package-test-lane.sh). The bundles are build output since cx-vn5, and the
# package tests read them: without this step every page-bundle suite fails on a mini.
#
# A source-keyed cache under CMUX_CI_CACHE_DIR (default ~/Library/Caches/cmux-ci) keeps one
# build per `web-bundle-key.py --source` key, as cmux-next.yml's Linux web-bundles job does
# with the Actions cache: a hit installs it (build-web-bundles.sh --from), a miss checks
# fail-open Prism CAS + prismd L1 AC (`web_bundles_prism_cache.py`) and otherwise builds into
# the cache (--out-root), stores it in Prism CAS, and installs that. Bundles that are already
# current build nothing.
# The build uses the bun that webviews/package.json pins and node 22.18 or newer; a mini
# without them gets the pinned versions installed into the cache's tools directory.
#
# Test seams: CMUX_WEB_BUNDLES_BUILD (the build script), CMUX_WEB_BUNDLES_KEY (the source key).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD="${CMUX_WEB_BUNDLES_BUILD:-scripts/cmux-next/build-web-bundles.sh}"
CACHE="${CMUX_CI_CACHE_DIR:-$HOME/Library/Caches/cmux-ci}"
PRISM_CACHE_HELPER="$SCRIPT_DIR/web_bundles_prism_cache.py"
# .node-version is the one Node pin (setup-node reads it with node-version-file). A tree from
# before that file builds with the Node web-bundle-key.py keys it on (PRE_NODE_VERSION_FILE_NODE).
if [ -f .node-version ]; then
  NODE_PIN="$(tr -d '[:space:]' < .node-version)"
else
  NODE_PIN="24.22.1"
fi

if "$BUILD" --verify > /dev/null 2>&1; then
  echo "web bundles are current"
  exit 0
fi

# The one shared reader of the pin; it says why when there is none.
bun_pin="$(python3 -I scripts/webviews_bun_version.py webviews/package.json)" || exit 1
tools="$CACHE/tools"
# CMUX_WEB_BUNDLES_NO_INSTALL=1 (nx-remote jobs, which never install a toolchain from
# the internet): a missing pin is an error instead of a curl.
no_install() {
  echo "error: $1 is not on PATH and CMUX_WEB_BUNDLES_NO_INSTALL=1 forbids installing it; install the host's pinned tools (nx-remote install-host)" >&2
  exit 1
}
# The cache's builds come from the pinned bun, so a host with another bun gets the pin
# installed next to the cache. Under NO_INSTALL a newer bun of the same major on PATH
# (scripts/check-webviews-bun-version.sh) builds instead of failing the lane, under a cache
# key that names its bun, so a pinned job never installs bundles another bun built.
key_bun=""
if [ "$(bun --version 2>/dev/null || true)" != "$bun_pin" ]; then
  if [ -x "$tools/bun-$bun_pin/bin/bun" ]; then
    export PATH="$tools/bun-$bun_pin/bin:$PATH"
  elif [ "${CMUX_WEB_BUNDLES_NO_INSTALL:-0}" = 1 ]; then
    scripts/check-webviews-bun-version.sh --quiet || no_install "bun $bun_pin or newer"
    key_bun="-bun$(bun --version)"
    echo "using $(command -v bun) (bun $(bun --version)), newer than the pinned bun $bun_pin"
  else
    echo "installing bun $bun_pin into $tools/bun-$bun_pin"
    mkdir -p "$tools"
    curl -fsSL https://bun.sh/install | BUN_INSTALL="$tools/bun-$bun_pin" bash -s "bun-v$bun_pin" > /dev/null
    export PATH="$tools/bun-$bun_pin/bin:$PATH"
  fi
fi
if ! node -e 'const [a, b] = process.versions.node.split(".").map(Number); process.exit(a > 22 || (a === 22 && b >= 18) ? 0 : 1)' 2>/dev/null; then
  # nodejs.org's own names: darwin or linux, x64 or arm64. A Linux host (a fleet step routed to
  # Linux, a GCP lane VM) got the darwin build, which cannot run there.
  node_os="$(uname -s | tr '[:upper:]' '[:lower:]')"
  node_arch="$(uname -m | sed -e 's/^x86_64$/x64/' -e 's/^aarch64$/arm64/')"
  node_dir="$tools/node-v$NODE_PIN-$node_os-$node_arch"
  if [ ! -x "$node_dir/bin/node" ] && [ "${CMUX_WEB_BUNDLES_NO_INSTALL:-0}" = 1 ]; then
    no_install "node >= 22.18"
  fi
  if [ ! -x "$node_dir/bin/node" ]; then
    echo "installing node $NODE_PIN into $node_dir"
    mkdir -p "$tools"
    curl -fsSL "https://nodejs.org/dist/v$NODE_PIN/$(basename "$node_dir").tar.gz" | tar -xz -C "$tools"
  fi
  export PATH="$node_dir/bin:$PATH"
fi

key="${CMUX_WEB_BUNDLES_KEY:-$(python3 scripts/cmux-next/web-bundle-key.py . --source)}$key_bun"
entry="$CACHE/web-bundles/$key"
if [ ! -d "$entry" ]; then
  cache_parent="$(dirname "$entry")"
  mkdir -p "$cache_parent"
  # Coalesce concurrent cache misses for the same source key on one host via per-key flock so
  # sibling Swift suite slots wait for the first build instead of running duplicate 45s Vite builds.
  # Still builds into a private temp dir and publishes via atomic rename (cx-t3e5).
  find "$cache_parent" -maxdepth 1 -name '*.tmp.*' -type d -mtime +0 -exec rm -rf {} + 2>/dev/null || true
  python3 -I - "$BUILD" "$entry" "$key" "$CACHE" "$PRISM_CACHE_HELPER" <<'PY_LOCK'
import fcntl
import os
import shutil
import subprocess
import sys
import tempfile

build_script, entry, key, cache_dir, prism_helper = sys.argv[1:6]
parent = os.path.dirname(entry)
lock_path = os.path.join(parent, f".lock-{key}")
prism_enabled = (
    os.path.isfile(prism_helper)
    and os.environ.get("CMUX_WEB_BUNDLES_NO_PRISM_CACHE", "").strip().lower() not in ("1", "true", "yes", "on")
    and os.environ.get("CMUX_PRISMD_DISABLE", "").strip() != "1"
    and os.environ.get("CMUX_PRISM_DAEMON", "").strip().lower() not in ("0", "off", "false", "no")
)
with open(lock_path, "a+") as lock_fh:
    fcntl.flock(lock_fh.fileno(), fcntl.LOCK_EX)
    if os.path.isdir(entry):
        print(f"web bundles cached for source key {key[:12]} (coalesced)", flush=True)
        sys.exit(0)
    if prism_enabled:
        try:
            rc_restore = subprocess.call(
                [sys.executable, "-I", prism_helper, "restore", "--key", key, "--dest", entry, "--cache-dir", cache_dir],
            )
            if rc_restore == 0 and os.path.isdir(entry):
                sys.exit(0)
        except OSError:
            pass
    print(f"building the web bundles for source key {key[:12]}", flush=True)
    tmp = tempfile.mkdtemp(prefix=f"{os.path.basename(entry)}.tmp.", dir=parent)
    try:
        rc = subprocess.call([build_script, "--out-root", tmp])
        if rc != 0:
            shutil.rmtree(tmp, ignore_errors=True)
            print("error: the cmux-next web bundles did not build", file=sys.stderr, flush=True)
            sys.exit(1)
        # Publish with one rename, which fails when another job published the key first
        # (mv would move the build inside that entry); either build serves.
        try:
            os.rename(tmp, entry)
        except OSError:
            shutil.rmtree(tmp, ignore_errors=True)
        if prism_enabled and os.path.isdir(entry):
            try:
                subprocess.call(
                    [sys.executable, "-I", prism_helper, "store", "--key", key, "--src", entry, "--cache-dir", cache_dir],
                )
            except OSError:
                pass
    except BaseException:
        shutil.rmtree(tmp, ignore_errors=True)
        raise
PY_LOCK
else
  echo "web bundles cached for source key ${key:0:12}"
fi
"$BUILD" --from "$entry"
