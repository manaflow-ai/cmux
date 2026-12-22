#!/usr/bin/env bash
# r2-cache.sh save: an archive above CI_CACHE_R2_MULTIPART_BYTES goes up as a multipart upload that
# reassembles byte for byte, and a smaller one still takes the single conditional PUT. A fake curl
# plays the bucket.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../r2-cache.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/bin" "$tmp/bucket"
cat > "$tmp/bin/curl" <<'FAKE'
#!/usr/bin/env bash
# Enough of curl and an S3 bucket for r2-cache.sh save.
set -euo pipefail
cat > /dev/null # the credentials config on stdin
method=GET out=/dev/null dump="" upload="" data="" url=""
while (($#)); do
  case "$1" in
    --head) method=HEAD ;;
    -X) method="$2"; shift ;;
    -o) out="$2"; shift ;;
    --dump-header) dump="$2"; shift ;;
    -T) upload="$2"; [[ "$method" == GET ]] && method=PUT; shift ;;
    --data-binary) data="$2"; shift ;;
    -H|-w|--config|--retry|--retry-delay|--connect-timeout|--max-time|--aws-sigv4) shift ;;
    -*) ;;
    *) url="$1" ;;
  esac
  shift
done
[[ "$method" == GET && -n "$data" ]] && method=POST
b="$FAKE_BUCKET"
path="${url#*://*/}"; query=""; [[ "$path" == *\?* ]] && query="${path#*\?}" && path="${path%%\?*}"
obj="$b/$(printf '%s' "$path" | tr '/' '_')"
echo "$method $path${query:+?$query}" >> "$b/log"
code=200
case "$method" in
  HEAD) if [[ -f "$obj" ]]; then
          [[ -z "$dump" ]] || printf 'etag: "x"\r\nx-amz-meta-generation: %s\r\n' "${FAKE_GENERATION:-77}" > "$dump"
        else code=404; fi ;;
  POST) if [[ "$query" == uploads= ]]; then
          echo '<InitiateMultipartUploadResult><UploadId>id+/=</UploadId></InitiateMultipartUploadResult>' > "$out"
        elif [[ "$query" == uploadId=id%2B%2F%3D ]]; then
          cp "${data#@}" "$b/complete.xml"
          : > "$obj"
          for part in $(ls "$b/parts" | sort -n); do cat "$b/parts/$part" >> "$obj"; done
          echo '<CompleteMultipartUploadResult/>' > "$out"
        else code=400; fi ;;
  PUT) if [[ "$query" == partNumber=*'&uploadId=id%2B%2F%3D' ]]; then
         n="${query#partNumber=}"; n="${n%%&*}"
         if [[ "$n" == "${FAKE_FAIL_PART:-}" ]]; then printf '%s' 503; exit 0; fi
         mkdir -p "$b/parts"; cp "$upload" "$b/parts/$n"
         [[ -z "$dump" ]] || printf 'etag: "e%s"\r\n' "$n" > "$dump"
       elif [[ -z "$query" ]]; then
         [[ "$(wc -c < "$upload")" -le "${FAKE_PUT_LIMIT:-999999999}" ]] || code=400
         [[ "$code" != 200 ]] || cp "$upload" "$obj"
       else code=400; fi ;;
  DELETE) echo aborted >> "$b/log" ;;
esac
printf '%s' "$code"
FAKE
# Count attempts against the fake bucket without waiting through production backoff.
printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/sleep"
chmod +x "$tmp/bin/curl" "$tmp/bin/sleep"

export PATH="$tmp/bin:$PATH" FAKE_BUCKET="$tmp/bucket" GITHUB_RUN_ID=77 RUNNER_OS=Linux RUNNER_ARCH=X64
export CI_CACHE_R2_ENDPOINT=https://r2.example CI_CACHE_R2_BUCKET=bkt CI_CACHE_R2_PUBLIC_URL=https://pub.example
export AWS_ACCESS_KEY_ID=k AWS_SECRET_ACCESS_KEY=s CI_CACHE_R2_SAVE_HEADROOM_KIB=0

mkdir -p "$tmp/dir"
head -c 3000000 /dev/urandom > "$tmp/dir/blob"

