#!/usr/bin/env bash
# Hermetic tests for Wave 33 warm-build caching and parallel universal builds:
#   1. scripts/cmux-next/build-web-bundles.sh (fresh-worktree current fast-path + parallel generators)
#   2. scripts/cmux-next/build-acpmux.sh (parallel universal cargo + isolated target/zig-cache + mtime-preserving --output)
#   3. scripts/build-ghostty-cli-helper.sh (parallel universal zig + isolated ZIG_LOCAL_CACHE_DIR + mtime-preserving --output)
#   4. scripts/cmux-next/ensure-remote-browser-host.sh (batched pin parse + verified stamp fast-path + tamper self-heal)
set -euo pipefail

# shellcheck source=scripts/cmux-next/tests/lib/git-fixture.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/git-fixture.sh"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/cmux-warm-build-test.XXXXXX")"
git_fixture_trap_exit 'rm -rf "$WORK"'

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

file_mtime_ns() {
  python3 -I - "$1" <<'PY'
import os, sys
print(os.lstat(sys.argv[1]).st_mtime_ns)
PY
}

# =============================================================================
# 1. build-web-bundles.sh: fresh-worktree current fast-path + parallel gens
# =============================================================================
test_web_bundles() {
  local base="$WORK/web"
  local repo="$base/repo"
  local cache="$base/cache"
  local bin="$base/bin"
  local log="$base/calls.log"
  local barrier="$base/barrier"
  mkdir -p "$repo/scripts/cmux-next/lib" "$repo/scripts/lib" "$repo/webviews/scripts/pages" "$bin" "$barrier"
  : > "$log"

  cp "$ROOT/scripts/cmux-next/build-web-bundles.sh" "$ROOT/scripts/cmux-next/web-bundle-key.py" "$repo/scripts/cmux-next/"
  cp "$ROOT/scripts/webviews_bun_version.py" "$repo/scripts/"
  cp "$ROOT/scripts/lib/bun-options.sh" "$repo/scripts/lib/"
  cp "$ROOT/webviews/package.json" "$repo/webviews/package.json"
  printf '24.22.1\n' > "$repo/.node-version"

  cat > "$bin/bun" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "--version" ]]; then echo "1.4.4"; exit 0; fi
echo "bun $*" >> "${TEST_CALL_LOG:?}"
if [[ "${TEST_REQUIRE_PARALLEL_GENS:-0}" == "1" ]]; then
  case "${1:-}" in
    scripts/pages/gen-strings.mjs)
      : > "${TEST_BARRIER:?}/strings.started"
      i=0
      while [[ ! -f "${TEST_BARRIER}/wasm.started" && "$i" -lt 100 ]]; do
        sleep 0.05
        i=$((i + 1))
      done
      [[ -f "${TEST_BARRIER}/wasm.started" ]] || { echo "gen-strings did not overlap gen-github-refs-wasm" >&2; exit 9; }
      ;;
    scripts/gen-github-refs-wasm.mjs)
      : > "${TEST_BARRIER:?}/wasm.started"
      i=0
      while [[ ! -f "${TEST_BARRIER}/strings.started" && "$i" -lt 100 ]]; do
        sleep 0.05
        i=$((i + 1))
      done
      [[ -f "${TEST_BARRIER}/strings.started" ]] || { echo "gen-github-refs-wasm did not overlap gen-strings" >&2; exit 9; }
      [[ "${TEST_FAIL_WASM_GEN:-0}" == "0" ]] || { echo "simulated wasm gen failure" >&2; exit 17; }
      ;;
  esac
fi
exit 0
STUB
  cat > "$bin/node" <<'STUB'
#!/bin/sh
exit 0
STUB
  chmod 755 "$bin/bun" "$bin/node"

  cat > "$repo/scripts/check-webviews-bun-version.sh" <<'STUB'
#!/bin/sh
exit 0
STUB
  cat > "$repo/scripts/cmux-next/lib/webviews-install.sh" <<'STUB'
webviews_install() { echo "webviews_install" >> "${TEST_CALL_LOG:?}"; mkdir -p "${1:-.}/node_modules"; }
STUB
  cat > "$repo/scripts/cmux-next/build-agent-pane-web.sh" <<'STUB'
