#!/usr/bin/env bash
# ensure-cef.sh --required (the nightly and release fetches): an unusable pin fails at once with an
# error that names the pin and says the notice check would fail, also over --optional and
# CMUX_NEXT_SKIP_CEF=1. --optional alone still warns and exits 0 (dev builds, PR compiles).
# Run 46413621123: a pinned archive without the framework warned, built without CEF and failed
# "Verify third-party notices" ~10 minutes later. No network: the archive comes from a local
# controller store stand-in; R2 and GitHub are off.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d); server_pid=""
trap '[[ -n "$server_pid" ]] && kill "$server_pid" 2>/dev/null; rm -rf "$TMP"' EXIT
version=cef-test-required
# The bad pin of run 46413621123: the archive has no <version>/Chromium Embedded Framework.framework.
mkdir -p "$TMP/pkg/other-version/Chromium Embedded Framework.framework"
echo engine > "$TMP/pkg/other-version/Chromium Embedded Framework.framework/engine"
tar -cJf "$TMP/serve" -C "$TMP/pkg" other-version
sha=$(shasum -a 256 "$TMP/serve" | awk '{print $1}')
cat > "$TMP/manifest.json" <<JSON
{"version": "$version", "repo": "manaflow-ai/cef", "tag": "$version",
 "asset": "$version-macos-arm64.tar.xz", "sha256": "$sha",
 "url": "http://127.0.0.1:9/unreachable.tar.xz"}
JSON
cat > "$TMP/server.py" <<'PY'
import http.server, json, os, sys
root, sha = sys.argv[1], sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        if self.path == f"/v1/artifacts/sha256:{sha}/url":
            body = json.dumps({"url": f"http://127.0.0.1:{self.server.server_port}/blob"}).encode()
        elif self.path == "/blob":
            body = open(os.path.join(root, "serve"), "rb").read()
        else:
            self.send_response(404); self.end_headers(); return
        self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers()
        self.wfile.write(body)
s = http.server.HTTPServer(("127.0.0.1", 0), H)
open(os.path.join(root, "port"), "w").write(str(s.server_port))
s.serve_forever()
PY
python3 "$TMP/server.py" "$TMP" "$sha" & server_pid=$!
for _ in $(seq 50); do [[ -s "$TMP/port" ]] && break; sleep 0.1; done
port=$(cat "$TMP/port")
n=0
run() { # [VAR=value...] -- [ensure-cef args...] -> $out, $status
  local vars=()
  while [[ "$1" != -- ]]; do vars+=("$1"); shift; done
  shift
  n=$((n + 1)); status=0
  out=$(env -u GH_TOKEN -u GITHUB_TOKEN -u GITHUB_ACTIONS -u CMUX_NEXT_SKIP_CEF -u CMUX_CEF_PATH PATH=/usr/bin:/bin \
    CMUX_CEF_MANIFEST="$TMP/manifest.json" CMUX_CEF_CACHE_DIR="$TMP/cache$n" CMUX_CEF_NO_R2=1 CMUX_CEF_NO_GITHUB=1 \
    CMUX_CEF_STORE_URL="http://127.0.0.1:$port" ${vars[@]+"${vars[@]}"} \
    bash "$ROOT/scripts/cmux-next/ensure-cef.sh" "$@" 2>&1) || status=$?
}
expect_required_error() { # <case> <reason substring>
  [[ "$status" == 1 ]] || { printf '%s: exit %s, want 1:\n%s\n' "$1" "$status" "$out" >&2; exit 1; }
  for want in "CEF is required for this build" "$2" "version $version" "sha256 $sha" \
      "Verify third-party notices cover every bundled binary" "WebRTC.framework" "CREDITS.html.gz"; do
    grep -qF -- "$want" <<<"$out" || { printf '%s: the error lacks "%s":\n%s\n' "$1" "$want" "$out" >&2; exit 1; }
  done
  if grep -q 'building without the Chromium engine' <<<"$out"; then
    printf '%s: still warned and built without CEF:\n%s\n' "$1" "$out" >&2; exit 1
  fi
}

# --optional alone (dev builds, PR compiles): warn, print nothing, exit 0, as before.
run -- --optional
[[ "$status" == 0 ]] && grep -q 'warning: CEF unavailable: archive .* has no' <<<"$out" ||
  { printf 'optional mode changed (exit %s):\n%s\n' "$status" "$out" >&2; exit 1; }
# --required: the bad pin fails at the fetch.
run -- --required
expect_required_error required "has no $version/Chromium Embedded Framework.framework"
# --required wins over --optional in either order.
run -- --optional --required
expect_required_error optional-then-required "has no $version"
run -- --required --optional
expect_required_error required-then-optional "has no $version"
# A GitHub annotation on Actions.
run GITHUB_ACTIONS=true -- --required
grep -q '^::error title=CEF pin unusable' <<<"$out" || { printf 'no ::error annotation:\n%s\n' "$out" >&2; exit 1; }
# CMUX_NEXT_SKIP_CEF=1 skips without --required and fails with it.
run CMUX_NEXT_SKIP_CEF=1 --
[[ "$status" == 0 ]] && grep -q 'skipping CEF' <<<"$out" || { printf 'skip changed:\n%s\n' "$out" >&2; exit 1; }
run CMUX_NEXT_SKIP_CEF=1 -- --required
expect_required_error skip-required "CMUX_NEXT_SKIP_CEF=1 is set"
# No source at all (no store, R2, GitHub): the same named failure.
run CMUX_CEF_NO_STORE=1 -- --required
expect_required_error no-source "could not download a verified $version-macos-arm64.tar.xz"
# A good pin still succeeds under --required and prints the cache folder.
rm -rf "$TMP/pkg/other-version"; mkdir -p "$TMP/pkg/$version/Chromium Embedded Framework.framework" "$TMP/pkg/$version/include"
echo engine > "$TMP/pkg/$version/Chromium Embedded Framework.framework/engine"
tar -cJf "$TMP/serve" -C "$TMP/pkg" "$version"
sha=$(shasum -a 256 "$TMP/serve" | awk '{print $1}')
sed -i.bak -E "s/\"sha256\": \"[0-9a-f]+\"/\"sha256\": \"$sha\"/" "$TMP/manifest.json"
pkill_server() { kill "$server_pid" 2>/dev/null || true; wait "$server_pid" 2>/dev/null || true; rm -f "$TMP/port"; }
pkill_server
python3 "$TMP/server.py" "$TMP" "$sha" & server_pid=$!
for _ in $(seq 50); do [[ -s "$TMP/port" ]] && break; sleep 0.1; done
port=$(cat "$TMP/port")
run -- --required
[[ "$status" == 0 && "$(tail -n 1 <<<"$out")" == "$TMP/cache$n/$version" ]] ||
  { printf 'a good pin failed under --required (exit %s):\n%s\n' "$status" "$out" >&2; exit 1; }
printf 'ensure-cef required tests: ok\n'
