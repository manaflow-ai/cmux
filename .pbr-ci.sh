set -o pipefail
cd webviews && bun install --frozen-lockfile >/dev/null 2>&1 && bun test src/agent-session/acpmux/QuickModelColumns.test.tsx src/agent-session/acpmux/QuickModelMenu.test.tsx test/model-menu-started-chat-fork.test.tsx
