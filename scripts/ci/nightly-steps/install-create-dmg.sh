#!/usr/bin/env bash
# nightly.yml "Install create-dmg" (recover-nightly-next-notarization, sign-nightly-identity-legacy,
# sign-live-code-variant) and "Install build deps" (build-sign-notarize-nightly, nightly-next-one). Moved out of the
# workflow to keep nightly.yml under its size budget (tests/test_workflow_file_size.py); the step's env: still sets
# every input.
set -e  # the inline steps ran under bash -e
CMUX_NODE_BIN="$(command -v node)"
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
if [ -f "$cache_dir/.complete" ] && [ -f "$cache_dir/lib/node_modules/create-dmg/cli.js" ]; then
  if cp -R "$cache_dir/lib" "$npm_config_prefix/lib" 2>/dev/null \
      && [ -f "$npm_config_prefix/lib/node_modules/create-dmg/cli.js" ]; then
    echo "create-dmg@${CREATE_DMG_VERSION} (Node ABI ${node_abi}): restored from local cache ($cache_dir)"
    installed_from_cache=1
  else
    rm -rf "$npm_config_prefix/lib"
  fi
fi

if [ "$installed_from_cache" != 1 ]; then
  has_loopback_proxy=0
  for v in "${HTTP_PROXY:-}" "${HTTPS_PROXY:-}" "${http_proxy:-}" "${https_proxy:-}" \
           "${ALL_PROXY:-}" "${all_proxy:-}" "${npm_config_proxy:-}" "${npm_config_https_proxy:-}" \
           "${npm_config_registry:-}"; do
    case "$v" in
      *127.0.0.1*|*localhost*|*"[::1]"*) has_loopback_proxy=1; break ;;
    esac
  done
  steps_dir="$(dirname "${BASH_SOURCE[0]}")"
  if [ "$has_loopback_proxy" = 1 ]; then
    # Try once through the configured loopback proxy; if it refuses connections (e.g. local proxy down),
    # bypass the loopback proxy and install directly from registry.npmjs.org instead of retrying a dead port.
    if ! npm install --global "create-dmg@${CREATE_DMG_VERSION}"; then
      echo "::warning title=create-dmg loopback proxy fallback::the loopback proxy install failed; retrying directly against registry.npmjs.org"
      rm -rf "$npm_config_prefix/lib"
      env -u HTTP_PROXY -u HTTPS_PROXY -u http_proxy -u https_proxy -u ALL_PROXY -u all_proxy \
        -u npm_config_proxy -u npm_config_https_proxy \
        npm_config_registry="https://registry.npmjs.org" \
        "$steps_dir/net-retry.sh" -- npm install --global "create-dmg@${CREATE_DMG_VERSION}"
    fi
  else
    "$steps_dir/net-retry.sh" -- npm install --global "create-dmg@${CREATE_DMG_VERSION}"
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
