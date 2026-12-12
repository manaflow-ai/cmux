#!/usr/bin/env bash
# .github/actions/runner-cargo-home/runner-cargo-home.sh (run by the
# runner-cargo-home and setup-cmux-tui-rust actions) gives each runner
# instance on a shared-HOME host its own CARGO_HOME. With one ~/.cargo, a
# sibling job's rust-cache post step deleted ~/.cargo/registry/src under a
# running cargo build (runs 42477732646 and 42478799348, 2026-11-08).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/.github/actions/runner-cargo-home/runner-cargo-home.sh"
listener_pids=""
TMP="$(mktemp -d)"; trap '[ -z "$listener_pids" ] || kill $listener_pids 2>/dev/null || true; rm -rf "$TMP"' EXIT
TMP="$(cd "$TMP" && pwd -P)"

fail() { echo "FAIL: $*" >&2; exit 1; }

# Runs the script as runner $2 under HOME $1, with an optional NAME=value $3;
# prints the output dir.
run_as() {
  local home="$1" runner="$2" extra="${3:-UNUSED_EXTRA=1}" out
  out="$(mktemp -d "$TMP/out.XXXXXX")"
  mkdir -p "$home/$runner/_work/_temp"
  : > "$out/env"; : > "$out/path"
  env -u CARGO_HOME HOME="$home" RUNNER_OS=macOS RUNNER_TEMP="$home/$runner/_work/_temp" \
    GITHUB_ENV="$out/env" GITHUB_PATH="$out/path" "$extra" bash "$SCRIPT" > "$out/log"
  echo "$out"
}

# A shared host: three runner instances under one HOME, with a host cargo config.
shared="$TMP/shared"
for r in actions-runner-glaeda actions-runner-glaeda-1 actions-runner-glaeda-2; do
  mkdir -p "$shared/$r"; echo '{}' > "$shared/$r/.runner"
done
mkdir -p "$shared/.cargo/registry/src"
echo '[net]' > "$shared/.cargo/config.toml"

a="$(run_as "$shared" actions-runner-glaeda-1)"
b="$(run_as "$shared" actions-runner-glaeda-2)"
home_a="$shared/actions-runner-glaeda-1/_work/.cargo-home"
home_b="$shared/actions-runner-glaeda-2/_work/.cargo-home"
[ "$(cat "$a/env")" = "CARGO_HOME=$home_a" ] || fail "runner 1 env: $(cat "$a/env")"
[ "$(cat "$b/env")" = "CARGO_HOME=$home_b" ] || fail "runner 2 env: $(cat "$b/env")"
[ "$(cat "$a/path")" = "$home_a/bin" ] || fail "runner 1 path: $(cat "$a/path")"
[ -d "$home_a/bin" ] && [ -d "$home_b/bin" ] || fail "the cargo homes were not made"
[ "$(readlink "$home_a/config.toml")" = "$shared/.cargo/config.toml" ] || fail "the host cargo config is not linked"
[ ! -e "$home_a/registry" ] || fail "the host registry leaked into the runner's cargo home"

# What rust-cache's cleanup does to one runner's registry leaves the other's.
mkdir -p "$home_a/registry/src/index/walkdir-2.5.0" "$home_b/registry/src/index/walkdir-2.5.0"
rm -rf "$home_b/registry/src/index/walkdir-2.5.0"
[ -d "$home_a/registry/src/index/walkdir-2.5.0" ] || fail "runner 2's cleanup reached runner 1's crate sources"

# A second run keeps the existing link and home.
again="$(run_as "$shared" actions-runner-glaeda-1)"
[ "$(cat "$again/env")" = "CARGO_HOME=$home_a" ] || fail "a rerun changed CARGO_HOME"

# A host with one runner instance (an ephemeral VM) keeps its CARGO_HOME.
single="$TMP/single"
mkdir -p "$single/runner"; echo '{}' > "$single/runner/.runner"
s="$(run_as "$single" runner)"
[ ! -s "$s/env" ] && [ ! -s "$s/path" ] || fail "a single-runner host got a CARGO_HOME"
[ ! -e "$single/runner/_work/.cargo-home" ] || fail "a single-runner host got a cargo home dir"

