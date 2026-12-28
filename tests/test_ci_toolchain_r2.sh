#!/usr/bin/env bash
# scripts/ci/toolchain-r2.sh restore puts the pinned Node, Bun and Rust where setup-node, setup-bun and rustup
# look first, from the CI cache bucket, on a Freestyle runner only; every miss, bad copy or odd runner leaves
# the real installer to run. Same shape as test_ci_zig_tarball_r2.sh.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/scripts/ci/toolchain-r2.sh"
TMP="$(mktemp -d)"
server_pid=""
cleanup() { [[ -z "$server_pid" ]] || kill "$server_pid" 2>/dev/null || true; rm -rf "$TMP"; }
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
python3 -I "$ROOT/tests/test_ci_toolchain_r2_keys.py" >"$TMP/keys.log" 2>&1 &
pid_keys=$!
if [[ "$(uname -s)" != Linux ]]; then
  wait "$pid_keys" || { cat "$TMP/keys.log" >&2; exit 1; }
  echo "SKIP toolchain-r2 (Linux only)"; exit 0
fi
python3 -I "$ROOT/tests/check_toolchain_r2_wiring.py" >"$TMP/wiring.log" 2>&1 &
pid_wiring=$!
[[ "$(uname -s)" == Linux ]] || { echo "SKIP toolchain-r2 (Linux only)"; exit 0; }
case "$(uname -m)" in x86_64) na=x64 ba=x64 triple=x86_64-unknown-linux-gnu ;; aarch64) na=arm64 ba=aarch64 triple=aarch64-unknown-linux-gnu ;; *) echo "SKIP"; exit 0 ;; esac
ns="Linux-X64"

# A fake bucket holding node 9.9.9, bun 8.8.8 and Rust 7.7.7, with a pins file for the first two.
bucket="$TMP/bucket/v1/$ns/objects"; mkdir -p "$bucket" "$TMP/n/node-v9.9.9-linux-$na/bin" "$TMP/b/bun-linux-$ba"
printf '#!/bin/sh\necho v9.9.9\n' > "$TMP/n/node-v9.9.9-linux-$na/bin/node"; chmod +x "$TMP/n/node-v9.9.9-linux-$na/bin/node"
printf '#!/bin/sh\necho 8.8.8\n' > "$TMP/b/bun-linux-$ba/bun"; chmod +x "$TMP/b/bun-linux-$ba/bun"
nname="node-v9.9.9-linux-$na.tar.gz"; bname="bun-v8.8.8-linux-$ba.zip"
tar -czf "$TMP/$nname" -C "$TMP/n" "node-v9.9.9-linux-$na"
(cd "$TMP/b" && python3 -c 'import zipfile,sys; z=zipfile.ZipFile(sys.argv[1],"w"); z.write(sys.argv[2]); z.close()' "$TMP/$bname" "bun-linux-$ba/bun")
nsum="$(sha256sum "$TMP/$nname" | cut -d' ' -f1)"; bsum="$(sha256sum "$TMP/$bname" | cut -d' ' -f1)"
printf '# test pins\n%s  %s\n%s  %s\n' "$nsum" "$nname" "$bsum" "$bname" > "$TMP/pins"
put() { # NAME SUM FILE
  mkdir -p "$TMP/o/$1"; cp "$3" "$TMP/o/$1/$(basename "$3")"; tar -czf "$bucket/toolchain-$1-${2:0:16}.tar.gz" -C "$TMP/o/$1" .
}
put "$nname" "$nsum" "$TMP/$nname"; put "$bname" "$bsum" "$TMP/$bname"
cat > "$TMP/rust-toolchain.toml" <<TOML
[toolchain]
channel = "7.7.7"
profile = "minimal"
components = ["clippy", "rustfmt"]
TOML
rname="7.7.7-$triple"; rkey="toolchain-rust-$rname-minimal-clippy-rustfmt-v1"
mkdir -p "$TMP/r/toolchains/$rname/bin" "$TMP/r/update-hashes" "$TMP/r/cargo-bin"
printf '#!/bin/sh\necho "rustc 7.7.7 (fake)"\n' > "$TMP/r/toolchains/$rname/bin/rustc"; chmod +x "$TMP/r/toolchains/$rname/bin/rustc"
echo hash > "$TMP/r/update-hashes/$rname"; printf '#!/bin/sh\n' > "$TMP/r/cargo-bin/rustup"; chmod +x "$TMP/r/cargo-bin/rustup"; ln -s rustup "$TMP/r/cargo-bin/cargo"
tar -czf "$bucket/$rkey.tar.gz" -C "$TMP/r" .

