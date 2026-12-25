#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Verifies build-cmux-tui-client.sh parallel execution:
#   1. Single-arch runs external-workspace companions concurrently with cmux-tui
#      (proven via a rendezvous barrier) while keeping cmux-tui in $target_dir.
#   2. Universal (--arch universal) runs both arm64 and x86_64 slices of cmux-tui
#      and external-workspace companions concurrently (4-way rendezvous barrier)
#      in isolated target dirs, and lipos deterministic arm64 + x86_64 slices.
#   3. A failing companion or target slice fails closed and publishes no output.
# Runs on Linux and macOS.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
# shellcheck source=scripts/cmux-next/tests/lib/git-fixture.sh
source "$ROOT/scripts/cmux-next/tests/lib/git-fixture.sh"
fail() { printf 'FAIL: %s\n%s\n' "$1" "${2:-}" >&2; exit 1; }

src="$TMP/src"
git_q init "$src"
detector="cmux-tui/bindings/examples/rust-agent-screen-detection"
mkdir -p "$src/cmux-tui/crates/cmux-holder" "$src/$detector" "$src/scripts/cmux-next" "$src/scripts/ci" "$src/scripts/lib"
cp "$ROOT/scripts/cmux-next/pin-cmux-tui.sh" "$ROOT/scripts/cmux-next/build-cmux-tui-client.sh" "$src/scripts/cmux-next/"
cp "$ROOT/scripts/ci/cmux_tui_tree_key.py" "$ROOT/scripts/ci/ci_process_tree.py" "$src/scripts/ci/"
cp "$ROOT/scripts/cmux-next/cmux-tui-tree-inputs.txt" "$src/scripts/cmux-next/"
cp "$ROOT/scripts/lib/cargo-heal.sh" "$ROOT/scripts/lib/rust-targets.sh" "$src/scripts/lib/"
echo reducer > "$src/scripts/cmux-next/build-layout-reducer-ffi.sh"
"$ROOT/scripts/cmux-next/tests/lib/tree-inputs-fixture.sh" "$src"
echo '[package]' > "$src/cmux-tui/crates/cmux-holder/Cargo.toml"
echo '[package]' > "$src/$detector/Cargo.toml"
printf '#!/bin/sh\n# installs cmux-holder and cmux-agent-screen-detection beside cmux\n' > "$src/scripts/cmux-next/bundle-cmux-tui.sh"
echo one > "$src/cmux-tui/a"
git_q -C "$src" add -A
git_q -C "$src" commit -m one

bin="$TMP/bin"
mkdir -p "$bin"
printf '#!/usr/bin/env bash\necho Darwin\n' > "$bin/uname"
cat > "$bin/rustup" <<'SH'
#!/usr/bin/env bash
if [[ "$1 $2 $3" == "target list --installed" ]]; then
  printf '%s\n' aarch64-apple-darwin x86_64-apple-darwin
  exit 0
fi
exit 0
SH
cat > "$bin/lipo" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == -create ]]; then
  shift
  inputs=(); out=""
  while [[ $# -gt 0 ]]; do
    if [[ "$1" == -output ]]; then out="$2"; shift 2; continue; fi
    inputs+=("$1"); shift
  done
  archs=""
  for f in "${inputs[@]}"; do
    a="$(sed -n 's/^# archs: //p' "$f" | head -1)"
    archs="${archs:+$archs }$a"
  done
  {
    head -n 1 "${inputs[0]}"
    printf '# archs: %s\n' "$archs"
    tail -n +3 "${inputs[0]}"
  } > "$out"
  chmod 755 "$out"
  exit 0
fi
if [[ "${2:-}" == -verify_arch ]]; then
  have=" $(sed -n 's/^# archs: //p' "$1" | head -1) "
  [[ "$have" == *" $3 "* ]]
  exit $?
fi
exit 1
SH
cat > "$bin/cargo" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
names=(); target=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --bin) names+=("$2"); shift ;;
    --target) target="$2"; shift ;;
  esac
  shift
done
first="${names[0]}"
printf '%s %s %s %s\n' "$first" "${target:-native}" "$CARGO_TARGET_DIR" "${ZIG_LOCAL_CACHE_DIR:-unset}" >> "${CARGO_LOG:?}"

if [[ -n "${FAIL_COMP:-}" && "$first" == "$FAIL_COMP" ]]; then
  echo "stub cargo: forced failure for $first" >&2
  exit 7
fi

if [[ -n "${BARRIER_DIR:-}" && -n "${BARRIER_EXPECT:-}" ]]; then
  tag="${first}__${target:-native}"
  case " $BARRIER_EXPECT " in
    *" $tag "*)
      : > "$BARRIER_DIR/$tag"
      waited=0
      for want in $BARRIER_EXPECT; do
        while [[ ! -f "$BARRIER_DIR/$want" ]]; do
          if (( waited >= 80 )); then
            echo "stub cargo: $want never started concurrently with $tag" >&2
            exit 9
          fi
          sleep 0.05
          waited=$((waited + 1))
        done
      done
      ;;
  esac
fi

