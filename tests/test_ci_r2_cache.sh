#!/usr/bin/env bash
# Exercises scripts/ci/r2-cache.sh against a local object server: save, exact
# restore, prefix restore, misses, and the failure paths that must stay misses.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT_DIR/scripts/ci/r2-cache.sh"
WORK="$(mktemp -d)"
SERVER_PID=""
BG_PIDS=()
cleanup() {
  for pid in "${BG_PIDS[@]:-}"; do
    [[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true
  done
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
            # Deterministic fault injection exercises repair and CAS retries (main namespace only).
            if "/TestOS-TestArch/latest/" in target:
                for marker, code in [("fail-pointer", 403), ("race-pointer", 412)]:
                    control = os.path.join(store, marker)
                    if os.path.exists(control):
                        os.unlink(control)
                        self.send_response(code); self.end_headers(); return
            # A dropped connection, before or after the bucket kept the upload: curl reports HTTP 000.
            drop = None
            if "/objects/" in target:
                key_stem = os.path.basename(target).split(".", 1)[0]
                for marker in ("drop-archive", "keep-then-drop-archive"):
                    for candidate in (f"{marker}.{key_stem}", marker):
                        control = os.path.join(store, candidate)
                        if os.path.exists(control):
                            os.unlink(control)
                            drop = marker
                            break
                    if drop:
                        break
            if drop == "drop-archive":
                self.close_connection = True; return
            os.makedirs(os.path.dirname(target), exist_ok=True)
            with open(target, "wb") as out: out.write(body)
            metadata[target] = self.headers.get("x-amz-meta-generation", "0")
            if drop:
                self.close_connection = True; return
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
        # A download that stalls once mid-body (the bucket or the path to it going quiet) holds the socket open.
        if with_body and "/objects/" in self.target():
            key_stem = os.path.basename(self.target()).split(".", 1)[0]
            stalled = False
            with lock:
                for candidate in (f"stall-archive.{key_stem}", "stall-archive"):
                    control = os.path.join(store, candidate)
                    if os.path.exists(control):
                        os.unlink(control)
                        stalled = True
                        break
            if stalled:
                self.wfile.write(data[:len(data) // 2]); self.wfile.flush()
                threading.Event().wait(30)
                return
        if with_body: self.wfile.write(data)
    def do_GET(self): self.serve(True)
    def do_HEAD(self): self.serve(False)
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
server.daemon_threads = True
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
output_of() {
  local out_file="${R2_OUT:-$WORK/out}" log_file="${R2_LOG:-$WORK/log}"
  : > "$out_file"
  GITHUB_OUTPUT="$out_file" bash "$SCRIPT" "$@" >"$log_file" 2>&1
  local rc=$?
  cat "$out_file" 2>/dev/null || true
  : > "$out_file"
  return $rc
}

# Start the 4 multi-second fault/stall/drop cases concurrently in isolated subshells under a
# dedicated RUNNER_OS namespace so their stall/retry waits overlap with the fast checks below
# without touching $NS/objects/ or main-namespace pointer fault markers.
BG_NS="$WORK/store/bucket/v1/TestOSBg-TestArch"
mkdir -p "$WORK/bg-src/nested"
echo alpha > "$WORK/bg-src/a.txt"
echo beta > "$WORK/bg-src/nested/b.txt"
head -c 2000000 /dev/urandom > "$WORK/bg-src/big.bin"

(
  set -euo pipefail
  export RUNNER_OS=TestOSBg
  w="$WORK/bg-stall-retry"; mkdir -p "$w/src/nested"
  cp "$WORK/bg-src/a.txt" "$w/src/a.txt"
  cp "$WORK/bg-src/nested/b.txt" "$w/src/nested/b.txt"
  cp "$WORK/bg-src/big.bin" "$w/src/big.bin"
  export R2_OUT="$w/out" R2_LOG="$w/log"
  output_of save "$w/src" stall-one >/dev/null
  : > "$WORK/store/stall-archive.stall-one"
  started=$SECONDS
  out="$(R2_CACHE_STALL_S=2 output_of restore "$w/dst" stall-one)"
  elapsed=$((SECONDS - started))
  grep -q '^cache-hit=true$' <<<"$out" || fail "a download that stalled once must restore on its retry, got: $out, log: $(cat "$w/log")"
  [[ -f "$w/dst/big.bin" ]] || fail "the retried restore must hold the whole archive"
  ((elapsed < 20)) || fail "a stall must be cut in seconds, not waited out (${elapsed} s)"
  [[ ! -e "$WORK/store/stall-archive.stall-one" ]] || fail "the stall was never served"
  echo "PASS: a stalled download is cut and retried (${elapsed} s)"
) >"$WORK/bg-stall-retry.stdout" 2>&1 &
BG_STALL_RETRY=$!; BG_PIDS+=("$BG_STALL_RETRY")

(
  set -euo pipefail
  export RUNNER_OS=TestOSBg
  w="$WORK/bg-stall-budget"; mkdir -p "$w/src/nested" "$w/dst" "$w/bounded-tmp"
  cp "$WORK/bg-src/a.txt" "$w/src/a.txt"
  cp "$WORK/bg-src/nested/b.txt" "$w/src/nested/b.txt"
  cp "$WORK/bg-src/big.bin" "$w/src/big.bin"
  export R2_OUT="$w/out" R2_LOG="$w/log"
  output_of save "$w/src" stallbudget-one >/dev/null
  echo keep > "$w/dst/sentinel"
  : > "$WORK/store/stall-archive.stallbudget-one"
  started=$SECONDS
  out="$(CI_CACHE_R2_RESTORE_FETCH_TIMEOUT_SECONDS=6 TMPDIR="$w/bounded-tmp" output_of restore "$w/dst" stallbudget-one stallbudget-)"
  elapsed=$((SECONDS - started))
  [[ "$out" == "cache-hit=false" ]] || fail "an expired fetch budget must report a miss, got: $out"
  grep -q 'restore fetch budget of 6s exhausted' "$w/log" || fail "an expired budget must explain the miss"
  [[ ! -e "$WORK/store/stall-archive.stallbudget-one" ]] || fail "the bounded stall was never served"
  [[ "$(cat "$w/dst/sentinel")" == keep && ! -e "$w/dst/big.bin" ]] || fail "an expired budget changed the target"
  [[ -z "$(ls -A "$w/bounded-tmp")" ]] || fail "an expired budget left temporary downloads"
  ((elapsed < 20)) || fail "the budget must cover the direct transfer and prefix fallback (${elapsed} s)"
  echo "PASS: the fetch deadline preserves the target and cleans up a partial download (${elapsed} s)"
) >"$WORK/bg-stall-budget.stdout" 2>&1 &
BG_STALL_BUDGET=$!; BG_PIDS+=("$BG_STALL_BUDGET")

(
  set -euo pipefail
  export RUNNER_OS=TestOSBg
  w="$WORK/bg-dropped-once"; mkdir -p "$w/src/nested"
  cp "$WORK/bg-src/a.txt" "$w/src/a.txt"
  cp "$WORK/bg-src/nested/b.txt" "$w/src/nested/b.txt"
  export R2_OUT="$w/out" R2_LOG="$w/log"
  touch "$WORK/store/drop-archive.dropped-once"
  output_of save "$w/src" dropped-once >/dev/null
  grep -q 'attempt 1 got HTTP 000; retrying' "$w/log" || fail "a dropped upload must be retried: $(cat "$w/log")"
  grep -q 'r2-cache: saved dropped-once' "$w/log" || fail "a retried upload must publish: $(cat "$w/log")"
  [[ "$(cat "$BG_NS/latest/dropped-")" == "dropped-once" ]] || fail "a retried upload must write its pointers"
) >"$WORK/bg-dropped-once.stdout" 2>&1 &
BG_DROPPED_ONCE=$!; BG_PIDS+=("$BG_DROPPED_ONCE")

(
  set -euo pipefail
  export RUNNER_OS=TestOSBg
  w="$WORK/bg-kept-dropped"; mkdir -p "$w/src/nested"
  cp "$WORK/bg-src/a.txt" "$w/src/a.txt"
  cp "$WORK/bg-src/nested/b.txt" "$w/src/nested/b.txt"
  export R2_OUT="$w/out" R2_LOG="$w/log"
  touch "$WORK/store/keep-then-drop-archive.kept-dropped"
  output_of save "$w/src" kept-dropped >/dev/null
  grep -q 'r2-cache: saved kept-dropped' "$w/log" || fail "an upload kept before the drop must publish: $(cat "$w/log")"
  [[ "$(cat "$BG_NS/latest/kept-")" == "kept-dropped" ]] || fail "an upload kept before the drop must write its pointers"
) >"$WORK/bg-kept-dropped.stdout" 2>&1 &
BG_KEPT_DROPPED=$!; BG_PIDS+=("$BG_KEPT_DROPPED")

# Exercise the real multipart part function with a local transport stub. A
# multi-part archive is large enough to trigger SIGPIPE in the old tail | head
# pipeline; a shortened archive must never upload an incomplete range.
(
  set -euo pipefail
  sed -n '/^upload_part() {/,/^# Prints the HTTP status:/p' "$SCRIPT" > "$WORK/upload_part.sh"
  source "$WORK/upload_part.sh"
  part_work="$WORK/multipart-ranges"
  mkdir -p "$part_work"
  part_bytes=5242880
  request() {
    [[ "$1" == --dump-header && "$3" == -T ]]
    cp "$4" "$4.uploaded"
    printf 'etag: "test"\n' > "$2"
    printf '200'
  }
  header() { printf '"test"'; }
  python3 - "$part_work" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
parts = [bytes([i]) * n for i, n in enumerate((5242880, 5242880, 5242880, 2097152), 1)]
(p / "archive").write_bytes(b"".join(parts))
for i, part in enumerate(parts, 1):
    (p / f"expected.{i}").write_bytes(part)
PY
  size=$(wc -c < "$part_work/archive" | tr -d ' ')
  for n in 1 2 3 4; do
    upload_part "$part_work/archive" https://example.invalid q "$part_work" "$n" "$(((n - 1) * part_bytes))" "$size" &
  done
  wait
  for n in 1 2 3 4; do
    cmp "$part_work/part.$n.uploaded" "$part_work/expected.$n"
    [[ "$(cat "$part_work/part.$n.result")" == '200 "test"' ]]
    [[ ! -e "$part_work/part.$n" ]]
  done
  rm -f "$part_work/part.4.uploaded" "$part_work/part.4.result"
  python3 - "$part_work/archive" <<'PY'
import os, sys
os.truncate(sys.argv[1], 16 * 1024 * 1024)
PY
  upload_part "$part_work/archive" https://example.invalid q "$part_work" 4 "$((3 * part_bytes))" "$size"
  [[ "$(cat "$part_work/part.4.result")" == 000 && ! -e "$part_work/part.4.uploaded" && ! -e "$part_work/part.4" ]]
)
echo "PASS: multipart ranges are exact under pipefail; short input never reaches transport"

# A failed batch must stop the upload before scheduling any later batch.
# Exercise the real coordinator with a deterministic transport/worker stub.
(
  set -euo pipefail
  sed -n '/^multipart_upload() {/,/^publish_pointer() {/p' "$SCRIPT" | sed '$d' > "$WORK/multipart_upload.sh"
  source "$WORK/multipart_upload.sh"
  part_bytes=5
  part_jobs=2
  printf 'abcdefghijklmnopqrstuvwxyz' > "$WORK/multipart-batches"
  request_to() {
    local dest="$1"
    case "$dest" in
      */create.xml) printf '<UploadId>fixture</UploadId>\n' > "$dest"; printf 200 ;;
      */completed.xml) printf 'complete\n' >> "$case_work/operations"; printf '<CompleteMultipartUploadResult/>' > "$dest"; printf 200 ;;
      *) return 1 ;;
    esac
  }
  request() {
    [[ "$1 $2" == "-X DELETE" ]] || return 1
    printf 'abort\n' >> "$case_work/operations"
  }
  upload_part() {
    local work="$4" n="$5"
    touch "$work/launched.$n"
    if [[ "$n" == "$failed_part" ]]; then
      case "$failure" in
        http) printf '403\n' > "$work/part.$n.result" ;;
        missing) return 0 ;;
        etag) printf '200 \n' > "$work/part.$n.result" ;;
      esac
    else
      printf '200 "part-%s"\n' "$n" > "$work/part.$n.result"
    fi
  }
  for scenario in first missing etag later success; do
    case_work="$WORK/batch-$scenario"
    mkdir -p "$case_work"
    : > "$case_work/operations"
    case "$scenario" in
      first) failed_part=1; failure=http; expected=403; launched=2 ;;
      missing) failed_part=2; failure=missing; expected=000; launched=2 ;;
      etag) failed_part=1; failure=etag; expected=000; launched=2 ;;
      later) failed_part=3; failure=http; expected=403; launched=4 ;;
      success) failed_part=0; failure=none; expected=200; launched=6 ;;
    esac
    result="$(multipart_upload "$WORK/multipart-batches" https://example.invalid 1 "$case_work")"
    [[ "$result" == "$expected" ]] || fail "$scenario: unexpected multipart status $result"
    count="$(find "$case_work" -name 'launched.*' | wc -l | tr -d ' ')"
    [[ "$count" == "$launched" ]] || fail "$scenario: launched $count parts, wanted $launched"
    if [[ "$scenario" == success ]]; then
      [[ "$(cat "$case_work/operations")" == complete ]] || fail "successful batch did not complete exactly once"
      python3 - "$case_work/complete.xml" <<'PY'
