set -o pipefail
for f in webviews/src/agent-session/acpmux/quickModelMenuModel.ts webviews/src/agent-session/acpmux/QuickModelColumns.test.tsx; do curl -fsSL https://raw.githubusercontent.com/manaflow-ai/cmux/5ddc0865a27cbb266fcd5c97e60f5f48a64009db/$f -o $f || exit 3; done
cd webviews && bun install --frozen-lockfile >/dev/null 2>&1; bun test src/agent-session/acpmux/QuickModelColumns.test.tsx src/agent-session/acpmux/QuickModelMenu.test.tsx test/model-menu-started-chat-fork.test.tsx 2>&1 | grep -E "\(fail\)| pass$| fail$|Ran "; echo done
