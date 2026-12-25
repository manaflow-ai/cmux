#!/usr/bin/env bash
# side-instance.sh launch writes side-copy.json (checkout, session, pid, port) so a cleanup pass can quit a copy
# whose checkout and session are both gone.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fn="$(sed -n '/^side_manifest() {/,/^}/p' "$here/side-instance.sh")"
[[ -n "$fn" ]] || { echo "FAIL: side_manifest not found"; exit 1; }
grep -q '^    side_manifest "\$launched"$' "$here/side-instance.sh" || { echo "FAIL: launch does not write the manifest"; exit 1; }
t="$(mktemp -d)"; trap 'rm -rf "$t"' EXIT
mkdir -p "$t/c/web-slot" "$t/repo"
printf '{"try_repo": "%s"}\n' "$t/repo" >"$t/c/hot-verify.json"
echo "/x/lane--y:5199" >"$t/c/web-slot/dev-server.tree"
read_key() { python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$t/c/side-copy.json" "$1"; }
( dir="$t/c" name=c; eval "$fn"; CMUX_AGENT_ID=agent-0123456789abcdef side_manifest 4242 )
[[ "$(read_key checkout)" == "$(cd "$t/repo" && pwd -P)" ]] || { echo "FAIL: checkout from hot-verify.json"; exit 1; }
[[ "$(read_key session)" == agent-0123456789abcdef ]] || { echo "FAIL: session"; exit 1; }
[[ "$(read_key port)" == 5199 && "$(read_key pid)" == 4242 ]] || { echo "FAIL: port or pid"; exit 1; }
( dir="$t/c" name=c; eval "$fn"; CMUX_SIDE_CHECKOUT=/elsewhere CMUX_AGENT_ID= ACPMUX_SESSION_ID=sess-abcdefghijklmnop side_manifest 7 )
[[ "$(read_key checkout)" == /elsewhere && "$(read_key session)" == sess-abcdefghijklmnop ]] || { echo "FAIL: explicit checkout, acpmux session"; exit 1; }
echo "PASS side-instance-manifest"