import sys
import xml.etree.ElementTree as ET
parts = ET.parse(sys.argv[1]).getroot()
assert [(int(p.findtext("PartNumber")), p.findtext("ETag")) for p in parts] == [
    (n, f'"part-{n}"') for n in range(1, 7)
]
PY
    else
      [[ "$(cat "$case_work/operations")" == abort ]] || fail "$scenario: upload not aborted exactly once"
    fi
  done
)
echo "PASS: multipart stops after a failed batch and only completes verified receipts"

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

# A persistent nightly cache is linked into the workspace. A populated target
# must win over a remote seed, and an empty target may be seeded without
# unlinking the workspace path.
rm -rf "$WORK/persistent" "$WORK/linked"
mkdir -p "$WORK/persistent"
echo local > "$WORK/persistent/local.txt"
ln -s "$WORK/persistent" "$WORK/linked"
out="$(output_of restore "$WORK/linked" family-tool-one family-tool-)"
[[ "$out" == "cache-hit=false" ]] || fail "a populated cache symlink must not be replaced, got: $out"
[[ -L "$WORK/linked" && -f "$WORK/persistent/local.txt" ]] || fail "a populated cache symlink was removed"
rm -f "$WORK/persistent/local.txt"
out="$(output_of restore "$WORK/linked" family-tool-one family-tool-)"
grep -q '^cache-hit=true$' <<<"$out" || fail "an empty cache symlink must accept a remote seed, got: $out"
[[ -L "$WORK/linked" && -f "$WORK/persistent/a.txt" ]] || fail "a seeded cache symlink was replaced"
echo "PASS: R2 restore preserves and seeds persistent cache symlinks"

