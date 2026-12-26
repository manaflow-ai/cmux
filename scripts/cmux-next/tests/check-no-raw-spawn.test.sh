#!/usr/bin/env bash
# check-no-raw-spawn.py (reviews 1 and 2 of pl-holder-11): a raw spawn in a
# daemon crate fails, cmux_process passes, other crates and tests are out of
# scope, and the baseline counts per file and ratchets down.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/../../.." && pwd)"
CHECK="$ROOT_DIR/scripts/cmux-next/check-no-raw-spawn.py"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/cmux-check-no-raw-spawn.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

# Runs the guard on a repo root whose sources are the "path=content" pairs
# after the first argument, the baseline (may be empty).
check() {
  local baseline="$1"
  shift
  rm -rf "$tmp/repo"
  mkdir -p "$tmp/repo/scripts/cmux-next"
  printf '%b' "$baseline" > "$tmp/repo/scripts/cmux-next/raw-spawn-baseline.tsv"
  local pair
  for pair in "$@"; do
    mkdir -p "$tmp/repo/$(dirname "${pair%%=*}")"
    printf '%s\n' "${pair#*=}" > "$tmp/repo/${pair%%=*}"
  done
  local code=0
  python3 -I "$CHECK" "$tmp/repo" >/dev/null 2>"$tmp/err" || code=$?
  return "$code"
}
CORE=cmux-tui/crates/cmux-tui-core/src/fixture.rs
TUI=cmux-tui/crates/cmux-tui/src/other.rs
PTY=cmux-tui/crates/cmux-pty/src/spawn.rs
pass() {
  local what="$1"
  shift
  check "$@" || { echo "FAIL: must pass: $what" >&2; cat "$tmp/err" >&2; exit 1; }
}
fail() {
  local what="$1"
  shift
  local code=0
  check "$@" || code=$?
  [[ $code -eq 1 ]] || { echo "FAIL: must fail with a finding (got $code): $what" >&2; cat "$tmp/err" >&2; exit 1; }
}

