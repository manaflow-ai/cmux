#!/usr/bin/env bash
# scripts/ci/zig-packages-r2.sh restore puts the locked Zig package archives a cache lacks into its p/ from
# the CI cache bucket, and seed-zig-package-archives.sh tries it before its GitHub-release mirror:
# nightly run 45776501690 (job 139764481921) failed with all 40 mirror downloads refused by github.com.
# A copy whose sha256 is not the lock's is never used; a miss or an unreachable bucket is never an error.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/scripts/ci/zig-packages-r2.sh"
SEED="$ROOT/scripts/ci/seed-zig-package-archives.sh"
TMP="$(mktemp -d)"
server_pid=""
cleanup() { [[ -z "$server_pid" ]] || kill "$server_pid" 2>/dev/null || true; rm -rf "$TMP"; }
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
sha() { sha256sum < "$1" | cut -d' ' -f1; }

# Two packages: a real tar each. A third copy in the bucket has bytes the lock does not pin.
mkdir -p "$TMP/pkg/a" "$TMP/pkg/b" "$TMP/pkg/c" "$TMP/copy"
echo a > "$TMP/pkg/a/build.zig.zon"; echo b > "$TMP/pkg/b/file"; echo c > "$TMP/pkg/c/file"
tar -czf "$TMP/copy/pkgA-1.tar.gz" -C "$TMP/pkg/a" .
tar -czf "$TMP/copy/pkgB-1.tar.gz" -C "$TMP/pkg/b" .
tar -czf "$TMP/copy/pkgC-1.tar.gz" -C "$TMP/pkg/c" .
cat > "$TMP/lock" <<EOF
# test lock
mirror http://127.0.0.1:1/zig-packages/
pkgA-1 $(sha "$TMP/copy/pkgA-1.tar.gz") ghostty https://example.invalid/a.tar.gz -
pkgB-1 $(sha "$TMP/copy/pkgB-1.tar.gz") ghostty https://example.invalid/b.tar.gz -
pkgC-1 0000000000000000000000000000000000000000000000000000000000000000 ghostty https://example.invalid/c.tar.gz -
EOF
key="zig-packages-v1-$(sha "$TMP/lock" | cut -c1-16)"
mkdir -p "$TMP/bucket/v1/any/objects"
tar -czf "$TMP/bucket/v1/any/objects/$key.tar.gz" -C "$TMP/copy" .

port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
python3 -m http.server "$port" --bind 127.0.0.1 --directory "$TMP/bucket" >"$TMP/http.log" 2>&1 &
server_pid=$!
for _ in $(seq 50); do curl -fsS "http://127.0.0.1:$port/" >/dev/null 2>&1 && break; sleep 0.1; done
export CMUX_ZIG_LOCK="$TMP/lock" PATH="/usr/bin:/bin:$PATH" CMUX_LAN_CACHE_SOCKET="$TMP/none.sock"
export ZIG_PACKAGES_R2_URL="http://127.0.0.1:$port"

# A hit fills what the cache lacks, keeps what it has, and skips a copy the lock does not pin.
mkdir -p "$TMP/cache/p"; echo mine > "$TMP/cache/p/pkgB-1.tar.gz"
out="$(bash "$SCRIPT" restore "$TMP/cache" 2>&1)"
cmp -s "$TMP/cache/p/pkgA-1.tar.gz" "$TMP/copy/pkgA-1.tar.gz" || fail "restore did not put pkgA: $out"
[[ "$(cat "$TMP/cache/p/pkgB-1.tar.gz")" == mine ]] || fail "restore replaced an archive the cache had"
[[ ! -e "$TMP/cache/p/pkgC-1.tar.gz" ]] || fail "restore used a copy whose sha256 is not the lock's"
grep -q "put 1 of 2 missing" <<<"$out" || fail "restore did not count: $out"
grep -q "not the locked sha256" <<<"$out" || fail "restore did not name the bad copy: $out"

