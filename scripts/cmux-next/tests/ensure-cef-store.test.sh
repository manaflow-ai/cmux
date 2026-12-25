#!/usr/bin/env bash
# ensure-cef.sh takes the CEF archive from the controller artifact store (keyed by
# the manifest sha256, tailnet identity, no credential) before R2 and GitHub, and
# keeps only bytes that hash to the manifest. A fake controller on 127.0.0.1 signs
# a URL for the archive; R2 is off and GitHub is unreachable.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d); server_pid=""; server2_pid=""
# A server that already ended is no failure: under `set -e` a failed kill here would end the test with 1.
trap 'for pid in $server_pid $server2_pid; do kill "$pid" 2>/dev/null || true; done; rm -rf "$TMP"' EXIT
version=cef-test-store
mkdir -p "$TMP/pkg/$version/Chromium Embedded Framework.framework" "$TMP/pkg/$version/include"
echo engine > "$TMP/pkg/$version/Chromium Embedded Framework.framework/Chromium Embedded Framework"
tar -cJf "$TMP/good.tar.xz" -C "$TMP/pkg" "$version"
echo not-the-engine > "$TMP/bad.tar.xz"
sha=$(shasum -a 256 "$TMP/good.tar.xz" | awk '{print $1}')
cat > "$TMP/manifest.json" <<JSON
{"version": "$version", "repo": "manaflow-ai/cef", "tag": "$version",
 "asset": "$version-macos-arm64.tar.xz", "sha256": "$sha",
 "url": "http://127.0.0.1:9/unreachable.tar.xz"}
JSON
# The fake controller: GET /v1/artifacts/sha256:<sha>/url -> {"url": ".../blob"}; /blob serves $TMP/serve.
cat > "$TMP/server.py" <<'PY'
import http.server, json, os, sys
root, sha = sys.argv[1], sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        if self.path == f"/v1/artifacts/sha256:{sha}/url":
            if self.headers.get("Authorization"):
                self.send_response(400); self.end_headers(); return
            signed = f"http://127.0.0.1:{self.server.server_port}/blob?X-Amz-Credential=FAKEKEY%2Fscope&X-Amz-Signature=fakesignature0123"
            body = json.dumps({"url": signed, "sha256": "sha256:" + sha}).encode()
        elif self.path.split("?")[0] == "/blob":
            body = open(os.path.join(root, "serve"), "rb").read()
        else:
            self.send_response(404); self.end_headers(); return
        self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers()
        self.wfile.write(body)
s = http.server.HTTPServer(("127.0.0.1", 0), H)
open(os.path.join(root, "port"), "w").write(str(s.server_port))
s.serve_forever()
PY
cp "$TMP/good.tar.xz" "$TMP/serve"
python3 "$TMP/server.py" "$TMP" "$sha" & server_pid=$!
for _ in $(seq 50); do [[ -s "$TMP/port" ]] && break; sleep 0.1; done
port=$(cat "$TMP/port")

run() { # <cache> [ensure-cef args...] -> output; status in $status
  local cache="$1"
  shift
  status=0
  out=$(env -u GH_TOKEN -u GITHUB_TOKEN PATH=/usr/bin:/bin CMUX_CEF_MANIFEST="$TMP/manifest.json" \
    CMUX_CEF_CACHE_DIR="$cache" CMUX_CEF_NO_R2=1 CMUX_CEF_STORE_URL="http://127.0.0.1:$port" \
    bash "$ROOT/scripts/cmux-next/ensure-cef.sh" "$@" 2>&1) || status=$?
}

run "$TMP/cache1"
[[ "$status" == 0 ]] || { printf 'the store did not serve the engine (exit %s):\n%s\n' "$status" "$out" >&2; exit 1; }
grep -q 'controller artifact store' < <(printf '%s\n' "$out") || { printf 'no store download:\n%s\n' "$out" >&2; exit 1; }
[[ "$(cat "$TMP/cache1/$version/.verified")" == "$sha" ]] || { echo "cache entry not verified" >&2; exit 1; }

# An ARM-only release can keep the existing Intel archive. Its directory and
# cache key follow the Intel version, not the newer top-level ARM version.
cp "$TMP/manifest.json" "$TMP/arm-manifest.json"
python3 - "$TMP/manifest.json" <<'PY'
import json, sys
p = sys.argv[1]
m = json.load(open(p))
m['x86_64'] = {k: m[k] for k in ('version', 'tag', 'asset', 'sha256', 'url')}
m['version'] = m['tag'] = 'cef-new-arm-release'
with open(p, 'w') as f: json.dump(m, f)
PY
run "$TMP/cache-intel" --arch x86_64
[[ "$status" == 0 ]] || { printf 'retained Intel archive failed (exit %s):\n%s\n' "$status" "$out" >&2; exit 1; }
[[ "$(cat "$TMP/cache-intel/$version-x86_64/.verified")" == "$sha" ]] || { echo 'Intel version cache not verified' >&2; exit 1; }
[[ ! -e "$TMP/cache-intel/cef-new-arm-release-x86_64" ]] || { echo 'Intel archive cached under ARM version' >&2; exit 1; }
cp "$TMP/arm-manifest.json" "$TMP/manifest.json"