# 1. Over the threshold, one part (parts are at least 5 MiB). The fake bucket refuses a single PUT
#    that large, as R2 refuses one over 5 GiB.
FAKE_PUT_LIMIT=1000 CI_CACHE_R2_MULTIPART_BYTES=1000 CI_CACHE_R2_PART_BYTES=5242880 \
  bash "$script" save "$tmp/dir" big-key-1 > "$tmp/out1" 2>&1
grep -q 'r2-cache: saved big-key-1' "$tmp/out1" || { cat "$tmp/out1" "$tmp/bucket/log"; echo "FAIL: big save"; exit 1; }
grep -q 'uploaded 1 parts' "$tmp/out1" || { cat "$tmp/out1"; echo "FAIL: expected 1 part at 5 MiB parts"; exit 1; }
obj="$tmp/bucket/bkt_v1_Linux-X64_objects_big-key-1.tar.zst"
[[ -f "$obj" ]] || obj="${obj%.tar.zst}.tar.gz"
mkdir "$tmp/back1"
if [[ "$obj" == *.zst ]]; then zstd -dc "$obj" | tar -xf - -C "$tmp/back1"; else tar -xzf "$obj" -C "$tmp/back1"; fi
cmp "$tmp/dir/blob" "$tmp/back1/blob" || { echo "FAIL: multipart object does not reassemble"; exit 1; }
grep -q '^PUT bkt/v1/Linux-X64/latest/big-' "$tmp/bucket/log" || { echo "FAIL: pointer not published"; exit 1; }
! grep -q aborted "$tmp/bucket/log" || { echo "FAIL: upload aborted"; exit 1; }

