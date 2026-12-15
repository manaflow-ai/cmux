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
"$(dirname "${BASH_SOURCE[0]}")/net-retry.sh" -- npm install --global "create-dmg@${CREATE_DMG_VERSION}"
wrapper_dir="$RUNNER_TEMP/create-dmg-wrapper"
mkdir -p "$wrapper_dir"
cat > "$wrapper_dir/create-dmg" <<EOF
#!/usr/bin/env bash
exec "$CMUX_NODE_BIN" "$npm_config_prefix/lib/node_modules/create-dmg/cli.js" "\$@"
EOF
chmod +x "$wrapper_dir/create-dmg"
echo "$wrapper_dir" >> "$GITHUB_PATH"