# An empty regular archive is a cache miss, not a reason to skip a locked copy.
mkdir -p "$TMP/empty/p"
: > "$TMP/empty/p/pkgA-1.tar.gz"
: > "$TMP/empty/p/pkgC-1.tar.gz"
echo mine > "$TMP/empty/p/pkgB-1.tar.gz"
out="$(bash "$SCRIPT" restore "$TMP/empty" 2>&1)"
cmp -s "$TMP/empty/p/pkgA-1.tar.gz" "$TMP/copy/pkgA-1.tar.gz" || fail "empty archive blocked R2 recovery: $out"
[[ "$(cat "$TMP/empty/p/pkgB-1.tar.gz")" == mine ]] || fail "R2 replaced a nonempty existing archive"
[[ ! -s "$TMP/empty/p/pkgC-1.tar.gz" ]] || fail "R2 repaired an empty file using an invalid digest"
grep -q "put 1 of 2 missing" <<<"$out" || fail "empty archive restore miscounted: $out"

# A consumer can select its missing members without changing the whole-lock
# cache key or materializing another source's packages.
out="$(ZIG_PACKAGES_R2_RESTORE_HASHES=pkgA-1 bash "$SCRIPT" restore "$TMP/scoped" 2>&1)"
cmp -s "$TMP/scoped/p/pkgA-1.tar.gz" "$TMP/copy/pkgA-1.tar.gz" || fail "scoped restore missed: $out"
[[ ! -e "$TMP/scoped/p/pkgB-1.tar.gz" && ! -e "$TMP/scoped/p/pkgC-1.tar.gz" ]] || fail "scoped restore copied an unrequested package"
grep -q "put 1 of 1 missing" <<<"$out" || fail "scoped restore miscounted: $out"
out="$(ZIG_PACKAGES_R2_RESTORE_HASHES=unknown bash "$SCRIPT" restore "$TMP/unselected" 2>&1)"
[[ -z "$(ls -A "$TMP/unselected/p")" ]] || fail "an unknown hash selected an archive member"

# The archive step calls two scoped restores against the same whole-lock object.
# Keep unrequested members out of p/ and check the second scope's digest too.
pair="$TMP/archive job"
mkdir -p "$pair/scripts/cmux-next" "$pair/temp"
cat > "$pair/scripts/cmux-next/build-ghostty-source-archive.sh" <<'SH'
#!/bin/bash
set -euo pipefail
cache="$ZIG_GLOBAL_CACHE_DIR"
ZIG_PACKAGES_R2_RESTORE_HASHES=pkgA-1 bash "$RESTORE" restore "$cache"
[[ -f "$cache/p/pkgA-1.tar.gz" ]]
second=pkgB-1
if [[ "$RUN" != warm ]]; then
  [[ ! -e "$cache/p/pkgB-1.tar.gz" && ! -e "$cache/p/pkgC-1.tar.gz" ]]
  # Zig may consume an archive that the second tree also requests.
  rm "$cache/p/pkgA-1.tar.gz"
  second+=$'\npkgA-1\npkgC-1'
fi
ZIG_PACKAGES_R2_RESTORE_HASHES="$second" bash "$RESTORE" restore "$cache"
[[ -f "$cache/p/pkgA-1.tar.gz" && -f "$cache/p/pkgB-1.tar.gz" && ! -e "$cache/p/pkgC-1.tar.gz" ]]
if [[ "$RUN" == failure ]]; then exit 23; fi
SH
chmod +x "$pair/scripts/cmux-next/build-ghostty-source-archive.sh"
gets() { grep -Fc "GET /v1/any/objects/$key.tar.gz " "$TMP/http.log" || true; }
for run in cold warm failure; do
  if [[ "$run" == failure ]]; then rm "$pair/home/.cache/zig/p/"pkg{A,B}-1.tar.gz; fi
  before="$(gets)"
  status=0
  (cd "$pair" && HOME="$pair/home" ZIG_GLOBAL_CACHE_DIR="$pair/home/.cache/zig" RUNNER_TEMP="$pair/temp" \
    RUN="$run" RESTORE="$SCRIPT" bash "$ROOT/scripts/ci/nightly-steps/helper-source-archive.sh") >"$pair/log" 2>&1 || status=$?
  if [[ "$run" == failure ]]; then
    [[ "$status" == 1 ]] && grep -q "::error" "$pair/log" || fail "archive failure lost"
  else
    [[ "$status" == 0 ]] || fail "$run: archive failed: $(cat "$pair/log")"
  fi
  count=$(($(gets) - before))
  expected=1
  if [[ "$run" == warm ]]; then expected=0; fi
  [[ "$count" == "$expected" ]] || fail "$run: expected $expected whole-lock downloads, got $count"
  [[ -z "$(ls -A "$pair/temp")" ]] || fail "$run: archive scratch leaked"
  cmp "$pair/home/.cache/zig/p/pkgB-1.tar.gz" "$TMP/copy/pkgB-1.tar.gz" || fail "$run: bad second package"
