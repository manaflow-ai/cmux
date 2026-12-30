#!/usr/bin/env bash
# nightly.yml "Install create-dmg" (recover-nightly-next-notarization, sign-nightly-identity-legacy,
# sign-live-code-variant) and "Install build deps" (build-sign-notarize-nightly, nightly-next-one). Moved out of the
# workflow to keep nightly.yml under its size budget (tests/test_workflow_file_size.py); the step's env: still sets
# every input.
set -e  # the inline steps ran under bash -e
# Name the command that failed. Nightly run 49614684103 (2026-12-15, pack-nightly-dmg-kit, during a GitHub
# connectivity outage) failed this step with exit 1 and no output at all: a bare
# `x="$(command -v node)"` under set -e exits silently, so the log could not say which line died.
trap 'echo "::error::install-create-dmg.sh line $LINENO: \`$BASH_COMMAND\` exited $?" >&2' ERR
CMUX_NODE_BIN="$(command -v node)" || {
  echo "::error::install-create-dmg.sh: no node on PATH (did Set up Node run and succeed?)" >&2
  exit 1
}
export npm_config_prefix="$RUNNER_TEMP/npm-global"
# create-dmg's native deps (fs-xattr, macos-alias) run node-gyp, which by default downloads this Node's headers from
# nodejs.org. That fetch returned 403 (nightly run 47513595671, 2026-12-05) and failed the nightly. The Node that
# runs here already ships its headers (include/node), so point node-gyp at them: no download.
CMUX_NODE_DIR="$(cd "$(dirname "$CMUX_NODE_BIN")/.." && pwd)"
if [ -f "$CMUX_NODE_DIR/include/node/node.h" ]; then
  export npm_config_nodedir="$CMUX_NODE_DIR"
fi
mkdir -p "$npm_config_prefix"

# Local persistent cache keyed by create-dmg version and Node ABI: avoids npm/network flakes (6 of 8 recent
# nightly.yml failures hit ECONNREFUSED 127.0.0.1:18438 in pack-nightly-dmg-kit) and skips node-gyp rebuilds.
node_abi="$("$CMUX_NODE_BIN" -p 'process.versions.modules' 2>/dev/null || echo unknown)"
cache_base="${CMUX_CREATE_DMG_CACHE_DIR:-${RUNNER_TOOL_CACHE:-${HOME:-/tmp}/.cache}/cmux-create-dmg}"
cache_dir="$cache_base/${CREATE_DMG_VERSION}-abi-${node_abi}"
installed_from_cache=0
steps_dir="$(dirname "${BASH_SOURCE[0]}")"
resident_helper="${CMUX_RESIDENT_HELPERS_SCRIPT:-$steps_dir/../resident_release_helpers.py}"
if [ "${CMUX_DISABLE_RESIDENT_RELEASE_HELPERS:-0}" != 1 ] && [ -f "$resident_helper" ]; then
  if python3 -I "$resident_helper" resolve-create-dmg       --version "$CREATE_DMG_VERSION" --node-abi "$node_abi" --dest-lib "$npm_config_prefix/lib" >/dev/null 2>&1       && [ -f "$npm_config_prefix/lib/node_modules/create-dmg/cli.js" ]; then
    echo "create-dmg@${CREATE_DMG_VERSION} (Node ABI ${node_abi}): restored from verified resident toolchain slot"
    installed_from_cache=1
  else
    rm -rf "$npm_config_prefix/lib"
  fi
fi
prism_helper="$steps_dir/../create_dmg_prism_cache.py"
if [ "$installed_from_cache" != 1 ] && [ -f "$prism_helper" ] && command -v python3 >/dev/null 2>&1; then
  if python3 -I "$prism_helper" restore --version "$CREATE_DMG_VERSION" --node-abi "$node_abi" --lib-dir "$npm_config_prefix/lib" >/dev/null 2>&1       && [ -f "$npm_config_prefix/lib/node_modules/create-dmg/cli.js" ]; then
    echo "create-dmg@${CREATE_DMG_VERSION} (Node ABI ${node_abi}): restored from Prism CAS"
    installed_from_cache=1
  fi
fi
if [ "$installed_from_cache" != 1 ] && [ -f "$cache_dir/.complete" ] && [ -f "$cache_dir/lib/node_modules/create-dmg/cli.js" ]; then
  if cp -R "$cache_dir/lib" "$npm_config_prefix/lib" 2>/dev/null \
      && [ -f "$npm_config_prefix/lib/node_modules/create-dmg/cli.js" ]; then
    echo "create-dmg@${CREATE_DMG_VERSION} (Node ABI ${node_abi}): restored from local cache ($cache_dir)"
    installed_from_cache=1
  else
    rm -rf "$npm_config_prefix/lib"
  fi
