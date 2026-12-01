#!/usr/bin/env bash
# nightly.yml "Install create-dmg" (recover-nightly-next-notarization, sign-nightly-identity-legacy,
# sign-live-code-variant) and "Install build deps" (build-sign-notarize-nightly, nightly-next-one). Moved out of the
# workflow to keep nightly.yml under its size budget (tests/test_workflow_file_size.py); the step's env: still sets
# every input.
set -e  # the inline steps ran under bash -e
CMUX_NODE_BIN="$(command -v node)"
export npm_config_prefix="$RUNNER_TEMP/npm-global"
# node-gyp builds create-dmg's fs-xattr against this Node's own headers, not a nodejs.org download (a 403 there failed cmux NEXT Stable / sign, run 46615881333).
node_prefix="$(dirname "$(dirname "$(node -p process.execPath)")")"; [[ ! -f "$node_prefix/include/node/common.gypi" ]] || export npm_config_nodedir="$node_prefix"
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