#!/bin/sh
echo "agent-pane" >> "${TEST_CALL_LOG:?}"
while [ $# -gt 0 ]; do [ "$1" = "--out" ] && out="$2" && shift; shift; done
mkdir -p "$out"
printf 'pane-%s\n' "$(cat "${TEST_REPO:?}/webviews/src.txt")" > "$out/index.html"
STUB
  cat > "$repo/scripts/cmux-next/build-pages-web.sh" <<'STUB'
#!/bin/sh
echo "pages" >> "${TEST_CALL_LOG:?}"
while [ $# -gt 0 ]; do [ "$1" = "--out" ] && out="$2" && shift; shift; done
mkdir -p "$out"
printf 'pages-%s\n' "$(cat "${TEST_REPO:?}/webviews/src.txt")" > "$out/index.html"
STUB
  cat > "$repo/scripts/cmux-next/build-agent-activity-web.sh" <<'STUB'
#!/bin/sh
echo "activity" >> "${TEST_CALL_LOG:?}"
while [ $# -gt 0 ]; do [ "$1" = "--out" ] && out="$2" && shift; shift; done
mkdir -p "$out"
printf 'activity-%s\n' "$(cat "${TEST_REPO:?}/webviews/src.txt")" > "$out/index.html"
STUB
  cat > "$repo/scripts/build-webviews-app.sh" <<'STUB'
#!/bin/sh
echo "webviews-app" >> "${TEST_CALL_LOG:?}"
while [ $# -gt 0 ]; do [ "$1" = "--out" ] && out="$2" && shift; shift; done
mkdir -p "$out"
printf 'app-%s\n' "$(cat "${TEST_REPO:?}/webviews/src.txt")" > "$out/index.html"
STUB
  cat > "$repo/scripts/cmux-next/build-optchat-inspector-web.sh" <<'STUB'
#!/bin/sh
echo "optchat-inspector $*" >> "${TEST_CALL_LOG:?}"
exit 0
STUB
  chmod 755 \
    "$repo/scripts/check-webviews-bun-version.sh" \
    "$repo/scripts/cmux-next/build-agent-pane-web.sh" \
    "$repo/scripts/cmux-next/build-pages-web.sh" \
    "$repo/scripts/cmux-next/build-agent-activity-web.sh" \
    "$repo/scripts/build-webviews-app.sh" \
    "$repo/scripts/cmux-next/build-optchat-inspector-web.sh"

  local pane="Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane"
  local pages="Packages/macOS/CmuxNext/Sources/CmuxNextPages/Resources/pages"
  local activity="Packages/macOS/CmuxNext/Sources/CmuxNextAgentActivity/Resources/agent-activity"
  local inspector="Native/OptChat/optchat-chief/inspector"
  mkdir -p "$repo/$inspector"
  printf '<!doctype html><title>inspector</title>\n' > "$repo/$inspector/index.html"
  local p
  for p in "$pane" "$pages" "$activity"; do
    mkdir -p "$repo/$p"
    printf 'committed %s\n' "$p" > "$repo/$p/GENERATED.md"
  done
  printf 'v1\n' > "$repo/webviews/src.txt"
  git -C "$repo" init -q
  git -C "$repo" add -f .
  git -C "$repo" -c user.name=t -c user.email=t@t commit -qm "v1"

  # Cold build verifies parallel gen-strings.mjs and gen-github-refs-wasm.mjs.
  local out1
  out1="$(PATH="$bin:$PATH" TEST_CALL_LOG="$log" TEST_REPO="$repo" TEST_BARRIER="$barrier" \
    TEST_REQUIRE_PARALLEL_GENS=1 CMUX_WEB_BUNDLES_CACHE_DIR="$cache" \
    "$repo/scripts/cmux-next/build-web-bundles.sh" 2>&1)"
  grep -q "web bundles built" < <(printf '%s\n' "$out1") || fail "expected cold web build: $out1"

  # Simulate fresh worktree without webviews/node_modules: first run restores from cache.
  rm -rf "$repo/webviews/node_modules" "$repo/.web-bundles.key"
  : > "$log"
  local out2
  out2="$(PATH="$bin:$PATH" TEST_CALL_LOG="$log" TEST_REPO="$repo" \
    CMUX_WEB_BUNDLES_CACHE_DIR="$cache" \
    "$repo/scripts/cmux-next/build-web-bundles.sh" 2>&1)"
  grep -q "web bundles restored from local cache" < <(printf '%s\n' "$out2") || fail "expected local cache restore: $out2"
  [[ ! -d "$repo/webviews/node_modules" ]] || fail "restore should not create node_modules"

  # Second run in the same fresh worktree (still no node_modules!) must hit 'current'
  # directly without re-copying local cache or invoking bun install.
  local mtime_before mtime_after out3
  mtime_before="$(file_mtime_ns "$repo/$pane/index.html")"
  : > "$log"
  out3="$(PATH="$bin:$PATH" TEST_CALL_LOG="$log" TEST_REPO="$repo" \
    CMUX_WEB_BUNDLES_CACHE_DIR="$cache" \
    "$repo/scripts/cmux-next/build-web-bundles.sh" 2>&1)"
  grep -q "web bundles are current" < <(printf '%s\n' "$out3") || fail "expected current fast-path without node_modules: $out3"
  [[ ! -s "$log" ]] || fail "warm current path invoked tools: $(cat "$log")"
  mtime_after="$(file_mtime_ns "$repo/$pane/index.html")"
  [[ "$mtime_before" == "$mtime_after" ]] || fail "warm current path rewrote output bundle"

  # Generator failure must fail the build and print output.
  rm -rf "${barrier:?}"/* "$repo/.web-bundles.key"
  printf 'v2\n' > "$repo/webviews/src.txt"
  local bad_out
  if bad_out="$(PATH="$bin:$PATH" TEST_CALL_LOG="$log" TEST_REPO="$repo" TEST_BARRIER="$barrier" \
    TEST_REQUIRE_PARALLEL_GENS=1 TEST_FAIL_WASM_GEN=1 CMUX_WEB_BUNDLES_LOCAL_CACHE=0 \
    "$repo/scripts/cmux-next/build-web-bundles.sh" 2>&1)"; then
    fail "wasm generator failure should fail build"
  fi
  grep -q "simulated wasm gen failure" < <(printf '%s\n' "$bad_out") || fail "missing generator error: $bad_out"
}

# =============================================================================
# 2. build-acpmux.sh: parallel universal Cargo + isolated zig cache + mtime
# =============================================================================
test_build_acpmux() {
  local base="$WORK/acpmux"
  local repo="$base/repo"
  local bin="$base/bin"
  local barrier="$base/barrier"
  local cargo_log="$base/cargo.log"
  local lipo_log="$base/lipo.log"
  mkdir -p "$repo/scripts/cmux-next" "$repo/scripts/ci" "$repo/scripts/lib" \
    "$repo/cmux-tui/crates/acpmux" "$repo/ghostty-next" "$bin" "$barrier"
  : > "$cargo_log"
  : > "$lipo_log"

  cp "$ROOT/scripts/cmux-next/build-acpmux.sh" "$repo/scripts/cmux-next/"
  printf '[package]\nname = "acpmux"\n' > "$repo/cmux-tui/crates/acpmux/Cargo.toml"
  touch "$repo/ghostty-next/build.zig"
  cat > "$repo/scripts/ci/acpmux-build-features.sh" <<'STUB'
#!/bin/sh
exit 0
STUB
  cat > "$repo/scripts/lib/rust-targets.sh" <<'STUB'
ensure_rust_targets() { return 0; }
STUB
  chmod 755 "$repo/scripts/ci/acpmux-build-features.sh"

  git -C "$repo" init -q
  git -C "$repo" add -A
  git -C "$repo" -c user.name=t -c user.email=t@t commit -qm init

  cat > "$bin/cargo" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
target=""
prev=""
for a in "$@"; do
  if [[ "$prev" == "--target" ]]; then target="$a"; break; fi
  prev="$a"
done
printf '%s %s %s\n' "$target" "${CARGO_TARGET_DIR:-unset}" "${ZIG_LOCAL_CACHE_DIR:-unset}" >> "${TEST_CARGO_LOG:?}"
if [[ "${TEST_REQUIRE_PARALLEL_CARGO:-0}" == "1" ]]; then
  : > "${TEST_BARRIER:?}/$target.started"
  other="x86_64-apple-darwin"
  [[ "$target" == "x86_64-apple-darwin" ]] && other="aarch64-apple-darwin"
  i=0
  while [[ ! -f "${TEST_BARRIER}/$other.started" && "$i" -lt 100 ]]; do
    sleep 0.05
    i=$((i + 1))
  done
  [[ -f "${TEST_BARRIER}/$other.started" ]] || { echo "slice $target did not overlap $other" >&2; exit 11; }
fi
if [[ "${TEST_FAIL_TARGET:-}" == "$target" ]]; then
  echo "simulated failure for $target" >&2
  exit 23
fi
out="${CARGO_TARGET_DIR:?}/$target/release/acpmux"
mkdir -p "$(dirname "$out")"
printf '#!/bin/sh\necho slice-%s\n' "$target" > "$out"
chmod 755 "$out"
STUB
  cat > "$bin/lipo" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "-create" ]]; then
  echo "$*" >> "${TEST_LIPO_LOG:?}"
  shift
  slices=()
  out=""
  while [[ $# -gt 0 ]]; do
    if [[ "$1" == "-output" ]]; then out="$2"; shift 2; else slices+=("$1"); shift; fi
  done
  cat "${slices[@]}" > "$out"
  chmod 755 "$out"
  exit 0
fi
exit 1
STUB
  chmod 755 "$bin/cargo" "$bin/lipo"

  local out_bin="$base/out/acpmux"
  local cache_dir="$base/cache"
  local target_root="$base/target"
  PATH="$bin:$PATH" CI=1 CMUX_FLEET_WORKER_TRUSTED=0 \
    CMUX_NEXT_ACPMUX_ARCHS="arm64 x86_64" \
    CMUX_NEXT_ACPMUX_CACHE="$cache_dir" \
    CMUX_NEXT_ACPMUX_TARGET_DIR="$target_root" \
    TEST_CARGO_LOG="$cargo_log" TEST_LIPO_LOG="$lipo_log" TEST_BARRIER="$barrier" \
    TEST_REQUIRE_PARALLEL_CARGO=1 \
    "$repo/scripts/cmux-next/build-acpmux.sh" --output "$out_bin" > "$base/build1.log" 2>&1 \
    || fail "universal build-acpmux.sh failed: $(cat "$base/build1.log")"

  grep -q "aarch64-apple-darwin $target_root/aarch64-apple-darwin $target_root/aarch64-apple-darwin/zig-cache" "$cargo_log" \
    || fail "arm64 cargo lacked isolated target/zig-cache: $(cat "$cargo_log")"
  grep -q "x86_64-apple-darwin $target_root/x86_64-apple-darwin $target_root/x86_64-apple-darwin/zig-cache" "$cargo_log" \
    || fail "x86_64 cargo lacked isolated target/zig-cache: $(cat "$cargo_log")"
  grep -q "aarch64-apple-darwin/release/acpmux .*x86_64-apple-darwin/release/acpmux" "$lipo_log" \
    || fail "lipo slice ordering wrong: $(cat "$lipo_log")"
  grep -q '^sha256=[0-9a-f]\{64\}$' "$out_bin.ref" \
    || fail "missing sha256 in out.ref: $(cat "$out_bin.ref")"

  # Warm cache-hit rerun must preserve out_bin and out_bin.ref mtime.
  local m_bin_before m_ref_before m_bin_after m_ref_after
  m_bin_before="$(file_mtime_ns "$out_bin")"
  m_ref_before="$(file_mtime_ns "$out_bin.ref")"
  PATH="$bin:$PATH" CI=1 CMUX_FLEET_WORKER_TRUSTED=0 \
    CMUX_NEXT_ACPMUX_ARCHS="arm64 x86_64" \
    CMUX_NEXT_ACPMUX_CACHE="$cache_dir" \
    CMUX_NEXT_ACPMUX_TARGET_DIR="$target_root" \
    TEST_CARGO_LOG="$cargo_log" TEST_LIPO_LOG="$lipo_log" \
    "$repo/scripts/cmux-next/build-acpmux.sh" --output "$out_bin" > "$base/build2.log" 2>&1 \
    || fail "warm build-acpmux.sh failed: $(cat "$base/build2.log")"
  m_bin_after="$(file_mtime_ns "$out_bin")"
  m_ref_after="$(file_mtime_ns "$out_bin.ref")"
  [[ "$m_bin_before" == "$m_bin_after" ]] || fail "warm build-acpmux.sh clobbered output mtime"
  [[ "$m_ref_before" == "$m_ref_after" ]] || fail "warm build-acpmux.sh clobbered output.ref mtime"

  # Failing one parallel slice must exit non-zero and surface its log.
  rm -rf "$cache_dir" "${barrier:?}"/*
  local fail_out
  if fail_out="$(PATH="$bin:$PATH" CI=1 CMUX_FLEET_WORKER_TRUSTED=0 \
    CMUX_NEXT_ACPMUX_ARCHS="arm64 x86_64" \
    CMUX_NEXT_ACPMUX_CACHE="$cache_dir" \
    CMUX_NEXT_ACPMUX_TARGET_DIR="$target_root" \
    TEST_CARGO_LOG="$cargo_log" TEST_LIPO_LOG="$lipo_log" TEST_BARRIER="$barrier" \
    TEST_REQUIRE_PARALLEL_CARGO=1 TEST_FAIL_TARGET="x86_64-apple-darwin" \
    "$repo/scripts/cmux-next/build-acpmux.sh" --output "$out_bin" 2>&1)"; then
    fail "parallel slice failure should fail build-acpmux.sh"
  fi
  grep -q "simulated failure for x86_64-apple-darwin" < <(printf '%s\n' "$fail_out") \
    || fail "missing parallel failure log: $fail_out"
}

# =============================================================================
# 3. build-ghostty-cli-helper.sh: parallel universal Zig + mtime preservation
# =============================================================================
test_ghostty_cli_helper() {
  local base="$WORK/ghostty"
  local repo="$base/repo"
  local bin="$base/bin"
  local barrier="$base/barrier"
  local zig_log="$base/zig.log"
  local fetch_log="$base/fetch.log"
  mkdir -p "$repo/scripts/cmux-next" "$repo/ghostty" "$bin" "$barrier"
  : > "$zig_log"
  : > "$fetch_log"

  sed 's|/usr/bin/lipo|fixture-lipo|g' "$ROOT/scripts/build-ghostty-cli-helper.sh" > "$repo/scripts/build-ghostty-cli-helper.sh"
  chmod 755 "$repo/scripts/build-ghostty-cli-helper.sh"
  cp "$ROOT/scripts/ghostty-zig-version.sh" "$repo/scripts/"
  cat > "$repo/scripts/cmux-next/zig-fetch-all.sh" <<'STUB'
#!/bin/sh
echo "prefetch $*" >> "${TEST_FETCH_LOG:?}"
exit 0
STUB
  chmod 755 "$repo/scripts/cmux-next/zig-fetch-all.sh"

  touch "$repo/ghostty/build.zig"
  printf '.minimum_zig_version = "1.2.3",\n' > "$repo/ghostty/build.zig.zon"
  git -C "$repo/ghostty" init -q
  git -C "$repo/ghostty" add .
  git -C "$repo/ghostty" -c user.name=t -c user.email=t@t commit -qm init

  cat > "$bin/fixture-lipo" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
cat "$2" "$3" > "$5"
chmod 755 "$5"
STUB
  cat > "$bin/zig" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "version" ]]; then echo "1.2.3"; exit 0; fi
if [[ "${1:-}" == "build" ]]; then
  prefix=""
  target="native"
  prev=""
  for a in "$@"; do
    if [[ "$prev" == "--prefix" ]]; then prefix="$a"; fi
    case "$a" in -Dtarget=*) target="${a#-Dtarget=}" ;; esac
    prev="$a"
  done
  printf '%s %s\n' "$target" "${ZIG_LOCAL_CACHE_DIR:-unset}" >> "${TEST_ZIG_LOG:?}"
  : > "${TEST_BARRIER:?}/$target.started"
  other="x86_64-macos"
  [[ "$target" == "x86_64-macos" ]] && other="aarch64-macos"
  if [[ "$target" == "native" ]]; then other="x86_64-macos"; fi
  i=0
  while [[ "$i" -lt 100 ]]; do
    started_count="$(find "${TEST_BARRIER}" -maxdepth 1 -name '*.started' | wc -l | tr -d ' ')"
    [[ "$started_count" -ge 2 ]] && break
    sleep 0.05
    i=$((i + 1))
  done
  started_count="$(find "${TEST_BARRIER}" -maxdepth 1 -name '*.started' | wc -l | tr -d ' ')"
  [[ "$started_count" -ge 2 ]] || { echo "zig slices did not run in parallel ($target)" >&2; exit 13; }
  mkdir -p "$prefix/bin"
  printf '#!/bin/sh\necho ghostty-%s\n' "$target" > "$prefix/bin/ghostty"
  chmod 755 "$prefix/bin/ghostty"
  exit 0
fi
exit 1
STUB
  chmod 755 "$bin/fixture-lipo" "$bin/zig"

  local out_bin="$base/out/ghostty"
  local cache_dir="$base/cache"
  PATH="$bin:$PATH" CMUX_ZIG="$bin/zig" CMUX_GHOSTTY_HELPER_CACHE_DIR="$cache_dir" \
    TEST_ZIG_LOG="$zig_log" TEST_FETCH_LOG="$fetch_log" TEST_BARRIER="$barrier" \
    "$repo/scripts/build-ghostty-cli-helper.sh" --universal --output "$out_bin" > "$base/u1.log" 2>&1 \
    || fail "universal build-ghostty-cli-helper.sh failed: $(cat "$base/u1.log")"

  # Prefetch ran exactly once; both slices ran with distinct non-unset ZIG_LOCAL_CACHE_DIR.
  local fetch_count unique_caches
  fetch_count="$(wc -l < "$fetch_log" | tr -d ' ')"
  [[ "$fetch_count" == "1" ]] || fail "expected 1 prefetch, got $fetch_count"
  unique_caches="$(awk '$2 != "unset" { print $2 }' "$zig_log" | sort -u | wc -l | tr -d ' ')"
  [[ "$unique_caches" == "2" ]] || fail "expected 2 isolated ZIG_LOCAL_CACHE_DIRs: $(cat "$zig_log")"

  # Warm rerun must hit cache and preserve out_bin mtime.
  local m_before m_after
  m_before="$(file_mtime_ns "$out_bin")"
  : > "$zig_log"
  : > "$fetch_log"
  PATH="$bin:$PATH" CMUX_ZIG="$bin/zig" CMUX_GHOSTTY_HELPER_CACHE_DIR="$cache_dir" \
    TEST_ZIG_LOG="$zig_log" TEST_FETCH_LOG="$fetch_log" TEST_BARRIER="$barrier" \
    "$repo/scripts/build-ghostty-cli-helper.sh" --universal --output "$out_bin" > "$base/u2.log" 2>&1 \
    || fail "warm build-ghostty-cli-helper.sh failed: $(cat "$base/u2.log")"
  [[ ! -s "$zig_log" ]] || fail "warm run invoked zig: $(cat "$zig_log")"
  [[ ! -s "$fetch_log" ]] || fail "warm run invoked prefetch: $(cat "$fetch_log")"
  m_after="$(file_mtime_ns "$out_bin")"
  [[ "$m_before" == "$m_after" ]] || fail "warm build-ghostty-cli-helper.sh clobbered output mtime"
}

# =============================================================================
# 4. ensure-remote-browser-host.sh: verified stamp fast-path + tamper heal
# =============================================================================
test_ensure_rb_host() {
  local base="$WORK/rbhost"
  local cache="$base/cache"
  local pin="$base/pin.json"
  local nohash_bin="$base/nohash"
  mkdir -p "$cache" "$nohash_bin"

  local payload="fake-remote-browser-host-payload-v1"
  local sha
  sha="$(python3 -I -c 'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest())' "$payload")"
  cat > "$pin" <<EOF
{
  "asset": "cmux-remote-browser-host-test",
  "sha256": "$sha",
  "r2_bucket": "bucket",
  "r2_key": "key"
}
EOF
  local dest="$cache/$sha/cmux-remote-browser-host-test"
  mkdir -p "$(dirname "$dest")"
  printf '%s' "$payload" > "$dest"
  chmod 755 "$dest"

  # 1st run verifies sha256 and writes $dest.verified.
  local got1
  got1="$(CMUX_NEXT_RB_HOST_PIN="$pin" CMUX_NEXT_RB_HOST_CACHE_DIR="$cache" \
    CMUX_RB_HOST_NO_STORE=1 CMUX_RB_HOST_NO_R2=1 \
    "$ROOT/scripts/cmux-next/ensure-remote-browser-host.sh")"
  [[ "$got1" == "$dest" ]] || fail "unexpected dest: $got1"
  [[ -f "$dest.verified" ]] || fail "expected $dest.verified stamp"

  # 2nd run must hit $dest.verified WITHOUT invoking shasum or sha256sum.
  cat > "$nohash_bin/shasum" <<'STUB'
#!/bin/sh
echo "shasum must not run on warm verified hit" >&2
exit 99
STUB
  cp "$nohash_bin/shasum" "$nohash_bin/sha256sum"
  chmod 755 "$nohash_bin/shasum" "$nohash_bin/sha256sum"
  local got2
  got2="$(PATH="$nohash_bin:$PATH" CMUX_NEXT_RB_HOST_PIN="$pin" CMUX_NEXT_RB_HOST_CACHE_DIR="$cache" \
    CMUX_RB_HOST_NO_STORE=1 CMUX_RB_HOST_NO_R2=1 \
    "$ROOT/scripts/cmux-next/ensure-remote-browser-host.sh")"
  [[ "$got2" == "$dest" ]] || fail "warm hit returned wrong path: $got2"

  # Tampering with $dest must invalidate .verified, delete damaged file + stamp, and fail closed.
  printf '%s' "tampered-bytes" > "$dest"
  local tamper_out
  if tamper_out="$(CMUX_NEXT_RB_HOST_PIN="$pin" CMUX_NEXT_RB_HOST_CACHE_DIR="$cache" \
    CMUX_RB_HOST_NO_STORE=1 CMUX_RB_HOST_NO_R2=1 \
    "$ROOT/scripts/cmux-next/ensure-remote-browser-host.sh" 2>&1)"; then
    fail "tampered binary should fail closed when no fetch source is available"
  fi
  grep -q "is damaged" < <(printf '%s\n' "$tamper_out") || fail "missing damaged warning: $tamper_out"
  [[ ! -e "$dest" && ! -e "$dest.verified" ]] || fail "damaged binary and stamp must be removed"

  # Replacing $dest with a symlink must never pass verified stamp check.
  printf '%s' "$payload" > "$base/real-target"
  ln -s "$base/real-target" "$dest"
  local sym_out
  if sym_out="$(CMUX_NEXT_RB_HOST_PIN="$pin" CMUX_NEXT_RB_HOST_CACHE_DIR="$cache" \
    CMUX_RB_HOST_NO_STORE=1 CMUX_RB_HOST_NO_R2=1 \
    "$ROOT/scripts/cmux-next/ensure-remote-browser-host.sh" 2>&1)"; then
    fail "symlinked cached binary should be rejected"
  fi
  grep -q "is damaged" < <(printf '%s\n' "$sym_out") || fail "missing damaged warning on symlink: $sym_out"
  [[ ! -L "$dest" ]] || fail "symlinked dest must be removed"
}

test_web_bundles
test_build_acpmux
test_ghostty_cli_helper
test_ensure_rb_host
echo "PASS: warm-build parallel and cache tests"
