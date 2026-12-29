#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
action_yml="$repo_root/.github/actions/setup-cmux-tui-rust/action.yml"

step_script="$(python3 - "$action_yml" << "PY"
import sys, yaml
doc = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
for step in doc["runs"]["steps"]:
    if step.get("name") == "Enable host kache rustc wrapper when available":
        print(step["run"])
        raise SystemExit(0)
raise SystemExit("step not found")
PY
)"

tmp="$(mktemp -d)"
trap 'kill "${sock_pid:-}" 2>/dev/null || true; rm -rf "$tmp"' EXIT

# Create fake executable kache binary and live UNIX domain socket.
fake_kache="$tmp/kache"
printf "#!/bin/sh\nexit 0\n" > "$fake_kache"
chmod +x "$fake_kache"
sock="$tmp/daemon.sock"
python3 - "$sock" << "PY" &
import socket, sys, time
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(sys.argv[1])
s.listen(8)
s.settimeout(15)
end = time.monotonic() + 15
while time.monotonic() < end:
    try:
        conn, _ = s.accept()
        conn.close()
    except socket.timeout:
        break
PY
sock_pid=$!
for _ in $(seq 1 50); do [[ -S "$sock" ]] && break; sleep 0.05; done
[[ -S "$sock" ]] || { echo "FAIL: fake kache socket did not appear" >&2; exit 1; }

# 1. Live host kache detected -> exports RUSTC_WRAPPER and disables Cargo incremental.
env_out="$tmp/env1"
: > "$env_out"
env -u RUSTC_WRAPPER -u CARGO_BUILD_RUSTC_WRAPPER -u CMUX_RUST_CACHE \
  GITHUB_ACTION_PATH="$repo_root/.github/actions/setup-cmux-tui-rust" \
  GITHUB_ENV="$env_out" \
  CMUX_KACHE_BIN="$fake_kache" \
  CMUX_KACHE_SOCKET="$sock" \
  bash -e -c "$step_script"
grep -Fxq "RUSTC_WRAPPER=$fake_kache" "$env_out" || { echo "FAIL: missing RUSTC_WRAPPER" >&2; cat "$env_out"; exit 1; }
grep -Fxq "CARGO_INCREMENTAL=0" "$env_out" || { echo "FAIL: missing CARGO_INCREMENTAL=0" >&2; cat "$env_out"; exit 1; }
grep -Fxq "CARGO_PROFILE_DEV_INCREMENTAL=false" "$env_out" || { echo "FAIL: missing DEV_INCREMENTAL" >&2; exit 1; }
grep -Fxq "CARGO_PROFILE_TEST_INCREMENTAL=false" "$env_out" || { echo "FAIL: missing TEST_INCREMENTAL" >&2; exit 1; }

# 2. Rule #0 Yield-If-Set: CMUX_RUST_CACHE=off writes nothing.
env_out2="$tmp/env2"
: > "$env_out2"
env -u RUSTC_WRAPPER -u CARGO_BUILD_RUSTC_WRAPPER \
  CMUX_RUST_CACHE=off \
  GITHUB_ACTION_PATH="$repo_root/.github/actions/setup-cmux-tui-rust" \
  GITHUB_ENV="$env_out2" \
  CMUX_KACHE_BIN="$fake_kache" \
  CMUX_KACHE_SOCKET="$sock" \
  bash -e -c "$step_script"
[[ ! -s "$env_out2" ]] || { echo "FAIL: CMUX_RUST_CACHE=off should not write GITHUB_ENV" >&2; cat "$env_out2"; exit 1; }

# 3. Rule #0 Yield-If-Set: caller-set RUSTC_WRAPPER is preserved (not overwritten).
env_out3="$tmp/env3"
: > "$env_out3"
env -u CARGO_BUILD_RUSTC_WRAPPER -u CMUX_RUST_CACHE \
  RUSTC_WRAPPER="/custom/sccache" \
  GITHUB_ACTION_PATH="$repo_root/.github/actions/setup-cmux-tui-rust" \
  GITHUB_ENV="$env_out3" \
  CMUX_KACHE_BIN="$fake_kache" \
  CMUX_KACHE_SOCKET="$sock" \
  bash -e -c "$step_script"
if grep -q "^RUSTC_WRAPPER=" "$env_out3"; then
  echo "FAIL: caller RUSTC_WRAPPER should not be overwritten" >&2
  cat "$env_out3"
  exit 1
fi
grep -Fxq "CARGO_INCREMENTAL=0" "$env_out3" || { echo "FAIL: cache wrapper should still disable incremental" >&2; exit 1; }

# 4. Fail-open when daemon socket is absent.
env_out4="$tmp/env4"
: > "$env_out4"
env -u RUSTC_WRAPPER -u CARGO_BUILD_RUSTC_WRAPPER -u CMUX_RUST_CACHE \
  GITHUB_ACTION_PATH="$repo_root/.github/actions/setup-cmux-tui-rust" \
  GITHUB_ENV="$env_out4" \
  CMUX_KACHE_BIN="$fake_kache" \
  CMUX_KACHE_SOCKET="$tmp/missing.sock" \
  bash -e -c "$step_script"
[[ ! -s "$env_out4" ]] || { echo "FAIL: missing socket should write nothing" >&2; cat "$env_out4"; exit 1; }

echo "PASS: setup-cmux-tui-rust host kache auto-detection and Rule #0 Yield-If-Set"