rm -rf "$WORK/dst"
out="$(output_of restore "$WORK/dst" family-tool-two family-tool-)"
grep -q '^cache-hit=false$' <<<"$out" || fail "a prefix match is not an exact hit, got: $out"
grep -q '^cache-matched-key=family-tool-one$' <<<"$out" || fail "a prefix match must name the key it restored, got: $out"
diff -r "$WORK/src" "$WORK/dst" >/dev/null || fail "prefix-restored contents differ"
echo "PASS: a prefix restores the newest key without claiming an exact hit"

# Workflows pass a home-relative path (`path: ~/.bun/install/cache`) that no
# shell expanded: the save must read, and the restore write, the real directory.
mkdir -p "$WORK/home/.cache/tool"
echo tilde > "$WORK/home/.cache/tool/t.txt"
HOME="$WORK/home" output_of save "~/.cache/tool" tilde-tool-one >/dev/null
ls "$NS/objects/" | grep -q '^tilde-tool-one\.tar\.' || fail "a ~/ path must save its directory, log: $(cat "$WORK/log")"
rm -rf "$WORK/home/.cache/tool"
out="$(cd "$WORK" && HOME="$WORK/home" output_of restore "~/.cache/tool" tilde-tool-one)"
grep -q '^cache-hit=true$' <<<"$out" || fail "a ~/ path must restore, got: $out"
[[ -f "$WORK/home/.cache/tool/t.txt" && ! -e "$WORK/~" ]] || fail "a ~/ restore must land under HOME, not ./~"
echo "PASS: a ~/ path saves and restores the home directory"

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