# Bytes that do not hash to the manifest are never cached; the other sources fail here.
cp "$TMP/bad.tar.xz" "$TMP/serve"
run "$TMP/cache2"
[[ "$status" == 1 ]] || { printf 'wrong bytes were accepted (exit %s):\n%s\n' "$status" "$out" >&2; exit 1; }
grep -q 'checksum mismatch' < <(printf '%s\n' "$out") || { printf 'no checksum refusal:\n%s\n' "$out" >&2; exit 1; }
[[ ! -e "$TMP/cache2/$version" ]] || { echo "a mismatched archive left a cache entry" >&2; exit 1; }

# CMUX_CEF_NO_STORE=1 skips the store.
cp "$TMP/good.tar.xz" "$TMP/serve"
status=0
out=$(env -u GH_TOKEN -u GITHUB_TOKEN PATH=/usr/bin:/bin CMUX_CEF_MANIFEST="$TMP/manifest.json" \
  CMUX_CEF_CACHE_DIR="$TMP/cache3" CMUX_CEF_NO_R2=1 CMUX_CEF_NO_STORE=1 CMUX_CEF_STORE_URL="http://127.0.0.1:$port" \
  bash "$ROOT/scripts/cmux-next/ensure-cef.sh" 2>&1) || status=$?
[[ "$status" == 1 ]] && ! grep -q 'controller artifact store' < <(printf '%s\n' "$out") || { printf 'CMUX_CEF_NO_STORE=1 still used the store:\n%s\n' "$out" >&2; exit 1; }
# A traced run (bash -x, as a debugging agent runs it) never prints the signed URL: it is a
# read capability for the archive.
cp "$TMP/good.tar.xz" "$TMP/serve"
status=0
out=$(env -u GH_TOKEN -u GITHUB_TOKEN PATH=/usr/bin:/bin CMUX_CEF_MANIFEST="$TMP/manifest.json" \
  CMUX_CEF_CACHE_DIR="$TMP/cache4" CMUX_CEF_NO_R2=1 CMUX_CEF_STORE_URL="http://127.0.0.1:$port" \
  bash -x "$ROOT/scripts/cmux-next/ensure-cef.sh" 2>&1) || status=$?
[[ "$status" == 0 ]] || { printf 'traced run failed (exit %s):\n%s\n' "$status" "$out" >&2; exit 1; }
if grep -E 'X-Amz-Signature|X-Amz-Credential' < <(printf '%s\n' "$out") >/dev/null; then
  echo "a traced run printed the signed URL" >&2; exit 1
fi
grep -q '^+' < <(printf '%s\n' "$out") || { echo "the run was not traced" >&2; exit 1; }
# No address is built in: with no CMUX_CEF_STORE_URL, CMUX_CI_CONTROLLER, fleet client config or env
# file line (a contributor's machine), the store is skipped and nothing dials a team host.
cp "$TMP/good.tar.xz" "$TMP/serve"
mkdir -p "$TMP/home-none" "$TMP/home-client/.local/share/cmux-fleet-client" "$TMP/home-envfile/.secrets"
printf '{"controller": "http://127.0.0.1:%s"}\n' "$port" > "$TMP/home-client/.local/share/cmux-fleet-client/client.json"
printf 'CMUX_CEF_R2_ACCOUNT_ID=x\nCMUX_CEF_STORE_URL="http://127.0.0.1:%s"\n' "$port" > "$TMP/home-envfile/.secrets/cmux-cef.env"
run_home() { # <home> <cache> [VAR=value...] -> output; status in $status
  local home="$1" cache="$2"
  shift 2
  status=0
  out=$(env -u GH_TOKEN -u GITHUB_TOKEN -u CMUX_CEF_STORE_URL -u CMUX_CI_CONTROLLER -u CMUX_FLEET_CLIENT_CONFIG \
    -u CMUX_CEF_R2_ENV_FILE PATH=/usr/bin:/bin HOME="$home" CMUX_CEF_MANIFEST="$TMP/manifest.json" \
    CMUX_CEF_CACHE_DIR="$cache" CMUX_CEF_NO_R2=1 "$@" bash "$ROOT/scripts/cmux-next/ensure-cef.sh" 2>&1) || status=$?
}
run_home "$TMP/home-none" "$TMP/cache5"
[[ "$status" == 1 ]] && ! grep -q 'controller artifact store' < <(printf '%s\n' "$out") || { printf 'no configured store still used one:\n%s\n' "$out" >&2; exit 1; }
for source in client envfile ci; do
  case "$source" in
    client) run_home "$TMP/home-client" "$TMP/cache-$source" ;;
    envfile) run_home "$TMP/home-envfile" "$TMP/cache-$source" ;;
    ci) run_home "$TMP/home-none" "$TMP/cache-$source" CMUX_CI_CONTROLLER="http://127.0.0.1:$port" ;;
  esac
  [[ "$status" == 0 ]] && grep -q 'controller artifact store' < <(printf '%s\n' "$out") ||
    { printf 'the store from the %s source was not used (exit %s):\n%s\n' "$source" "$status" "$out" >&2; exit 1; }
