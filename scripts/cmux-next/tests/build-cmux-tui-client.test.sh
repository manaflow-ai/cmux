#!/usr/bin/env bash
# build-cmux-tui-client.sh: a build host builds an unpublished tree's cmux-tui
# client set instead of waiting for a cmux-tui-artifacts run that a newer push
# may have replaced (cx-t3e5). A developer Mac refuses; an nx-remote job
# builds cmux-tui and the companions the bundle scripts name, with the build
# commit stamped so pin-cmux-tui.sh local-build accepts it; a clean tree reuses
# the set, and a tree with uncommitted cmux-tui edits rebuilds. Fake cargo.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
# git_q, and no background git maintenance in the scratch repositories.
# shellcheck source=scripts/cmux-next/tests/lib/git-fixture.sh
source "$ROOT/scripts/cmux-next/tests/lib/git-fixture.sh"
fail() { printf '%s\n' "$@" >&2; exit 1; }

src="$TMP/src"
git_q init "$src"
detector="cmux-tui/bindings/examples/rust-agent-screen-detection"
mkdir -p "$src/cmux-tui/crates/cmux-app-host" "$src/cmux-tui/crates/cmux-holder" "$src/$detector" "$src/scripts/cmux-next" "$src/scripts/ci" "$TMP/bin"
cp "$ROOT/scripts/cmux-next/pin-cmux-tui.sh" "$ROOT/scripts/cmux-next/build-cmux-tui-client.sh" "$src/scripts/cmux-next/"
cp "$ROOT/scripts/ci/cmux_tui_tree_key.py" "$ROOT/scripts/ci/ci_process_tree.py" "$src/scripts/ci/"
cp "$ROOT/scripts/cmux-next/cmux-tui-tree-inputs.txt" "$src/scripts/cmux-next/"
mkdir -p "$src/scripts/lib"; cp "$ROOT/scripts/lib/cargo-heal.sh" "$src/scripts/lib/"
echo reducer > "$src/scripts/cmux-next/build-layout-reducer-ffi.sh"
"$ROOT/scripts/cmux-next/tests/lib/tree-inputs-fixture.sh" "$src"
echo '[package]' > "$src/cmux-tui/crates/cmux-app-host/Cargo.toml"
echo '[package]' > "$src/cmux-tui/crates/cmux-holder/Cargo.toml"
echo '[package]' > "$src/$detector/Cargo.toml"
printf '#!/bin/sh\n# installs cmux-app-host, cmux-holder, cmux-agent-screen-detection and cmux-launch-preread beside cmux\n' > "$src/scripts/cmux-next/bundle-cmux-tui.sh"
echo one > "$src/cmux-tui/a"
git_q -C "$src" add -A
git_q -C "$src" commit -m one

