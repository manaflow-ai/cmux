#!/usr/bin/env bash
# Setup for bench/idle-pane-disk.bench.ts (goal idle-gpu-disk): a scratch acpmux daemon with N idle chats on the test
# fake agent, a build of the agent pane on a static server, then the bench over one pane page per chat. Stops what it started on exit.
#   bash bench/idle-pane-disk.sh [chats=10] [settleS=60] [measureS=600]
# ACPMUX_BIN overrides the daemon binary (default: cmux-tui/target/debug/acpmux). OUT (default /tmp/idle-pane-disk) holds
# the scratch home, profile, strace log and report.txt.
set -euo pipefail
chats="${1:-10}" settle="${2:-60}" measure="${3:-600}"
webviews="$(cd "$(dirname "$0")/.." && pwd)"
repo="$(cd "$webviews/.." && pwd)"
bin="${ACPMUX_BIN:-$repo/cmux-tui/target/debug/acpmux}"
out="${OUT:-/tmp/idle-pane-disk}"
port="${DAEMON_PORT:-47977}" vport="${VITE_PORT:-4277}"
home="$out/acpmux-home" cwd="$out/cwd"
mkdir -p "$home" "$cwd" && chmod 700 "$out" "$home"  # acpmux refuses a group-writable state ancestor
origin="http://127.0.0.1:$vport"
token="$(python3 -c 'import secrets;print(secrets.token_hex(16))')"
python3 - "$home/config.json" "$port" "$token" "$origin" "$repo/cmux-tui/crates/acpmux/tests/fake_agent.py" <<'PY'
import json, sys
path, port, token, origin, fake = sys.argv[1:]
json.dump({
    "harnesses": {"fake": {"argv": ["python3", fake]}},
    "defaultHarness": "fake",
    "permissionPolicy": "approve-all",
    "websocket": {"listen": f"127.0.0.1:{port}", "token": token, "allowed_origins": [origin], "tokenRotated": 1},
}, open(path, "w"), indent=2)
PY
chmod 600 "$home/config.json"
pids=()
cleanup() { for p in "${pids[@]}"; do kill -- "-$p" 2>/dev/null || true; done; }  # each its own process group (setsid)
trap cleanup EXIT
export ACPMUX_HOME="$home" ACPMUX_SOCKET="$home/acpmux.sock"
setsid bash -c 'cd "$0" && exec "$@"' "$cwd" "$bin" daemon run --listen "127.0.0.1:$port" --token "$token" --allow-dev-origin "$origin" --dev \
  </dev/null >"$out/daemon.log" 2>&1 & pids+=($!)
# The shipped pane is a build (scripts/cmux-next/build-agent-pane-web.sh), not a dev server: no HMR socket or file
# watcher (a whole-repo `bun run dev` also runs out of inotify instances on shared hosts).
(cd "$webviews" && bun run protocol:codegen >/dev/null && bunx vp build --config vite.config.acpmux-pane.mjs \
  --outDir "$out/pane" --emptyOutDir --logLevel error) >"$out/vite.log" 2>&1
setsid python3 -m http.server "$vport" --bind 127.0.0.1 --directory "$out/pane" </dev/null >>"$out/vite.log" 2>&1 & pids+=($!)
for _ in $(seq 120); do [ -S "$ACPMUX_SOCKET" ] && curl -s -o /dev/null "$origin/" && break; sleep 1; done
[ -S "$ACPMUX_SOCKET" ] && curl -sf -o /dev/null "$origin/" || { echo "daemon or pane server did not start; see $out" >&2; exit 1; }
: >"$out/urls.txt"
for i in $(seq "$chats"); do
  sid="$(cd "$cwd" && "$bin" new acp --json -d -m fake "idle disk chat $i" | python3 -c 'import json,sys;print(json.load(sys.stdin)["sessionId"])')"
  echo "$origin/#endpoint=ws://127.0.0.1:$port/&token=$token&cwd=$cwd&editor=$origin&session=$sid" >>"$out/urls.txt"
done
echo "chats: $(wc -l <"$out/urls.txt")" >&2
cd "$webviews" && OUT="$out" URLS_FILE="$out/urls.txt" bun bench/idle-pane-disk.bench.ts "$settle" "$measure"
