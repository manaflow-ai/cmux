#!/usr/bin/env bash
set -euo pipefail

export PATH="$HOME/.cargo/bin:$PATH"

# Jobs on one owned Mac share $HOME, so they share one rustup home. Two jobs
# installing the same toolchain at once break it: main run 47945709798 (macOS
# compile admission, cmux-austin-mini-0) failed with "could not create
# component directory ... File exists (os error 17)". Every rustup change below
# holds this lock; the wait is bounded so a hung holder cannot stall a job.
RUSTUP_LOCK="${RUSTUP_HOME:-$HOME/.rustup}.ci.lock"
# A container image can set RUSTUP_HOME under a root-owned directory (/opt/rustup):
# the lock beside it is then unwritable and every rustup call failed with
# "Permission denied: '/opt/rustup.ci.lock'" (cmux#81676 linux-preflight). Keep the
# lock in the rustup home when its parent is read-only, else in the temp dir.
if ! { [ -e "$RUSTUP_LOCK" ] && [ -w "$RUSTUP_LOCK" ]; } && [ ! -w "$(dirname "$RUSTUP_LOCK")" ]; then
  if [ -d "${RUSTUP_HOME:-$HOME/.rustup}" ] && [ -w "${RUSTUP_HOME:-$HOME/.rustup}" ]; then
    RUSTUP_LOCK="${RUSTUP_HOME:-$HOME/.rustup}/.ci.lock"
  else
    RUSTUP_LOCK="${TMPDIR:-/tmp}/rustup.ci.lock"
  fi
fi
RUSTUP_LOCK_WAIT_S="${RUSTUP_LOCK_WAIT_S:-900}"

locked() {
  python3 - "$RUSTUP_LOCK" "$RUSTUP_LOCK_WAIT_S" "$@" <<'PY'
import fcntl, subprocess, sys, time
path, wait_s, cmd = sys.argv[1], float(sys.argv[2]), sys.argv[3:]
lock = open(path, "a")
deadline = time.monotonic() + wait_s
while True:
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        break
    except BlockingIOError:
        if time.monotonic() > deadline:
            sys.exit(f"install-rust-ci: {path} still held after {wait_s:.0f}s")
        time.sleep(1)
sys.exit(subprocess.call(cmd))
PY
}

# A race before this lock existed can leave a half-written toolchain; rustup
# repairs it on the next attempt, so each change gets one retry under the lock.
rustup_locked() {
  locked rustup "$@" || { echo "install-rust-ci: rustup $* failed; retrying once" >&2; locked rustup "$@"; }
}

if ! command -v rustup >/dev/null 2>&1; then
  locked sh -c "curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain stable"
  export PATH="$HOME/.cargo/bin:$PATH"
fi

if [ -n "${BASH_ENV:-}" ]; then
  echo 'export PATH="$HOME/.cargo/bin:$PATH"' >> "$BASH_ENV"
fi

if [ -n "${GITHUB_PATH:-}" ]; then
  echo "$HOME/.cargo/bin" >> "$GITHUB_PATH"
fi

if ! locked rustup show active-toolchain >/dev/null 2>&1; then
  rustup_locked default stable
fi

rustup_locked target add aarch64-apple-darwin x86_64-apple-darwin
cargo --version
rustc --version

if [ -f Native/DiffSidecar/rust-toolchain.toml ]; then
  DIFF_RUST_TOOLCHAIN="$(awk -F '"' '/^[[:space:]]*channel[[:space:]]*=/{print $2; exit}' Native/DiffSidecar/rust-toolchain.toml)"
  rustup_locked toolchain install "$DIFF_RUST_TOOLCHAIN" --profile minimal --component clippy,rustfmt
  rustup_locked target add --toolchain "$DIFF_RUST_TOOLCHAIN" aarch64-apple-darwin x86_64-apple-darwin
  locked rustup run "$DIFF_RUST_TOOLCHAIN" cargo --version
  locked rustup run "$DIFF_RUST_TOOLCHAIN" rustc --version
fi
