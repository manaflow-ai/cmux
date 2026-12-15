#!/usr/bin/env bash
# Exercises scripts/ci/r2-cache.sh against a local object server: save, exact
# restore, prefix restore, misses, and the failure paths that must stay misses.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT_DIR/scripts/ci/r2-cache.sh"
WORK="$(mktemp -d)"
SERVER_PID=""
cleanup() {
  if [[ -n "$SERVER_PID" ]]; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

mkfifo "$WORK/ready"
python3 - "$WORK/store" "$WORK/ready" <<'PY' &
import hashlib, http.server, os, sys, threading
store, ready = sys.argv[1], sys.argv[2]
os.makedirs(store, exist_ok=True)
metadata = {}
lock = threading.Lock()
class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def target(self): return os.path.join(store, self.path.lstrip("/"))
    def do_PUT(self):
        if "AWS4-HMAC-SHA256" not in self.headers.get("Authorization", ""):
            self.send_response(403); self.end_headers(); return
        body = self.rfile.read(int(self.headers["Content-Length"]))
        with lock:
            target = self.target()
            exists = os.path.isfile(target)
            etag = '"' + hashlib.md5(open(target, "rb").read()).hexdigest() + '"' if exists else None
            if (self.headers.get("If-None-Match") == "*" and exists) or (self.headers.get("If-Match") and self.headers["If-Match"] != etag):
                self.send_response(412); self.end_headers(); return
            # Deterministic fault injection exercises repair and CAS retries.
            if "/latest/" in target:
                for marker, code in [("fail-pointer", 403), ("race-pointer", 412)]:
                    control = os.path.join(store, marker)
                    if os.path.exists(control):
                        os.unlink(control)
                        self.send_response(code); self.end_headers(); return
            os.makedirs(os.path.dirname(target), exist_ok=True)
            with open(target, "wb") as out: out.write(body)
            metadata[target] = self.headers.get("x-amz-meta-generation", "0")
            self.send_response(200); self.end_headers()
    def serve(self, with_body):
        if not os.path.isfile(self.target()):
            self.send_response(404); self.end_headers(); return
        data = open(self.target(), "rb").read()
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("ETag", '"' + hashlib.md5(data).hexdigest() + '"')
        self.send_header("x-amz-meta-generation", metadata.get(self.target(), "0"))
        self.end_headers()
        stall = os.path.join(store, "stall-archive")
        if with_body and "/objects/" in self.target() and os.path.exists(stall):
            os.unlink(stall)
            self.wfile.write(data[:len(data) // 2])
            self.wfile.flush()
            threading.Event().wait(10)
            return
        if with_body: self.wfile.write(data)
    def do_GET(self): self.serve(True)
    def do_HEAD(self): self.serve(False)
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(ready, "w") as out: out.write(str(server.server_address[1]))
server.serve_forever()
PY
SERVER_PID=$!
PORT="$(cat "$WORK/ready")"

export RUNNER_OS=TestOS RUNNER_ARCH=TestArch GITHUB_RUN_ID=10
export CI_CACHE_R2_PUBLIC_URL="http://127.0.0.1:$PORT/bucket"
export CI_CACHE_R2_ENDPOINT="http://127.0.0.1:$PORT"
export CI_CACHE_R2_BUCKET="bucket"
export AWS_ACCESS_KEY_ID="test-id" AWS_SECRET_ACCESS_KEY="test-secret"
NS="$WORK/store/bucket/v1/TestOS-TestArch"

fail() { echo "FAIL: $1"; exit 1; }
output_of() { GITHUB_OUTPUT="$WORK/out" bash "$SCRIPT" "$@" >"$WORK/log" 2>&1; local rc=$?; cat "$WORK/out" 2>/dev/null; : > "$WORK/out"; return $rc; }

mkdir -p "$WORK/src/nested"
echo alpha > "$WORK/src/a.txt"
echo beta > "$WORK/src/nested/b.txt"

out="$(output_of restore "$WORK/dst" spm-one spm-)"
[[ "$out" == "cache-hit=false" ]] || fail "an empty store must be a miss, got: $out"
[[ ! -e "$WORK/dst" ]] || fail "a miss must not create the directory"
echo "PASS: an empty store is a miss"

output_of save "$WORK/src" family-tool-one >/dev/null
ls "$NS/objects/" | grep -q '^family-tool-one\.tar\.' || fail "save did not upload the object"
[[ "$(cat "$NS/latest/family-")" == "family-tool-one" && "$(cat "$NS/latest/family-tool-")" == "family-tool-one" ]] \
  || fail "save must write one pointer per dash-terminated prefix"
echo "PASS: save uploads the archive and its prefix pointers"

out="$(output_of restore "$WORK/dst" family-tool-one family-tool-)"
grep -q '^cache-hit=true$' <<<"$out" || fail "an exact key must report a hit, got: $out"
diff -r "$WORK/src" "$WORK/dst" >/dev/null || fail "restored contents differ"
echo "PASS: an exact key restores the same files and reports a hit"

# A directory that is a mountpoint (a shared cache mounted over a read-only base) already holds its contents:
# the restore must be a miss and leave no staging copy beside it.
mkdir -p "$WORK/fakebin" "$WORK/mounted"
printf '#!/bin/sh\n[ "$1" = -q ] && shift\n[ "$1" = "%s" ]\n' "$WORK/mounted" > "$WORK/fakebin/mountpoint"
chmod +x "$WORK/fakebin/mountpoint"
out="$(PATH="$WORK/fakebin:$PATH" output_of restore "$WORK/mounted" family-tool-one family-tool-)"
[[ "$out" == "cache-hit=false" ]] || fail "a mounted cache directory must not be restored over, got: $out"
[[ -z "$(ls -A "$WORK/mounted")" ]] || fail "a mounted cache directory was written to"
! compgen -G "$WORK/mounted.r2-restoring.*" >/dev/null || fail "a mounted cache directory left a staging copy"
echo "PASS: R2 restore leaves a mounted cache directory alone"

rm -rf "$WORK/dst"
out="$(output_of restore "$WORK/dst" family-tool-two family-tool-)"
grep -q '^cache-hit=false$' <<<"$out" || fail "a prefix match is not an exact hit, got: $out"
grep -q '^cache-matched-key=family-tool-one$' <<<"$out" || fail "a prefix match must name the key it restored, got: $out"
diff -r "$WORK/src" "$WORK/dst" >/dev/null || fail "prefix-restored contents differ"
echo "PASS: a prefix restores the newest key without claiming an exact hit"

# A partial download must not consume a second budget for a retry or prefix hit.
mkdir -p "$WORK/bounded" "$WORK/bounded-tmp"
echo keep > "$WORK/bounded/sentinel"
: > "$WORK/store/stall-archive"
out="$(CI_CACHE_R2_RESTORE_FETCH_TIMEOUT_SECONDS=3 TMPDIR="$WORK/bounded-tmp" \
  output_of restore "$WORK/bounded" family-tool-one family-tool-)"
[[ ! -e "$WORK/store/stall-archive" ]] || fail "the stalled archive was never requested"
[[ "$out" == "cache-hit=false" ]] || fail "an expired fetch budget must be a miss, got: $out"
grep -q 'restore fetch budget of 3s exhausted' "$WORK/log" || fail "the timeout was not reported"
[[ "$(cat "$WORK/bounded/sentinel")" == keep && ! -e "$WORK/bounded/a.txt" ]] || fail "timeout changed the target"
[[ -z "$(ls -A "$WORK/bounded-tmp")" ]] || fail "timeout left partial downloads"
echo "PASS: a stalled download and fallback share a deadline and preserve the target"

# The real SwiftPM keys get a bound even when the workflow sets no override.
mkdir -p "$WORK/record"
cat > "$WORK/record/python3" <<SH
#!/usr/bin/env bash
if [[ "\$1" == */run_with_timeout.py && "\$2" == --timeout-seconds ]]; then echo "\$3" >> "$WORK/budgets"; fi
exec "$(command -v python3)" "\$@"
SH
chmod +x "$WORK/record/python3"
for cache_key in spm-one swiftpm-manifests-v1-one; do
  : > "$WORK/budgets"
  output_of save "$WORK/src" "$cache_key" >/dev/null
  out="$(CI_CACHE_R2_RESTORE_FETCH_TIMEOUT_SECONDS= PATH="$WORK/record:$PATH" output_of restore "$WORK/swift" "$cache_key")"
  [[ "$out" == *"cache-hit=true"* ]] || fail "a bounded $cache_key restore must still hit"
  budget="$(head -n 1 "$WORK/budgets")"
  [[ -n "$budget" ]] && (( budget > 0 && budget <= 420 )) || fail "$cache_key has no bounded fetch"
done
echo "PASS: SwiftPM source and manifest restores have a default fetch deadline"

# Extra tar padding must be consumed so a successful extraction cannot send
# SIGPIPE to the decompressor under pipefail (notably with macOS bsdtar).
if command -v zstd >/dev/null 2>&1; then
  tar -cf "$WORK/padded.tar" -C "$WORK/src" .
  dd if=/dev/zero bs=1024 count=256 >> "$WORK/padded.tar" 2>/dev/null
  zstd -q "$WORK/padded.tar" -o "$NS/objects/padded-one.tar.zst"
  out="$(output_of restore "$WORK/dst" padded-one)"
  grep -q '^cache-hit=true$' <<<"$out" || fail "a padded archive must restore successfully"
  diff -r "$WORK/src" "$WORK/dst" >/dev/null || fail "padded archive contents differ"
  echo "PASS: padded archives restore without decompressor SIGPIPE"
fi

# DerivedData seeds and compilation caches repeat content far apart (module
# copies, duplicated objects). Saves use a 128 MiB window (--long=27), which
# shrank real seeds by 27% and the compilation cache by 33%, and which a plain
# `zstd -d` still reads without --long or --memory.
if command -v zstd >/dev/null 2>&1; then
  mkdir -p "$WORK/far/x"
  head -c 6000000 /dev/urandom > "$WORK/far/a.bin"
  head -c 4000000 /dev/urandom > "$WORK/far/x/gap.bin"
  cp "$WORK/far/a.bin" "$WORK/far/x/z.bin"
  output_of save "$WORK/far" far-one >/dev/null
  size="$(wc -c < "$NS/objects/far-one.tar.zst")"
  (( size < 11000000 )) || fail "repeats 10 MB apart must compress once, archive is $size bytes"
  zstd -q -t "$NS/objects/far-one.tar.zst" || fail "a plain zstd must read the long-window archive"
  rm -rf "$WORK/dst"
  out="$(output_of restore "$WORK/dst" far-one)"
  grep -q '^cache-hit=true$' <<<"$out" || fail "a long-window archive must restore, got: $out"
  diff -r "$WORK/far" "$WORK/dst" >/dev/null || fail "long-window archive contents differ"
  echo "PASS: saves find repeats beyond the default window and restore with plain zstd"
fi

before="$(ls -l "$NS/objects/")"
output_of save "$WORK/src" family-tool-one >/dev/null
grep -q "already exists" "$WORK/log" || fail "saving an existing key must be skipped"
[[ "$before" == "$(ls -l "$NS/objects/")" ]] || fail "saving an existing key must not rewrite it"
echo "PASS: an existing key is not saved again"

# Retrying a save repairs a failed pointer without re-uploading its archive.
touch "$WORK/store/fail-pointer"
output_of save "$WORK/src" repair-one >/dev/null
[[ ! -f "$NS/latest/repair-" ]] || fail "the injected pointer failure did not occur"
output_of save "$WORK/src" repair-one >/dev/null
[[ "$(cat "$NS/latest/repair-")" == "repair-one" ]] || fail "an existing archive must repair a missing pointer"
echo "PASS: an existing archive repairs failed pointer publication"

# A later-finishing older run must not replace a newer run's pointer.
GITHUB_RUN_ID=30 output_of save "$WORK/src" order-new >/dev/null
GITHUB_RUN_ID=20 output_of save "$WORK/src" order-old >/dev/null
[[ "$(cat "$NS/latest/order-")" == "order-new" ]] || fail "an older run regressed a newer pointer"
# An existing object retains its original generation on a later retry.
GITHUB_RUN_ID=40 output_of save "$WORK/src" order-old >/dev/null
[[ "$(cat "$NS/latest/order-")" == "order-new" ]] || fail "an old archive was promoted by a later retry"
echo "PASS: out-of-order saves cannot regress pointers"

# Two workflows write the same prefix (nightly.yml and seed-derived-data.yml).
# Their run numbers are separate counters, so a newer seed from the younger
# workflow must still replace a pointer the older, higher-numbered one wrote.
GITHUB_RUN_NUMBER=5872 GITHUB_RUN_ID=35950000000 output_of save "$WORK/src" cross-nightly >/dev/null
GITHUB_RUN_NUMBER=38 GITHUB_RUN_ID=35960000000 output_of save "$WORK/src" cross-seeder >/dev/null
[[ "$(cat "$NS/latest/cross-")" == "cross-seeder" ]] || fail "a newer run of another workflow was ignored"
grep -q "pointer cross- names a newer save" "$WORK/log" && fail "the newer save reported itself as older"
GITHUB_RUN_NUMBER=5873 GITHUB_RUN_ID=35955000000 output_of save "$WORK/src" cross-late >/dev/null
[[ "$(cat "$NS/latest/cross-")" == "cross-seeder" ]] || fail "an older run of another workflow regressed the pointer"
grep -q "pointer cross- names a newer save" "$WORK/log" || fail "a pointer left in place must say so"
echo "PASS: pointers order saves across workflows"

touch "$WORK/store/race-pointer"
output_of save "$WORK/src" race-one >/dev/null
[[ "$(cat "$NS/latest/race-")" == "race-one" ]] || fail "a conditional write conflict must retry"
echo "PASS: conditional pointer conflicts retry"

echo "other-thing" > "$NS/latest/family-tool-"
rm -rf "$WORK/dst"
out="$(output_of restore "$WORK/dst" family-tool-three family-tool-)"
[[ "$out" == "cache-hit=false" && ! -e "$WORK/dst" ]] || fail "a pointer outside its prefix must be ignored, got: $out"
echo "PASS: a pointer that names a key outside its prefix is ignored"

for object in "$NS"/objects/family-tool-one.tar.*; do echo "not an archive" > "$object"; done
echo "family-tool-one" > "$NS/latest/family-tool-"
out="$(output_of restore "$WORK/dst" family-tool-one family-tool-)" || fail "a corrupt archive must not fail the job"
[[ "$out" == "cache-hit=false" && ! -e "$WORK/dst" ]] || fail "a corrupt archive must be a clean miss, got: $out"
echo "PASS: a corrupt archive is a miss and leaves no partial directory"

if output_of restore "$WORK/dst" 'bad/key' >/dev/null; then fail "a key with a slash must be rejected"; fi
echo "PASS: keys outside [A-Za-z0-9._-] are rejected"

# The site's LAN cache host, through the mini's glaeda broker (a Unix socket): an archive comes from it
# first; its miss is the bucket's miss; any other answer falls through to the bucket.
lan_dir="$(mktemp -d /tmp/r2lan.XXXXXX)"
mkfifo "$WORK/lan-ready"
python3 - "$lan_dir/fetch.sock" "$WORK/lan-ready" "$WORK/lan-log" "$WORK/lan-src" <<'PY' &
import json, os, shutil, socket, sys, threading
path, ready, log, src = sys.argv[1:]
server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
server.bind(path); server.listen(4)
open(ready, "w").write("ok")
while True:
    conn, _ = server.accept()
    request = json.loads(conn.makefile().readline())
    open(log, "a").write(json.dumps(request) + "\n")
    mode = open(os.path.join(src, "mode")).read().strip()
    if mode == "stall":
        threading.Event().wait(10)
        conn.close()
        continue
    if mode == "hit":
        shutil.copy(os.path.join(src, "archive"), request["dest"])
        answer = {"code": 0, "record": {"bytes": os.path.getsize(request["dest"]), "seconds": 0.1, "wait_seconds": 0}}
    elif mode == "miss":
        answer = {"code": 3, "record": {"reason": "not in the bucket"}}
    elif mode == "old":
        answer = {"code": 1, "record": {"tool": "glaeda-lan-fetch", "error": "bad request"}}
    else:
        answer = {"code": 1, "record": {"error": "host down"}}
    conn.sendall((json.dumps(answer) + "\n").encode()); conn.close()
PY
LAN_PID=$!
mkdir -p "$WORK/lan-src"
cat "$WORK/lan-ready" >/dev/null
rm -rf "$WORK/src" "$WORK/dst"; mkdir -p "$WORK/src"; echo lan > "$WORK/src/f.txt"
output_of save "$WORK/src" lan-one >/dev/null
lan_object="$(cd "$NS/objects" && ls lan-one.tar.*)"
mkdir -p "$WORK/lan-copy"; echo from-lan > "$WORK/lan-copy/f.txt"
if [[ "$lan_object" == *.tar.zst ]]; then tar -cf - -C "$WORK/lan-copy" . | zstd -q -o "$WORK/lan-src/archive"
else tar -czf "$WORK/lan-src/archive" -C "$WORK/lan-copy" .; fi
export CMUX_LAN_CACHE_SOCKET="$lan_dir/fetch.sock"
# lan_cache_fetch.py takes only an https bucket; the local test server is http, so pretend for it.
lan_shim="$WORK/shim"; mkdir -p "$lan_shim"
real_python="$(command -v python3)"  # resolved before the shim goes first on PATH
cat > "$lan_shim/python3" <<SH
#!/usr/bin/env bash
if [[ "\$1" == *lan_cache_fetch.py ]]; then set -- "\$1" "https://ci-cache.example" "\${@:3}"; fi
exec "$real_python" "\$@"
SH
chmod +x "$lan_shim/python3"
echo hit > "$WORK/lan-src/mode"
out="$(PATH="$lan_shim:$PATH" output_of restore "$WORK/dst" lan-one)"
[[ "$out" == *"cache-hit=true"* && "$(cat "$WORK/dst/f.txt")" == from-lan ]] || fail "a LAN hit must restore its copy, got: $out"
grep -q '"verb": "cache"' "$WORK/lan-log" && grep -q "\"file\": \"$lan_object\"" "$WORK/lan-log" || fail "the broker was not asked for the object"
echo down > "$WORK/lan-src/mode"; rm -rf "$WORK/dst"
out="$(PATH="$lan_shim:$PATH" output_of restore "$WORK/dst" lan-one)"
[[ "$out" == *"cache-hit=true"* && "$(cat "$WORK/dst/f.txt")" == lan ]] || fail "a down LAN host must fall back to the bucket, got: $out"
# A broker without the cache verb (an older glaeda) falls through to the bucket and warns, once per job.
echo old > "$WORK/lan-src/mode"; rm -rf "$WORK/dst"; warn_tmp="$(mktemp -d "$WORK/rt.XXXXXX")"
out="$(RUNNER_TEMP="$warn_tmp" PATH="$lan_shim:$PATH" output_of restore "$WORK/dst" lan-one)"
[[ "$out" == *"cache-hit=true"* && "$(cat "$WORK/dst/f.txt")" == lan ]] || fail "an old broker must fall back to the bucket, got: $out"
grep -q '^::warning title=LAN cache unused::' "$WORK/log" || fail "an old broker must warn, log: $(cat "$WORK/log")"
rm -rf "$WORK/dst"
out="$(RUNNER_TEMP="$warn_tmp" PATH="$lan_shim:$PATH" output_of restore "$WORK/dst" lan-one)"
[[ "$out" == *"cache-hit=true"* ]] || fail "a second old-broker restore must still hit the bucket, got: $out"
grep -q '::warning' "$WORK/log" && fail "the old-broker warning must show once per job, log: $(cat "$WORK/log")"
echo miss > "$WORK/lan-src/mode"; rm -rf "$WORK/dst"
out="$(PATH="$lan_shim:$PATH" output_of restore "$WORK/dst" lan-one)"
[[ "$out" == "cache-hit=false" ]] || fail "the LAN host's miss is the bucket's miss, got: $out"
echo stall > "$WORK/lan-src/mode"
: > "$WORK/lan-log"
out="$(CI_CACHE_R2_RESTORE_FETCH_TIMEOUT_SECONDS=3 TMPDIR="$WORK/bounded-tmp" PATH="$lan_shim:$PATH" \
  output_of restore "$WORK/bounded" lan-one lan-)"
[[ -s "$WORK/lan-log" ]] || fail "the stalled broker was never asked"
[[ "$out" == "cache-hit=false" ]] || fail "the bucket got a fresh budget after the broker stalled, got: $out"
grep -q 'restore fetch budget of 3s exhausted' "$WORK/log" || fail "the broker timeout was not reported"
[[ "$(cat "$WORK/bounded/sentinel")" == keep ]] || fail "broker timeout changed the target"
[[ -z "$(ls -A "$WORK/bounded-tmp")" ]] || fail "broker timeout left temporary files"
echo "PASS: a stalled LAN cache cannot consume the job's remaining time"
kill "$LAN_PID" 2>/dev/null || true; wait "$LAN_PID" 2>/dev/null || true
rm -rf "$lan_dir"; unset CMUX_LAN_CACHE_SOCKET
echo "PASS: archives come from the LAN cache host first and fall back to the bucket"

unset AWS_SECRET_ACCESS_KEY
output_of save "$WORK/src" family-tool-four >/dev/null || fail "a save without credentials must not fail the job"
ls "$NS/objects/" | grep -q '^family-tool-four' && fail "a save without credentials must upload nothing"
echo "PASS: a save without credentials warns and uploads nothing"