rel="$CARGO_TARGET_DIR/${target:+$target/}release"
mkdir -p "$rel"
arch_tag="native"
[[ "$target" == aarch64-apple-darwin ]] && arch_tag="arm64"
[[ "$target" == x86_64-apple-darwin ]] && arch_tag="x86_64"
for name in "${names[@]}"; do
  printf '#!/bin/sh\n# archs: %s\necho "%s 0.1.0 (%s 2026-10-08)"\n' \
    "$arch_tag" "$name" "${CMUX_TUI_BUILD_COMMIT:-0000000000000000000000000000000000000000}" > "$rel/$name"
  chmod 755 "$rel/$name"
done
SH
chmod 755 "$bin"/*

# 1. Single-arch runs cmux-tui and external companion concurrently; cmux-tui stays in shared target_dir.
mkdir -p "$TMP/b1"
log1="$TMP/log1"
out1="$(cd "$src" && env -i PATH="$bin:/usr/bin:/bin" HOME="$TMP" TMPDIR="$TMP" \
  NX_JOB_ID=test CI_SHARED_CACHE_DIR="$TMP/shared1" CARGO_LOG="$log1" \
  BARRIER_DIR="$TMP/b1" BARRIER_EXPECT="cmux-tui__native cmux-agent-screen-detection__native" \
  bash scripts/cmux-next/build-cmux-tui-client.sh --print-path 2>"$TMP/err1")" \
  || fail "single-arch parallel build failed" "$(cat "$TMP/err1")"
[[ -x "$out1" && -x "$(dirname "$out1")/cmux-holder" && -x "$(dirname "$out1")/cmux-agent-screen-detection" ]] \
  || fail "single-arch missing outputs"
grep -qx "cmux-tui native $TMP/shared1/cmux-tui-client-target $TMP/shared1/cmux-tui-client-target/zig-cache" "$log1" \
  || fail "cmux-tui did not keep primary target_dir / zig-cache" "$(cat "$log1")"
grep -qx "cmux-agent-screen-detection native $TMP/shared1/cmux-tui-client-target/companions/cmux-agent-screen-detection unset" "$log1" \
  || fail "external companion did not use isolated target_dir" "$(cat "$log1")"

# 2. Universal (--arch universal) runs all 4 lanes (2 arches x {cmux-tui, external companion}) concurrently.
mkdir -p "$TMP/b2"
log2="$TMP/log2"
out2="$(cd "$src" && env -i PATH="$bin:/usr/bin:/bin" HOME="$TMP" TMPDIR="$TMP" \
  ZIG_LOCAL_CACHE_DIR="$TMP/outer-shared-zig-cache" \
  NX_JOB_ID=test CI_SHARED_CACHE_DIR="$TMP/shared2" CARGO_LOG="$log2" \
  BARRIER_DIR="$TMP/b2" \
  BARRIER_EXPECT="cmux-tui__aarch64-apple-darwin cmux-tui__x86_64-apple-darwin cmux-agent-screen-detection__aarch64-apple-darwin cmux-agent-screen-detection__x86_64-apple-darwin" \
  bash scripts/cmux-next/build-cmux-tui-client.sh --arch universal --print-path 2>"$TMP/err2")" \
  || fail "universal 4-way parallel build failed" "$(cat "$TMP/err2")"
grep -qx "cmux-tui aarch64-apple-darwin $TMP/shared2/cmux-tui-client-target $TMP/shared2/cmux-tui-client-target/zig-cache" "$log2" \
  || fail "universal arm64 did not isolate ZIG_LOCAL_CACHE_DIR" "$(cat "$log2")"
grep -qx "cmux-tui x86_64-apple-darwin $TMP/shared2/cmux-tui-client-target/slice-x86_64-apple-darwin $TMP/shared2/cmux-tui-client-target/slice-x86_64-apple-darwin/zig-cache" "$log2" \
  || fail "universal x86_64 did not isolate ZIG_LOCAL_CACHE_DIR" "$(cat "$log2")"
for b in cmux-tui cmux-tui-host cmux-holder cmux-agent-screen-detection; do
  f="$(dirname "$out2")/$b"
  [[ -x "$f" ]] || fail "universal missing $b"
  grep -qx "# archs: arm64 x86_64" "$f" || fail "$b slices not deterministic arm64 x86_64" "$(cat "$f")"
done

# 3. Failing companion fails closed and leaves no published cache directory.
echo two >> "$src/cmux-tui/a"
log3="$TMP/log3"
set +e
out3="$(cd "$src" && env -i PATH="$bin:/usr/bin:/bin" HOME="$TMP" TMPDIR="$TMP" \
  NX_JOB_ID=test CI_SHARED_CACHE_DIR="$TMP/shared3" CARGO_LOG="$log3" \
  FAIL_COMP="cmux-agent-screen-detection" \
  bash scripts/cmux-next/build-cmux-tui-client.sh --arch universal --print-path 2>"$TMP/err3")"
rc=$?
set -e
[[ "$rc" != 0 ]] || fail "failing companion unexpectedly succeeded" "$(cat "$TMP/err3")"
[[ -z "$out3" ]] || fail "failing build printed output path $out3"

echo "PASS: build-cmux-tui-client.sh parallel universal and companion builds"
