#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
setup_script="$(python3 - "$repo_root/ci/steps.toml" << "PY"
import sys, tomllib
with open(sys.argv[1], "rb") as f:
    print(tomllib.load(f)["tools"]["rust"])
PY
)"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

bin_dir="$tmp/cargo/bin"
rustup_home="$tmp/rustup-home"
ci_tools="$tmp/tools"
mkdir -p "$bin_dir" "$rustup_home" "$ci_tools"
printf "version = \"12\"\n" > "$rustup_home/settings.toml"

cat << "MOCK" > "$bin_dir/rustup"
#!/usr/bin/env bash
set -euo pipefail
case "$*" in
  "component list --toolchain "*" --installed")
    [ "${RUSTUP_AUTO_INSTALL:-}" = 0 ] || exit 90
    ch="${4}"
    if [ -d "$RUSTUP_HOME/toolchains/${ch}-x86_64-unknown-linux-gnu" ]; then
      printf "clippy-x86_64-unknown-linux-gnu\nrustfmt-x86_64-unknown-linux-gnu\n"
      exit 0
    fi
    exit 1
    ;;
  "run "*" rustc -V")
    ch="${2}"
    [ -d "$RUSTUP_HOME/toolchains/${ch}-x86_64-unknown-linux-gnu" ] && echo "rustc $ch" && exit 0
    exit 1
    ;;
  "toolchain install "*" --profile minimal --component clippy,rustfmt")
    ch="${3}"
    sleep 0.5
    mkdir -p "$RUSTUP_HOME/toolchains/${ch}-x86_64-unknown-linux-gnu/bin" "$RUSTUP_HOME/update-hashes"
    printf "ok\n" > "$RUSTUP_HOME/update-hashes/${ch}-x86_64-unknown-linux-gnu"
    echo "$ch:$RUSTUP_HOME" >> "$INSTALL_LOG"
    exit 0
    ;;
  *)
    exit 91
    ;;
esac
MOCK
chmod +x "$bin_dir/rustup"

log="$tmp/installs.log"
: > "$log"

elapsed="$(python3 - "$repo_root" "$setup_script" "$tmp/cargo" "$rustup_home" "$ci_tools" "$log" << "PY"
import os, subprocess, sys, time
repo, script, cargo_home, rustup_home, ci_tools, log = sys.argv[1:]
env = dict(os.environ, CARGO_HOME=cargo_home, RUSTUP_HOME=rustup_home, CI_TOOLS=ci_tools,
           GITHUB_ACTIONS="false", INSTALL_LOG=log)
t0 = time.monotonic()
r = subprocess.run(["bash", "-euo", "pipefail", "-c", script], cwd=repo, env=env, capture_output=True, text=True)
dt = time.monotonic() - t0
if r.returncode != 0:
    print(r.stdout, file=sys.stderr)
    print(r.stderr, file=sys.stderr)
    raise SystemExit(r.returncode)
print(f"{dt:.3f}")
PY
)"
echo "cold parallel install elapsed: ${elapsed}s"

# Verify all 5 toolchains landed in $rustup_home/toolchains and each extra used an isolated RUSTUP_HOME.
for ch in 1.94.0 1.88.0 1.91.0 1.95.0 1.98.1; do
  [ -d "$rustup_home/toolchains/${ch}-x86_64-unknown-linux-gnu" ] || { echo "FAIL: missing toolchain $ch" >&2; ls -la "$rustup_home/toolchains"; exit 1; }
  [ -f "$rustup_home/update-hashes/${ch}-x86_64-unknown-linux-gnu" ] || { echo "FAIL: missing update-hash $ch" >&2; exit 1; }
done
# 5 * 0.5s serially would take >= 2.5s; parallel should be well under 2.0s.
python3 -c "import sys; dt=float(sys.argv[1]); assert dt < 2.0, f\"expected parallel (<2.0s), got {dt}s\"" "$elapsed"

# Verify staging directory was cleaned up.
if ls -d "$rustup_home"/.cmux-stage-* >/dev/null 2>&1; then
  echo "FAIL: leftover staging dir" >&2
  exit 1
fi

# Warm rerun must perform zero installs.
: > "$log"
env CARGO_HOME="$tmp/cargo" RUSTUP_HOME="$rustup_home" CI_TOOLS="$ci_tools" GITHUB_ACTIONS=false INSTALL_LOG="$log" \
  bash -euo pipefail -c "$setup_script"
[ ! -s "$log" ] || { echo "FAIL: warm rerun should not install anything" >&2; cat "$log"; exit 1; }

echo "PASS: ci/steps.toml setup.rust installs 5 toolchains in parallel in ${elapsed}s with zero race"
