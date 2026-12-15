set -euo pipefail
cd webviews
bun install --frozen-lockfile >/dev/null 2>&1 || bun install --frozen-lockfile
echo "RUNNER host=$(hostname) os=$(uname -sm) cores=$(getconf _NPROCESSORS_ONLN 2>/dev/null) head=$(git rev-parse HEAD)"; uptime
mkdir -p .rm