port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
python3 -m http.server "$port" --bind 127.0.0.1 --directory "$TMP/bucket" >/dev/null 2>&1 &
server_pid=$!
for _ in $(seq 50); do curl -fsS "http://127.0.0.1:$port/" >/dev/null 2>&1 && break; sleep 0.1; done
export RUNNER_OS=Linux RUNNER_ARCH=X64 CMUX_LAN_CACHE_SOCKET="$TMP/none.sock" TOOLCHAIN_PINS_FILE="$TMP/pins"
export TOOLCHAIN_R2_URL="http://127.0.0.1:$port" HOME="$TMP/home"; mkdir -p "$HOME"
export RUNNER_TOOL_CACHE="$TMP/tool" RUNNER_NAME=fsr-1-test-j1
# The runner kind comes from these cases alone, not the host: a self-hosted runner (the owned fleet runner that runs
# the guard group) exports RUNNER_ENVIRONMENT=self-hosted, which the restore reads since #67776.
unset RUNNER_ENVIRONMENT TOOLCHAIN_R2_ALL
# no real rustup on this PATH: the restore must bring its own
export PATH="/usr/bin:/bin"; command -v rustup >/dev/null 2>&1 && fail "this machine has rustup on /usr/bin; the test needs it absent"


# Run Node/Bun and Rust restore suites concurrently against the shared threaded HTTP server (Bash 3.2 compatible).
(
  set -euo pipefail
  export HOME="$TMP/home-nb" RUNNER_TOOL_CACHE="$TMP/tool-nb"
  mkdir -p "$HOME"
# node: a hit lands in the tool cache with .complete, and setup-node's version check passes.
out="$(bash "$SCRIPT" restore node 9.9.9)"
[[ -f "$RUNNER_TOOL_CACHE/node/9.9.9/$na.complete" && "$("$RUNNER_TOOL_CACHE/node/9.9.9/$na/bin/node" --version)" == v9.9.9 ]] || fail "node not restored: $out"
grep -q "sha256 matches the pin" <<<"$out" || fail "node restore did not say it verified: $out"
out="$(bash "$SCRIPT" restore node 9.9.9)"; grep -q "is in the tool cache" <<<"$out" || fail "second node restore refetched: $out"

# bun: a hit installs ~/.bun/bin/bun.
bash "$SCRIPT" restore bun 8.8.8 >/dev/null
[[ "$("$HOME/.bun/bin/bun" --version)" == 8.8.8 ]] || fail "bun not restored"

# A copy that does not match its pin is discarded and nothing is installed.
echo tampered > "$TMP/o/$nname/$nname"; tar -czf "$bucket/toolchain-$nname-${nsum:0:16}.tar.gz" -C "$TMP/o/$nname" .
rm -rf "$RUNNER_TOOL_CACHE"
out="$(bash "$SCRIPT" restore node 9.9.9)" || fail "a bad copy failed the step"
[[ ! -e "$RUNNER_TOOL_CACHE/node/9.9.9/$na.complete" ]] || fail "a copy that does not match its pin was installed"
grep -q "does not match its pin" <<<"$out" || fail "a bad copy did not say so: $out"

# A version with no pin, a miss, an unreachable bucket and an empty URL leave the installer to run, exit 0.
bash "$SCRIPT" restore node 1.2.3 | grep -q "no pin" || fail "an unpinned version was not left alone"
bash "$SCRIPT" restore bun 8.8.9 | grep -q "no pin" || fail "an unpinned bun was not left alone"
TOOLCHAIN_R2_URL="http://127.0.0.1:1" bash "$SCRIPT" restore node 9.9.9 >/dev/null || fail "an unreachable bucket failed the step"
TOOLCHAIN_R2_URL='' bash "$SCRIPT" restore node 9.9.9 | grep -q "no cache URL" || fail "an empty URL did not turn it off"

# A GitHub-hosted runner (neither Freestyle nor self-hosted): nothing happens.
rm -rf "$RUNNER_TOOL_CACHE"
RUNNER_NAME=GitHub-Actions-1 RUNNER_ENVIRONMENT=github-hosted bash "$SCRIPT" restore node 9.9.9 \
  | grep -q "not a Freestyle or self-hosted runner" || fail "a hosted runner was touched"
[[ ! -e "$RUNNER_TOOL_CACHE" ]] || fail "a hosted runner got a node"

# seed refuses without write credentials once the bucket lacks the key; exits at once when it holds it.
if env -u AWS_ACCESS_KEY_ID RUNNER_ARCH=ARM64 bash "$SCRIPT" seed node 9.9.9 2>/dev/null; then fail "seed ran without credentials"; fi
bash "$SCRIPT" seed node 9.9.9 2>/dev/null && fail "seed without credentials passed" || true
AWS_ACCESS_KEY_ID=x AWS_SECRET_ACCESS_KEY=x CI_CACHE_R2_ENDPOINT=x CI_CACHE_R2_BUCKET=x bash "$SCRIPT" seed node 9.9.9 | grep -q "already holds" || fail "seed did not see the held key"

) >"$TMP/nb.log" 2>&1 &
pid_nb=$!

