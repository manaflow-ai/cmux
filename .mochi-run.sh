set -o pipefail
cd "$(dirname "$0")"
cmux-ci test --route fleet -- bash -c 'cd webviews && bun test ./src/agent-session/acpmux/annotations/ ./src/annotations/ && NODE_OPTIONS=--max-old-space-size=12000 bun run typecheck 2>&1 | tail -25'
exit ${PIPESTATUS[0]}
