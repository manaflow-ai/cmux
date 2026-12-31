set -euo pipefail
cd webviews
bun install --frozen-lockfile >/dev/null 2>&1 || bun install --frozen-lockfile
echo "RUNNER host=$(hostname) os=$(uname -sm) cores=$(getconf _NPROCESSORS_ONLN 2>/dev/null) head=$(git rev-parse HEAD)"; uptime
mkdir -p .rm
./node_modules/.bin/playwright install chromium >/dev/null 2>&1 || true
D=$(mktemp -d)/dist; O=$(mktemp -d)
t() { local s=$(date +%s.%N); "$@"; local rc=$?; echo "ELAPSED $(echo "$(date +%s.%N) - $s" | bc) s rc=$rc"; }
echo "### cold (builds dist)"; t bun scripts/hotspot-profiler.ts --dist $D --top 10 --out $O/r0.json
for i in 1 2 3; do echo "### warm run $i"; t bun scripts/hotspot-profiler.ts --dist $D --top 10 --out $O/r$i.json; done
echo "### warm --no-trace"; t bun scripts/hotspot-profiler.ts --dist $D --no-trace --top 10 --out $O/nt.json
for i in 1 2 3; do echo "### input requery $i"; t bun scripts/hotspot-profiler.ts --input $O/r1.json --top 5 >/dev/null; done
echo "### compare r3 vs r1"; bun scripts/hotspot-profiler.ts --input $O/r3.json --compare $O/r1.json --top 15 || true