fi

if [ "$installed_from_cache" != 1 ]; then
  # npm takes its proxy from ~/.npmrc as well as the environment, so ask npm which one it will use. a nightly build Mac,
  # 2026-12-15: ~/.npmrc pinned proxy=http://127.0.0.1:18438, an ssh forward whose tunnel had been down for hours
  # (its server's host key changed), and no proxy variable named it; 6 of 8 nightly failures were ECONNREFUSED on it.
  loopback_proxy=""
  for v in "${HTTP_PROXY:-}" "${HTTPS_PROXY:-}" "${http_proxy:-}" "${https_proxy:-}" \
           "${ALL_PROXY:-}" "${all_proxy:-}" "${npm_config_proxy:-}" "${npm_config_https_proxy:-}" \
           "${npm_config_registry:-}" \
           "$(npm config get https-proxy 2>/dev/null || true)" "$(npm config get proxy 2>/dev/null || true)"; do
    case "$v" in
      *127.0.0.1*|*localhost*|*"[::1]"*) loopback_proxy="$v"; break ;;
    esac
  done
  steps_dir="$(dirname "${BASH_SOURCE[0]}")"
  # Direct to the public registry, whatever the environment or ~/.npmrc names: unsetting the variables alone leaves
  # ~/.npmrc's proxy in force, and npm honors noproxy and env-set proxy=null over it.
  direct_npm() {
    env -u HTTP_PROXY -u HTTPS_PROXY -u http_proxy -u https_proxy -u ALL_PROXY -u all_proxy \
      npm_config_proxy=null npm_config_https_proxy=null npm_config_noproxy="registry.npmjs.org" \
      npm_config_registry="https://registry.npmjs.org" \
      "$steps_dir/net-retry.sh" -- npm install --global "create-dmg@${CREATE_DMG_VERSION}"
  }
  if [ -n "$loopback_proxy" ]; then
    hostport="${loopback_proxy#*://}"; hostport="${hostport%%/*}"; hostport="${hostport##*@}"
    port="${hostport##*:}"
    case "$port" in ''|*[!0-9]*) port="" ;; esac
    if [ -n "$port" ] && ! (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
      echo "::warning title=create-dmg loopback proxy down::$loopback_proxy is not listening; installing directly from registry.npmjs.org"
      direct_npm
    elif ! npm install --global "create-dmg@${CREATE_DMG_VERSION}"; then
      # Try once through the configured loopback proxy; if it fails, go direct instead of retrying it.
      echo "::warning title=create-dmg loopback proxy fallback::the loopback proxy install failed; retrying directly against registry.npmjs.org"
      rm -rf "$npm_config_prefix/lib"
      direct_npm
    fi
  else
    "$steps_dir/net-retry.sh" -- npm install --global "create-dmg@${CREATE_DMG_VERSION}"
  fi
  if [ -f "$npm_config_prefix/lib/node_modules/create-dmg/cli.js" ] && [ -f "$prism_helper" ] && command -v python3 >/dev/null 2>&1; then
    python3 -I "$prism_helper" store --version "$CREATE_DMG_VERSION" --node-abi "$node_abi" --lib-dir "$npm_config_prefix/lib" >/dev/null 2>&1 || true
  fi
  if [ -f "$npm_config_prefix/lib/node_modules/create-dmg/cli.js" ] && mkdir -p "$cache_base" 2>/dev/null; then
    staging="${cache_dir}.tmp.$$"
    rm -rf "$staging"
    if mkdir -p "$staging" && cp -R "$npm_config_prefix/lib" "$staging/lib" && : > "$staging/.complete"; then
      rm -rf "$cache_dir" 2>/dev/null || true
      mv "$staging" "$cache_dir" 2>/dev/null || rm -rf "$staging"
    else
      rm -rf "$staging"
    fi
  fi
fi

wrapper_dir="$RUNNER_TEMP/create-dmg-wrapper"
mkdir -p "$wrapper_dir"
cat > "$wrapper_dir/create-dmg" <<EOF
#!/usr/bin/env bash
exec "$CMUX_NODE_BIN" "$npm_config_prefix/lib/node_modules/create-dmg/cli.js" "\$@"
EOF
chmod +x "$wrapper_dir/create-dmg"
echo "$wrapper_dir" >> "$GITHUB_PATH"