done

# A full cache does nothing; a missing key, an unreachable bucket and an empty URL are misses, exit 0.
mkdir -p "$TMP/full/p"; for h in pkgA-1 pkgB-1 pkgC-1; do echo x > "$TMP/full/p/$h.tar.gz"; done
bash "$SCRIPT" restore "$TMP/full" | grep -q "already holds every locked package" || fail "a full cache was restored"
echo "# moved" >> "$TMP/lock2"; cat "$TMP/lock" >> "$TMP/lock2"
CMUX_ZIG_LOCK="$TMP/lock2" bash "$SCRIPT" restore "$TMP/miss" | grep -q "no cached" || fail "a missing key did not say so"
ZIG_PACKAGES_R2_URL="http://127.0.0.1:1" bash "$SCRIPT" restore "$TMP/down" >/dev/null || fail "an unreachable bucket failed"
ZIG_PACKAGES_R2_URL='' bash "$SCRIPT" restore "$TMP/off" | grep -q "no cache URL" || fail "an empty URL did not turn it off"

# seed exits at once when the bucket holds the key, and refuses without write credentials when it does not.
bash "$SCRIPT" seed "$TMP/seed" | grep -q "already holds $key" || fail "seed did not see the held key"
if CMUX_ZIG_LOCK="$TMP/lock2" env -u AWS_ACCESS_KEY_ID bash "$SCRIPT" seed "$TMP/seed2" 2>/dev/null; then
  fail "seed ran without credentials"
fi

# The seeder falls back to the bucket when its mirror (unreachable here) leaves packages missing.
src="$TMP/src/ghostty"; mkdir -p "$src"
cat > "$src/build.zig.zon" <<'EOF'
.{ .dependencies = .{ .a = .{ .url = "https://example.invalid/a.tar.gz", .hash = "pkgA-1" } } }
EOF
# pkgC-1 has no good copy anywhere: mirror only, the seed names it and exits 3.
status=0
out="$(CI=true CMUX_ZIG_SEED_TIMEOUT=60 bash "$SEED" "$TMP/seedcache" "$src" 2>&1)" || status=$?
cmp -s "$TMP/seedcache/p/pkgA-1.tar.gz" "$TMP/copy/pkgA-1.tar.gz" || fail "the seeder did not fall back to the bucket: $out"
grep -q "zig-packages-r2: put" <<<"$out" || fail "the seeder did not say it used the bucket: $out"
[[ "$status" == 3 ]] || fail "a seed that left pkgC-1 out exited $status, not 3: $out"
grep -q "::error title=Zig package not seeded::pkgC-1 (https://example.invalid/c.tar.gz)" <<<"$out" || fail "the left-out package was not named: $out"
! grep -q "::error title=Zig package not seeded::pkg[AB]-1" <<<"$out" || fail "a seeded package was named: $out"

# Replay the actual seeder with deterministic local transports. Cache hits
# must skip even the release API lookup; partial hits fetch only leftovers.
mkdir -p "$TMP/route" "$TMP/route-src/ghostty"
cp "$SEED" "$TMP/route/seed.sh"; chmod +x "$TMP/route/seed.sh"
cat > "$TMP/route/zig-packages-r2.sh" <<'SH'
#!/bin/bash
set -euo pipefail
printf 'r2:%s\n' "$CI_CACHE_R2_RESTORE_FETCH_TIMEOUT_SECONDS" >> "$CASE_CALLS"
for hash in $CASE_R2_HITS; do
  grep -Fxq "$hash" < <(printf '%s\n' "$ZIG_PACKAGES_R2_RESTORE_HASHES") || continue
  cp "$CASE_ARCHIVES/$hash.tar.gz" "$2/p/"
