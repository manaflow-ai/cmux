#!/usr/bin/env bash
# nightly.yml "Install create-dmg" (recover-nightly-next-notarization, sign-nightly-identity-legacy,
# sign-live-code-variant) and "Install build deps" (build-sign-notarize-nightly, nightly-next-one). Moved out of the
# workflow to keep nightly.yml under its size budget (tests/test_workflow_file_size.py); the step's env: still sets
# every input.
set -e  # the inline steps ran under bash -e
CMUX_NODE_BIN="$(command -v node)"
export npm_config_prefix="$RUNNER_TEMP/npm-global"
# create-dmg's native deps (fs-xattr, macos-alias) run node-gyp, which by default downloads this Node's headers from
# nodejs.org. That fetch returned 403 on cmux15 (run 47513595671, 2026-12-05) and failed the nightly. The Node that
# runs here already ships its headers (include/node), so point node-gyp at them: no download.
CMUX_NODE_DIR="$(cd "$(dirname "$CMUX_NODE_BIN")/.." && pwd)"
if [ -f "$CMUX_NODE_DIR/include/node/node.h" ]; then
  export npm_config_nodedir="$CMUX_NODE_DIR"
fi
mkdir -p "$npm_config_prefix"
"$(dirname "${BASH_SOURCE[0]}")/net-retry.sh" -- npm install --global "create-dmg@${CREATE_DMG_VERSION}"
wrapper_dir="$RUNNER_TEMP/create-dmg-wrapper"
mkdir -p "$wrapper_dir"
cat > "$wrapper_dir/create-dmg" <<EOF
#!/usr/bin/env bash
exec "$CMUX_NODE_BIN" "$npm_config_prefix/lib/node_modules/create-dmg/cli.js" "\$@"
EOF
chmod +x "$wrapper_dir/create-dmg"
echo "$wrapper_dir" >> "$GITHUB_PATH"
