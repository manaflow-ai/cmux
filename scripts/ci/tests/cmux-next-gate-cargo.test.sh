#!/usr/bin/env bash
# The cmux_next_ member tests build exactly what the daemon gate saves: same profile, profile arguments and linker flags
# (scripts/ci/lib/cmux-next-gate-cargo.sh). Runs both real scripts against a stub cargo and compares what it was given.
# Before that file, the member tests built target/debug beside a restored 14.4 GiB target/fast-test nobody read.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
repo="$TMP/repo"; bin="$TMP/bin"
mkdir -p "$repo/scripts/ci" "$repo/scripts/cmux-next" "$repo/cmux-tui/crates/cmux-tui" "$bin"
cp -R "$ROOT/scripts/ci/lib" "$repo/scripts/ci/lib"
cp "$ROOT"/scripts/ci/cmux-next-{daemon,member}-tests.sh "$repo/scripts/ci/"
git init -q "$repo"
printf 'channel = "1.95.0"\n' > "$repo/cmux-tui/rust-toolchain.toml"
printf 'name = "cmux-tui"\n' > "$repo/cmux-tui/crates/cmux-tui/Cargo.toml"
printf '#!/usr/bin/env bash\necho "-p cmux-tui --test it"\n' > "$repo/scripts/ci/cmux-next-daemon-test-packages.sh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/scripts/ci/cmux-tui-test-target.sh"
printf '#!/usr/bin/env bash\necho 1\n' > "$repo/scripts/ci/cargo-mem-jobs.sh"
printf 'import sys\nsys.exit(1)\n' > "$repo/scripts/cmux-next/cargo-locks.py"
cat > "$bin/cargo" <<'SH'
#!/usr/bin/env bash
[[ "${1:-}" == test ]] || exit 0
{
  shift
  while (($#)); do
    case "$1" in
      --profile|--config) printf '%s %s\n' "$1" "$2"; shift ;;
      --release) echo "$1" ;;
    esac
    shift
  done
  printf 'RUSTFLAGS=%s\nFAST_TEST_DEBUG=%s\nDEV_DEBUG=%s\n' \
    "${RUSTFLAGS:-}" "${CARGO_PROFILE_FAST_TEST_DEBUG:-}" "${CARGO_PROFILE_DEV_DEBUG:-}"
} | sort > "$SEEN"
echo 'test result: ok. 1 passed; 0 failed'
SH
printf '#!/usr/bin/env bash\nexit 0\n' > "$bin/rustup"
printf '#!/usr/bin/env bash\nexit 0\n' > "$bin/ld.lld"
# Linux on any host, so the linker flag is part of what is compared.
printf '#!/usr/bin/env bash\n[[ "${1:-}" == -s || $# -eq 0 ]] && { echo Linux; exit; }\nexec /usr/bin/uname "$@"\n' > "$bin/uname"
chmod +x "$bin"/* "$repo"/scripts/ci/*.sh
seen() { # NAME SCRIPT [ARG...]
  local name="$1"; shift
  (cd "$repo" && env -u RUSTFLAGS -u CARGO_ENCODED_RUSTFLAGS -u CARGO_PROFILE_DEV_DEBUG -u CARGO_PROFILE_FAST_TEST_DEBUG \
    PATH="$bin:$PATH" SEEN="$TMP/$name" RUNNER_TEMP="$TMP" CMUX_RUST_CACHE=off CARGO_GROUPS_NO_GIANT_LOCK=1 \
    bash "$@" > "$TMP/$name.out" 2>&1) || true
  [[ -s "$TMP/$name" ]] || { echo "FAIL: $name never ran cargo test"; tail -n 20 "$TMP/$name.out"; exit 1; }
}
seen gate scripts/ci/cmux-next-daemon-tests.sh
seen member scripts/ci/cmux-next-member-tests.sh crates/cmux-tui
seen member-one scripts/ci/cmux-next-member-tests.sh crates/cmux-tui it idle_wakeups::cmux_next_
[[ "$(grep -c '^--profile ' "$TMP/gate")" == 1 ]] || { echo "FAIL: the gate names its profile once"; cat "$TMP/gate"; exit 1; }
grep -q 'fuse-ld=lld' "$TMP/gate" || { echo "FAIL: the gate links with lld where it exists"; cat "$TMP/gate"; exit 1; }
for name in member member-one; do
  diff "$TMP/gate" "$TMP/$name" || { echo "FAIL: $name builds other files than the gate saves"; exit 1; }
done
echo "cmux-next-gate-cargo: ok"