# 2. Three parts (5 MiB, 5 MiB, the rest of 12 MB of incompressible bytes), listed in order.
head -c 12000000 /dev/urandom > "$tmp/dir/blob"
rm -rf "$tmp/bucket"/*
FAKE_PUT_LIMIT=1000 CI_CACHE_R2_MULTIPART_BYTES=1000 CI_CACHE_R2_PART_BYTES=5242880 \
  bash "$script" save "$tmp/dir" big-key-2 > "$tmp/out2" 2>&1
grep -q 'uploaded 3 parts' "$tmp/out2" || { cat "$tmp/out2" "$tmp/bucket/log"; echo "FAIL: expected 3 parts"; exit 1; }
grep -q '<Part><PartNumber>1</PartNumber><ETag>"e1"</ETag></Part><Part><PartNumber>2</PartNumber><ETag>"e2"</ETag></Part><Part><PartNumber>3</PartNumber>' \
  "$tmp/bucket/complete.xml" || { cat "$tmp/bucket/complete.xml"; echo "FAIL: completion body"; exit 1; }
obj="$(ls "$tmp/bucket"/bkt_v1_Linux-X64_objects_big-key-2.*)"
mkdir "$tmp/back2"
if [[ "$obj" == *.zst ]]; then zstd -dc "$obj" | tar -xf - -C "$tmp/back2"; else tar -xzf "$obj" -C "$tmp/back2"; fi
cmp "$tmp/dir/blob" "$tmp/back2/blob" || { echo "FAIL: 3-part object does not reassemble"; exit 1; }

# 2b. The same three parts two at a time (two batches) reassemble the same.
rm -rf "$tmp/bucket"/*
FAKE_PUT_LIMIT=1000 CI_CACHE_R2_MULTIPART_BYTES=1000 CI_CACHE_R2_PART_BYTES=5242880 CI_CACHE_R2_PART_JOBS=2 \
  bash "$script" save "$tmp/dir" big-key-2b > "$tmp/out2b" 2>&1
grep -q 'uploaded 3 parts, 2 at a time' "$tmp/out2b" || { cat "$tmp/out2b"; echo "FAIL: 2 at a time"; exit 1; }
obj="$(ls "$tmp/bucket"/bkt_v1_Linux-X64_objects_big-key-2b.*)"
mkdir "$tmp/back2b"
if [[ "$obj" == *.zst ]]; then zstd -dc "$obj" | tar -xf - -C "$tmp/back2b"; else tar -xzf "$obj" -C "$tmp/back2b"; fi
cmp "$tmp/dir/blob" "$tmp/back2b/blob" || { echo "FAIL: 2-at-a-time object does not reassemble"; exit 1; }

# 2c. Exhaust retries on part 2 of the first batch. Part 3 must never start.
rm -rf "$tmp/bucket"/*
FAKE_FAIL_PART=2 CI_CACHE_R2_PART_JOBS=2 CI_CACHE_R2_MULTIPART_BYTES=1000 CI_CACHE_R2_PART_BYTES=5242880 \
  CACHE_REQUIRED=false bash "$script" save "$tmp/dir" big-key-2c > "$tmp/out2c" 2>&1
grep -q 'part 2 got HTTP 503' "$tmp/out2c" || { cat "$tmp/out2c"; echo "FAIL: failed part not reported"; exit 1; }
! grep -q 'part\.2\.headers' "$tmp/out2c" || { cat "$tmp/out2c"; echo "FAIL: read missing response headers"; exit 1; }
[[ "$(grep -c 'partNumber=2&' "$tmp/bucket/log")" == 3 ]] || { echo "FAIL: expected three attempts"; exit 1; }
! grep -q 'partNumber=3&' "$tmp/bucket/log" || { echo "FAIL: attempted a later batch"; exit 1; }
grep -q aborted "$tmp/bucket/log" || { echo "FAIL: upload not aborted"; exit 1; }
! ls "$tmp/bucket"/bkt_v1_Linux-X64_objects_big-key-2c.* >/dev/null 2>&1 || { echo "FAIL: object saved"; exit 1; }

# 3. Under the threshold: one conditional PUT, no multipart calls.
rm -rf "$tmp/bucket"/*
bash "$script" save "$tmp/dir" small-key > "$tmp/out3" 2>&1
grep -q 'r2-cache: saved small-key' "$tmp/out3" || { cat "$tmp/out3"; echo "FAIL: small save"; exit 1; }
! grep -q 'uploads=\|partNumber=' "$tmp/bucket/log" || { echo "FAIL: small save went multipart"; exit 1; }

# 3b. The default threshold (256 MiB) still sends this 12 MB archive as one PUT.
grep -q '^PUT bkt/v1/Linux-X64/objects/small-key' "$tmp/bucket/log" || { echo "FAIL: no single PUT"; exit 1; }

# 4. CI_CACHE_R2_SKIP_SUPERSEDED=1 and the deepest prefix's pointer names a newer run: nothing archived
#    or uploaded, the step stays green.
rm -rf "$tmp/bucket"/*
: > "$tmp/bucket/bkt_v1_Linux-X64_latest_ws-leg-"
FAKE_GENERATION=99 CI_CACHE_R2_SKIP_SUPERSEDED=1 bash "$script" save "$tmp/dir" ws-leg-sha1 > "$tmp/out4" 2>&1
grep -q 'already names a newer save (generation 99 > 77); nothing to save' "$tmp/out4" || { cat "$tmp/out4"; echo "FAIL: superseded not skipped"; exit 1; }
! grep -q '^PUT ' "$tmp/bucket/log" || { cat "$tmp/bucket/log"; echo "FAIL: superseded save uploaded"; exit 1; }

# 5. The same pointer from an older run (or no opt-in) still saves.
rm -rf "$tmp/bucket"/*
: > "$tmp/bucket/bkt_v1_Linux-X64_latest_ws-leg-"
FAKE_GENERATION=50 CI_CACHE_R2_SKIP_SUPERSEDED=1 bash "$script" save "$tmp/dir" ws-leg-sha2 > "$tmp/out5" 2>&1
grep -q '^PUT bkt/v1/Linux-X64/objects/ws-leg-sha2' "$tmp/bucket/log" || { cat "$tmp/out5" "$tmp/bucket/log"; echo "FAIL: older pointer skipped the save"; exit 1; }
rm -rf "$tmp/bucket"/*
: > "$tmp/bucket/bkt_v1_Linux-X64_latest_ws-leg-"
FAKE_GENERATION=99 bash "$script" save "$tmp/dir" ws-leg-sha3 > "$tmp/out6" 2>&1
grep -q '^PUT bkt/v1/Linux-X64/objects/ws-leg-sha3' "$tmp/bucket/log" || { cat "$tmp/out6"; echo "FAIL: save without the opt-in skipped"; exit 1; }

echo "PASS r2-cache-multipart"
