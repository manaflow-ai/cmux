#!/usr/bin/env bash
# scripts/ci/feat-parity-check.sh: feat-cmux-next checks with no fleet mode before 2026-10-29
# (rust-workspaces roots, the Rust SDK and its MSRV, the CEF shim C++ tests, web/), as fleet steps.
# Stub cargo, rustup and bun record what runs; rust-workspaces.py is the real one on a scratch repo.
set -euo pipefail
# shellcheck source=scripts/cmux-next/tests/lib/git-fixture.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../cmux-next/tests/lib/git-fixture.sh"  # drops inherited GIT_DIR/GIT_CONFIG redirects; turns off background maintenance
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
SCRIPT="$ROOT/scripts/ci/feat-parity-check.sh"
BASE_TMP=$(mktemp -d); git_fixture_trap_exit 'rm -rf "$BASE_TMP"'
fail() { echo "FAIL: $*"; exit 1; }
calls() { cat "$TMP/calls" 2>/dev/null || true; }
python3 -c 'import tomllib' 2>/dev/null || { echo "SKIP: python3 has no tomllib"; exit 0; }
init_stub_bin() {
  TMP="$1"
  mkdir -p "$TMP"
mkdir -p "$TMP/bin"
cat >"$TMP/bin/cargo" <<STUB
#!/bin/bash
# rust-workspaces.py's probes, unrecorded: no nextest here (so the tests are plain cargo test), metadata says nothing.
[[ "\$1 \$2" != "nextest --version" ]] || exit 1
[[ "\$1" != metadata ]] || exit 0
echo "cargo \$(basename "\$PWD") \${CARGO_TARGET_DIR:-unset} \$*" >> "$TMP/calls"
[[ "\${CARGO_RED:-}" != "\$1" ]]
STUB
cat >"$TMP/bin/rustup" <<STUB
#!/bin/bash
echo "rustup \$(basename "\$PWD") \${RUSTUP_TOOLCHAIN:+[\$RUSTUP_TOOLCHAIN] }\$*" >> "$TMP/calls"
[[ "\$1" != which ]] || echo "\${RUSTUP_WHICH_CARGO:-$TMP/bin/cargo}"
[[ "\$1" != run ]] || { shift 2; exec "$TMP/bin/cargo" "\$@"; }
STUB
printf '#!/bin/bash\necho "${FAKE_OS:-Linux}"\n' >"$TMP/bin/uname"
cat >"$TMP/bin/swift" <<STUB
#!/bin/bash
echo "swift \${CMUX_SWIFTPM_TARGET_LINUX:-unset} \$*" >> "$TMP/calls"
STUB
cat >"$TMP/bin/bun" <<STUB
#!/bin/bash
[[ "\$1" != --version ]] || { echo 1.4.4; exit 0; }
echo "bun \$(basename "\$PWD") \$*" >> "$TMP/calls"
STUB
chmod +x "$TMP/bin/"*
# Linked after the chmod: chmod follows a symlink, so `chmod +x $TMP/bin/*` reached the runner's own python3 and
# failed "Operation not permitted" wherever that file is not the runner user's (cmux#75908 put the link first).
ln -s "$(command -v python3)" "$TMP/bin/python3"
}