done
# A damaged cache entry whose .verified and .framework dir remain, but whose framework binary was
# removed, is detected as incomplete and re-downloaded cleanly from the store.
rm -f "$TMP/cache1/$version/Chromium Embedded Framework.framework/Chromium Embedded Framework"
cp "$TMP/good.tar.xz" "$TMP/serve"
run "$TMP/cache1"
[[ "$status" == 0 ]] || { printf 'damaged cache self-heal failed (exit %s):\n%s\n' "$status" "$out" >&2; exit 1; }
grep -q 'incomplete' < <(printf '%s\n' "$out") || { printf 'no incomplete cache warning:\n%s\n' "$out" >&2; exit 1; }
[[ -s "$TMP/cache1/$version/Chromium Embedded Framework.framework/Chromium Embedded Framework" ]] || {
  echo "damaged cache self-heal did not restore framework binary" >&2; exit 1; }

# An archive whose .framework directory lacks the Chromium Embedded Framework binary is rejected
# and never stamped .verified.
mkdir -p "$TMP/empty-pkg/$version/Chromium Embedded Framework.framework/Resources" "$TMP/empty-pkg/$version/include"
tar -cJf "$TMP/empty-fw.tar.xz" -C "$TMP/empty-pkg" "$version"
empty_sha=$(shasum -a 256 "$TMP/empty-fw.tar.xz" | awk '{print $1}')
cat > "$TMP/empty-manifest.json" <<JSON
{"version": "$version", "repo": "manaflow-ai/cef", "tag": "$version",
 "asset": "$version-macos-arm64.tar.xz", "sha256": "$empty_sha",
 "url": "http://127.0.0.1:9/unreachable.tar.xz"}
JSON
# Start a second tiny server keyed by empty_sha to serve the incomplete archive.
python3 "$TMP/server.py" "$TMP/empty-fw.tar.xz" "$empty_sha" > "$TMP/port2" 2>&1 &
server2_pid=$!
for _ in $(seq 1 50); do [[ -s "$TMP/port2" ]] && break; sleep 0.1; done
port2=$(cat "$TMP/port2")
status=0
out=$(env -u GH_TOKEN -u GITHUB_TOKEN PATH=/usr/bin:/bin CMUX_CEF_MANIFEST="$TMP/empty-manifest.json"   CMUX_CEF_CACHE_DIR="$TMP/cache-empty" CMUX_CEF_NO_R2=1 CMUX_CEF_STORE_URL="http://127.0.0.1:$port2"   bash "$ROOT/scripts/cmux-next/ensure-cef.sh" 2>&1) || status=$?
kill "$server2_pid" 2>/dev/null || true
[[ "$status" == 1 ]] || { printf 'archive missing framework binary was accepted (exit %s):\n%s\n' "$status" "$out" >&2; exit 1; }
[[ ! -e "$TMP/cache-empty/$version/.verified" ]] || { echo "archive missing framework binary wrote .verified" >&2; exit 1; }

# Versioned macOS framework layout (Versions/A/Chromium Embedded Framework) is also recognized as complete.
rm -f "$TMP/cache1/$version/Chromium Embedded Framework.framework/Chromium Embedded Framework"
mkdir -p "$TMP/cache1/$version/Chromium Embedded Framework.framework/Versions/A"
echo engine > "$TMP/cache1/$version/Chromium Embedded Framework.framework/Versions/A/Chromium Embedded Framework"
run "$TMP/cache1"
[[ "$status" == 0 ]] || { printf 'versioned macOS framework cache hit failed (exit %s):\n%s\n' "$status" "$out" >&2; exit 1; }
! grep -q 'incomplete' < <(printf '%s\n' "$out") || { printf 'versioned layout falsely marked incomplete:\n%s\n' "$out" >&2; exit 1; }

printf 'ensure-cef store tests: ok\n'