done
SH
cat > "$TMP/route/github-release-download.sh" <<'SH'
#!/bin/bash
set -euo pipefail
file="${1##*/}"
printf 'mirror:%s\n' "${file%.tar.gz}" >> "$CASE_CALLS"
cp "$CASE_ARCHIVES/$file" "$2"
SH
chmod +x "$TMP/route/github-release-download.sh"
cat > "$TMP/route/github_release_asset.py" <<'PY'
import os
with open(os.environ["CASE_CALLS"], "a") as log:
    log.write("api\n")
PY
{
  echo 'mirror https://github.com/example/packages/releases/download/v1/'
  grep '^pkg[AB]-1 ' "$TMP/lock"
} > "$TMP/route-lock"
export CASE_ARCHIVES="$TMP/copy"
export CASE_CALLS="$TMP/route-calls"
for scenario in warm full partial miss partly-warm empty-r2 empty-release; do
  cache="$TMP/route-$scenario"
  mkdir -p "$cache/p"
  : > "$CASE_CALLS"
  case "$scenario" in
    warm) cp "$TMP/copy/pkgA-1.tar.gz" "$TMP/copy/pkgB-1.tar.gz" "$cache/p/"; CASE_R2_HITS='' ;;
    full) CASE_R2_HITS='pkgA-1 pkgB-1' ;;
    partial) CASE_R2_HITS='pkgA-1' ;;
    miss) CASE_R2_HITS='' ;;
    partly-warm) cp "$TMP/copy/pkgA-1.tar.gz" "$cache/p/"; CASE_R2_HITS='pkgB-1' ;;
    empty-r2) : > "$cache/p/pkgA-1.tar.gz"; cp "$TMP/copy/pkgB-1.tar.gz" "$cache/p/"; CASE_R2_HITS='pkgA-1' ;;
    empty-release) : > "$cache/p/pkgA-1.tar.gz"; cp "$TMP/copy/pkgB-1.tar.gz" "$cache/p/"; CASE_R2_HITS='' ;;
  esac
  export CASE_R2_HITS
  out="$(CI=true CMUX_ZIG_LOCK="$TMP/route-lock" CMUX_ZIG_LOCK_TAG=ghostty CMUX_ZIG_SEED_TIMEOUT=30 \
    CI_CACHE_R2_RESTORE_FETCH_TIMEOUT_SECONDS=7 bash "$TMP/route/seed.sh" "$cache" "$TMP/route-src/ghostty" 2>&1)"
  for h in pkgA-1 pkgB-1; do cmp -s "$cache/p/$h.tar.gz" "$TMP/copy/$h.tar.gz" || fail "$scenario: missing $h: $out"; done
  if [[ "$scenario" == warm ]]; then
    [[ ! -s "$CASE_CALLS" ]] || fail "warm seed contacted a transport"
  else
    [[ "$(head -1 "$CASE_CALLS")" == r2:7 ]] || fail "$scenario: cache was not first with bounded budget"
    [[ "$(grep -c '^r2:' "$CASE_CALLS")" == 1 ]] || fail "$scenario: repeated cache download"
  fi
  case "$scenario" in
    warm|full|partly-warm|empty-r2) ! grep -Eq '^(api|mirror:)' "$CASE_CALLS" || fail "$scenario: unnecessary release access" ;;
    empty-release) [[ "$(tail -n +2 "$CASE_CALLS")" == $'api\nmirror:pkgA-1' ]] || fail "empty archive did not use only the missing package's release fallback" ;;
    partial) [[ "$(tail -n +2 "$CASE_CALLS")" == $'api\nmirror:pkgB-1' ]] || fail "partial hit fetched more than the missing package" ;;
    miss) [[ "$(sed -n '2p' "$CASE_CALLS")" == api ]] || fail "miss omitted mirror lookup"
          [[ "$(grep '^mirror:' "$CASE_CALLS" | sort)" == $'mirror:pkgA-1\nmirror:pkgB-1' ]] || fail "miss did not recover both packages" ;;
  esac
done
echo "PASS: Zig package cache-first routes (7 scenarios)"

grep -q 'zig-packages-r2.sh seed' "$ROOT/.github/workflows/cmux-next-fast-tier-seed.yml" || fail "nothing seeds the Zig packages"
echo "PASS zig-packages-r2"