# Stalled download retry and bounded fetch deadline are running concurrently in BG_STALL_RETRY and BG_STALL_BUDGET.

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

# Dropped archive upload retries are running concurrently in BG_DROPPED_ONCE and BG_KEPT_DROPPED.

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

# A platform-independent cache (web bundles a Linux job saves and a Mac
# restores) lives under one shared namespace, whatever runner wrote it.
rm -rf "$WORK/src" "$WORK/dst"; mkdir -p "$WORK/src"; echo shared > "$WORK/src/bundle.js"
CI_CACHE_R2_NAMESPACE=any output_of save "$WORK/src" shared-bundle-one >/dev/null || fail "a namespaced save must succeed"
ls "$WORK/store/bucket/v1/any/objects/shared-bundle-one.tar."* >/dev/null 2>&1 || fail "a namespaced save must land under v1/any"
out="$(RUNNER_OS=OtherOS RUNNER_ARCH=OtherArch CI_CACHE_R2_NAMESPACE=any output_of restore "$WORK/dst" shared-bundle-one)"
[[ "$out" == *"cache-hit=true"* && "$(cat "$WORK/dst/bundle.js")" == shared ]] || fail "another OS must restore the shared namespace, got: $out"
out="$(output_of restore "$WORK/dst2" shared-bundle-one)"
[[ "$out" == *"cache-hit=false"* ]] || fail "the runner namespace must not see the shared one, got: $out"
if CI_CACHE_R2_NAMESPACE='../x' output_of restore "$WORK/dst" shared-bundle-one >/dev/null; then fail "a namespace with a slash must be rejected"; fi
echo "PASS: CI_CACHE_R2_NAMESPACE shares one cache across runner platforms"

