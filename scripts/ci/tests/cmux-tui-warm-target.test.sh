#!/usr/bin/env bash
# scripts/ci/cmux-tui-warm-target.sh: the macOS job's Cargo target. An owned Mac keeps one
# per runner across jobs; any other runner keeps cmux-tui/target. A stub xcrun stands in for
# the SDK build.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
HELPER="$ROOT/scripts/ci/cmux-tui-warm-target.sh"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/home"
printf '#!/bin/bash\necho "${STUB_SDK:-25A100}"\n' > "$TMP/bin/xcrun"
printf '#!/bin/bash\necho "Xcode 16.2"\n' > "$TMP/bin/xcodebuild"
chmod +x "$TMP/bin/xcrun" "$TMP/bin/xcodebuild"
run() { PATH="$TMP/bin:$PATH" HOME="$TMP/home" "$@" "$HELPER"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

got=$(run env RUNNER_NAME=blacksmith-6vcpu-macos-15)
[[ "$got" == "$ROOT/cmux-tui/target" ]] || fail "a hosted runner keeps cmux-tui/target, got $got"
got=$(run env -u RUNNER_NAME)
[[ "$got" == "$ROOT/cmux-tui/target" ]] || fail "no runner name keeps cmux-tui/target, got $got"

first=$(run env RUNNER_NAME=ultra1-glaeda-4)
[[ "$first" == "$TMP/home/Library/Caches/cmux-next-ci/cmux-tui-cargo/"*/rust-* ]] \
  || fail "an owned Mac's target sits under cmux-next-ci, got $first"
[[ -d "$first" ]] || fail "the target directory exists"
touch "$first/kept"
again=$(run env RUNNER_NAME=ultra1-glaeda-4)
[[ "$again" == "$first" && -f "$again/kept" ]] || fail "the same runner gets its kept target back"

other=$(run env RUNNER_NAME=ultra1-glaeda-2)
[[ "$other" != "$first" && -f "$first/kept" ]] || fail "another runner slot gets its own tree"

# An SDK update is a new toolchain: the old tree goes, the new one starts empty.
updated=$(run env RUNNER_NAME=ultra1-glaeda-4 STUB_SDK=25B200)
[[ "$updated" != "$first" && ! -e "$first" && ! -e "$updated/kept" ]] \
  || fail "another toolchain's tree is removed"

# Another Xcode with the same SDK build is a new toolchain too.
xcode=$(run env RUNNER_NAME=ultra1-glaeda-4 STUB_SDK=25B200 DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer)
[[ "$xcode" != "$updated" && ! -e "$updated" ]] || fail "another Xcode's tree is separate"
updated=$(run env RUNNER_NAME=ultra1-glaeda-4 STUB_SDK=25B200)

# A tree over the cap starts over cold.
head -c 2048 /dev/zero > "$updated/big"
capped=$(run env RUNNER_NAME=ultra1-glaeda-4 STUB_SDK=25B200 CMUX_TUI_WARM_TARGET_MAX_GIB=0 2>"$TMP/err")
[[ "$capped" == "$updated" && -d "$capped" && ! -e "$capped/big" ]] || fail "an oversized tree is reset"
grep -q "building cold" "$TMP/err" || fail "the reset says so"

# A cold sibling slot seeds via CoW from an unlocked warm sibling with the exact same toolchain key,
# stripping incremental/ and .cargo-lock while leaving the sibling untouched.
warm=$(run env RUNNER_NAME=ultra1-glaeda-10 STUB_SDK=25C300)
mkdir -p "$warm/debug/deps" "$warm/debug/incremental"
printf 'compiled-rlib' > "$warm/debug/deps/libdemo.rlib"
printf 'stale-inc' > "$warm/debug/incremental/part"
: > "$warm/.cargo-lock"

seeded=$(run env RUNNER_NAME=ultra1-glaeda-11 STUB_SDK=25C300 2>"$TMP/seed.err")
[[ "$seeded" != "$warm" ]] || fail "seeded slot must get its own directory"
[[ -f "$seeded/debug/deps/libdemo.rlib" ]] || fail "cold sibling should be seeded with warm deps"
[[ "$(cat "$seeded/debug/deps/libdemo.rlib")" == "compiled-rlib" ]] || fail "seeded artifact mismatch"
[[ ! -e "$seeded/debug/incremental" ]] || fail "incremental/ should be stripped from seeded clone"
[[ ! -e "$seeded/.cargo-lock" ]] || fail ".cargo-lock should be stripped from seeded clone"
[[ -f "$warm/debug/incremental/part" ]] || fail "seeding must not mutate source sibling"
grep -q "seeded cmux-tui warm target via CoW" "$TMP/seed.err" || fail "expected seed notice on stderr"

# A sibling actively held by an exclusive Cargo lock is skipped (never cloned mid-build).
rm -rf -- "$seeded"
python3 -c '
import fcntl, pathlib, sys, time
lock_path, ready_path, stop_path = map(pathlib.Path, sys.argv[1:4])
with lock_path.open("r+b") as fh:
    fcntl.flock(fh, fcntl.LOCK_EX)
    ready_path.write_text("locked")
    for _ in range(1200):
        if stop_path.exists():
            break
        time.sleep(0.05)
' "$warm/.cargo-lock" "$TMP/lock.ready" "$TMP/lock.stop" </dev/null >/dev/null 2>&1 &
lock_pid=$!
for _ in $(seq 1 100); do [[ -f "$TMP/lock.ready" ]] && break; sleep 0.02; done
# Also verify a locked sibling is skipped BEFORE invoking `du -sk` over its tree.
mkdir -p "$TMP/du-spy"
real_du="$(command -v du)"
printf '#!/bin/bash\nif [[ "$*" == *"%s"* ]]; then echo "du-called" >> "%s/du.log"; fi\nexec "%s" "$@"\n' "$warm" "$TMP" "$real_du" > "$TMP/du-spy/du"
chmod +x "$TMP/du-spy/du"
locked_out=$(PATH="$TMP/du-spy:$TMP/bin:$PATH" HOME="$TMP/home" env RUNNER_NAME=ultra1-glaeda-12 STUB_SDK=25C300 "$HELPER" 2>"$TMP/locked.err")
touch "$TMP/lock.stop"
wait "$lock_pid"
[[ ! -e "$locked_out/debug/deps/libdemo.rlib" ]] || fail "locked sibling must not be cloned"
[[ ! -s "$TMP/du.log" ]] || fail "locked sibling must be skipped before running du -sk"

# A different toolchain/SDK never seeds from an incompatible sibling.
diff_sdk=$(run env RUNNER_NAME=ultra1-glaeda-13 STUB_SDK=25D400)
[[ ! -e "$diff_sdk/debug/deps/libdemo.rlib" ]] || fail "different SDK must not seed from incompatible sibling"

# The job names its kept folder to the runner hook, and only a kept one (the default lies in the workspace).
mkdir -p "$TMP/temp"
named=$(run env RUNNER_NAME=ultra1-glaeda-4 RUNNER_TEMP="$TMP/temp")
[[ "$(cat "$TMP/temp/glaeda-build-dirs")" == "$named" ]] || fail "the kept folder is named in RUNNER_TEMP"
rm -f "$TMP/temp/glaeda-build-dirs"
run env RUNNER_NAME=blacksmith-6vcpu-macos-15 RUNNER_TEMP="$TMP/temp" >/dev/null
[[ ! -e "$TMP/temp/glaeda-build-dirs" ]] || fail "a hosted runner names nothing"

echo "cmux-tui-warm-target: ok"
