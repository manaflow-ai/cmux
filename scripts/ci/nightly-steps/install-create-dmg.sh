#!/usr/bin/env bash
# nightly.yml "Install create-dmg" (recover-nightly-next-notarization, sign-nightly-identity-legacy,
# sign-live-code-variant) and "Install build deps" (build-sign-notarize-nightly, nightly-next-one). Moved out of the
# workflow to keep nightly.yml under its size budget (tests/test_workflow_file_size.py); the step's env: still sets
# every input.
set -e  # the inline steps ran under bash -e
CMUX_NODE_BIN="$(command -v node)"
# create-dmg's fs-xattr builds with node-gyp, which fetches this node's headers from nodejs.org unless told
# where they are. A node install ships them (include/node), so point node-gyp there: no download. On
# 2026-12-05 nodejs.org answered 403 to the signer's three header fetches and the NEXT nightly published nothing.
cmux_node_prefix="$(cd "$(dirname "$CMUX_NODE_BIN")/.." && pwd)"
if [ -f "$cmux_node_prefix/include/node/node.h" ]; then
  export npm_config_nodedir="$cmux_node_prefix"
fi
export npm_config_prefix="$RUNNER_TEMP/npm-global"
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