fail "std Command by path" "" "$CORE=    let out = std::process::Command::new(\"git\").output();"
fail "std Command imported" "" "$CORE=use std::process::Command;
fn f() { Command::new(\"git\").spawn(); }"
fail "std Command in a use group" "" "$CORE=use std::process::{Command, Stdio};"
fail "std Command in a multi-line use group" "" "$CORE=use std::process::{
    Command,
    Stdio,
};"
fail "Command through a glob" "" "$CORE=use super::*;
fn f() { let mut c = Command::new(\"cat\"); }"
fail "tokio Command" "" "$TUI=    let c = tokio::process::Command::new(\"sh\");"
fail "a pre_exec hook" "" "$PTY=    unsafe { command.pre_exec(|| Ok(())) };"
fail "libc::fork" "" "$CORE=    let pid = unsafe { libc::fork() };"
fail "libc::posix_spawnp" "" "$CORE=    unsafe { libc::posix_spawnp(&mut pid, p, a, b, c, d) };"

pass "cmux_process imported by name" "" "$CORE=use cmux_process::{Command, Stdio};
fn f() { Command::new(\"git\").output(); }"
pass "cmux_process by path" "" "$CORE=fn f() { cmux_process::Command::new(\"git\").output(); }"
pass "a PtyCommand" "" "$CORE=    let c = cmux_pty::PtyCommand::new(\"sh\");"
pass "a comment" "" "$CORE=    // std::process::Command::new(\"git\") was the old way"
pass "a test file" "" "cmux-tui/crates/cmux-tui-core/src/fixture_tests.rs=    std::process::Command::new(\"git\");"
pass "an integration test" "" "cmux-tui/crates/cmux-tui-core/tests/it.rs=    std::process::Command::new(\"git\");"
pass "another crate (a separate process)" "" "cmux-tui/crates/acpmux/src/lib.rs=    std::process::Command::new(\"git\");"

ROW="$CORE\t1\tPL-daemon\n"
pass "a baselined site" "$ROW" "$CORE=    std::process::Command::new(\"git\");"
fail "one more site than the baseline" "$ROW" "$CORE=    std::process::Command::new(\"git\");
    std::process::Command::new(\"gh\");"
fail "a site moved to a file with no row" "$ROW" \
  "$CORE=fn f() {}" "$TUI=    std::process::Command::new(\"git\");"
# Fewer sites than the row: a note to lower it, not a refusal (the hook reads
# the installed baseline, so a refusal would refuse every push that moves a site).
pass "fewer sites than the baseline (a note to lower the row)" "$ROW" "$CORE=fn f() {}"
grep -q "Lower its row" "$tmp/err" || { echo "FAIL: the ratchet must say to lower the row" >&2; exit 1; }
check "x\tnot-a-number\towner\n" "$CORE=fn f() {}" && { echo "FAIL: a bad baseline row must be refused" >&2; exit 1; }


fail "relative process::Command::new" "" "$CORE=    let _ = process::Command::new(\"git\");"
fail "libc::execvp" "" "$CORE=    unsafe { libc::execvp(p, a) };"
fail "nix::unistd::fork" "" "$CORE=    let _ = unsafe { nix::unistd::fork() };"
fail "Command::new at start of file" "" "$CORE=Command::new(\"git\");"
pass "word-prefixed Command::new" "" "$CORE=fn f() { let _ = MyCommand::new(\"git\"); }"
pass "path-qualified non-std Command::new" "" "$CORE=fn f() { let _ = my_helper::Command::new(\"git\"); }"
pass "cmux_process direct import" "" "$CORE=use cmux_process::Command;
fn f() { Command::new(\"git\").output(); }"

# An unreadable file or ELOOP symlink loop must not abort scan() or mask a sibling violation.
rm -rf "$tmp/repo"
mkdir -p "$tmp/repo/scripts/cmux-next" "$tmp/repo/cmux-tui/crates/cmux-tui-core/src"
: > "$tmp/repo/scripts/cmux-next/raw-spawn-baseline.tsv"
ln -s loop_b.rs "$tmp/repo/cmux-tui/crates/cmux-tui-core/src/loop_a.rs"
ln -s loop_a.rs "$tmp/repo/cmux-tui/crates/cmux-tui-core/src/loop_b.rs"
printf '%s\n' 'fn unreadable() {}' > "$tmp/repo/cmux-tui/crates/cmux-tui-core/src/aaa_unreadable.rs"
chmod 000 "$tmp/repo/cmux-tui/crates/cmux-tui-core/src/aaa_unreadable.rs"
printf '%s\n' 'fn f() { std::process::Command::new("git"); }' > "$tmp/repo/cmux-tui/crates/cmux-tui-core/src/zzz_bad.rs"
code=0
python3 -I "$CHECK" "$tmp/repo" >/dev/null 2>"$tmp/err" || code=$?
chmod 644 "$tmp/repo/cmux-tui/crates/cmux-tui-core/src/aaa_unreadable.rs"
[[ $code -eq 1 ]] || { echo "FAIL: OSError on one .rs file must not suppress sibling violation (got $code)" >&2; cat "$tmp/err" >&2; exit 1; }
grep -q "zzz_bad.rs" "$tmp/err" || { echo "FAIL: sibling violation zzz_bad.rs missing from stderr" >&2; cat "$tmp/err" >&2; exit 1; }

# Symlinked directory matching .rs extension must be skipped cleanly; check Python 3.9 AST and pool lifecycle.
ext_dir="$tmp/ext-nrs"
rm -rf "$tmp/repo" "$ext_dir"
mkdir -p "$tmp/repo/scripts/cmux-next" "$tmp/repo/cmux-tui/crates/cmux-tui-core/src" "$ext_dir"
: > "$tmp/repo/scripts/cmux-next/raw-spawn-baseline.tsv"
printf 'fn leak() { std::process::Command::new("git"); }\n' > "$ext_dir/leak.rs"
ln -s "$ext_dir" "$tmp/repo/cmux-tui/crates/cmux-tui-core/src/Fake.rs"
printf 'fn ok() {}\n' > "$tmp/repo/cmux-tui/crates/cmux-tui-core/src/ok.rs"
if ! python3 -I "$CHECK" "$tmp/repo" >"$tmp/out" 2>"$tmp/err"; then
    echo "FAIL: symlinked dir Fake.rs must be skipped" >&2
    cat "$tmp/err" >&2
    exit 1
fi

python3 - "$CHECK" <<'PY'
import ast, importlib.util, sys
from pathlib import Path
from unittest import mock

script = Path(sys.argv[1])
ast.parse(script.read_text(encoding="utf-8"), str(script), feature_version=(3, 9))
spec = importlib.util.spec_from_file_location("cnrs_mod", script)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

fake_ok = mock.MagicMock()
fake_ctx = mock.MagicMock()
fake_ctx.Pool.return_value = fake_ok
with mock.patch.object(mod.multiprocessing, "get_context", return_value=fake_ctx):
    with mod._managed_fork_pool(2) as p:
        assert p is fake_ok
fake_ok.close.assert_called_once()
fake_ok.terminate.assert_not_called()
fake_ok.join.assert_called_once()

fake_err = mock.MagicMock()
fake_ctx.Pool.return_value = fake_err
with mock.patch.object(mod.multiprocessing, "get_context", return_value=fake_ctx):
    try:
        with mod._managed_fork_pool(2) as p:
            assert p is fake_err
            raise KeyboardInterrupt("stop")
    except KeyboardInterrupt:
        pass
fake_err.terminate.assert_called_once()
fake_err.close.assert_not_called()
fake_err.join.assert_called_once()
PY

echo "check-no-raw-spawn tests: ok"
