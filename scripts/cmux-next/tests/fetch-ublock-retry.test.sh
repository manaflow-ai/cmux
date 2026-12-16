#!/usr/bin/env bash
# fetch-ublock.sh retries a dropped download instead of failing the build.
# Runs 49362009296 and 49364899165 (2026-12-14 18:35-18:49Z) failed NIGHTLY NEXT's
# Release build on a host with a cold uBlock cache: GitHub closed the connection
# once ("RemoteDisconnected: Remote end closed connection without response") and
# the single urlopen took the whole build down. Here a local server drops the
# first request and serves a wrong ZIP to the next: the script must make the
# second request and then refuse the ZIP by its pinned sha256. No network: every
# other host goes through a dead proxy.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/fetch-ublock-retry.XXXXXX")
server=""
cleanup() { [[ -n "$server" ]] && kill "$server" 2>/dev/null; rm -rf "$tmp"; }
trap cleanup EXIT

python3 -I - "$tmp" <<'PY' &
import socket, sys
from pathlib import Path
tmp = Path(sys.argv[1])
s = socket.socket()
s.bind(("127.0.0.1", 0))
s.listen(4)
(tmp / "port").write_text(str(s.getsockname()[1]))
n = 0
while True:
    c, _ = s.accept()
    c.recv(65536)
    n += 1
    (tmp / "requests").write_text(str(n))
    if n > 1:
        body = b"not the pinned zip"
        c.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s" % (len(body), body))
    c.close()
PY
server=$!
for _ in $(seq 50); do [[ -s "$tmp/port" ]] && break; sleep 0.1; done
port=$(cat "$tmp/port")

set +e
out=$(CMUX_UBLOCK_CACHE="$tmp/cache" CMUX_UBLOCK_DOWNLOAD_URL="http://127.0.0.1:$port/ublock.zip" \
  CMUX_UBLOCK_RETRY_DELAY_S=0 HTTPS_PROXY=http://127.0.0.1:9 https_proxy=http://127.0.0.1:9 \
  HTTP_PROXY=http://127.0.0.1:9 http_proxy=http://127.0.0.1:9 NO_PROXY=127.0.0.1 no_proxy=127.0.0.1 \
  bash "$ROOT/scripts/cmux-next/fetch-ublock.sh" 2>&1)
status=$?
set -e
requests=$(cat "$tmp/requests" 2>/dev/null || echo 0)
[[ "$status" -ne 0 ]] || { echo "fetch-ublock.sh staged a ZIP that is not the pinned one" >&2; exit 1; }
[[ "$requests" -ge 2 ]] || { echo "fetch-ublock.sh made $requests download request(s) after a dropped connection; it must retry. Output: $out" >&2; exit 1; }
[[ "$out" == *"ZIP sha256 "*" != pinned "* ]] || { echo "after the retry the pinned sha256 check did not refuse the ZIP. Output: $out" >&2; exit 1; }
echo "fetch-ublock retry test: ok ($requests requests; the dropped one retried, the wrong ZIP refused)"