# The site's LAN cache host, through the mini's glaeda broker (a Unix socket): an archive comes from it
# first; its miss is the bucket's miss; any other answer falls through to the bucket.
lan_dir="$(mktemp -d /tmp/r2lan.XXXXXX)"
mkfifo "$WORK/lan-ready"
python3 - "$lan_dir/fetch.sock" "$WORK/lan-ready" "$WORK/lan-log" "$WORK/lan-src" <<'PY' &
import json, os, shutil, socket, sys
path, ready, log, src = sys.argv[1:]
server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
server.bind(path); server.listen(4)
open(ready, "w").write("ok")
while True:
    conn, _ = server.accept()
    request = json.loads(conn.makefile().readline())
    open(log, "a").write(json.dumps(request) + "\n")
    mode = open(os.path.join(src, "mode")).read().strip()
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
# Once the LAN cache reports unavailable, later extensions and fallback prefixes in the same restore skip it.
: > "$WORK/lan-log"
echo down > "$WORK/lan-src/mode"; rm -rf "$WORK/dst"
out="$(PATH="$lan_shim:$PATH" output_of restore "$WORK/dst" lan-missing lan-)"
[[ "$out" == *"cache-hit=false"* && "$out" == *"cache-matched-key=lan-one"* && "$(cat "$WORK/dst/f.txt")" == lan ]] \
  || fail "a down LAN host must fall back across prefixes to the bucket, got: $out"