# cargo build -p P --bin B [--bin B2...]: writes $CARGO_TARGET_DIR/release/B for
# each --bin, each reporting CMUX_TUI_BUILD_COMMIT the way the real binary's
# --version does, and logs one line per invocation under its first --bin.
cat > "$TMP/bin/cargo" <<'EOF'
#!/usr/bin/env bash
names=()
while [[ $# -gt 0 ]]; do case "$1" in --bin) names+=("$2"); shift ;; esac; shift; done
mkdir -p "$CARGO_TARGET_DIR/release"
for name in "${names[@]}"; do
  printf '#!/bin/sh\necho "%s 0.1.0 (%s 2026-10-08)"\n' "$name" "${CMUX_TUI_BUILD_COMMIT:-0000000000000000000000000000000000000000}" > "$CARGO_TARGET_DIR/release/$name"
  chmod 755 "$CARGO_TARGET_DIR/release/$name"
done
echo "${names[0]} $PWD" >> "$FAKE_CARGO_LOG"
# Cargo's freshness: a workspace crate recompiles only when a source file is
# newer than its last build in this target, whichever checkout that was from.
stamp="$CARGO_TARGET_DIR/.fake-stamp-${names[0]}"
if [[ ! -e "$stamp" || -n "$(find "$PWD" -path "$PWD/target" -prune -o -type f -newer "$stamp" -print | head -1)" ]]; then
  echo "$PWD" > "$CARGO_TARGET_DIR/release/${names[0]}.compiled-from"
  touch "$stamp"
fi
EOF
chmod 755 "$TMP/bin/cargo"
run() { (cd "$src" && env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP" TMPDIR="$TMP" FAKE_CARGO_LOG="$TMP/cargo.log" "$@"); }
builds() { grep -c . "$TMP/cargo.log" 2>/dev/null || echo 0; }

if run bash scripts/cmux-next/build-cmux-tui-client.sh 2>"$TMP/err"; then fail "a developer Mac built cmux-tui"; fi
grep -q "never runs Cargo" "$TMP/err" || fail "unexpected refusal: $(cat "$TMP/err")"

path=$(run NX_JOB_ID=job bash scripts/cmux-next/build-cmux-tui-client.sh --print-path 2>"$TMP/err") || fail "an nx-remote job did not build: $(cat "$TMP/err")"
[[ -x "$path" && -x "$(dirname "$path")/cmux-tui-host" && -x "$(dirname "$path")/cmux-holder" && -x "$(dirname "$path")/cmux-agent-screen-detection" ]] || fail "missing client set at $path: $(ls "$(dirname "$path")" 2>&1)"
(cd "$src" && bash scripts/cmux-next/pin-cmux-tui.sh local-build "$path") || fail "pin-cmux-tui.sh local-build refused the build"
[[ "$(builds)" == 3 ]] || fail "want cmux-tui, cmux-holder and the detector built once each: $(cat "$TMP/cargo.log")"
# The app host runs from cmux-tui by argv[0] (link-folded-hosts.sh): never built on its own.
if [[ -e "$(dirname "$path")/cmux-app-host" ]] || grep -q '^cmux-app-host ' "$TMP/cargo.log"; then
  fail "cmux-app-host was built on its own: $(cat "$TMP/cargo.log")"
fi
# The detector is its own Cargo workspace: built from its own directory.
grep -qx "cmux-agent-screen-detection $src/$detector" "$TMP/cargo.log" \
  || grep -q "^cmux-agent-screen-detection .*/rust-agent-screen-detection$" "$TMP/cargo.log" \
  || fail "the detector was not built from $detector: $(cat "$TMP/cargo.log")"

again=$(run NX_JOB_ID=job bash scripts/cmux-next/build-cmux-tui-client.sh --print-path 2>/dev/null)
[[ "$again" == "$path" && "$(builds)" == 3 ]] || fail "a clean tree rebuilt its set"

# A failed/invalid key lookup must never authorize reuse of a local executable.
# Exercise the real pin command with its key process fault-injected, independently
# of the build cache and without network access.
key_script="$src/scripts/ci/cmux_tui_tree_key.py"
cp "$key_script" "$TMP/real-key.py"
cat > "$key_script" <<'PY'
import os
import sys

case = os.environ["KEY_CASE"]
head = sys.argv[-1] == "HEAD"
if case == "both-error":
    sys.exit(1)
if case == "both-empty":
    sys.exit(0)
if case == "malformed":
    print("garbage")
    sys.exit(0)
if case == "head-error" and head:
    sys.exit(1)
print("b" * 40 if case == "different" and head else "a" * 40)
if case == "error-with-output":
    sys.exit(1)
PY
run KEY_CASE=same bash scripts/cmux-next/pin-cmux-tui.sh local-build "$path" || fail "valid equal keys refused"
for key_case in both-error both-empty malformed head-error different error-with-output; do
  if run KEY_CASE="$key_case" bash scripts/cmux-next/pin-cmux-tui.sh local-build "$path" >/dev/null 2>&1; then
    fail "local-build accepted $key_case"
  fi
done
cp "$TMP/real-key.py" "$key_script"

echo edit >> "$src/cmux-tui/a"
run NX_JOB_ID=job bash scripts/cmux-next/build-cmux-tui-client.sh --print-path >/dev/null 2>&1 || fail "a dirty tree did not build"
[[ "$(builds)" == 6 ]] || fail "a tree with uncommitted cmux-tui edits reused the set"

# A cmux-ci fleet job or step (CMUX_CI_PHASE_FILE set; a scripts/measure/ bench runs reload.sh in
# one, with no NX_JOB_ID or CI) builds too, in the host's shared cache (CI_SHARED_CACHE_DIR) so
# the next step's fresh checkout compiles incrementally (#30855).
git_q -C "$src" commit -am two
rm -rf "$src/cmux-tui/target" # a step's checkout is fresh
run CMUX_CI_PHASE_FILE="$TMP/phases.jsonl" CI_SHARED_CACHE_DIR="$TMP/shared" bash scripts/cmux-next/build-cmux-tui-client.sh --print-path >/dev/null 2>"$TMP/err" \
  || fail "a fleet step did not build: $(cat "$TMP/err")"
[[ "$(builds)" == 9 ]] || fail "a fleet step did not build the set once: $(cat "$TMP/cargo.log")"
[[ -x "$TMP/shared/cmux-tui-client-target/release/cmux-tui" ]] || fail "a fleet step did not build in the shared cache"
# The optional reader can land after the bundle scripts. Absent source must
# not leak a leftover shared-target binary into the newly staged set.
[[ ! -e "$(dirname "$path")/cmux-launch-preread" ]] || fail "missing source bundled preread"
mkdir -p "$src/cmux-tui/crates/cmux-launch-preread"
echo '[package]' > "$src/cmux-tui/crates/cmux-launch-preread/Cargo.toml"
path=$(run NX_JOB_ID=job CI_SHARED_CACHE_DIR="$TMP/shared" bash scripts/cmux-next/build-cmux-tui-client.sh --print-path 2>"$TMP/err") \
  || fail "reader source did not build: $(cat "$TMP/err")"
[[ -x "$(dirname "$path")/cmux-launch-preread" ]] || fail "reader missing from client set"
[[ "$(builds)" == 13 ]] || fail "reader did not build in its own invocation: $(cat "$TMP/cargo.log")"
grep -qx "cmux-launch-preread $src/cmux-tui" "$TMP/cargo.log" || fail "reader not built in workspace"
rm "$src/cmux-tui/crates/cmux-launch-preread/Cargo.toml"
echo dirty >> "$src/cmux-tui/a"
path=$(run NX_JOB_ID=job CI_SHARED_CACHE_DIR="$TMP/shared" bash scripts/cmux-next/build-cmux-tui-client.sh --print-path 2>"$TMP/err") \
  || fail "missing reader source failed: $(cat "$TMP/err")"
[[ -f "$TMP/shared/cmux-tui-client-target/release/cmux-launch-preread" ]] || fail "stale fixture missing"
[[ ! -e "$(dirname "$path")/cmux-launch-preread" ]] || fail "stale target reader bundled without source"
# Two checkouts share one target (fleet warm slots and step checkouts do). Tree
# A was checked out before tree B built: A's sources are older than B's build,
# so Cargo would hand A B's artifacts, build scripts included (step 76c434d3:
# cmux-wallpaper's build script from a deleted checkout, "engine.wgsl: missing").
# The script makes Cargo rebuild A's own crates.
git_q clone -q "$src" "$TMP/treeA"
git_q clone -q "$src" "$TMP/treeB"
(cd "$TMP/treeA" && git ls-files -z | xargs -0 touch -t 202001010000)
both() { (cd "$1" && env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP" TMPDIR="$TMP" FAKE_CARGO_LOG="$TMP/cargo.log" \
  CMUX_CI_PHASE_FILE="$TMP/phases.jsonl" CI_SHARED_CACHE_DIR="$TMP/shared2" bash scripts/cmux-next/build-cmux-tui-client.sh >/dev/null 2>"$TMP/err") \
  || fail "$1 did not build: $(cat "$TMP/err")"; }
both "$TMP/treeB"
from="$TMP/shared2/cmux-tui-client-target/release/cmux-tui.compiled-from"
[[ "$(cat "$from")" == "$TMP/treeB/cmux-tui" ]] || fail "tree B did not compile: $(cat "$from")"
sleep 1
both "$TMP/treeA"
[[ "$(cat "$from")" == "$TMP/treeA/cmux-tui" ]] || fail "tree A got tree B's artifacts from the shared target: compiled from $(cat "$from")"
[[ "$(cat "$TMP/shared2/cmux-tui-client-target/.cmux-last-root")" == "$TMP/treeA" ]] || fail "the target does not record tree A as its last checkout"
# The same checkout again keeps Cargo's incremental reuse: nothing touched.
sleep 1
both "$TMP/treeA"
[[ "$TMP/treeA/cmux-tui/a" -ot "$TMP/shared2/cmux-tui-client-target/.fake-stamp-cmux-tui" ]] || fail "a rebuild from the same checkout touched its sources"
# Every path dependency the built crates reach outside their roots is under a
# root the script touches: a crate outside them would stay stale.
roots=$(sed -n 's/^rust_roots=(\(.*\))$/\1/p' "$ROOT/scripts/cmux-next/build-cmux-tui-client.sh")
[[ -n "$roots" ]] || fail "no rust_roots in build-cmux-tui-client.sh"
while IFS= read -r manifest; do
  while IFS= read -r rel; do
    dep=$(cd "$(dirname "$ROOT/$manifest")" && cd "$rel" 2>/dev/null && pwd) || continue
    inside=0
    for r in $roots; do [[ "$dep" == "$ROOT/$r" || "$dep" == "$ROOT/$r/"* ]] && inside=1; done
    [[ "$inside" == 1 ]] || fail "$manifest depends on $rel, outside rust_roots ($roots)"
  done < <(grep -oE 'path *= *"[^"]+"' "$ROOT/$manifest" | sed 's/.*"\(.*\)"/\1/')
done < <(cd "$ROOT" && for r in $roots; do git ls-files -- ":(glob)$r/**/Cargo.toml"; done)

# --arch universal builds both aarch64-apple-darwin and x86_64-apple-darwin, lipos
# every staged binary, verifies both slices, and keeps its output separate from native.
u_src="$TMP/universal-src"
git_q clone -q "$src" "$u_src"
mkdir -p "$u_src/scripts/lib" "$TMP/u-bin"
printf '#!/usr/bin/env bash\necho Darwin\n' > "$TMP/u-bin/uname"
chmod 755 "$TMP/u-bin/uname"
  cp "$ROOT/scripts/lib/rust-targets.sh" "$u_src/scripts/lib/"
  cat > "$TMP/u-bin/rustup" <<'EOF'
#!/usr/bin/env bash
if [[ "$1 $2 $3" == "target list --installed" ]]; then
  printf '%s\n' aarch64-apple-darwin x86_64-apple-darwin
  exit 0
fi
echo "unexpected rustup call: $*" >&2
exit 1
EOF
  cat > "$TMP/u-bin/cargo" <<'EOF'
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
rel="$CARGO_TARGET_DIR/${target:+$target/}release"
mkdir -p "$rel"
arch_tag="native"
[[ "$target" == aarch64-apple-darwin ]] && arch_tag="arm64"
[[ "$target" == x86_64-apple-darwin ]] && arch_tag="x86_64"
for name in "${names[@]}"; do
  printf '#!/bin/sh\n# archs: %s\necho "%s 0.1.0 (%s 2026-10-08)"\n' "$arch_tag" "$name" "${CMUX_TUI_BUILD_COMMIT:-0000000000000000000000000000000000000000}" > "$rel/$name"
  chmod 755 "$rel/$name"
done
echo "${names[0]} ${target:-native}" >> "$FAKE_U_CARGO_LOG"
EOF
  cat > "$TMP/u-bin/lipo" <<'EOF'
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
  # Preserve the executable body from the first slice with combined arch metadata.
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
echo "unexpected lipo call: $*" >&2
exit 1
EOF
  chmod 755 "$TMP/u-bin/rustup" "$TMP/u-bin/cargo" "$TMP/u-bin/lipo"
  run_u() {
    (cd "$u_src" && env -i PATH="$TMP/u-bin:/usr/bin:/bin" HOME="$TMP" TMPDIR="$TMP" \
      NX_JOB_ID=job FAKE_U_CARGO_LOG="$TMP/u-cargo.log" \
      bash scripts/cmux-next/build-cmux-tui-client.sh "$@")
  }
  native_p=$(run_u --print-path 2>"$TMP/u-err") || fail "native build failed: $(cat "$TMP/u-err")"
  univ_p=$(run_u --arch universal --print-path 2>"$TMP/u-err") || fail "universal build failed: $(cat "$TMP/u-err")"
  [[ "$univ_p" != "$native_p" ]] || fail "universal output collided with native cache path: $univ_p"
  for bin in cmux-tui cmux-tui-host cmux-holder cmux-agent-screen-detection; do
    f="$(dirname "$univ_p")/$bin"
    [[ -x "$f" ]] || fail "universal client set missing $bin"
    "$TMP/u-bin/lipo" "$f" -verify_arch arm64 || fail "$bin missing arm64 slice"
    "$TMP/u-bin/lipo" "$f" -verify_arch x86_64 || fail "$bin missing x86_64 slice"
  done
  (cd "$u_src" && bash scripts/cmux-next/pin-cmux-tui.sh local-build "$univ_p") || fail "pin local-build refused universal binary"
  grep -qx "cmux-tui aarch64-apple-darwin" "$TMP/u-cargo.log" || fail "missing arm64 cmux-tui build"
  grep -qx "cmux-tui x86_64-apple-darwin" "$TMP/u-cargo.log" || fail "missing x86_64 cmux-tui build"
  before_reuse=$(wc -l < "$TMP/u-cargo.log" | tr -d ' ')
  univ_again=$(run_u --arch universal --print-path 2>"$TMP/u-err") || fail "universal reuse failed: $(cat "$TMP/u-err")"
  after_reuse=$(wc -l < "$TMP/u-cargo.log" | tr -d ' ')
  [[ "$univ_again" == "$univ_p" && "$before_reuse" == "$after_reuse" ]] || fail "universal clean tree rebuilt instead of reusing"
  if run_u --arch bogus --print-path 2>"$TMP/u-err"; then fail "invalid --arch succeeded"; fi

echo "build-cmux-tui-client: ok"
