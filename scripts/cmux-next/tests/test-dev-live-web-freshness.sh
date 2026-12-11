#!/usr/bin/env bash
# A DEV live server may be reused across tagged starts, but only while its web input key is the
# current checkout's key. A changed key forces the server through the owned stop path before start.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
SCRIPT="$ROOT_DIR/scripts/cmux-next/dev-live-web.sh"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/cmux-dev-live-web-freshness.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

fail() { echo "dev-live-web-freshness.test: $*" >&2; exit 1; }

tree="$tmp/tree"
bin="$tmp/bin"
state="$tmp/state"
mkdir -p "$tree/webviews" "$tree/scripts/cmux-next" "$bin" "$state"
echo '{}' >"$tree/webviews/package.json"
printf 'one\n' >"$tree/source-key"

cat >"$tree/scripts/cmux-next/web-bundle-key.py" <<'PY'
#!/usr/bin/env python3
from pathlib import Path
print((Path(__file__).resolve().parents[2] / "source-key").read_text().strip())
PY
chmod 755 "$tree/scripts/cmux-next/web-bundle-key.py"

cat >"$tree/scripts/cmux-next/web-overlay.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
mkdir -p "$CMUX_WEB_SLOT_STATE_DIR"
case "${1:-}" in
  server)
    if [[ "${2:-}" == off ]]; then
      printf 'off\n' >>"$CMUX_WEB_SLOT_STATE_DIR/calls"
      rm -f "$CMUX_WEB_SLOT_STATE_DIR/dev-server.pid" "$CMUX_WEB_SLOT_STATE_DIR/dev-server.tree"
    else
      port="${6:-}"
      tree="${4:-}"
      printf 'start %s\n' "$tree:$port" >>"$CMUX_WEB_SLOT_STATE_DIR/calls"
      printf '12345\n' >"$CMUX_WEB_SLOT_STATE_DIR/dev-server.pid"
      printf '%s:%s\n' "$tree" "$port" >"$CMUX_WEB_SLOT_STATE_DIR/dev-server.tree"
    fi
    ;;
esac
SH
chmod 755 "$tree/scripts/cmux-next/web-overlay.sh"

cat >"$bin/curl" <<'SH'
#!/bin/sh
exit 0
SH
cat >"$bin/ps" <<'SH'
#!/bin/sh
printf 'bun\n'
SH
chmod 755 "$bin/curl" "$bin/ps"

env PATH="$bin:$PATH" CMUX_DEV_LIVE_WEB_STATE_DIR="$state" \
  bash "$SCRIPT" start --tree "$tree" --port 4310 >/dev/null
calls=("$state"/*/slot/calls)
[[ -f "${calls[0]}" ]] || fail "first start did not record a server call"
[[ "$(grep -c '^start ' "${calls[0]}")" == 1 ]] || fail "first start did not start once"

env PATH="$bin:$PATH" CMUX_DEV_LIVE_WEB_STATE_DIR="$state" \
  bash "$SCRIPT" start --tree "$tree" --port 4310 >/dev/null
[[ "$(grep -c '^start ' "${calls[0]}")" == 1 ]] || fail "same source key did not reuse the server"

printf 'two\n' >"$tree/source-key"
env PATH="$bin:$PATH" CMUX_DEV_LIVE_WEB_STATE_DIR="$state" \
  bash "$SCRIPT" start --tree "$tree" --port 4310 >/dev/null
[[ "$(grep -c '^off$' "${calls[0]}")" == 1 ]] || fail "changed source key did not stop the old server"
[[ "$(grep -c '^start ' "${calls[0]}")" == 2 ]] || fail "changed source key did not start a fresh server"

echo "dev-live-web-freshness.test: ok"