lan_calls="$(wc -l < "$WORK/lan-log" | tr -d " ")"
[[ "$lan_calls" == "1" ]] || fail "a down LAN host must be asked once per restore, not $lan_calls times"
# CMUX_LAN_CACHE=0 skips the LAN broker completely without opening the socket.
: > "$WORK/lan-log"
echo hit > "$WORK/lan-src/mode"; rm -rf "$WORK/dst"
out="$(CMUX_LAN_CACHE=0 PATH="$lan_shim:$PATH" output_of restore "$WORK/dst" lan-one)"
[[ "$out" == *"cache-hit=true"* && "$(cat "$WORK/dst/f.txt")" == lan ]] || fail "CMUX_LAN_CACHE=0 must use the bucket, got: $out"
[[ ! -s "$WORK/lan-log" ]] || fail "CMUX_LAN_CACHE=0 must not contact the LAN broker"
kill "$LAN_PID" 2>/dev/null || true; wait "$LAN_PID" 2>/dev/null || true
rm -rf "$lan_dir"; unset CMUX_LAN_CACHE_SOCKET
echo "PASS: archives come from the LAN cache host first and fall back to the bucket"

CI_CACHE_R2_SAVE_HEADROOM_KIB=$((1 << 40)) output_of save "$WORK/src" no-room-one >/dev/null \
  || fail "a save without disk room must not fail the job"
ls "$NS/objects/" | grep -q '^no-room-one' && fail "a save without disk room must upload nothing"
grep -q '::warning::r2-cache: no-room-one not saved' "$WORK/log" || fail "a save without disk room must warn, log: $(cat "$WORK/log")"
ls "$NS/latest/" | grep -q '^no-room-' && fail "a skipped save must publish no pointer"
echo "PASS: a save whose disk lacks room for its archive warns and uploads nothing"

unset AWS_SECRET_ACCESS_KEY
output_of save "$WORK/src" family-tool-four >/dev/null || fail "a save without credentials must not fail the job"
ls "$NS/objects/" | grep -q '^family-tool-four' && fail "a save without credentials must upload nothing"
echo "PASS: a save without credentials warns and uploads nothing"

# A required save (the base's test log pull requests compare against) that writes nothing fails its
# step: from #57363 to #57975 that save had no credentials, went green, and starved every pull request.
CACHE_REQUIRED=true output_of save "$WORK/src" family-tool-five >/dev/null && fail "a required save without credentials must fail"
grep -q '::error::r2-cache: AWS_SECRET_ACCESS_KEY is not set' "$WORK/log" || fail "a required save must say what it lacked, log: $(cat "$WORK/log")"
echo "PASS: a required save without credentials fails"
export AWS_SECRET_ACCESS_KEY="test-secret"
CACHE_REQUIRED=true output_of save "$WORK/missing-dir" family-tool-six >/dev/null && fail "a required save of no directory must fail"
CACHE_REQUIRED=true output_of save "$WORK/src" required-one >/dev/null || fail "a required save that wrote must pass, log: $(cat "$WORK/log")"
[[ "$(cat "$NS/latest/required-")" == "required-one" ]] || fail "a required save must publish its pointers"
touch "$WORK/store/fail-pointer"
CACHE_REQUIRED=true output_of save "$WORK/src" required-two >/dev/null && fail "a required save whose pointer failed must fail: a prefix reader cannot find it"
rm -f "$WORK/store/fail-pointer"
echo "PASS: a required save fails when it saved nothing a reader finds, and passes when it did"

