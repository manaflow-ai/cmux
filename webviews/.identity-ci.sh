#!/usr/bin/env bash
set -euo pipefail

bun_dir=/tmp/cmux-bun-1.4.4
if [ ! -x "$bun_dir/bin/bun" ]; then
  mkdir -p "$bun_dir"
  curl -fsSL https://bun.sh/install | BUN_INSTALL="$bun_dir" bash -s bun-v1.4.4 >/dev/null
fi
export PATH="$bun_dir/bin:$PATH"
cd "$(dirname "$0")"
bun install --ignore-scripts --frozen-lockfile
bun scripts/pages/gen-design-scale.mjs
mv bunfig.toml bunfig.toml.identity-backup
cat > test/.identity-preload.ts <<'EOF'
const { trackReactScheduler } = await import("./support/domTeardown");
trackReactScheduler();
EOF
printf '[test]\npreload = ["./test/.identity-preload.ts"]\n' > bunfig.toml
bun test test/subagent-click-opens-right-split.test.ts
bun test test/subagent-pane-tab-title.test.ts
bun test test/subagent-shown.test.tsx
bun test test/agent-tones.test.tsx
bun test src/agent-session/acpmux/subagents/subagentOwnLog.test.ts