# An owned elastic host (Linux): its slots all run as one user with one HOME, each work folder apart from its
# runner directory, so no .runner sits beside another (/cache/work/elastic/wK/work; nightly App Store shelf jobs
# 143643045587 and 143699857213 lost syn's crate sources to a sibling slot's registry cleanup, 2026-12-02). The
# slots are live Runner.Listener processes of this user under this HOME: two of them share ~/.cargo, one does not,
# and listeners under another HOME say nothing about this one. A link named Runner.Listener runs sleep (the kernel
# names a process after the path it was started by), as sleep (argv[0], for a multi-call coreutils).
if [ -r /proc/self/comm ]; then
  mkdir -p "$TMP/bin"; ln -s "$(command -v sleep)" "$TMP/bin/Runner.Listener"
  listen() { # $1 HOME: start a listener and wait until it runs under its name
    local pid i
    ( export HOME="$1"; exec -a sleep "$TMP/bin/Runner.Listener" 600 ) </dev/null >/dev/null 2>&1 &
    pid=$!; listener_pids="$listener_pids $pid"
    for i in $(seq 100); do
      [ "$(cat "/proc/$pid/comm" 2>/dev/null)" != Runner.Listener ] || return 0
      sleep 0.05
    done
    fail "the stand-in listener $pid never ran as Runner.Listener"
  }
  elastic="$TMP/elastic"
  mkdir -p "$elastic/.cargo/registry/src"
  echo '[build]' > "$elastic/.cargo/config.toml"
  listen "$elastic"
  one="$(run_as "$elastic" cache/work/elastic/w11)"
  [ ! -s "$one/env" ] || fail "one listener under this HOME got a CARGO_HOME: $(cat "$one/env")"
  listen "$elastic"
  w11="$(run_as "$elastic" cache/work/elastic/w11)"
  w3="$(run_as "$elastic" cache/work/elastic/w3)"
  home_w11="$elastic/cache/work/elastic/w11/_work/.cargo-home"
  home_w3="$elastic/cache/work/elastic/w3/_work/.cargo-home"
  [ "$(cat "$w11/env")" = "CARGO_HOME=$home_w11" ] || fail "two listeners under one HOME kept the shared ~/.cargo: $(cat "$w11/log")"
  [ "$(cat "$w3/env")" = "CARGO_HOME=$home_w3" ] || fail "slot w3 env: $(cat "$w3/env")"
  grep -q "2 live runner instances run as $(id -un) with HOME $elastic" "$w11/log" || fail "the reason: $(cat "$w11/log")"
  [ "$(readlink "$home_w11/config.toml")" = "$elastic/.cargo/config.toml" ] || fail "the host cargo config is not linked"
  # The deletion that failed the shelf (a sibling's rust-cache post step or strip step) now reaches only its own slot.
  mkdir -p "$home_w11/registry/src/index/syn-2.0.119" "$home_w3/registry/src/index/syn-2.0.119"
  rm -rf "$home_w3/registry/src"
  [ -d "$home_w11/registry/src/index/syn-2.0.119" ] || fail "slot w3's cleanup reached slot w11's crate sources"
  # Another HOME's listeners are not this runner's siblings.
  lone="$TMP/lone"
  l="$(run_as "$lone" cache/work/elastic/w1)"
  [ ! -s "$l/env" ] || fail "listeners under another HOME gave this runner a CARGO_HOME: $(cat "$l/env")"
fi