# Run the 4 independent fixture groups concurrently (Bash 3.2 compatible; no wait -n).
(
  set -euo pipefail
  init_stub_bin "$BASE_TMP/g1"
# A checkout with every input the modes read.
W="$TMP/work"
mkdir -p "$W/.github/workflows" "$W/Packages/Shared/Port/Tests" "$W/Packages/Shared/NoTests" "$W/.github/scripts" "$W/crates/ws" "$W/crates/pinned" "$W/crates/off" "$W/cmux-tui" "$W/scripts/cmux-next" "$W/web/scripts"
cp "$ROOT/.github/scripts/rust-workspaces.py" "$W/.github/scripts/"
cat >"$W/.github/rust-workspaces.toml" <<'TOML'
[[workspace]]
root = "crates/ws"
run = true

[[workspace]]
root = "crates/pinned"
run = true

[[workspace]]
root = "crates/off"
skip = "a test root nothing checks"
TOML
printf '[package]\nname = "ws"\nversion = "0.1.0"\n\n[workspace]\n' >"$W/crates/ws/Cargo.toml"
printf '[package]\nname = "pinned"\nversion = "0.1.0"\n\n[workspace]\n' >"$W/crates/pinned/Cargo.toml"
printf '[toolchain]\nchannel = "1.90.0"\n' >"$W/crates/pinned/rust-toolchain.toml"
printf '[toolchain]\nchannel = "1.95.0"\n' >"$W/cmux-tui/rust-toolchain.toml"
printf '[package]\nname = "off"\nversion = "0.1.0"\n\n[workspace]\n' >"$W/crates/off/Cargo.toml"
cat >"$W/.github/workflows/swift-linux-packages.yml" <<'YML'
jobs:
  packages:
    strategy:
      matrix:
        include:
          - group: shared
            packages: >-
              Packages/Shared/Port
              Packages/Shared/NoTests
          - group: one
            packages: Packages/Shared/Single
          - group: vendored
            packages: vendor/sdk-prerelease
    steps:
      - run: echo Packages/Shared/Other
YML
touch "$W/Packages/Shared/Port/Tests/.keep" "$W/Packages/Shared/NoTests/Package.swift"
mkdir -p "$W/Packages/Shared/Single" && touch "$W/Packages/Shared/Single/Package.swift"
mkdir -p "$W/vendor/sdk-prerelease" && touch "$W/vendor/sdk-prerelease/Package.swift"
for t in a b; do printf '#!/bin/bash\necho "cpp %s" >> "%s"\n[[ "%s" != "${CPP_RED:-}" ]]\n' "$t" "$TMP/calls" "$t" >"$W/scripts/cmux-next/test-$t-cpp.sh"; done
printf '#!/bin/bash\necho "run-tests $*" >> "%s"\n' "$TMP/calls" >"$W/web/scripts/run-tests.sh"
# The web step's bun is the one webviews/package.json pins (scripts/webviews_bun_version.py).
mkdir -p "$W/webviews"
printf '{"devEngines": {"packageManager": {"name": "bun", "version": "1.4.4"}}}\n' >"$W/webviews/package.json"
chmod +x "$W"/scripts/cmux-next/*.sh "$W/web/scripts/run-tests.sh"
git -C "$W" init -q && git -C "$W" add -A && git -C "$W" -c user.email=t@t -c user.name=t commit -qm fixture
run() { (cd "$W" && env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP" "$@" /bin/bash "$SCRIPT" "${ARGS[@]}") 2>&1; }
calls() { cat "$TMP/calls" 2>/dev/null || true; }

ARGS=(sdk-rust)
out=$(run) && fail "ran outside a fleet step"
grep -q 'cmux-ci run --class light --script scripts/ci/feat-parity-check.sh' < <(printf '%s\n' "$out") || fail "refusal does not name the fleet command: $out"
[[ -z "$(calls)" ]] || fail "ran tools outside a fleet step: $(calls)"

# rust-workspace ROOT: the root's toolchain, then rust-workspaces.py run (clippy, then cargo test).
# A root with no rust-toolchain.toml gets cmux-tui's channel, as setup-cmux-tui-rust makes it the default.
ARGS=(rust-workspace crates/pinned)
out=$(run CMUX_CI_STEP_KEY=k) || fail "rust-workspace (pinned) refused: $out"
grep -q '^rustup pinned toolchain install$' "$TMP/calls" || fail "no toolchain install in the pinned root: $(calls)"
grep -q 'RUSTUP_TOOLCHAIN\|\[1.95.0\]' "$TMP/calls" && fail "a pinned root got cmux-tui's toolchain: $(calls)"
rm -f "$TMP/calls"
ARGS=(rust-workspace crates/ws)
out=$(run CMUX_CI_STEP_KEY=k) || fail "rust-workspace refused: $out"
grep -q '^rustup work \[1.95.0\] toolchain install 1.95.0 --profile minimal --component clippy --component rustfmt$' "$TMP/calls" || fail "an unpinned root did not get cmux-tui's toolchain: $(calls)"
grep -q '^cargo ws .*/.build/rust-workspace-target/crates__ws clippy --workspace --all-targets -- -D warnings$' "$TMP/calls" || fail "clippy: $(calls)"
grep -q '^cargo ws .*/.build/rust-workspace-target/crates__ws test --workspace$' "$TMP/calls" || fail "test: $(calls)"
grep -q 'feat-parity-check: green' < <(printf '%s\n' "$out") || fail "no green summary: $out"
rm -f "$TMP/calls"
# The cargo on a fleet Mac's PATH is not always the rustup proxy: then `cargo clippy` finds no
# cargo-clippy (2026-10-29, step dbb2c454 on cmux8s: "error: no such command: `clippy`"). The
# root's toolchain cargo (`rustup which cargo`, whose bin dir holds cargo-clippy) must run them.
mkdir -p "$TMP/toolchain"
cat >"$TMP/toolchain/cargo" <<STUB
#!/bin/bash
[[ "\$1 \$2" != "nextest --version" ]] || exit 1
[[ "\$1" != metadata ]] || exit 0
echo "toolchain-cargo \$(basename "\$PWD") \$*" >> "$TMP/calls"
STUB
chmod +x "$TMP/toolchain/cargo"
for root in crates/ws crates/pinned; do
  ARGS=(rust-workspace "$root")
  out=$(run CMUX_CI_STEP_KEY=k RUSTUP_WHICH_CARGO="$TMP/toolchain/cargo") || fail "rust-workspace $root with a non-proxy PATH cargo is red: $out"
  name="${root#crates/}"
  grep -q "^toolchain-cargo $name clippy --workspace --all-targets -- -D warnings$" "$TMP/calls" || fail "$root: clippy did not run with the toolchain's cargo: $(calls)"
  grep -q "^toolchain-cargo $name test --workspace$" "$TMP/calls" || fail "$root: tests did not run with the toolchain's cargo: $(calls)"
  ! grep -q "^cargo $name .* clippy" "$TMP/calls" || fail "$root: clippy ran with the PATH cargo: $(calls)"
  want_which="^rustup $name which cargo$"
  [[ "$name" != ws ]] || want_which='^rustup ws \[1.95.0\] which cargo$'
  grep -q "$want_which" "$TMP/calls" || fail "$root: rustup which cargo did not run in the root with its toolchain: $(calls)"
  rm -f "$TMP/calls"
done
for bad in crates/off crates/none ../crates/ws crates/./ws; do
  ARGS=(rust-workspace "$bad")
  run CMUX_CI_STEP_KEY=k >/dev/null && fail "rust-workspace accepted $bad"
done
ARGS=(rust-workspace)
run CMUX_CI_STEP_KEY=k >/dev/null && fail "rust-workspace ran with no root"
grep -q '^cargo' "$TMP/calls" 2>/dev/null && fail "cargo ran for a refused root: $(calls)"
rm -f "$TMP/calls"

# sdk-rust: cmux-tui-sdks.yml's rust package job, in cmux-tui, with the pinned cargo.
ARGS=(sdk-rust)
run CMUX_CI_STEP_KEY=k >/dev/null || fail "sdk-rust refused"
want=("fmt -p cmux-sdk -p cmux-sidebar -- --check"
  "test -p cmux-sdk -p cmux-sidebar --all-targets --locked"
  "test -p cmux-sdk -p cmux-sidebar --doc --locked"
  "clippy -p cmux-sdk -p cmux-sidebar --all-targets --locked -- -D warnings"
  "test -p cmux-sdk --all-targets --locked --no-default-features"
  "clippy -p cmux-sdk --all-targets --locked --no-default-features -- -D warnings"
  "doc -p cmux-sdk -p cmux-sidebar --locked --no-deps"
  "package -p cmux-sdk --locked"
  "package -p cmux-sidebar --locked --list")
[[ "$(grep '^cargo' "$TMP/calls" | sed 's/^cargo cmux-tui [^ ]* //')" == "$(printf '%s\n' "${want[@]}")" ]] || fail "sdk-rust: $(calls)"
rm -f "$TMP/calls"
# A red step does not stop the others; the step exits red.
ARGS=(sdk-rust)
out=$(run CMUX_CI_STEP_KEY=k CARGO_RED=fmt) && fail "a red fmt passed"
[[ "$(grep -c '^cargo' "$TMP/calls")" == 9 ]] || fail "a red fmt stopped the other steps: $(calls)"
grep -q 'feat-parity-check: RED' < <(printf '%s\n' "$out") || fail "no red summary: $out"
rm -f "$TMP/calls"

# sdk-msrv: Rust 1.88 for the public SDK crates and examples.
ARGS=(sdk-msrv)
run CMUX_CI_STEP_KEY=k >/dev/null || fail "sdk-msrv refused"
grep -q '^rustup work toolchain install 1.88.0 --profile minimal --component clippy --component rustfmt$' "$TMP/calls" || fail "msrv toolchain: $(calls)"
[[ "$(grep -c '^rustup work run 1.88.0 cargo ' "$TMP/calls")" == 6 ]] || fail "msrv runs not through rustup run 1.88.0: $(calls)"
grep -q '^cargo work .* test --manifest-path .*/cmux-tui/bindings/rust/Cargo.toml --locked$' "$TMP/calls" || fail "msrv rust test: $(calls)"
rm -f "$TMP/calls"

# cef-shim-cpp: every test-*-cpp.sh, all of them even after a red one.
ARGS=(cef-shim-cpp)
run CMUX_CI_STEP_KEY=k >/dev/null || fail "cef-shim-cpp refused"
[[ "$(calls)" == $'cpp a\ncpp b' ]] || fail "cef-shim-cpp: $(calls)"
rm -f "$TMP/calls"
run CMUX_CI_STEP_KEY=k CPP_RED=a >/dev/null && fail "a red shim test passed"
[[ "$(calls)" == $'cpp a\ncpp b' ]] || fail "a red shim test stopped the others: $(calls)"
rm -f "$TMP/calls"
# The Chromium Host's C++ tests (perf/chrome-parity: the dispatcher and the remote shim ABI), where
# the commit has them: run after the shim tests, each its own sub-step, every one even after a red.
mkdir -p "$W/scripts/cmux-next/tests"
for t in chromium-host-dispatch remote-shim-abi; do
  printf '#!/bin/bash\necho "host %s" >> "%s"\n[[ "%s" != "${HOST_RED:-}" ]]\n' "$t" "$TMP/calls" "$t" >"$W/scripts/cmux-next/tests/$t.test.sh"
  chmod +x "$W/scripts/cmux-next/tests/$t.test.sh"
done
out=$(run CMUX_CI_STEP_KEY=k) || fail "cef-shim-cpp with the host tests is red: $out"
[[ "$(calls)" == $'cpp a\ncpp b\nhost chromium-host-dispatch\nhost remote-shim-abi' ]] || fail "cef-shim-cpp did not run the host tests: $(calls)"
grep -q '^chromium-host-dispatch.test *pass' < <(printf '%s\n' "$out") || fail "no summary row for the host dispatcher test: $out"
rm -f "$TMP/calls"
out=$(run CMUX_CI_STEP_KEY=k HOST_RED=chromium-host-dispatch) && fail "a red host test passed"
grep -q '^chromium-host-dispatch.test *FAIL (exit 1)' < <(printf '%s\n' "$out") || fail "the summary does not name the red host test: $out"
[[ "$(calls)" == $'cpp a\ncpp b\nhost chromium-host-dispatch\nhost remote-shim-abi' ]] || fail "a red host test stopped the others: $(calls)"
rm -rf "$W/scripts/cmux-next/tests"
rm -f "$TMP/calls"

# swift-portable PKG: swift-linux-packages.yml's build and test, only for a package its matrix lists.
ARGS=(swift-portable Packages/Shared/Port)
run CMUX_CI_STEP_KEY=k >/dev/null || fail "swift-portable refused"
[[ "$(calls)" == "$(printf '%s\n' 'swift 1 build --package-path Packages/Shared/Port --build-tests' 'swift 1 test --package-path Packages/Shared/Port --skip-build --parallel')" ]] || fail "swift-portable: $(calls)"
rm -f "$TMP/calls"
ARGS=(swift-portable Packages/Shared/NoTests)
run CMUX_CI_STEP_KEY=k >/dev/null || fail "swift-portable with no Tests refused"
[[ "$(calls)" == 'swift 1 build --package-path Packages/Shared/NoTests --build-tests' ]] || fail "swift-portable ran tests a package does not have: $(calls)"
rm -f "$TMP/calls"
ARGS=(swift-portable Packages/Shared/Port)
rc=0; out=$(run CMUX_CI_STEP_KEY=k FAKE_OS=Darwin) || rc=$?
[[ "$rc" == 78 ]] || fail "swift-portable on macOS exited $rc, want 78 (no Linux evidence): $out"
ARGS=(swift-portable Packages/Shared/Single)
run CMUX_CI_STEP_KEY=k >/dev/null || fail "swift-portable refused a one-line packages: group"
ARGS=(swift-portable vendor/sdk-prerelease)
run CMUX_CI_STEP_KEY=k >/dev/null || fail "swift-portable refused a vendor/ package its matrix lists"
rm -f "$TMP/calls"
for bad in Packages/Shared/Other Packages/Shared ../Packages/Shared/Port vendor ../vendor/sdk-prerelease; do
  ARGS=(swift-portable "$bad")
  run CMUX_CI_STEP_KEY=k >/dev/null && fail "swift-portable accepted $bad"
done
[[ -z "$(calls)" ]] || fail "swift ran for a refused package: $(calls)"

# web: ci-web.yml's web/ checks with the pinned bun.
ARGS=(web)
run CMUX_CI_STEP_KEY=k >/dev/null || fail "web refused"
[[ "$(calls)" == "$(printf '%s\n' 'bun web install --frozen-lockfile' 'bun web tools/generate-managed-iroh-relay-catalog.ts --check' 'bun web run typecheck' 'bun web run lint:complexity' 'run-tests ')" ]] || fail "web: $(calls)"
rm -f "$TMP/calls"

# notices: cmux-next-guards.yml rust-notices-tree's "Generate the Rust notices from this tree (as the nightly does)", the
# same command and environment (cargo writes the cargo trees) with cmux-tui's pinned cargo first on PATH, and its
# cache and trees in the step's .build.
cat >"$W/scripts/cmux-next/generate-third-party-notices.sh" <<STUB
#!/bin/bash
echo "notices \$(basename "\$PWD") allow=\${CMUX_NOTICES_ALLOW_CARGO:-unset} cache=\${CMUX_NOTICES_CACHE#\$PWD/} \${*//\$PWD\//}" >> "$TMP/calls"
[[ -z "\${NOTICES_RED:-}" ]] || { echo "error: no license mapping for crate red-crate 1.0.0" >&2; exit 1; }
STUB
chmod +x "$W/scripts/cmux-next/generate-third-party-notices.sh"
ARGS=(notices)
out=$(run CMUX_CI_STEP_KEY=k) || fail "notices refused: $out"
[[ "$(calls)" == "$(printf '%s\n' 'rustup cmux-tui which cargo' 'notices work allow=1 cache=.build/notices/cache --tui-source tree --cargo-trees .build/notices/cargo-trees --write-cargo-trees')" ]] || fail "notices: $(calls)"
grep -q 'feat-parity-check: green' < <(printf '%s\n' "$out") || fail "no green summary for notices: $out"
rm -f "$TMP/calls"
out=$(run CMUX_CI_STEP_KEY=k NOTICES_RED=1) && fail "a red notices generation passed"
grep -q '^notices from the tree *FAIL (exit 1)' < <(printf '%s\n' "$out") || fail "the summary does not name the red notices step: $out"
grep -q 'error: no license mapping for crate red-crate' < <(printf '%s\n' "$out") || fail "the generator's error is not in the step log: $out"
rm -f "$TMP/calls"
ARGS=(notices extra)
run CMUX_CI_STEP_KEY=k >/dev/null && fail "notices accepted an argument"
[[ -z "$(calls)" ]] || fail "the generator ran for a refused request: $(calls)"

# The pin comes from webviews/package.json, not a copy in the script: another pin is the
# version the step asks bun for, and no bun pin stops it before any bun runs.
# A bun at that pin already in the step's .build, so nothing downloads.
ARGS=(web)
printf '{"devEngines": {"packageManager": [{"name": "npm", "version": "10.9.2"}, {"name": "bun", "version": "1.4.5"}]}}\n' >"$W/webviews/package.json"
mkdir -p "$W/.build/tools/bun-1.4.5/bin"
printf '#!/bin/bash\n[[ "$1" != --version ]] || { echo 1.4.5; exit 0; }\necho "bun-1.4.5 $(basename "$PWD") $*" >> "%s"\n' "$TMP/calls" >"$W/.build/tools/bun-1.4.5/bin/bun"
chmod +x "$W/.build/tools/bun-1.4.5/bin/bun"
: >"$TMP/calls"
out=$(run CMUX_CI_STEP_KEY=k) || fail "web with a 1.4.5 pin: $out"
[[ "$out" == *"bun-1.4.5/bin/bun (1.4.5)"* && "$(calls)" == "bun-1.4.5 web install --frozen-lockfile"* ]] || fail "web must use the bun webviews/package.json pins (1.4.5): $out $(calls)"
rm -rf "$W/.build"
printf '{"devEngines": {"packageManager": {"name": "npm", "version": "10.9.2"}}}\n' >"$W/webviews/package.json"
: >"$TMP/calls"
status=0; out=$(run CMUX_CI_STEP_KEY=k 2>&1) || status=$?
[[ "$status" != 0 && "$out" == *"no bun in devEngines.packageManager"* && ! -s "$TMP/calls" ]] || fail "web must refuse with no bun pin: $status $out"
printf '{"devEngines": {"packageManager": {"name": "bun", "version": "1.4.4"}}}\n' >"$W/webviews/package.json"
ARGS=(web extra)
run CMUX_CI_STEP_KEY=k >/dev/null && fail "web accepted an argument"
# A BASE neither origin nor github.com serves is no verdict (exit 3, the pool poster's setup fault), never
# exit 1, which the poster reads as the change's red. github.com is pointed at a path that does not exist.
for mode in clippy-changed react-doctor; do
  ARGS=("$mode" 0123456789abcdef0123456789abcdef01234567)
  : >"$TMP/calls"
  status=0; out=$(run CMUX_CI_STEP_KEY=k GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.file://$TMP/no-such-repo/.insteadOf" GIT_CONFIG_VALUE_0=https://github.com/) || status=$?
  [[ "$status" == 3 ]] || fail "$mode with an unfetchable BASE must exit 3 (no verdict), got $status: $out"
  grep -q 'base: cannot fetch' < <(printf '%s\n' "$out") || fail "$mode did not say BASE is missing: $out"
  [[ ! -s "$TMP/calls" ]] || fail "$mode ran tools with no BASE: $(calls)"
done
ARGS=(deploy)
run CMUX_CI_STEP_KEY=k >/dev/null && fail "accepted an unknown mode"
[[ -z "$(calls)" ]] || fail "tools ran for a refused request: $(calls)"
) >"$BASE_TMP/g1.log" 2>&1 &
pid_g1=$!

(
  set -euo pipefail
  init_stub_bin "$BASE_TMP/g2"
# BASE is the base tip; the comparison point is where HEAD meets it, even in a pool worker's depth-1 checkout of HEAD.
# cmux#53262 (2026-11-24): merge-base found nothing at depth 1, BASE itself stood in, and the panic ratchet charged
# the branch for a file the base rewrote 20 commits after the branch was cut.
O="$TMP/origin"
git_fixture_init "$O" && git -C "$O" config uploadpack.allowAnySHA1InWant true
oc() { git -C "$O" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "$1"; }
oc root; for i in 1 2 3; do oc "trunk $i"; done
fork=$(git -C "$O" rev-parse HEAD)
git -C "$O" checkout -q -b side; for i in 1 2 3; do oc "side $i"; done
head=$(git -C "$O" rev-parse HEAD)
git -C "$O" checkout -q -; for i in $(seq 1 20); do oc "base $i"; done
tip=$(git -C "$O" rev-parse HEAD)
P="$TMP/pool"
git_fixture_init "$P" && git -C "$P" remote add origin "file://$O"
git -C "$P" fetch --no-recurse-submodules -q --no-tags --depth=1 origin "$head" && git -C "$P" checkout -q --detach FETCH_HEAD
ARGS=(react-doctor "$tip")
out=$( (cd "$P" && env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP" CMUX_CI_STEP_KEY=k /bin/bash "$SCRIPT" "${ARGS[@]}") 2>&1) || true
grep -q "^base: $fork$" < <(printf '%s\n' "$out") || fail "a depth-1 HEAD must be compared with its merge base $fork, not the tip $tip: $out"

# Land gates report the actual merged checkout before routing, even when no gates match.
mkdir -p "$O/scripts/ci"
cat >"$O/scripts/ci/ci_steps.py" <<'PY'
TABLE = None

def load(path):
    return []

def controller_land_gates(table, paths):
    return []
PY
git -C "$O" add scripts/ci/ci_steps.py
oc "land-gate router"
tip=$(git -C "$O" rev-parse HEAD)
git -C "$O" checkout -q --detach "$head"
# Keep lg_newer_tip offline (same insteadOf redirect as the unfetchable-BASE check above): $O has no origin remote,
# so without this redirect lg_newer_tip resolves the default github.com/manaflow-ai/cmux.git and clones full history
# into $O only to discard it when merge-base --is-ancestor fails.
out=$( (cd "$O" && env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP" CMUX_CI_STEP_KEY=k \
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.file://$TMP/no-such-repo/.insteadOf" GIT_CONFIG_VALUE_0=https://github.com/ \
  /bin/bash "$SCRIPT" land-gates "$tip") 2>&1) || fail "land-gates failed: $out"
checkout_commit=$(sed -n 's/^land-gate checkout: commit=\([0-9a-f]*\) .*/\1/p' < <(printf '%s\n' "$out"))
[[ -n "$checkout_commit" ]] || fail "missing land-gate checkout identity: $out"
checkout_tree=$(git -C "$O" rev-parse "${checkout_commit}^{tree}")
[[ "$(git -C "$O" rev-parse "$checkout_commit^1" "$checkout_commit^2")" == "$tip"$'\n'"$head" ]] || fail "wrong land-gate merge parents: $out"
[[ "$out" == *"land-gate checkout: commit=$checkout_commit tree=$checkout_tree parents=$tip $head"$'\n'* ]] || fail "incorrect land-gate checkout identity: $out"

) >"$BASE_TMP/g2.log" 2>&1 &
pid_g2=$!

(
  set -euo pipefail
  init_stub_bin "$BASE_TMP/g3"
# clippy-changed: a red clippy step (a compile or manifest red; lints never fail it) already makes the check red,
# so the panic ratchet, which would lint HEAD and the base again, does not run; a green clippy step runs it.
C="$TMP/clippy"
mkdir -p "$C/.github/scripts" "$C/ghostty-next" "$C/cmux-tui/crates/cmux-tailnet" "$C/scripts/ci"
cp "$ROOT/scripts/ci/cargo-mem-jobs.sh" "$C/scripts/ci/cargo-mem-jobs.sh"
cat >"$C/.github/scripts/cmux-tui-clippy-changed.py" <<PY
import os, sys
from pathlib import Path
target = os.environ.get("CARGO_TARGET_DIR", "")
seed = Path(target) / ".cmux-clippy-workspace-seed" if target else None
scope = Path(target) / ".cmux-clippy-workspace-scope" if target else None
seed_present = int(seed is not None and seed.is_file())
if "--panic-ratchet" not in sys.argv and scope is not None and seed_present:
    scope.write_text("hack\\n")
keep = os.environ.get("CMUX_CLIPPY_SEED_MARKER_KEEP") == "1"
scope_present = int(scope is not None and scope.is_file())
if "--panic-ratchet" in sys.argv and scope is not None and not keep:
    scope.unlink(missing_ok=True)
jobs = os.environ.get("CARGO_BUILD_JOBS", "unset")
open("$TMP/calls", "a").write(
    "clippy-changed incremental=" + os.environ.get("CARGO_INCREMENTAL", "unset")
    + " jobs=" + jobs
    + " wrapper=" + os.environ.get("RUSTC_WRAPPER", "unset")
    + " stamps=" + os.environ.get("ACPMUX_BUILD_OVERRIDE", "unset") + "/" + os.environ.get("CMUX_TUI_BUILD_COMMIT", "unset") + "/" + os.environ.get("CMUX_TUI_BUILD_TIME", "unset")
    + f" seed={seed_present} scope={scope_present} "
    + " ".join(a for a in sys.argv[1:] if a.startswith("--")) + "\\n"
)
kill = os.environ.get("CLIPPY_KILL", "")
if "--panic-ratchet" not in sys.argv and (kill == "always" or (kill == "parallel" and jobs != "1")):
    print("::error title=cmux-tui clippy::the compiler was killed (SIGKILL) on acpmux (lib test): the runner ran out of memory")
    sys.exit(137)
if os.environ.get("CLIPPY_FAKE_KILL_TEXT") == "1" and "--panic-ratchet" not in sys.argv:
    print("warning: docs mention the compiler was killed in an example")
    sys.exit(1)
if os.environ.get("RATCHET_KILLED_FIRST") == "1" and "--panic-ratchet" in sys.argv and jobs != "1":
    print("::error title=cmux-tui panic ratchet::the compiler was killed (SIGKILL) on acpmux (lib)")
    sys.exit(137)
if os.environ.get("RATCHET_KILLED_ALWAYS") == "1" and "--panic-ratchet" in sys.argv:
    print("::error title=cmux-tui panic ratchet::the compiler was killed (SIGKILL) on acpmux (lib)")
    sys.exit(137)
sys.exit(int(os.environ.get("CLIPPY_RED", "0")) if "--panic-ratchet" not in sys.argv else 0)
PY
for f in cargo-mem-env.sh cargo-mem-jobs.sh cargo-giant-lock.sh; do cp "$ROOT/scripts/ci/$f" "$C/scripts/ci/"; done
printf 'import sys\nsys.exit(0)\n' >"$C/.github/scripts/test_cmux_tui_clippy_changed.py"
: >"$C/.github/scripts/cmux-tui-fmt-changed.py"
printf 'import sys\nsys.exit(1)\n' >"$C/scripts/ci/cargo_test_verdict.py"
cat >"$C/scripts/ci/clippy-base-seed.sh" <<SEEDSTUB
#!/bin/bash
echo "clippy-base-seed \$* cargo_home=\${CARGO_HOME:-unset}" >> "$TMP/calls"
if [[ "\$1" == cargo-home-prepare ]]; then
  want="\$PWD/.build/clippy-seed-cargo-home"
  mkdir -p "\$want"
  echo "\$want"
  exit 0
fi
[[ "\$1" != restore || "\${CLIPPY_SEED_SKIP:-0}" == 1 ]] || { mkdir -p "\$2"; echo inputs > "\$2/.cmux-clippy-workspace-seed"; }
SEEDSTUB
chmod +x "$C/scripts/ci/clippy-base-seed.sh"
: >"$C/ghostty-next/build.zig"
echo 1.24.0 >"$C/cmux-tui/crates/cmux-tailnet/go-version"
git_fixture_init "$C" && git -C "$C" add -A && git -C "$C" -c user.email=t@t -c user.name=t commit -qm base
cbase=$(git -C "$C" rev-parse HEAD)
printf '#!/bin/bash\necho "go version go1.24.0 linux/amd64"\n' >"$TMP/bin/go"
printf '#!/bin/bash\n' >"$TMP/bin/zig"
chmod +x "$TMP/bin/go" "$TMP/bin/zig"
ARGS=(clippy-changed "$cbase")
crun() { (cd "$C" && env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP" CMUX_CI_STEP_KEY=k "$@" /bin/bash "$SCRIPT" "${ARGS[@]}") 2>&1; }
# A head that reaches no input of the check (here: a README) passes before any setup or lint.
echo docs >"$C/README.md"
git -C "$C" add README.md && git -C "$C" -c user.email=t@t -c user.name=t commit -qm "docs only"
: >"$TMP/calls"
out=$(crun CLIPPY_RED=1) || fail "clippy-changed with no input changed must pass: $out"
[[ ! -s "$TMP/calls" ]] || fail "clippy-changed linted a change that reaches none of its inputs: $(calls)"
grep -q '^clippy-changed inputs *pass (none changed)' < <(printf '%s\n' "$out") || fail "the summary does not say no input changed: $out"
echo '// changed' >"$C/cmux-tui/crates/cmux-tailnet/lib.rs"
git -C "$C" add -A && git -C "$C" -c user.email=t@t -c user.name=t commit -qm head
: >"$TMP/calls"
status=0; out=$(crun CLIPPY_RED=1) || status=$?
[[ "$status" == 1 ]] || fail "clippy-changed with a red clippy step must exit 1, got $status: $out"
[[ "$(grep -c '^clippy-changed' "$TMP/calls")" == 1 ]] && ! grep -q -- '--panic-ratchet' "$TMP/calls" || fail "the ratchet ran after a red clippy step: $(calls)"
grep -q '^Rust panic ratchet on changed cmux-tui packages *skip (clippy red)' < <(printf '%s\n' "$out") || fail "the summary does not say the ratchet was skipped: $out"
: >"$TMP/calls"
out=$(crun) || fail "clippy-changed with a green clippy step: $out"
grep -q -- '--panic-ratchet' "$TMP/calls" || fail "the ratchet did not run after a green clippy step: $(calls)"
grep -q '^Rust panic ratchet on changed cmux-tui packages *pass' < <(printf '%s\n' "$out") || fail "no ratchet row: $out"
# The seed CARGO_HOME is prepared before restore, and restore sees that prepared CARGO_HOME (never default ~/.cargo).
[[ "$(grep -n -m1 -e '^clippy-base-seed cargo-home-prepare' -e '^clippy-base-seed restore' "$TMP/calls" | cut -d: -f2)" == "clippy-base-seed cargo-home-prepare "* ]] || fail "cargo-home-prepare must run before restore in clippy-changed: $(calls)"
grep -q "^clippy-base-seed restore .* cargo_home=.*/\.build/clippy-seed-cargo-home$" "$TMP/calls" || fail "clippy-base-seed restore did not see prepared CARGO_HOME: $(calls)"
# A cold target is seeded from the base's build before clippy runs.
[[ "$(grep -n -m1 -e '^clippy-base-seed restore' -e '^clippy-changed' "$TMP/calls" | cut -d: -f2 | cut -c1-17)" == 'clippy-base-seed ' ]] || fail "clippy-base-seed must run before clippy: $(calls)"
# Not incremental: sccache cannot cache an incremental unit, so each workspace crate would be checked from nothing.
[[ "$(grep -c '^clippy-changed incremental=0 ' "$TMP/calls")" == 2 ]] || fail "clippy and the ratchet must run with CARGO_INCREMENTAL=0: $(calls)"
# Memory-capped slot (24 GiB cgroup on a 96-thread host): cap CARGO_BUILD_JOBS at 10 GiB/job (-j2) without
# changing RUSTC_WRAPPER (so the clippy base seed stays Fresh), and retry remaining units at -j1 after a SIGKILL
# while keeping .cmux-clippy-workspace-seed alive for the retry and removing it afterward.
mkdir -p "$TMP/cg/slot" "$TMP/membin"
printf '#!/bin/sh\necho 96\n' >"$TMP/membin/getconf"; chmod +x "$TMP/membin/getconf"
echo "0::/slot" >"$TMP/proc-cgroup"
echo max >"$TMP/cg/memory.max"
echo $((24 * 1073741824)) >"$TMP/cg/slot/memory.max"
echo "MemTotal:       $((256 * 1048576)) kB" >"$TMP/meminfo"
: >"$TMP/calls"
out=$( (cd "$C" && env -i PATH="$TMP/membin:$TMP/bin:/usr/bin:/bin" HOME="$TMP" CMUX_CI_STEP_KEY=k \
  CARGO_GROUPS_CGROUP_ROOT="$TMP/cg" CARGO_GROUPS_PROC_CGROUP="$TMP/proc-cgroup" CARGO_GROUPS_MEMINFO="$TMP/meminfo" \
  CLIPPY_KILL=parallel /bin/bash "$SCRIPT" clippy-changed "$cbase") 2>&1) || fail "clippy-changed SIGKILL retry failed: $out"
grep -q '^clippy-changed incremental=0 jobs=2 wrapper=unset stamps=clippy-seed/clippy-seed/0 seed=1 scope=1 --repo --base$' "$TMP/calls" || fail "first clippy-changed pass did not cap jobs at 2 (10 GiB/job) or keep seed: $(calls)"
grep -q '^clippy-changed incremental=0 jobs=1 wrapper=unset stamps=clippy-seed/clippy-seed/0 seed=1 scope=1 --repo --base$' "$TMP/calls" || fail "killed clippy-changed pass did not retry at -j1 with seed: $(calls)"
grep -q 'running the rest at -j1' < <(printf '%s\n' "$out") || fail "the rerun notice is missing: $out"
grep -q '^clippy-changed incremental=0 jobs=1 wrapper=unset stamps=clippy-seed/clippy-seed/0 seed=0 scope=1 --repo --base --panic-ratchet --compare-base$' "$TMP/calls" || fail "panic ratchet did not stay at -j1 after kill recovery with seed marker cleaned: $(calls)"
[[ ! -e "$C/.build/cmux-tui-clippy-target/.cmux-clippy-workspace-scope" ]] || fail "panic ratchet left .cmux-clippy-workspace-scope behind"
# A panic ratchet killed at -j2 retries at -j1 while keeping .cmux-clippy-workspace-scope, then removes it.
: >"$TMP/calls"
out=$( (cd "$C" && env -i PATH="$TMP/membin:$TMP/bin:/usr/bin:/bin" HOME="$TMP" CMUX_CI_STEP_KEY=k \
  CARGO_GROUPS_CGROUP_ROOT="$TMP/cg" CARGO_GROUPS_PROC_CGROUP="$TMP/proc-cgroup" CARGO_GROUPS_MEMINFO="$TMP/meminfo" \
  RATCHET_KILLED_FIRST=1 /bin/bash "$SCRIPT" clippy-changed "$cbase") 2>&1) || fail "panic ratchet SIGKILL retry failed: $out"
grep -q '^clippy-changed incremental=0 jobs=2 wrapper=unset stamps=clippy-seed/clippy-seed/0 seed=0 scope=1 --repo --base --panic-ratchet --compare-base$' "$TMP/calls" || fail "panic ratchet first pass did not run at -j2 with scope: $(calls)"
grep -q '^clippy-changed incremental=0 jobs=1 wrapper=unset stamps=clippy-seed/clippy-seed/0 seed=0 scope=1 --repo --base --panic-ratchet --compare-base$' "$TMP/calls" || fail "killed panic ratchet did not retry at -j1 with scope preserved: $(calls)"
[[ ! -e "$C/.build/cmux-tui-clippy-target/.cmux-clippy-workspace-scope" ]] || fail "panic ratchet retry left .cmux-clippy-workspace-scope behind"
# Killed at -j1 too: no verdict (exit 3, a fault the controller retries), never the change's red (exit 1).
: >"$TMP/calls"
status=0; out=$(crun CARGO_BUILD_JOBS=4 CLIPPY_KILL=always) || status=$?
[[ "$status" == 3 ]] || fail "a kill at -j1 too must exit 3 (no verdict), got $status: $out"
! grep -q -- '--panic-ratchet' "$TMP/calls" || fail "the ratchet ran after a killed clippy step: $(calls)"
: >"$TMP/calls"
status=0; out=$(crun CARGO_BUILD_JOBS=1 CLIPPY_KILL=always) || status=$?
[[ "$status" == 3 && "$(grep -c '^clippy-changed' "$TMP/calls")" == 1 ]] || fail "a kill at -j1 must exit 3 with no rerun, got $status: $(calls) $out"
: >"$TMP/calls"
status=0; out=$(crun CARGO_BUILD_JOBS=1 RATCHET_KILLED_ALWAYS=1) || status=$?
[[ "$status" == 3 ]] || fail "a ratchet kill at -j1 must exit 3 (no verdict), got $status: $out"
# Ordinary red output mentioning "the compiler was killed" without the anchored error title stays exit 1 with no retry.
: >"$TMP/calls"
status=0; out=$(crun CARGO_BUILD_JOBS=4 CLIPPY_FAKE_KILL_TEXT=1) || status=$?
[[ "$status" == 1 && "$(grep -c '^clippy-changed' "$TMP/calls")" == 1 ]] || fail "unanchored kill text must not retry or exit 3, got $status: $(calls) $out"
# compile-rust also caps its first pass at 10 GiB/job on a memory-capped slot.
: >"$TMP/calls"
out=$( (cd "$C" && env -i PATH="$TMP/membin:$TMP/bin:/usr/bin:/bin" HOME="$TMP" CMUX_CI_STEP_KEY=k \
  CARGO_GROUPS_CGROUP_ROOT="$TMP/cg" CARGO_GROUPS_PROC_CGROUP="$TMP/proc-cgroup" CARGO_GROUPS_MEMINFO="$TMP/meminfo" \
  /bin/bash "$SCRIPT" compile-rust "$cbase") 2>&1) || fail "compile-rust capped pass failed: $out"
grep -q '^clippy-changed incremental=0 jobs=2 wrapper=unset stamps=clippy-seed/clippy-seed/0 seed=1 scope=1 --repo --base --lints-on-changed-lines$' "$TMP/calls" || fail "compile-rust did not cap jobs at 2 (10 GiB/job): $(calls)"
grep -q "^clippy-base-seed cargo-home-prepare " "$TMP/calls" || fail "compile-rust did not prepare seed CARGO_HOME: $(calls)"
grep -q "^clippy-base-seed restore .* cargo_home=.*/\.build/clippy-seed-cargo-home$" "$TMP/calls" || fail "compile-rust restore did not see prepared CARGO_HOME: $(calls)"
# prepare_clippy_seed_cargo_home copies 0600 $have/config.toml as a regular 0664 file (never a symlink, never 0600).
rm -rf "$C/.build/clippy-seed-cargo-home" "$TMP/have-cargo"
mkdir -p "$TMP/have-cargo"
printf '[build]\njobs = 2\n' >"$TMP/have-cargo/config.toml"
chmod 0600 "$TMP/have-cargo/config.toml"
: >"$TMP/calls"
out=$( (cd "$C" && env -i PATH="$TMP/membin:$TMP/bin:/usr/bin:/bin" HOME="$TMP" CARGO_HOME="$TMP/have-cargo" CMUX_CI_STEP_KEY=k \
  CARGO_GROUPS_CGROUP_ROOT="$TMP/cg" CARGO_GROUPS_PROC_CGROUP="$TMP/proc-cgroup" CARGO_GROUPS_MEMINFO="$TMP/meminfo" \
  /bin/bash "$SCRIPT" compile-rust "$cbase") 2>&1) || fail "compile-rust with 0600 have/config.toml failed: $out"
[[ -f "$C/.build/clippy-seed-cargo-home/config.toml" && ! -L "$C/.build/clippy-seed-cargo-home/config.toml" ]] || fail "seed config.toml must be a regular file, not a symlink"
cfg_mode=$(python3 -c 'import os,sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$C/.build/clippy-seed-cargo-home/config.toml")
[[ "$cfg_mode" == "0o664" ]] || fail "seed config.toml must be 0o664, got $cfg_mode"
# If the prepared CARGO_HOME still holds an unreadable config.toml (e.g. cross-UID 0600), fall back to $have instead of crashing cargo.
if [[ "$(id -u)" != 0 ]]; then
  chmod 0000 "$C/.build/clippy-seed-cargo-home/config.toml"
  : >"$TMP/calls"
  out=$( (cd "$C" && env -i PATH="$TMP/membin:$TMP/bin:/usr/bin:/bin" HOME="$TMP" CARGO_HOME="$TMP/have-cargo" CMUX_CI_STEP_KEY=k \
    CARGO_GROUPS_CGROUP_ROOT="$TMP/cg" CARGO_GROUPS_PROC_CGROUP="$TMP/proc-cgroup" CARGO_GROUPS_MEMINFO="$TMP/meminfo" \
    /bin/bash "$SCRIPT" compile-rust "$cbase") 2>&1) || fail "compile-rust fallback on unreadable seed config.toml failed: $out"
  chmod 0644 "$C/.build/clippy-seed-cargo-home/config.toml"
  grep -q "is not readable; keeping $TMP/have-cargo" < <(printf '%s\n' "$out") || fail "did not log fallback for unreadable seed config.toml: $out"
  grep -q "^clippy-base-seed restore .* cargo_home=$TMP/have-cargo$" "$TMP/calls" || fail "did not keep have CARGO_HOME when seed config.toml was unreadable: $(calls)"
fi
# Reused warm slot (clippy-base-seed restore skipped, non-empty target) and kache-backed cold slot
# both keep .cmux-clippy-workspace-seed active when cmux-workspace-hack exists so clippy-changed.py
# preserves `-p cmux-workspace-hack` + split_targets and hits fill-kache.py remote clippy keys.
mkdir -p "$C/cmux-tui/crates/cmux-workspace-hack"
printf '[package]\nname = "cmux-workspace-hack"\n' >"$C/cmux-tui/crates/cmux-workspace-hack/Cargo.toml"
mkdir -p "$C/.build/cmux-tui-clippy-target/debug"
: >"$C/.build/cmux-tui-clippy-target/debug/existing"
rm -f "$C/.build/cmux-tui-clippy-target/.cmux-clippy-workspace-seed" "$C/.build/cmux-tui-clippy-target/.cmux-clippy-workspace-scope"
: >"$TMP/calls"
out=$( (cd "$C" && env -i PATH="$TMP/membin:$TMP/bin:/usr/bin:/bin" HOME="$TMP" CMUX_CI_STEP_KEY=k   CLIPPY_SEED_SKIP=1   CARGO_GROUPS_CGROUP_ROOT="$TMP/cg" CARGO_GROUPS_PROC_CGROUP="$TMP/proc-cgroup" CARGO_GROUPS_MEMINFO="$TMP/meminfo"   /bin/bash "$SCRIPT" compile-rust "$cbase") 2>&1) || fail "compile-rust reused warm slot failed: $out"
grep -q '^clippy-changed incremental=0 jobs=2 wrapper=unset stamps=clippy-seed/clippy-seed/0 seed=1 scope=1 --repo --base --lints-on-changed-lines$' "$TMP/calls"   || fail "compile-rust reused warm slot did not restore workspace-hack seed marker: $(calls)"
# clippy-changed on a reused warm slot also restores the marker and passes scope=1 to the panic ratchet.
rm -f "$C/.build/cmux-tui-clippy-target/.cmux-clippy-workspace-seed" "$C/.build/cmux-tui-clippy-target/.cmux-clippy-workspace-scope"
: >"$TMP/calls"
out=$( (cd "$C" && env -i PATH="$TMP/membin:$TMP/bin:/usr/bin:/bin" HOME="$TMP" CMUX_CI_STEP_KEY=k   CLIPPY_SEED_SKIP=1   CARGO_GROUPS_CGROUP_ROOT="$TMP/cg" CARGO_GROUPS_PROC_CGROUP="$TMP/proc-cgroup" CARGO_GROUPS_MEMINFO="$TMP/meminfo"   /bin/bash "$SCRIPT" clippy-changed "$cbase") 2>&1) || fail "clippy-changed reused warm slot failed: $out"
grep -q '^clippy-changed incremental=0 jobs=2 wrapper=unset stamps=clippy-seed/clippy-seed/0 seed=1 scope=1 --repo --base$' "$TMP/calls"   || fail "clippy-changed reused warm slot did not restore workspace-hack seed marker: $(calls)"
grep -q '^clippy-changed incremental=0 jobs=2 wrapper=unset stamps=clippy-seed/clippy-seed/0 seed=0 scope=1 --repo --base --panic-ratchet --compare-base$' "$TMP/calls"   || fail "clippy-changed reused warm slot panic ratchet did not see scope=1: $(calls)"
# Cold slot with kache wrapper also writes the workspace-hack marker.
rm -rf "$C/.build/cmux-tui-clippy-target"
: >"$TMP/calls"
out=$( (cd "$C" && env -i PATH="$TMP/membin:$TMP/bin:/usr/bin:/bin" HOME="$TMP" CMUX_CI_STEP_KEY=k   CLIPPY_SEED_SKIP=1 RUSTC_WRAPPER=/opt/kache/kache   CARGO_GROUPS_CGROUP_ROOT="$TMP/cg" CARGO_GROUPS_PROC_CGROUP="$TMP/proc-cgroup" CARGO_GROUPS_MEMINFO="$TMP/meminfo"   /bin/bash "$SCRIPT" compile-rust "$cbase") 2>&1) || fail "compile-rust cold kache slot failed: $out"
grep -q '^clippy-changed incremental=0 jobs=2 wrapper=/opt/kache/kache stamps=clippy-seed/clippy-seed/0 seed=1 scope=1 --repo --base --lints-on-changed-lines$' "$TMP/calls"   || fail "compile-rust cold kache slot did not set workspace-hack seed marker: $(calls)"
# Without cmux-workspace-hack in the checkout, never synthesize the marker (avoid widening to --workspace).
rm -rf "$C/cmux-tui/crates/cmux-workspace-hack"
mkdir -p "$C/.build/cmux-tui-clippy-target/debug"
: >"$C/.build/cmux-tui-clippy-target/debug/existing"
rm -f "$C/.build/cmux-tui-clippy-target/.cmux-clippy-workspace-seed" "$C/.build/cmux-tui-clippy-target/.cmux-clippy-workspace-scope"
: >"$TMP/calls"
out=$( (cd "$C" && env -i PATH="$TMP/membin:$TMP/bin:/usr/bin:/bin" HOME="$TMP" CMUX_CI_STEP_KEY=k   CLIPPY_SEED_SKIP=1 RUSTC_WRAPPER=/opt/kache/kache   CARGO_GROUPS_CGROUP_ROOT="$TMP/cg" CARGO_GROUPS_PROC_CGROUP="$TMP/proc-cgroup" CARGO_GROUPS_MEMINFO="$TMP/meminfo"   /bin/bash "$SCRIPT" compile-rust "$cbase") 2>&1) || fail "compile-rust without workspace-hack failed: $out"
grep -q '^clippy-changed incremental=0 jobs=2 wrapper=/opt/kache/kache stamps=clippy-seed/clippy-seed/0 seed=0 scope=0 --repo --base --lints-on-changed-lines$' "$TMP/calls"   || fail "compile-rust synthesized seed marker without cmux-workspace-hack: $(calls)"
rm -f "$TMP/bin/go" "$TMP/bin/zig" "$TMP/calls"
# A shallow cut early in a long list of commits is a cut (2026-12-25: `grep -q` under pipefail read it as none).
seq -f 'commit-%.0f' 1 20000 >"$TMP/revs"; echo commit-1 >"$TMP/cut"; echo elsewhere >"$TMP/no-cut"
unobstructed() ( # SHALLOW_FILE N_BASES
  root=. shallow="$1" n="$2"
  git() { case "$*" in *merge-base*) seq "$n" ;; *rev-parse*) echo "$shallow" ;; *rev-list*) cat "$TMP/revs" ;; esac; }
  eval "$(sed -n '/^has_unobstructed_merge_base()/,/^}/p' "$SCRIPT")"
  has_unobstructed_merge_base base head
)
for n in 1 2; do
  ! unobstructed "$TMP/cut" "$n" || fail "a shallow cut above $n merge base(s) was missed"
  unobstructed "$TMP/no-cut" "$n" || fail "a cut outside the range blocked $n merge base(s)"
done
) >"$BASE_TMP/g3.log" 2>&1 &
pid_g3=$!

(
  set -euo pipefail
  init_stub_bin "$BASE_TMP/g4"
# Pre-seed no-op fast-exit: when cmux-tui/Cargo.toml exists and cmux-tui-clippy-changed.py supports --size-out
# and reports no cmux-tui workspace package changed (with an empty/absent size file), both compile-rust and
# clippy-changed skip ghostty-next, pinned go, clippy-base-seed restore, and clippy-base-seed verdict.
NOOP="$TMP/preseed-noop"
mkdir -p "$NOOP/.github/scripts" "$NOOP/ghostty-next" "$NOOP/cmux-tui/crates/cmux-tailnet" "$NOOP/cmux-tui/docs" "$NOOP/scripts/ci"
printf '[workspace]\nmembers = []\n' >"$NOOP/cmux-tui/Cargo.toml"
: >"$NOOP/ghostty-next/build.zig"
echo 1.24.0 >"$NOOP/cmux-tui/crates/cmux-tailnet/go-version"
for f in cargo-mem-jobs.sh; do cp "$ROOT/scripts/ci/$f" "$NOOP/scripts/ci/"; done
printf 'import sys\nsys.exit(0)\n' >"$NOOP/.github/scripts/test_cmux_tui_clippy_changed.py"
: >"$NOOP/.github/scripts/cmux-tui-fmt-changed.py"
printf 'import sys\nsys.exit(1)\n' >"$NOOP/scripts/ci/cargo_test_verdict.py"
cat >"$NOOP/.github/scripts/cmux-tui-clippy-changed.py" <<NOOPPY
import os, sys
open("$TMP/calls", "a").write("noop-clippy " + " ".join(sys.argv[1:]) + "\n")
if "--size-out" in sys.argv:
    if os.environ.get("NOOP_HAS_PKG") == "1":
        idx = sys.argv.index("--size-out")
        open(sys.argv[idx + 1], "w").write("2\n")
        print("cmux-tui-clippy-changed: selected 2 package(s)")
    else:
        print("cmux-tui-clippy-changed: no cmux-tui workspace package changed")
    sys.exit(0)
print("cmux-tui-clippy-changed: full run")
NOOPPY
cat >"$NOOP/scripts/ci/clippy-base-seed.sh" <<NOOPSEED
#!/bin/bash
echo "noop-seed \$*" >> "$TMP/calls"
if [[ "\$1" == cargo-home-prepare ]]; then
  want="\$PWD/.build/clippy-seed-cargo-home"
  mkdir -p "\$want"
  echo "\$want"
fi
NOOPSEED
chmod +x "$NOOP/scripts/ci/clippy-base-seed.sh"
git_fixture_init "$NOOP" && git -C "$NOOP" add -A && git -C "$NOOP" -c user.email=t@t -c user.name=t commit -qm base
nbase=$(git -C "$NOOP" rev-parse HEAD)
echo "doc edit" >"$NOOP/cmux-tui/docs/note.md"
git -C "$NOOP" add -A && git -C "$NOOP" -c user.email=t@t -c user.name=t commit -qm "non-member doc edit"
printf '#!/bin/bash\necho "go version go1.24.0 linux/amd64"\n' >"$TMP/bin/go"
printf '#!/bin/bash\n' >"$TMP/bin/zig"
chmod +x "$TMP/bin/go" "$TMP/bin/zig"

: >"$TMP/calls"
out=$( (cd "$NOOP" && env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP" CMUX_CI_STEP_KEY=k /bin/bash "$SCRIPT" compile-rust "$nbase") 2>&1) || fail "compile-rust pre-seed no-op failed: $out"
! grep -q '^noop-seed restore' "$TMP/calls" || fail "compile-rust pre-seed no-op ran clippy-base-seed restore: $(calls)"
! grep -q '^noop-seed verdict' "$TMP/calls" || fail "compile-rust pre-seed no-op ran clippy-base-seed verdict: $(calls)"
grep -q 'pass (no workspace package)' < <(printf '%s\n' "$out") || fail "compile-rust pre-seed no-op summary missing: $out"

: >"$TMP/calls"
out=$( (cd "$NOOP" && env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP" CMUX_CI_STEP_KEY=k /bin/bash "$SCRIPT" clippy-changed "$nbase") 2>&1) || fail "clippy-changed pre-seed no-op failed: $out"
! grep -q '^noop-seed restore' "$TMP/calls" || fail "clippy-changed pre-seed no-op ran clippy-base-seed restore: $(calls)"
grep -q 'pass (no workspace package)' < <(printf '%s\n' "$out") || fail "clippy-changed pre-seed no-op summary missing: $out"

# When --size-out writes a non-empty size file (workspace packages changed), the full seeded path runs.
: >"$TMP/calls"
out=$( (cd "$NOOP" && env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP" CMUX_CI_STEP_KEY=k NOOP_HAS_PKG=1 /bin/bash "$SCRIPT" compile-rust "$nbase") 2>&1) || fail "compile-rust with changed workspace package failed: $out"
grep -q '^noop-seed restore' "$TMP/calls" || fail "compile-rust with changed workspace package skipped clippy-base-seed restore: $(calls)"
grep -q 'full run' < <(printf '%s\n' "$out") || fail "compile-rust with changed workspace package did not run full clippy: $out"

# head-check overlaps `every Cargo.lock matches its manifests` behind `cargo check --workspace`
# while keeping deterministic summary order and exit=1 on either failure.
mkdir -p "$NOOP/scripts/cmux-next" "$TMP/hc-barrier"
cat >"$NOOP/scripts/cmux-next/cargo-locks.py" <<HCL
import os, pathlib, sys, time
b = pathlib.Path("$TMP/hc-barrier")
(b / "locks").write_text("here")
deadline = time.monotonic() + 3.0
while not (b / "cargo").exists() and time.monotonic() < deadline:
    time.sleep(0.02)
if not (b / "cargo").exists():
    sys.stderr.write("cargo-locks did not overlap with cargo check\n")
    sys.exit(42)
print("cargo-locks: ok")
sys.exit(int(os.environ.get("HC_LOCKS_RC", "0")))
HCL
cat >"$TMP/bin/cargo" <<HCC
#!/bin/bash
if [[ "\$1" == check ]]; then
  echo "cargo check \$*" >> "$TMP/calls"
  touch "$TMP/hc-barrier/cargo"
  for _ in \$(seq 1 150); do [[ -f "$TMP/hc-barrier/locks" ]] && break; sleep 0.02; done
  [[ -f "$TMP/hc-barrier/locks" ]] || { echo "cargo check did not overlap with cargo-locks" >&2; exit 43; }
  exit "\${HC_CARGO_RC:-0}"
fi
exit 0
HCC
chmod +x "$TMP/bin/cargo"
: >"$TMP/calls"
out=$( (cd "$NOOP" && env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP" CMUX_CI_STEP_KEY=k /bin/bash "$SCRIPT" head-check "$nbase") 2>&1) || fail "head-check overlapped green run failed: $out"
grep -q 'cargo-locks: ok' < <(printf '%s\n' "$out") || fail "head-check missing cargo-locks output: $out"
grep -q '^every Cargo\.lock matches its manifests *pass' < <(printf '%s\n' "$out") || fail "head-check missing lock summary row: $out"
grep -q '^cargo check --workspace --all-targets --locked (cmux-tui) *pass' < <(printf '%s\n' "$out") || fail "head-check missing cargo summary row: $out"
# Failure in cargo-locks exits 1 even when cargo check passes (and still runs cargo check).
rm -f "$TMP/hc-barrier/"*
status=0
out=$( (cd "$NOOP" && env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP" CMUX_CI_STEP_KEY=k HC_LOCKS_RC=2 /bin/bash "$SCRIPT" head-check "$nbase") 2>&1) || status=$?
[[ "$status" == 1 ]] || fail "head-check lock failure must exit 1, got $status: $out"
grep -q '^every Cargo\.lock matches its manifests *FAIL (exit 2)' < <(printf '%s\n' "$out") || fail "head-check lock FAIL row missing: $out"
grep -q '^cargo check --workspace --all-targets --locked (cmux-tui) *pass' < <(printf '%s\n' "$out") || fail "head-check cargo pass row missing on lock failure: $out"
rm -f "$TMP/bin/go" "$TMP/bin/zig" "$TMP/calls"

) >"$BASE_TMP/g4.log" 2>&1 &
pid_g4=$!

(
  set -euo pipefail
  init_stub_bin "$BASE_TMP/g5"
  TC="$TMP/tc"
  mkdir -p "$TC/cmux-tui/crates/cmux-tailnet" "$TC/scripts/cmux-next" "$TC/scripts/ci" "$TC/webviews" "$TC/tests"
  printf '[toolchain]\nchannel = "1.95.0"\n' >"$TC/cmux-tui/rust-toolchain.toml"
  printf '1.27.1\n' >"$TC/cmux-tui/crates/cmux-tailnet/go-version"
  printf '{"devEngines": {"packageManager": {"name": "bun", "version": "1.4.4"}}}\n' >"$TC/webviews/package.json"
  printf '#!/bin/bash\nexit 0\n' >"$TC/scripts/ci/init-submodule.sh"
  cat >"$TC/scripts/ci/clippy-base-seed.sh" <<'SEEDSH'
#!/bin/bash
if [[ "$1" == cargo-home-prepare ]]; then
  want="$PWD/.build/clippy-seed-cargo-home"
  mkdir -p "$want"
  echo "$want"
fi
SEEDSH
  cat >"$TC/tests/test_react_doctor_gate.py" <<'RDPY'
print("gate tests ok")
RDPY
  cat >"$TC/scripts/ci/react_doctor_gate.py" <<'RDGATE'
import shutil
def select_projects(paths):
    return ["webviews"] if any(p.startswith("webviews/") for p in paths) else []
if __name__ == "__main__":
    print(f"rd-gate bun={shutil.which('bun')} node={shutil.which('node')}")
RDGATE
  chmod +x "$TC/scripts/ci/clippy-base-seed.sh" "$TC/scripts/ci/init-submodule.sh"
  git_fixture_init "$TC" && git -C "$TC" add -A && git -C "$TC" -c user.email=t@t -c user.name=t commit -qm base
  tbase=$(git -C "$TC" rev-parse HEAD)
  echo "export const x = 1;" >"$TC/webviews/app.tsx"
  git -C "$TC" add -A && git -C "$TC" -c user.email=t@t -c user.name=t commit -qm "touch webviews"

  # Persistent CMUX_CI_CACHE_DIR/tools reuse in react-doctor without invoking curl.
  rm -f "$TMP/bin/bun"
  printf '#!/bin/bash\nif [[ "${1:-}" == -m ]]; then echo x86_64; else echo Linux; fi\n' >"$TMP/bin/uname"
  chmod +x "$TMP/bin/uname"
  CACHE_DIR="$TMP/shared-cache"
  mkdir -p "$CACHE_DIR/tools/bun-1.4.4/bin" "$CACHE_DIR/tools/node-v24.22.1-linux-x64/bin"
  printf '#!/bin/bash\necho "1.4.4"\n' >"$CACHE_DIR/tools/bun-1.4.4/bin/bun"
  printf '#!/bin/bash\necho "v24.22.1"\n' >"$CACHE_DIR/tools/node-v24.22.1-linux-x64/bin/node"
  printf '#!/bin/bash\necho "curl-called $*" >&2; exit 99\n' >"$TMP/bin/curl"
  chmod +x "$CACHE_DIR/tools/bun-1.4.4/bin/bun" "$CACHE_DIR/tools/node-v24.22.1-linux-x64/bin/node" "$TMP/bin/curl"
  out=$( (cd "$TC" && env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP" CMUX_CI_STEP_KEY=k CMUX_CI_CACHE_DIR="$CACHE_DIR" /bin/bash "$SCRIPT" react-doctor "$tbase") 2>&1) || fail "react-doctor cached tools failed: $out"
  grep -Fq "rd-gate bun=$CACHE_DIR/tools/bun-1.4.4/bin/bun node=$CACHE_DIR/tools/node-v24.22.1-linux-x64/bin/node" < <(printf '%s\n' "$out") || fail "react-doctor did not reuse CMUX_CI_CACHE_DIR/tools: $out"

  # Persistent CMUX_CI_CACHE_DIR/tools/go-1.27.1 reuse in use_pinned_go without invoking curl.
  mkdir -p "$CACHE_DIR/tools/go-1.27.1/go/bin"
  printf '#!/bin/bash\necho "go version go1.27.1 linux/amd64"\n' >"$CACHE_DIR/tools/go-1.27.1/go/bin/go"
  printf '#!/bin/bash\n' >"$TMP/bin/zig"
  printf 'print("cargo-locks: 0 stale")\n' >"$TC/scripts/cmux-next/cargo-locks.py"
  chmod +x "$CACHE_DIR/tools/go-1.27.1/go/bin/go" "$TMP/bin/zig"
  out=$( (cd "$TC" && env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP" CMUX_CI_STEP_KEY=k CMUX_CI_CACHE_DIR="$CACHE_DIR" /bin/bash "$SCRIPT" head-check "$tbase") 2>&1) || fail "head-check cached go failed: $out"
  grep -Fq "go: $CACHE_DIR/tools/go-1.27.1/go/bin/go (go1.27.1)" < <(printf '%s\n' "$out") || fail "use_pinned_go did not reuse CMUX_CI_CACHE_DIR/tools: $out"
) >"$BASE_TMP/g5.log" 2>&1 &
pid_g5=$!

(
  set -euo pipefail
  init_stub_bin "$BASE_TMP/g6"
  # kache preserved build-script self-heal in head-check and clippy-changed:
  # Surgically deletes only the referenced build/<crate>-<hash> and matching .fingerprint/<crate>-<hex>
  # inside CARGO_TARGET_DIR, retries once, refuses paths outside/escaping CARGO_TARGET_DIR, and does
  # not trigger on normal compile errors.
  K="$TMP/kache"
  mkdir -p "$K/.github/scripts" "$K/ghostty-next" "$K/cmux-tui/crates/cmux-tailnet" "$K/scripts/ci" "$K/scripts/cmux-next" "$TMP/kache-bin"
  for f in cargo-mem-env.sh cargo-mem-jobs.sh cargo-giant-lock.sh; do cp "$ROOT/scripts/ci/$f" "$K/scripts/ci/"; done
  printf 'import sys\nsys.exit(0)\n' >"$K/.github/scripts/test_cmux_tui_clippy_changed.py"
  : >"$K/.github/scripts/cmux-tui-fmt-changed.py"
  printf 'import sys\nsys.exit(1)\n' >"$K/scripts/ci/cargo_test_verdict.py"
  printf 'import sys\nsys.exit(0)\n' >"$K/scripts/cmux-next/cargo-locks.py"
  cat >"$K/scripts/ci/clippy-base-seed.sh" <<SEEDSTUB
#!/bin/bash
if [[ "\$1" == cargo-home-prepare ]]; then
  want="\$PWD/.build/clippy-seed-cargo-home"
  mkdir -p "\$want"
  echo "\$want"
  exit 0
fi
[[ "\$1" != restore ]] || { mkdir -p "\$2"; echo inputs > "\$2/.cmux-clippy-workspace-seed"; }
SEEDSTUB
  chmod +x "$K/scripts/ci/clippy-base-seed.sh"
  : >"$K/ghostty-next/build.zig"
  echo 1.24.0 >"$K/cmux-tui/crates/cmux-tailnet/go-version"
  cat >"$K/.github/scripts/cmux-tui-clippy-changed.py" <<PY
import os, sys
from pathlib import Path
target = Path(os.environ["CARGO_TARGET_DIR"])
seed = target / ".cmux-clippy-workspace-seed"
poison = target / "debug" / "build" / "aws-lc-rs-9b8604254911bbee" / "build-script-build"
open("$TMP/calls", "a").write(f"clippy-kache seed={int(seed.is_file())} poison={int(poison.exists())} " + " ".join(a for a in sys.argv[1:] if a.startswith("--")) + "\\n")
if "--panic-ratchet" not in sys.argv and poison.exists():
    sys.stderr.write(f"kache: the preserved build script beside {poison} is missing or invalid; run 'cargo clean'\\n")
    sys.exit(101)
sys.exit(0)
PY
  git_fixture_init "$K" && git -C "$K" add -A && git -C "$K" -c user.email=t@t -c user.name=t commit -qm base
  kbase=$(git -C "$K" rev-parse HEAD)
  echo '// changed' >"$K/cmux-tui/crates/cmux-tailnet/lib.rs"
  git -C "$K" add -A && git -C "$K" -c user.email=t@t -c user.name=t commit -qm head
  printf '#!/bin/bash\necho "go version go1.24.0 linux/amd64"\n' >"$TMP/bin/go"
  printf '#!/bin/bash\n' >"$TMP/bin/zig"
  cat >"$TMP/kache-bin/cargo" <<'STUB'
#!/bin/bash
echo "kache-cargo $*" >> "${KACHE_CALLS:?}"
case "${KACHE_MODE:-}" in
  heal-once)
    p1="$CARGO_TARGET_DIR/debug/build/aws-lc-rs-9b8604254911bbee/build-script-build"
    p2="$CARGO_TARGET_DIR/x86_64-unknown-linux-gnu/debug/build/ring-deadbeefcafebabe/build-script-main"
    if [[ -e "$p1" || -e "$p2" ]]; then
      echo "kache: the preserved build script beside $p1 is missing or invalid; run 'cargo clean'" >&2
      echo "kache: the preserved build script beside $p2 is missing or invalid; run 'cargo clean'" >&2
      exit 101
    fi
    echo "cargo healed ok"
    exit 0
    ;;
  outside)
    echo "kache: the preserved build script beside $OUTSIDE_BS is missing or invalid; run 'cargo clean'" >&2
    echo "kache: the preserved build script beside $CARGO_TARGET_DIR/debug/build/../../../outside/debug/build/aws-lc-rs-9b8604254911bbee/build-script-build is missing or invalid; run 'cargo clean'" >&2
    echo "kache: the preserved build script beside $CARGO_TARGET_DIR/debug/build/evil-0123456789abcdef/build-script-build is missing or invalid; run 'cargo clean'" >&2
    exit 101
    ;;
  compile-err)
    echo "error[E0308]: mismatched types" >&2
    exit 101
    ;;
  always-kache)
    p1="$CARGO_TARGET_DIR/debug/build/aws-lc-rs-9b8604254911bbee/build-script-build"
    echo "kache: the preserved build script beside $p1 is missing or invalid; run 'cargo clean'" >&2
    exit 101
    ;;
esac
exit 0
STUB
  chmod +x "$TMP/bin/go" "$TMP/bin/zig" "$TMP/kache-bin/cargo"
  hc_target="$K/.build/cmux-tui-clippy-target"
  hc_run() {
    (cd "$K" && env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP" TMPDIR="$TMP" CMUX_CI_STEP_KEY=k \
      RUSTUP_WHICH_CARGO="$TMP/kache-bin/cargo" KACHE_CALLS="$TMP/kache-calls" \
      "$@" /bin/bash "$SCRIPT" head-check "$kbase") 2>&1
  }

  # 1. Poisoned aws-lc-rs (host) + ring (cross-target) are surgically removed and retried once to green.
  rm -rf "$hc_target" "$TMP/kache-calls"
  mkdir -p \
    "$hc_target/debug/build/aws-lc-rs-9b8604254911bbee" \
    "$hc_target/debug/build/serde-abcdef0123456789" \
    "$hc_target/debug/.fingerprint/aws-lc-rs-9b8604254911bbee" \
    "$hc_target/debug/.fingerprint/aws-lc-rs-1122334455667788" \
    "$hc_target/debug/.fingerprint/aws-lc-rs-extra-aabbccddeeff0011" \
    "$hc_target/debug/.fingerprint/aws-lc-sys-aabbccddeeff0011" \
    "$hc_target/x86_64-unknown-linux-gnu/debug/build/ring-deadbeefcafebabe" \
    "$hc_target/x86_64-unknown-linux-gnu/debug/.fingerprint/ring-deadbeefcafebabe" \
    "$hc_target/x86_64-unknown-linux-gnu/debug/.fingerprint/ring-0011223344556677"
  : >"$hc_target/debug/build/aws-lc-rs-9b8604254911bbee/build-script-build"
  : >"$hc_target/debug/build/serde-abcdef0123456789/build-script-build"
  : >"$hc_target/x86_64-unknown-linux-gnu/debug/build/ring-deadbeefcafebabe/build-script-main"
  out=$(hc_run KACHE_MODE=heal-once) || fail "head-check did not self-heal poisoned kache build scripts: $out"
  [[ "$(grep -c '^kache-cargo ' "$TMP/kache-calls")" == 2 ]] || fail "want 2 cargo runs (fail + healed retry), got: $(cat "$TMP/kache-calls")"
  grep -q 'feat-parity-check: green' < <(printf '%s\n' "$out") || fail "healed head-check not green: $out"
  grep -q 'kache self-heal: removed poisoned build-script cache entries' < <(printf '%s\n' "$out") || fail "missing self-heal diagnostic: $out"
  [[ ! -e "$hc_target/debug/build/aws-lc-rs-9b8604254911bbee" ]] || fail "aws-lc-rs build dir not removed"
  [[ ! -e "$hc_target/debug/.fingerprint/aws-lc-rs-9b8604254911bbee" ]] || fail "aws-lc-rs compile fingerprint not removed"
  [[ ! -e "$hc_target/debug/.fingerprint/aws-lc-rs-1122334455667788" ]] || fail "aws-lc-rs run fingerprint not removed"
  [[ ! -e "$hc_target/x86_64-unknown-linux-gnu/debug/build/ring-deadbeefcafebabe" ]] || fail "cross-target ring build dir not removed"
  [[ ! -e "$hc_target/x86_64-unknown-linux-gnu/debug/.fingerprint/ring-deadbeefcafebabe" ]] || fail "cross-target ring fingerprint not removed"
  [[ ! -e "$hc_target/x86_64-unknown-linux-gnu/debug/.fingerprint/ring-0011223344556677" ]] || fail "cross-target ring sibling fingerprint not removed"
  [[ -f "$hc_target/debug/build/serde-abcdef0123456789/build-script-build" ]] || fail "unrelated serde build dir was removed"
  [[ -d "$hc_target/debug/.fingerprint/aws-lc-rs-extra-aabbccddeeff0011" ]] || fail "prefix-sharing crate aws-lc-rs-extra fingerprint was removed"
  [[ -d "$hc_target/debug/.fingerprint/aws-lc-sys-aabbccddeeff0011" ]] || fail "unrelated aws-lc-sys fingerprint was removed"

  # 2. Path safety: outside paths, .. traversal, and escaping symlinks are refused with no retry.
  rm -rf "$hc_target" "$TMP/outside" "$TMP/kache-calls"
  mkdir -p \
    "$TMP/outside/debug/build/aws-lc-rs-9b8604254911bbee" \
    "$TMP/outside/evil-target" \
    "$hc_target/debug/build"
  : >"$TMP/outside/debug/build/aws-lc-rs-9b8604254911bbee/build-script-build"
  : >"$TMP/outside/evil-target/keep"
  ln -s "$TMP/outside/evil-target" "$hc_target/debug/build/evil-0123456789abcdef"
  status=0
  out=$(hc_run KACHE_MODE=outside OUTSIDE_BS="$TMP/outside/debug/build/aws-lc-rs-9b8604254911bbee/build-script-build") || status=$?
  [[ "$status" == 1 ]] || fail "outside kache path must exit 1, got $status: $out"
  [[ "$(grep -c '^kache-cargo ' "$TMP/kache-calls")" == 1 ]] || fail "outside kache path must not retry: $(cat "$TMP/kache-calls")"
  [[ -f "$TMP/outside/debug/build/aws-lc-rs-9b8604254911bbee/build-script-build" ]] || fail "deleted file outside CARGO_TARGET_DIR"
  [[ -f "$TMP/outside/evil-target/keep" ]] || fail "deleted symlink target outside CARGO_TARGET_DIR"

  # 3. Normal compile error does not trigger kache self-heal or retry.
  rm -rf "$hc_target" "$TMP/kache-calls"
  mkdir -p "$hc_target/debug/build/aws-lc-rs-9b8604254911bbee"
  : >"$hc_target/debug/build/aws-lc-rs-9b8604254911bbee/build-script-build"
  status=0
  out=$(hc_run KACHE_MODE=compile-err) || status=$?
  [[ "$status" == 1 ]] || fail "compile error must exit 1, got $status: $out"
  [[ "$(grep -c '^kache-cargo ' "$TMP/kache-calls")" == 1 ]] || fail "compile error must not retry: $(cat "$TMP/kache-calls")"
  [[ -f "$hc_target/debug/build/aws-lc-rs-9b8604254911bbee/build-script-build" ]] || fail "compile error touched target dir"

  # 4. Persistent kache error retries at most once (never loops).
  rm -rf "$hc_target" "$TMP/kache-calls"
  mkdir -p "$hc_target/debug/build/aws-lc-rs-9b8604254911bbee"
  : >"$hc_target/debug/build/aws-lc-rs-9b8604254911bbee/build-script-build"
  status=0
  out=$(hc_run KACHE_MODE=always-kache) || status=$?
  [[ "$status" == 1 ]] || fail "persistent kache error must exit 1, got $status: $out"
  [[ "$(grep -c '^kache-cargo ' "$TMP/kache-calls")" == 2 ]] || fail "persistent kache error must retry once only: $(cat "$TMP/kache-calls")"

  # 5. clippy-changed also self-heals poisoned kache build scripts while keeping the seed marker across retry.
  rm -rf "$hc_target" "$TMP/calls"
  mkdir -p "$hc_target/debug/build/aws-lc-rs-9b8604254911bbee" "$hc_target/debug/.fingerprint/aws-lc-rs-9b8604254911bbee"
  : >"$hc_target/debug/build/aws-lc-rs-9b8604254911bbee/build-script-build"
  out=$( (cd "$K" && env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP" TMPDIR="$TMP" CMUX_CI_STEP_KEY=k /bin/bash "$SCRIPT" clippy-changed "$kbase") 2>&1) || fail "clippy-changed kache self-heal failed: $out"
  grep -q '^clippy-kache seed=1 poison=1 --repo --base$' "$TMP/calls" || fail "first clippy pass did not see poison+seed: $(calls)"
  grep -q '^clippy-kache seed=1 poison=0 --repo --base$' "$TMP/calls" || fail "healed clippy retry did not keep seed with poison removed: $(calls)"
  grep -q '^clippy-kache seed=0 poison=0 --repo --base --panic-ratchet --compare-base$' "$TMP/calls" || fail "ratchet did not run after healed clippy: $(calls)"
  [[ ! -e "$hc_target/debug/build/aws-lc-rs-9b8604254911bbee" && ! -e "$hc_target/debug/.fingerprint/aws-lc-rs-9b8604254911bbee" ]] || fail "clippy-changed did not remove poisoned dirs"

  # 6. Cloud host identity tests use --profile fast-test + debug=0 and fail-open prismd L1 AC.
  HI="$TMP/host-id"
  mkdir -p "$HI/.github/scripts" "$HI/ghostty-next" "$HI/cmux-tui/crates/cmux-host/src" "$HI/cmux-tui/crates/cmux-tailnet" "$HI/scripts/ci"
  printf '[workspace]\nmembers = ["crates/cmux-host"]\n[profile.fast-test]\ninherits = "dev"\nopt-level = 0\ndebug = 0\n' >"$HI/cmux-tui/Cargo.toml"
  printf '[package]\nname = "cmux-host"\nversion = "0.1.0"\n' >"$HI/cmux-tui/crates/cmux-host/Cargo.toml"
  printf 'pub fn id() {}\n' >"$HI/cmux-tui/crates/cmux-host/src/lib.rs"
  : >"$HI/ghostty-next/build.zig"
  echo 1.24.0 >"$HI/cmux-tui/crates/cmux-tailnet/go-version"
  for f in cargo-mem-jobs.sh; do cp "$ROOT/scripts/ci/$f" "$HI/scripts/ci/"; done
  printf 'import sys\nsys.exit(0)\n' >"$HI/.github/scripts/test_cmux_tui_clippy_changed.py"
  : >"$HI/.github/scripts/cmux-tui-fmt-changed.py"
  printf 'import sys\nsys.exit(0)\n' >"$HI/.github/scripts/cmux-tui-clippy-changed.py"
  cat >"$HI/scripts/ci/clippy-base-seed.sh" <<'HISEED'
#!/bin/bash
if [[ "$1" == cargo-home-prepare ]]; then
  want="$PWD/.build/clippy-seed-cargo-home"
  mkdir -p "$want"
  echo "$want"
fi
HISEED
  chmod +x "$HI/scripts/ci/clippy-base-seed.sh"
  cat >"$HI/scripts/ci/cargo_test_verdict.py" <<HIPY
import os, pathlib, sys
cmd = sys.argv[1]
open("$TMP/hi-calls", "a").write("verdict " + " ".join(sys.argv[1:]) + f" dev={os.environ.get('CARGO_PROFILE_DEV_DEBUG','')} fast={os.environ.get('CARGO_PROFILE_FAST_TEST_DEBUG','')}\n")
if cmd == "touches":
    sys.exit(0)
if cmd == "prism-check":
    mode = sys.argv[sys.argv.index("--mode") + 1]
    state = sys.argv[sys.argv.index("--state") + 1]
    pathlib.Path(state).write_text('{"mode":"' + mode + '"}\n')
    if mode == "host-identity" and os.environ.get("HI_PRISM_HIT") == "1":
        sys.exit(0)
    sys.exit(1)
sys.exit(0)
HIPY
  git_fixture_init "$HI" && git -C "$HI" add -A && git -C "$HI" -c user.email=t@t -c user.name=t commit -qm base
  hibase=$(git -C "$HI" rev-parse HEAD)
  printf 'pub fn id() { /* edit */ }\n' >"$HI/cmux-tui/crates/cmux-host/src/lib.rs"
  git -C "$HI" add -A && git -C "$HI" -c user.email=t@t -c user.name=t commit -qm head
  mkdir -p "$TMP/hibin"
  cat >"$TMP/hibin/rustup" <<HIRUSTUP
#!/bin/bash
if [[ "\$1" == component ]]; then echo "clippy-x86_64"; exit 0; fi
if [[ "\$1" == which ]]; then echo "$TMP/hibin/cargo"; exit 0; fi
exit 0
HIRUSTUP
  chmod +x "$TMP/hibin/rustup"
  printf '#!/bin/bash\necho "go version go1.24.0 linux/amd64"\n' >"$TMP/hibin/go"
  printf '#!/bin/bash\n' >"$TMP/hibin/zig"
  cat >"$TMP/hibin/cargo" <<HICARGO
#!/bin/bash
echo "cargo \$* dev=\${CARGO_PROFILE_DEV_DEBUG:-} fast=\${CARGO_PROFILE_FAST_TEST_DEBUG:-}" >> "$TMP/hi-calls"
echo "test result: ok. 4 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out"
HICARGO
  chmod +x "$TMP/hibin/go" "$TMP/hibin/zig" "$TMP/hibin/cargo"

  # 6a. Cold miss runs cargo test with --profile fast-test + debug=0 and records via prism-record.
  : >"$TMP/hi-calls"
  out=$( (cd "$HI" && env -i PATH="$TMP/hibin:/usr/bin:/bin" HOME="$TMP" TMPDIR="$TMP" CMUX_CI_STEP_KEY=k HI_PRISM_HIT=0 /bin/bash "$SCRIPT" clippy-changed "$hibase") 2>&1) || fail "host_identity cold run failed: $out"
  grep -q '^cargo test --profile fast-test --locked -p cmux-host --lib identity dev=0 fast=0$' "$TMP/hi-calls" || fail "host_identity did not use fast-test + debug=0: $(cat "$TMP/hi-calls")"
  grep -q '^verdict prism-record .*host-identity-prism-state' "$TMP/hi-calls" || fail "host_identity did not record pass: $(cat "$TMP/hi-calls")"

  # 6b. Warm prismd hit skips cargo test completely.
  : >"$TMP/hi-calls"
  out=$( (cd "$HI" && env -i PATH="$TMP/hibin:/usr/bin:/bin" HOME="$TMP" TMPDIR="$TMP" CMUX_CI_STEP_KEY=k HI_PRISM_HIT=1 /bin/bash "$SCRIPT" clippy-changed "$hibase") 2>&1) || fail "host_identity warm hit failed: $out"
  ! grep -q '^cargo test ' "$TMP/hi-calls" || fail "host_identity warm hit still ran cargo test: $(cat "$TMP/hi-calls")"
  grep -q 'reused verified pass from prismd L1 AC' < <(printf '%s\n' "$out") || fail "host_identity warm hit missing log: $out"
) >"$BASE_TMP/g6.log" 2>&1 &
pid_g6=$!

bg_fail=0
for spec in \
  "work:$pid_g1:$BASE_TMP/g1.log" \
  "origin-land-gates:$pid_g2:$BASE_TMP/g2.log" \
  "clippy-compile:$pid_g3:$BASE_TMP/g3.log" \
  "preseed-noop:$pid_g4:$BASE_TMP/g4.log" \
  "tools-cache:$pid_g5:$BASE_TMP/g5.log" \
  "kache-self-heal:$pid_g6:$BASE_TMP/g6.log"
do
  label="${spec%%:*}"
  rest="${spec#*:}"
  pid="${rest%%:*}"
  log_path="${rest#*:}"
  if ! wait "$pid"; then
    bg_fail=1
    echo "FAIL: feat-parity-check group $label failed:" >&2
    [[ -s "$log_path" ]] && cat "$log_path" >&2
  fi
done
[[ "$bg_fail" == 0 ]] || exit 1
printf 'feat-parity-check tests: ok\n'