# A staging directory an old restore left inside the cache is neither saved nor, from an archive that has one, restored.
left="$WORK/leftover"; mkdir -p "$left/registry.r2-restoring.30onaS/index" "$left/cache"
echo keep > "$left/cache/crate"; echo junk > "$left/registry.r2-restoring.30onaS/index/big"
output_of save "$left" leftover-new >/dev/null
output_of restore "$WORK/leftover-out" leftover-new >/dev/null
[[ "$(cat "$WORK/leftover-out/cache/crate")" == keep ]] || fail "the cache itself must come back"
for f in "$NS/objects/leftover-new".*; do
  case "$f" in *.zst) list="$(zstd -dc "$f" | tar -tf -)";; *) list="$(tar -tzf "$f")";; esac
done
grep -q 'cache/crate' <<<"$list" || fail "the archive must hold the cache: $list"
! grep -q 'r2-restoring' <<<"$list" || fail "a save must leave the staging directory out: $list"
for ext in tar.gz tar.zst; do
  if [[ "$ext" == tar.zst ]]; then command -v zstd >/dev/null 2>&1 || continue
    tar -cf - -C "$left" . | zstd -q -o "$NS/objects/leftover-old-zst.$ext"; k=leftover-old-zst
  else tar -czf "$NS/objects/leftover-old-gz.$ext" -C "$left" .; k=leftover-old-gz; fi
  output_of restore "$WORK/$k" "$k" >/dev/null
  [[ "$(cat "$WORK/$k/cache/crate")" == keep ]] || fail "$k must restore the cache"
  [[ -z "$(find "$WORK/$k" -name '*.r2-restoring.*')" ]] || fail "$k must restore without the staging directory"
done
echo "PASS: a restore's leftover staging directory is neither saved nor restored"

# A restore deletes a dead staging directory beside its target, never one another step may be unpacking into.
mkdir -p "$WORK/beside.r2-restoring.live1/debug" "$WORK/beside.r2-restoring.dead1"
touch -t 202001010000 "$WORK/beside.r2-restoring.dead1"
output_of restore "$WORK/beside" leftover-new >/dev/null
[[ "$(cat "$WORK/beside/cache/crate")" == keep ]] || fail "the restore beside another one must land"
[[ -d "$WORK/beside.r2-restoring.live1/debug" ]] || fail "a restore must leave a staging directory in use alone"
[[ ! -e "$WORK/beside.r2-restoring.dead1" ]] || fail "a restore must delete a dead staging directory"
rm -rf "$WORK/beside.r2-restoring.live1"
echo "PASS: a restore leaves another step's unpack alone and deletes a dead one"

bg_fail=0
for spec in \
  "stall-retry:$BG_STALL_RETRY:$WORK/bg-stall-retry.stdout" \
  "stall-budget:$BG_STALL_BUDGET:$WORK/bg-stall-budget.stdout" \
  "dropped-once:$BG_DROPPED_ONCE:$WORK/bg-dropped-once.stdout" \
  "kept-dropped:$BG_KEPT_DROPPED:$WORK/bg-kept-dropped.stdout"
do
  IFS=: read -r label pid log_path <<<"$spec"
  if ! wait "$pid"; then
    bg_fail=1
    echo "FAIL: concurrent case $label exited non-zero:"
  fi
  [[ -s "$log_path" ]] && cat "$log_path"
done
[[ "$bg_fail" == 0 ]] || exit 1
echo "PASS: a dropped archive upload is retried and published"