# A single runner whose host registry holds a crate it cannot write (a pool slot's shared crate cache:
# run 46104595002, cargo-zigbuild-0.20.0.crate Permission denied) gets a cargo home of its own.
if [ "$(id -u)" != 0 ]; then
  slot="$TMP/slot"
  mkdir -p "$slot/runner" "$slot/.cargo/registry/cache/index.crates.io-x"; echo '{}' > "$slot/runner/.runner"
  echo crate > "$slot/.cargo/registry/cache/index.crates.io-x/cargo-zigbuild-0.20.0.crate"
  chmod 444 "$slot/.cargo/registry/cache/index.crates.io-x/cargo-zigbuild-0.20.0.crate"
  f="$(run_as "$slot" runner)"
  [ "$(cat "$f/env")" = "CARGO_HOME=$slot/runner/_work/.cargo-home" ] || fail "a foreign registry crate kept the shared home: $(cat "$f/env")"
  grep -q 'cannot write (first: .*cargo-zigbuild-0.20.0.crate)' "$f/log" || fail "the reason does not name the crate: $(cat "$f/log")"
  chmod 644 "$slot/.cargo/registry/cache/index.crates.io-x/cargo-zigbuild-0.20.0.crate"
  # A read-only ~/.cargo itself.
  ro="$TMP/ro"
  mkdir -p "$ro/runner" "$ro/.cargo"; echo '{}' > "$ro/runner/.runner"; chmod 555 "$ro/.cargo"
  r="$(run_as "$ro" runner)"
  chmod 755 "$ro/.cargo"
  [ -s "$r/env" ] || fail "a read-only ~/.cargo kept the shared home"
fi

# A runner with no .runner of its own (a container job) keeps its CARGO_HOME.
c="$(run_as "$shared" container)"
[ ! -s "$c/env" ] || fail "a job outside the runner dirs got a CARGO_HOME"

# A job that sets CARGO_HOME itself keeps it.
k="$(run_as "$shared" actions-runner-glaeda "CARGO_HOME=$TMP/job-cargo")"
[ ! -s "$k/env" ] || fail "a job's own CARGO_HOME was replaced"

# dtolnay/rust-toolchain's CARGO_HOME=$HOME/.cargo is the shared home: replaced.
d="$(run_as "$shared" actions-runner-glaeda "CARGO_HOME=$shared/.cargo")"
[ "$(cat "$d/env")" = "CARGO_HOME=$shared/actions-runner-glaeda/_work/.cargo-home" ] \
  || fail "the shared \$HOME/.cargo from dtolnay/rust-toolchain was kept: $(cat "$d/env")"
d="$(run_as "$shared" actions-runner-glaeda "CARGO_HOME=$shared/.cargo/")"
[ -s "$d/env" ] || fail "the shared \$HOME/.cargo/ (trailing slash) was kept"

# Windows runners keep theirs.
w="$(run_as "$shared" actions-runner-glaeda RUNNER_OS=Windows)"
[ ! -s "$w/env" ] || fail "a Windows runner got a CARGO_HOME"

# A pool runner keeps HOME: a registry link an earlier job left (the darwin warm-target leg) is a
# directory again before rust-cache restores, and a missing registry is made, so a saved link
# cannot land there and dangle (jobs 140850174447, 140851740236, 2026-11-28: os error 17).
pool="$TMP/pool"
mkdir -p "$pool/runner" "$pool/.cargo" "$TMP/elsewhere"; echo '{}' > "$pool/runner/.runner"
ln -s "$TMP/elsewhere/gone" "$pool/.cargo/registry"
p="$(run_as "$pool" runner)"
[ -d "$pool/.cargo/registry" ] && [ ! -L "$pool/.cargo/registry" ] || fail "a registry link was kept"
grep -q "was a link" "$p/log" || fail "the replaced link was not reported: $(cat "$p/log")"
[ ! -s "$p/env" ] || fail "a single-runner host got a CARGO_HOME"
fresh="$TMP/fresh"
mkdir -p "$fresh/runner"; echo '{}' > "$fresh/runner/.runner"
run_as "$fresh" runner > /dev/null
[ -d "$fresh/.cargo/registry" ] && [ ! -L "$fresh/.cargo/registry" ] || fail "a fresh runner got no registry directory"

echo "PASS: setup-cmux-tui-rust gives each shared-HOME runner its own CARGO_HOME"