(
  set -euo pipefail
  export HOME="$TMP/home-rust" RUNNER_TOOL_CACHE="$TMP/tool-rust"
  mkdir -p "$HOME"
# rust: the toolchain and its update hash go into RUSTUP_HOME and rustup arrives when none is installed.
export RUSTUP_HOME="$TMP/rustup"
out="$(bash "$SCRIPT" restore rust "$TMP/rust-toolchain.toml")"
[[ -x "$RUSTUP_HOME/toolchains/$rname/bin/rustc" && -f "$RUSTUP_HOME/update-hashes/$rname" && -x "$HOME/.cargo/bin/rustup" && -L "$HOME/.cargo/bin/cargo" ]] || fail "rust not restored: $out"
out="$(bash "$SCRIPT" restore rust "$TMP/rust-toolchain.toml")"; grep -q "is installed" <<<"$out" || fail "second rust restore refetched: $out"
# A cached toolchain that reports another version is discarded.
sed -i 's/7.7.7/7.7.8/' "$TMP/r/toolchains/$rname/bin/rustc"; tar -czf "$bucket/$rkey.tar.gz" -C "$TMP/r" .
rm -rf "$RUSTUP_HOME"
bash "$SCRIPT" restore rust "$TMP/rust-toolchain.toml" | grep -q "does not run as Rust 7.7.7" || fail "a wrong-version toolchain was not discarded"
[[ ! -e "$RUSTUP_HOME/toolchains/$rname" ]] || fail "a wrong-version toolchain was installed"


# A targeted Rust archive must be keyed by the sorted set and rejected when a target is missing.
export TOOLCHAIN_R2_RUST_TARGETS="x86_64-apple-darwin wasm32-unknown-unknown x86_64-apple-darwin"
target_hash="$(printf '%s\n' wasm32-unknown-unknown x86_64-apple-darwin | sha256sum)"
target_key="${rkey%-v1}-targets-${target_hash:0:32}-v2"
sed -i 's/7.7.8/7.7.7/' "$TMP/r/toolchains/$rname/bin/rustc"
tar -czf "$bucket/$target_key.tar.gz" -C "$TMP/r" .
out="$(bash "$SCRIPT" restore rust "$TMP/rust-toolchain.toml")"
grep -q "lacks requested Rust targets" <<<"$out" || fail "incomplete targeted bundle was not rejected: $out"
[[ ! -e "$RUSTUP_HOME/toolchains/$rname" ]] || fail "incomplete targeted bundle was installed"
for target in x86_64-apple-darwin wasm32-unknown-unknown; do
  dir="$TMP/r/toolchains/$rname/lib/rustlib/$target/lib"
  mkdir -p "$dir"; touch "$dir/libstd-test.rlib"
done
tar -czf "$bucket/$target_key.tar.gz" -C "$TMP/r" .
# Cold target hit: a preceding native restore must not hide missing metadata
# or rustup launchers when this is the first toolchain installed on a worker.
rm -rf "$HOME/.cargo/bin"
out="$(bash "$SCRIPT" restore rust "$TMP/rust-toolchain.toml")"
grep -q "restored in" <<<"$out" || fail "targeted Rust bundle not restored: $out"
[[ "$(cat "$RUSTUP_HOME/update-hashes/$rname")" == hash && -x "$HOME/.cargo/bin/rustup" && -L "$HOME/.cargo/bin/cargo" ]] \
  || fail "targeted restore did not finish installing its metadata and launcher: $out"
# Simulate a concurrent installer winning between validation and mv -n.
mkdir -p "$TMP/race-bin"
cat > "$TMP/race-bin/mv" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$1" == -T && "$2" == -n ]]; then
  mkdir -p "$4"
  printf 'winner\n' > "$4/owner"
  # Exercise both GNU mv -n conventions regardless of the runner's version.
  exit "$FAKE_MV_SKIP_STATUS"
fi
exec /bin/mv "$@"
SH
chmod +x "$TMP/race-bin/mv"
for skip_status in 0 1; do
  race_home="$TMP/race-rustup-$skip_status"
  mkdir -p "$race_home/update-hashes"
  printf 'winner\n' > "$race_home/update-hashes/$rname"
  out="$(PATH="$TMP/race-bin:$PATH" RUSTUP_HOME="$race_home" FAKE_MV_SKIP_STATUS="$skip_status" bash "$SCRIPT" restore rust "$TMP/rust-toolchain.toml")"
  grep -q "another installer populated" <<<"$out" || fail "lost targeted move ($skip_status) was not recognized: $out"
  [[ "$(cat "$race_home/toolchains/$rname/owner")" == winner && "$(cat "$race_home/update-hashes/$rname")" == winner ]] \
    || fail "targeted restore overwrote the concurrent installer"
done

export TOOLCHAIN_R2_RUST_TARGETS="wasm32-unknown-unknown x86_64-apple-darwin"
AWS_ACCESS_KEY_ID=x AWS_SECRET_ACCESS_KEY=x CI_CACHE_R2_ENDPOINT=x CI_CACHE_R2_BUCKET=x \
  bash "$SCRIPT" seed rust "$TMP/rust-toolchain.toml" | grep -q "already holds $target_key" \
  || fail "reordered targets did not resolve to the same key at seed time"
rm -f "$bucket/$target_key.tar.gz"
out="$(bash "$SCRIPT" restore rust "$TMP/rust-toolchain.toml")"
grep -q "is installed" <<<"$out" || fail "warm targeted Rust tried to fetch an archive: $out"
rm "$RUSTUP_HOME/toolchains/$rname/lib/rustlib/x86_64-apple-darwin/lib/libstd-test.rlib"
out="$(bash "$SCRIPT" restore rust "$TMP/rust-toolchain.toml")"
grep -q "not replacing it" <<<"$out" || fail "existing partial image was not preserved: $out"
unset TOOLCHAIN_R2_RUST_TARGETS

) >"$TMP/rust.log" 2>&1 &
pid_rust=$!

bg_fail=0
for spec in \
  "keys:$pid_keys:$TMP/keys.log" \
  "wiring:$pid_wiring:$TMP/wiring.log" \
  "node-bun:$pid_nb:$TMP/nb.log" \
  "rust:$pid_rust:$TMP/rust.log"
do
  label="${spec%%:*}"
  rest="${spec#*:}"
  pid="${rest%%:*}"
  log_path="${rest#*:}"
  if ! wait "$pid"; then
    bg_fail=1
    echo "FAIL: toolchain-r2 group $label failed:" >&2
    [[ -s "$log_path" ]] && cat "$log_path" >&2
  fi
done
[[ "$bg_fail" == 0 ]] || exit 1
echo "PASS toolchain-r2"
