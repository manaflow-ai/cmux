#!/usr/bin/env python3
"""Tests for `scripts/ci/cmux-tui-rust-check.sh channel` jobserver, target guard, and pruning."""
from __future__ import annotations

import json
import os
import shutil
import sys
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/cmux-tui-rust-check.sh"


class ChannelModeTests(unittest.TestCase):
    def test_channel_mode_guards_musl_target_without_duplicate_guard(self) -> None:
        src = SCRIPT.read_text(encoding="utf-8")
        channel_section = src[
            src.index('if [[ "$mode" == channel ]]; then'):src.index('if [[ "$mode" == screen ]]; then')
        ]
        self.assertNotIn("\n  warm_target_guard\n", channel_section)
        self.assertIn('(export CARGO_TARGET_DIR="$channel_musl_target"; warm_target_guard)', channel_section)
        self.assertIn("channel_run_builds", channel_section)
        self.assertIn('step "channel prune targets" channel_prune_targets', channel_section)

    def test_channel_prune_deps_dir_prefix_only_and_exact(self) -> None:
        src = SCRIPT.read_text(encoding="utf-8")
        start = src.index("channel_prune_deps_dir() {")
        end = src.index("\nchannel_prune_targets() {", start)
        func_src = src[start:end]

        with tempfile.TemporaryDirectory() as td:
            deps = Path(td) / "deps"
            deps.mkdir()
            listing = Path(td) / "list.json"

            # Create 12 current units (passes the len(keep) >= 10 safety floor),
            # 2 superseded hashes of active prefixes, and 1 unrelated crate file.
            lines = []
            for i in range(12):
                h = f"{i:016x}"
                f = deps / f"libactive_{i}-{h}.rlib"
                f.write_text("cur")
                lines.append(json.dumps({"reason": "compiler-artifact", "filenames": [str(f)]}))
            listing.write_text("\n".join(lines) + "\n")

            stale_active_1 = deps / "libactive_0-ffffffffffffffff.rlib"
            stale_active_2 = deps / "active_1-eeeeeeeeeeeeeeee.d"
            other_crate = deps / "libunrelated_crate-1111111111111111.rlib"
            stale_active_1.write_text("old")
            stale_active_2.write_text("old")
            other_crate.write_text("other")

            # prefix-only mode: removes stale active_0 / active_1 hashes, preserves unrelated_crate.
            res = subprocess.run(
                ["bash", "-c", func_src + '\nchannel_prune_deps_dir "$1" "$2" prefix-only\n', "x", str(deps), str(listing)],
                capture_output=True, text=True, check=True,
            )
            self.assertIn("deleted 2 stale files", res.stdout)
            self.assertFalse(stale_active_1.exists())
            self.assertFalse(stale_active_2.exists())
            self.assertTrue(other_crate.exists())
            self.assertTrue((deps / f"libactive_0-{0:016x}.rlib").exists())

            # exact mode: also removes unrelated_crate (for exclusive musl target).
            res2 = subprocess.run(
                ["bash", "-c", func_src + '\nchannel_prune_deps_dir "$1" "$2" exact\n', "x", str(deps), str(listing)],
                capture_output=True, text=True, check=True,
            )
            self.assertIn("deleted 1 stale files", res2.stdout)
            self.assertFalse(other_crate.exists())
            self.assertTrue((deps / f"libactive_0-{0:016x}.rlib").exists())

    def test_prune_respects_private_target_ownership(self) -> None:
        src = SCRIPT.read_text(encoding="utf-8")
        setup = src[src.index("channel_daemon_test_setup() {"):src.index("\nchannel_daemon_tests() {")]
        helpers = setup + "\n" + src[src.index("channel_private_prune_dir() {"):src.index("\nchannel_jobserver_cleanup() {")]
        shell = r'''
set -euo pipefail
root="$1"
cd "$root"
private="$root/.build/cmux-tui-rust-target"
shared="$root/shared"
channel_triple=x86_64-unknown-linux-musl
channel_musl_target="$root/.build/cmux-tui-channel-musl-target"
channel_build_rc=1
mkdir -p "$private/debug/deps" "$shared/debug/deps" "$channel_musl_target/$channel_triple/release/deps"
unset CMUX_RUST_CHECK_KEEP_TARGET_DIR
fleet_target_helper=""
channel_daemon_members() { channel_members=(-p stub); }
cargo() { printf 'cargo\n' >> "$root/calls"; }
channel_prune_deps_dir() { printf '%s\n' "$1" >> "$root/pruned"; }
export CARGO_TARGET_DIR="$shared"
channel_prune_targets
[[ ! -e "$root/calls" && ! -e "$root/pruned" ]]
export CARGO_TARGET_DIR="$private"
fleet_target_helper=managed
channel_prune_targets
[[ ! -e "$root/calls" && ! -e "$root/pruned" ]]
fleet_target_helper=""
CMUX_RUST_CHECK_KEEP_TARGET_DIR=1 channel_prune_targets
[[ ! -e "$root/calls" && ! -e "$root/pruned" ]]
rmdir "$private/debug/deps"
ln -s "$shared/debug/deps" "$private/debug/deps"
channel_prune_targets
[[ ! -e "$root/calls" && ! -e "$root/pruned" ]]
rm "$private/debug/deps"
mkdir "$private/debug/deps"
channel_prune_targets
[[ "$(cat "$root/calls")" == cargo ]]
[[ "$(cat "$root/pruned")" == "$private/debug/deps" ]]
# Exercise the newly landed alternate profile with the same ownership guard.
rm "$root/calls" "$root/pruned"
printf '[profile.fast-test]\nopt-level = 0\n' > Cargo.toml
mkdir -p "$shared/fast-test/deps" "$private/fast-test"
ln -s "$shared/fast-test/deps" "$private/fast-test/deps"
channel_prune_targets
[[ ! -e "$root/calls" && ! -e "$root/pruned" ]]
rm "$private/fast-test/deps"
mkdir "$private/fast-test/deps"
channel_prune_targets
[[ "$(cat "$root/calls")" == cargo ]]
[[ "$(cat "$root/pruned")" == "$private/fast-test/deps" ]]
channel_private_prune_dir "$channel_musl_target/$channel_triple/release/deps" "$channel_musl_target/$channel_triple/release/deps"
! CMUX_RUST_CHECK_KEEP_TARGET_DIR=1 channel_private_prune_dir "$channel_musl_target/$channel_triple/release/deps" "$channel_musl_target/$channel_triple/release/deps"
'''
        with tempfile.TemporaryDirectory() as td:
            res = subprocess.run(["bash", "-c", helpers + "\n" + shell, "x", td],
                                 capture_output=True, text=True, timeout=15)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

    def test_jobserver_reservations_and_fallback(self) -> None:
        src = SCRIPT.read_text(encoding="utf-8")
        helpers = src[src.index("channel_jobserver_cleanup() {"):src.index("\nchannel_candidate() {")]
        # Exercise the production scheduler, including handback from either side.
        probe = r'''
import os, select, sys, time
from pathlib import Path
root, side, budget, parallel, rc, short = sys.argv[1:]
root = Path(root)
if parallel == "1":
    flags = os.environ["CARGO_MAKEFLAGS"]
    assert os.environ.get("CARGO_BUILD_JOBS") is None
    fifo = flags.split("fifo:", 1)[1]
    fd = os.open(fifo, os.O_RDWR | os.O_NONBLOCK)
    if side != short:
        # Drain the initial pool while both implicit reservations are live.
        initial = os.read(fd, 4096) if int(budget) > 2 else b""
        assert len(initial) == int(budget) - 2, (budget, initial)
        assert not select.select([fd], [], [], 0)[0], "extra token"
        os.write(fd, initial)
        (root / "long-ready").touch()
        received = b""
        while len(received) < int(budget) - 1:
            assert select.select([fd], [], [], 5)[0], "missing handback"
            received += os.read(fd, int(budget) - 1 - len(received))
        assert not select.select([fd], [], [], 0)[0], "oversubscribed"
        os.write(fd, received)
    else:
        deadline = time.monotonic() + 5
        while not (root / "long-ready").exists():
            assert time.monotonic() < deadline
            time.sleep(.01)
    os.close(fd)
else:
    assert os.environ["CARGO_BUILD_JOBS"] == budget
    assert "--jobserver-" not in os.environ.get("CARGO_MAKEFLAGS", "")
    if side == "build":
        assert (root / "daemon-done").exists(), "fallback overlapped"
    else:
        assert not (root / "build-done").exists()
(root / (side + "-done")).touch()
sys.exit(int(rc))
'''
        cases = ((1, "none", "build", 0, 0), (2, "none", "build", 0, 0),
                 (8, "none", "build", 0, 7), (8, "none", "daemon", 6, 0),
                 (8, "fifo", "build", 0, 0), (8, "seed", "build", 0, 0))
        for budget, broken, short, daemon_rc, build_rc in cases:
            with self.subTest(budget=budget, broken=broken, short=short), tempfile.TemporaryDirectory() as td:
                root = Path(td)
                (root / "probe.py").write_text(probe)
                env = {k: v for k, v in os.environ.items() if k not in ("MAKEFLAGS", "MFLAGS", "CARGO_MAKEFLAGS")}
                env.update(CARGO_BUILD_JOBS=str(budget), PROBE_ROOT=td, BUILD_RC=str(build_rc),
                           DAEMON_RC=str(daemon_rc), BROKEN=broken, SHORT_SIDE=short,
                           PARALLEL=str(int(budget >= 2 and broken == "none")))
                shell = r'''
set -euo pipefail
first_rc=0
step() { shift; "$@" || first_rc=$?; }
channel_daemon_tests() { python3 "$PROBE_ROOT/probe.py" "$PROBE_ROOT" daemon "$budget" "$PARALLEL" "$DAEMON_RC" "$SHORT_SIDE"; }
channel_build_acpmux() { python3 "$PROBE_ROOT/probe.py" "$PROBE_ROOT" build "$budget" "$PARALLEL" "$BUILD_RC" "$SHORT_SIDE"; }
budget="$CARGO_BUILD_JOBS"
channel_musl_target="$PROBE_ROOT/musl"
channel_build_log="$PROBE_ROOT/build.log"
if [[ "$BROKEN" == fifo ]]; then mkfifo() { return 1; }; fi
if [[ "$BROKEN" == seed ]]; then
  python3() { if [[ "$1" == -c ]]; then return 1; fi; command python3 "$@"; }
fi
# Track the actual private directory, even when init fails.
mktemp() { local d; d="$(command mktemp "$@")" || return; printf '%s' "$d" > "$PROBE_ROOT/dir"; printf '%s\n' "$d"; }
channel_run_builds
cat "$channel_build_log"
# Check the external environment as well as the shell's budget after handback.
[[ "$CARGO_BUILD_JOBS" == "$budget" ]]
command python3 -c 'import os, sys; assert os.environ["CARGO_BUILD_JOBS"] == sys.argv[1]' "$budget"
[[ -z "${MAKEFLAGS:-}" && -z "${CARGO_MAKEFLAGS:-}" ]]
[[ "$first_rc" == "$DAEMON_RC" && "$channel_build_rc" == "$BUILD_RC" ]]
[[ -f "$PROBE_ROOT/build-done" && -f "$PROBE_ROOT/daemon-done" ]]
if [[ -f "$PROBE_ROOT/dir" ]]; then [[ ! -e "$(cat "$PROBE_ROOT/dir")" ]]; fi
'''
                res = subprocess.run(["bash", "-c", helpers + "\n" + shell], env=env,
                                     capture_output=True, text=True, timeout=20)
                self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

    def test_jobserver_preserves_inherited_lease_fd(self) -> None:
        src = SCRIPT.read_text(encoding="utf-8")
        helpers = src[src.index("channel_jobserver_cleanup() {"):src.index("\nchannel_candidate() {")]
        shell = r'''
set -euo pipefail
first_rc=0
step() { shift; "$@" || first_rc=$?; }
lease="$1/lease"
exec 9<>"$lease"
python3 -c 'import fcntl; fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)'
probe_lease() {
  python3 - "$lease" <<'PY'
import fcntl, os, sys
opened = os.fstat(9)
named = os.stat(sys.argv[1])
assert (opened.st_dev, opened.st_ino) == (named.st_dev, named.st_ino)
with open(sys.argv[1], "rb") as contender:
    try:
        fcntl.flock(contender, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        pass
    else:
        raise AssertionError("the caller's lease was released")
PY
}
channel_build_acpmux() { [[ -f "$PROBE_ROOT/daemon-done" ]] && probe_lease; }
# The daemon step must finish before the build and both must retain the lease.
channel_daemon_tests() { probe_lease && touch "$PROBE_ROOT/daemon-done"; }
channel_musl_target="$PROBE_ROOT/musl"
channel_build_log="$PROBE_ROOT/build.log"
channel_run_builds
[[ "$first_rc" == 0 && "$channel_build_rc" == 0 ]]
probe_lease
'''
        with tempfile.TemporaryDirectory() as td:
            env = {k: v for k, v in os.environ.items() if k not in ("MAKEFLAGS", "MFLAGS", "CARGO_MAKEFLAGS")}
            env.update(CARGO_BUILD_JOBS="2", PROBE_ROOT=td)
            result = subprocess.run(["bash", "-c", helpers + "\n" + shell, "x", td],
                                    env=env, capture_output=True, text=True, timeout=20)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_daemon_pipeline_propagates_cargo_and_tee_errors(self) -> None:
        src = SCRIPT.read_text(encoding="utf-8")
        daemon = src[src.index("channel_daemon_test_setup() {"):src.index("\nchannel_build_acpmux() {")]
        shell = r'''
set -euo pipefail
channel_daemon_members() { channel_members=(-p stub); }
channel_out="$1"
cd "$channel_out"
CARGO_TARGET_DIR="$channel_out/target"
cargo_status="$2"; tee_status="$3"
cargo() { printf 'test result: ok\n'; return "$cargo_status"; }
tee() { command cat >/dev/null; return "$tee_status"; }
channel_daemon_tests
'''
        for cargo_rc, tee_rc, expected in ((0, 0, 0), (7, 0, 7), (0, 9, 9), (7, 9, 9)):
            with self.subTest(cargo=cargo_rc, tee=tee_rc), tempfile.TemporaryDirectory() as td:
                res = subprocess.run(["bash", "-c", daemon + "\n" + shell, "x", td, str(cargo_rc), str(tee_rc)],
                                     capture_output=True, text=True, timeout=10)
                self.assertEqual(res.returncode, expected, res.stdout + res.stderr)

    def test_build_log_open_failure_returns_reservation(self) -> None:
        src = SCRIPT.read_text(encoding="utf-8")
        helpers = src[src.index("channel_jobserver_cleanup() {"):src.index("\nchannel_candidate() {")]
        shell = r'''
set -euo pipefail
first_rc=0
step() { shift; "$@" || first_rc=$?; }
channel_build_acpmux() { return 99; }
channel_daemon_tests() {
  python3 - <<'PY'
import os, select
fifo = os.environ["CARGO_MAKEFLAGS"].split("fifo:", 1)[1]
fd = os.open(fifo, os.O_RDWR | os.O_NONBLOCK)
assert select.select([fd], [], [], 5)[0], "build log failure lost reservation"
assert os.read(fd, 1) == b"+"
os.write(fd, b"+")
os.close(fd)
PY
}
channel_musl_target="$1/musl"
channel_build_log="$1/absent/build.log"
channel_run_builds
[[ "$first_rc" == 0 && "$channel_build_rc" != 0 && "$channel_build_rc" != 99 ]]
'''
        with tempfile.TemporaryDirectory() as td:
            env = {k: v for k, v in os.environ.items() if k not in ("MAKEFLAGS", "MFLAGS", "CARGO_MAKEFLAGS")}
            env["CARGO_BUILD_JOBS"] = "2"
            res = subprocess.run(["bash", "-c", helpers + "\n" + shell, "x", td], env=env,
                                 capture_output=True, text=True, timeout=15)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

    def test_native_cargo_job_budget(self) -> None:
        # No dependencies, network, product build, or shared target. This is a
        # native compiler concurrency check, not a product-performance receipt.
        if sys.platform != "linux" or not (shutil.which("cargo") and shutil.which("rustc")):
            if os.environ.get("CMUX_CHANNEL_REQUIRE_NATIVE_CARGO") == "1":
                self.fail("native Cargo and rustc required")
            print("native Cargo skipped: toolchain unavailable", flush=True)
            self.skipTest("native Cargo and rustc unavailable")
        src = SCRIPT.read_text(encoding="utf-8")
        helpers = src[src.index("channel_jobserver_cleanup() {"):src.index("\nchannel_candidate() {")]
        wrapper = r'''
import fcntl, os, subprocess, sys, time
from pathlib import Path
args = sys.argv[1:]
if "--crate-name" not in args or not any(a.startswith("--emit") for a in args):
    sys.exit(subprocess.call(args))
events = Path(os.environ["PROBE_ROOT"]) / "events"
def log(kind):
    with events.open("a") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        f.write(f"{kind} {os.getpid()}\n")
        f.flush()
log("start")
try:
    # At budgets >= 2 prove both independent Cargo processes really overlap;
    # a silently serialized or ignored jobserver must not pass on a busy host.
    if int(os.environ["PROBE_BUDGET"]) >= 2:
        side = args[args.index("--crate-name") + 1].split("_", 1)[0]
        assert side in ("daemon", "build"), side
        (events.parent / (side + "-started")).touch()
        other = "build" if side == "daemon" else "daemon"
        deadline = time.monotonic() + 20
        while not (events.parent / (other + "-started")).exists():
            assert time.monotonic() < deadline, "independent Cargo processes did not overlap"
            time.sleep(.01)
    time.sleep(.08)
    rc = subprocess.call(args)
finally:
    log("end")
sys.exit(rc)
'''
        shell = r'''
set -euo pipefail
first_rc=0
step() { shift; "$@" || first_rc=$?; }
channel_daemon_tests() { cargo build --offline --workspace --manifest-path "$PROBE_ROOT/daemon/Cargo.toml" --target-dir "$PROBE_ROOT/daemon-target"; }
channel_build_acpmux() { cargo build --offline --workspace --manifest-path "$PROBE_ROOT/build/Cargo.toml"; }
channel_musl_target="$PROBE_ROOT/build-target"
channel_build_log="$PROBE_ROOT/build.log"
channel_run_builds
cat "$channel_build_log"
[[ "$first_rc" == 0 && "$channel_build_rc" == 0 ]]
'''
        for budget in (1, 2, 8):
            with self.subTest(budget=budget), tempfile.TemporaryDirectory() as td:
                root = Path(td)
                # Independent DAGs: the larger build can borrow the short one's slot.
                for side, count in (("daemon", 3), ("build", 10)):
                    work = root / side
                    work.mkdir()
                    members = [f"unit{i}" for i in range(count)]
                    (work / "Cargo.toml").write_text("[workspace]\nresolver = \"2\"\nmembers = " + json.dumps(members) + "\n")
                    for member in members:
                        crate = work / member
                        (crate / "src").mkdir(parents=True)
                        (crate / "Cargo.toml").write_text(f'[package]\nname = "{side}_{member}"\nversion = "0.1.0"\nedition = "2021"\n')
                        (crate / "src/lib.rs").write_text("pub fn answer() -> u32 { 42 }\n")
                script = root / "wrapper"
                script.write_text("#!" + sys.executable + "\n" + wrapper)
                script.chmod(0o700)
                env = {k: v for k, v in os.environ.items() if k not in (
                    "MAKEFLAGS", "MFLAGS", "CARGO_MAKEFLAGS", "RUSTC_WORKSPACE_WRAPPER", "RUSTFLAGS", "CARGO_ENCODED_RUSTFLAGS")}
                env.update(CARGO_BUILD_JOBS=str(budget), PROBE_BUDGET=str(budget), PROBE_ROOT=td, RUSTC_WRAPPER=str(script),
                           CARGO_HOME=str(root / "cargo-home"))
                res = subprocess.run(["bash", "-c", helpers + "\n" + shell], env=env, cwd=root,
                                     capture_output=True, text=True, timeout=90)
                self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                active = set()
                peak = starts = 0
                for line in (root / "events").read_text().splitlines():
                    kind, pid = line.split()
                    if kind == "start":
                        self.assertNotIn(pid, active)
                        active.add(pid)
                        starts += 1
                        peak = max(peak, len(active))
                    else:
                        self.assertEqual(kind, "end")
                        active.remove(pid)
                self.assertFalse(active)
                self.assertEqual(starts, 13)
                self.assertGreaterEqual(peak, min(budget, 2), (budget, peak, res.stdout, res.stderr))
                self.assertLessEqual(peak, budget, (budget, peak, res.stdout, res.stderr))
                print(f"native Cargo budget={budget} peak_rustc={peak} compilation_units={starts}", flush=True)


    def test_channel_daemon_tests_uses_fast_test_shard_and_stable_stamps(self) -> None:
        src = SCRIPT.read_text(encoding="utf-8")
        start = src.index("channel_daemon_test_setup() {")
        end = src.index("\nchannel_build_acpmux() {", start)
        fn_src = src[start:end]

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "scripts/ci").mkdir(parents=True)
            (root / "cmux-tui").mkdir(parents=True)
            (root / "bin").mkdir(parents=True)
            out_dir = root / "out"
            out_dir.mkdir()
            (root / "cmux-tui/Cargo.toml").write_text("[profile.fast-test]\nopt-level = 0\n", encoding="utf-8")
            (root / "scripts/ci/acpmux-test-shards.py").write_text('print("rest")\n', encoding="utf-8")
            (root / "bin/ld.lld").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            (root / "bin/ld.lld").chmod(0o755)
            cap = root / "cargo-call.json"
            fake_cargo = root / "bin/cargo"
            fake_cargo.write_text(
                f"""#!/usr/bin/env python3
import json, os, sys
with open({str(cap)!r}, "w", encoding="utf-8") as fh:
    json.dump({{
        "argv": sys.argv[1:],
        "CARGO_PROFILE_DEV_DEBUG": os.environ.get("CARGO_PROFILE_DEV_DEBUG"),
        "CARGO_PROFILE_FAST_TEST_DEBUG": os.environ.get("CARGO_PROFILE_FAST_TEST_DEBUG"),
        "ACPMUX_TEST_SHARD": os.environ.get("ACPMUX_TEST_SHARD"),
        "ACPMUX_BUILD_OVERRIDE": os.environ.get("ACPMUX_BUILD_OVERRIDE"),
        "CMUX_TUI_BUILD_COMMIT": os.environ.get("CMUX_TUI_BUILD_COMMIT"),
        "CMUX_TUI_BUILD_TIME": os.environ.get("CMUX_TUI_BUILD_TIME"),
        "RUSTFLAGS": os.environ.get("RUSTFLAGS", ""),
    }}, fh)
print("test result: ok. 7 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.01s")
""",
                encoding="utf-8",
            )
            fake_cargo.chmod(0o755)
            runner = (
                "set -euo pipefail\n"
                f"cd {str(root / 'cmux-tui')!r}\n"
                f"CARGO_TARGET_DIR={str(root / 'target')!r}\n"
                f"channel_out={str(out_dir)!r}\n"
                "channel_daemon_members() { channel_members=(-p acpmux --lib); }\n"
                + fn_src
                + "\nchannel_daemon_tests\n"
            )
            env = {k: v for k, v in os.environ.items() if k not in (
                "ACPMUX_TEST_SHARD", "ACPMUX_BUILD_OVERRIDE", "CMUX_TUI_BUILD_COMMIT",
                "CMUX_TUI_BUILD_TIME", "CARGO_PROFILE_DEV_DEBUG", "CARGO_PROFILE_FAST_TEST_DEBUG",
                "RUSTFLAGS", "CARGO_ENCODED_RUSTFLAGS",
            )}
            env["PATH"] = f"{root / 'bin'}{os.pathsep}{env.get('PATH', '')}"
            res = subprocess.run(["bash", "-c", runner], env=env, capture_output=True, text=True, check=False)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            called = json.loads(cap.read_text(encoding="utf-8"))
            self.assertEqual(called["argv"][:4], ["test", "--profile", "fast-test", "-p"])
            self.assertIn("profile.fast-test.package.acpmux.debug=0", called["argv"])
            self.assertIn("profile.fast-test.package.acpmux.codegen-units=16", called["argv"])
            self.assertEqual(called["CARGO_PROFILE_DEV_DEBUG"], "0")
            self.assertEqual(called["CARGO_PROFILE_FAST_TEST_DEBUG"], "0")
            self.assertEqual(called["ACPMUX_TEST_SHARD"], "rest")
            self.assertEqual(called["ACPMUX_BUILD_OVERRIDE"], "clippy-seed")
            self.assertEqual(called["CMUX_TUI_BUILD_COMMIT"], "clippy-seed")
            self.assertEqual(called["CMUX_TUI_BUILD_TIME"], "0")
            if os.uname().sysname == "Linux":
                self.assertIn("-C link-arg=-fuse-ld=lld", called["RUSTFLAGS"])

    def test_channel_build_acpmux_still_stamps_live_head_commit(self) -> None:
        src = SCRIPT.read_text(encoding="utf-8")
        start = src.index("channel_build_acpmux() {")
        end = src.index("\n}", start)
        body = src[start:end]
        self.assertIn('CMUX_TUI_BUILD_COMMIT="$(git -C "$root" rev-parse HEAD)"', body)

    def test_channel_daemon_tests_reuses_crate_results_and_skips_prune_compile(self) -> None:
        src = SCRIPT.read_text(encoding="utf-8")
        start = src.index("channel_daemon_test_setup() {")
        end = src.index("\nchannel_build_acpmux() {", start)
        fn_src = src[start:end]
        p_start = src.index("channel_prune_deps_dir() {")
        p_end = src.index("\nchannel_candidate() {", p_start)
        prune_src = src[p_start:p_end]

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "scripts/ci").mkdir(parents=True)
            (root / "cmux-tui").mkdir(parents=True)
            (root / "bin").mkdir(parents=True)
            out_dir = root / "out"
            out_dir.mkdir()
            target_dir = root / ".build/cmux-tui-rust-target"
            (target_dir / "fast-test/deps").mkdir(parents=True)
            (root / "cmux-tui/Cargo.toml").write_text("[profile.fast-test]\ninherits = \"dev\"\n", encoding="utf-8")

            cargo_calls = root / "cargo-calls.txt"
            fake_cargo = root / "bin/cargo"
            fake_cargo.write_text(
                f"#!/usr/bin/env bash\necho \"$*\" >> {cargo_calls}\n"
                "echo 'test result: ok. 2 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out'\n"
                'exit "${FAKE_CARGO_RC:-0}"\n',
                encoding="utf-8",
            )
            fake_cargo.chmod(0o755)

            post_log = root / "post-calls.json"
            fake_cr = root / "scripts/ci/crate_results.py"
            fake_cr.write_text(
                "import json, os, pathlib, sys\n"
                "# supports --status\n"
                "mode = sys.argv[1]\n"
                "state = pathlib.Path(sys.argv[2])\n"
                "if mode == 'plan':\n"
                "    state.write_text('{}')\n"
                "    print(os.environ['FAKE_PLAN'])\n"
                "elif mode == 'post':\n"
                f"    pathlib.Path({str(post_log)!r}).write_text(json.dumps(sys.argv[1:]))\n",
                encoding="utf-8",
            )

            base_env = {k: v for k, v in os.environ.items() if k not in (
                "MAKEFLAGS", "MFLAGS", "CARGO_MAKEFLAGS", "CMUX_RUST_CHECK_KEEP_TARGET_DIR")}
            base_env["CARGO_BUILD_JOBS"] = "2"
            base_env["PATH"] = f"{root / 'bin'}:{base_env.get('PATH', '')}"
            base_env["CARGO_TARGET_DIR"] = str(target_dir)

            # Case 1: REUSED_ALL skips cargo test AND skips cargo test --no-run in channel_prune_targets.
            env1 = dict(base_env, FAKE_PLAN="REUSED_ALL")
            runner = (
                f'set -euo pipefail\ncd "{root / "cmux-tui"}"\n'
                f'root="{root}"\nchannel_out="{out_dir}"\nchannel_triple=x86_64-unknown-linux-musl\n'
                f'channel_musl_target="{root / "musl"}"\nchannel_build_rc=1\n'
                "channel_daemon_members() { channel_members=(-p acpmux -p cmux-config --lib); }\n"
                + fn_src + "\n" + prune_src
                + "\nfirst_rc=0\nstep() { shift; \"$@\" || first_rc=$?; }\n"
                + "channel_build_acpmux() { return 0; }\nchannel_build_log=\"$channel_out/build.log\"\n"
                + 'tee() { if [[ "${FAIL_TEE:-0}" == 1 ]]; then command cat >/dev/null; return 9; fi; command tee "$@"; }\n'
                + "channel_run_builds\n[[ $channel_build_rc == 0 && $CARGO_BUILD_JOBS == 2 ]]\n"
                + '[[ -z "${CARGO_MAKEFLAGS:-}" && -z "${MAKEFLAGS:-}" ]]\n'
                + 'printf "ran=%s reused=%s\\n" "$channel_daemon_tests_ran" "$channel_daemon_tests_reused"\n'
                + '[[ "$first_rc" == 0 ]] || exit "$first_rc"\nchannel_prune_targets\n'
            )
            res1 = subprocess.run(["bash", "-c", runner], env=env1, capture_output=True, text=True, check=False)
            self.assertEqual(res1.returncode, 0, res1.stdout + res1.stderr)
            self.assertIn("ran=0 reused=1", res1.stdout)
            self.assertIn("every one reused", (out_dir / "daemon-tests.txt").read_text(encoding="utf-8"))
            self.assertFalse(cargo_calls.exists(), "REUSED_ALL must not invoke cargo at all")

            # Case 2: partial hit runs ONLY missed crate and posts status + log.
            env2 = dict(base_env, FAKE_PLAN="-p cmux-config --lib")
            res2 = subprocess.run(["bash", "-c", runner], env=env2, capture_output=True, text=True, check=False)
            self.assertEqual(res2.returncode, 0, res2.stdout + res2.stderr)
            self.assertIn("ran=1 reused=0", res2.stdout)
            calls = cargo_calls.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(calls), 2, calls)
            self.assertIn("-p cmux-config --lib", calls[0])
            self.assertNotIn("-p acpmux", calls[0])
            self.assertIn("--no-fail-fast", calls[0])
            self.assertIn("-p cmux-config --lib", calls[1])
            self.assertIn("--no-run", calls[1])
            posted = json.loads(post_log.read_text(encoding="utf-8"))
            self.assertEqual(posted[0], "post")
            self.assertIn("--status", posted)
            self.assertIn("0", posted)
            self.assertIn("--log", posted)

            # Case 3: CI_STEP_RESULTS=off bypasses crate_results.py and runs all members.
            cargo_calls.unlink()
            post_log.unlink()
            env3 = dict(base_env, FAKE_PLAN="REUSED_ALL", CI_STEP_RESULTS="off")
            res3 = subprocess.run(["bash", "-c", runner], env=env3, capture_output=True, text=True, check=False)
            self.assertEqual(res3.returncode, 0, res3.stdout + res3.stderr)
            self.assertIn("ran=1 reused=0", res3.stdout)
            calls3 = cargo_calls.read_text(encoding="utf-8").splitlines()
            self.assertIn("-p acpmux -p cmux-config --lib", calls3[0])
            self.assertFalse(post_log.exists())
            self.assertIn("shared Cargo jobserver", res2.stdout)

            # Failed Cargo with a complete log can publish its real partial status.
            cargo_calls.unlink()
            res4 = subprocess.run(["bash", "-c", runner], env=dict(env2, FAKE_CARGO_RC="7"),
                                  capture_output=True, text=True, check=False)
            self.assertEqual(res4.returncode, 7, res4.stdout + res4.stderr)
            self.assertIn("ran=1 reused=0", res4.stdout)
            self.assertIn("7", json.loads(post_log.read_text(encoding="utf-8")))
            self.assertEqual(len(cargo_calls.read_text().splitlines()), 1)

            # Failed log writes must never publish partial or all-reused success.
            for plan, state in (("REUSED_ALL", "ran=0 reused=0"), ("-p cmux-config --lib", "ran=1 reused=0")):
                with self.subTest(plan=plan):
                    post_log.unlink(missing_ok=True)
                    cargo_calls.unlink(missing_ok=True)
                    res = subprocess.run(["bash", "-c", runner], env=dict(base_env, FAKE_PLAN=plan, FAIL_TEE="1"),
                                         capture_output=True, text=True, check=False)
                    self.assertEqual(res.returncode, 9, res.stdout + res.stderr)
                    self.assertIn(state, res.stdout)
                    self.assertFalse(post_log.exists())
                    self.assertEqual(len(cargo_calls.read_text().splitlines()) if cargo_calls.exists() else 0,
                                     int(plan != "REUSED_ALL"))


    def test_channel_daemon_tests_enables_step_results_on_fleet_worker_scoped_to_crate_results(self) -> None:
        src = SCRIPT.read_text(encoding="utf-8")
        start = src.index("channel_daemon_test_setup() {")
        end = src.index("\nchannel_build_acpmux() {", start)
        fn_src = src[start:end]

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "scripts/ci").mkdir(parents=True)
            (root / "cmux-tui").mkdir(parents=True)
            (root / "bin").mkdir(parents=True)
            out_dir = root / "out"
            out_dir.mkdir()
            (root / "cmux-tui/Cargo.toml").write_text("[profile.fast-test]\ninherits = \"dev\"\n", encoding="utf-8")

            cargo_env_log = root / "cargo-env.json"
            fake_cargo = root / "bin/cargo"
            fake_cargo.write_text(
                f"#!/usr/bin/env python3\nimport json, os, pathlib\n"
                f"pathlib.Path({str(cargo_env_log)!r}).write_text(json.dumps({{'CI_STEP_RESULTS': os.environ.get('CI_STEP_RESULTS')}}))\n"
                "print('test result: ok. 1 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out')\n",
                encoding="utf-8",
            )
            fake_cargo.chmod(0o755)

            cr_env_log = root / "cr-env.jsonl"
            fake_cr = root / "scripts/ci/crate_results.py"
            fake_cr.write_text(
                "import json, os, pathlib, sys\n"
                "# supports --status\n"
                "mode = sys.argv[1]\n"
                "state = pathlib.Path(sys.argv[2])\n"
                f"with open({str(cr_env_log)!r}, 'a', encoding='utf-8') as fh:\n"
                "    fh.write(json.dumps({'mode': mode, 'CI_STEP_RESULTS': os.environ.get('CI_STEP_RESULTS'), "
                "'CI_STEP_RESULTS_REPO': os.environ.get('CI_STEP_RESULTS_REPO'), "
                "'CI_STEP_RESULTS_RUN_URL': os.environ.get('CI_STEP_RESULTS_RUN_URL')}) + '\\n')\n"
                "if mode == 'plan':\n"
                "    state.write_text('{}')\n"
                "    print('-p cmux-config --lib')\n",
                encoding="utf-8",
            )

            env = {k: v for k, v in os.environ.items() if not k.startswith("CI_STEP_RESULTS")}
            env["PATH"] = f"{root / 'bin'}:{env.get('PATH', '')}"
            env["CARGO_TARGET_DIR"] = str(root / "target")
            env["CMUX_FLEET_WORKER_TRUSTED"] = "1"
            env["CMUX_CI_STEP_KEY"] = "step-abc"
            runner = (
                f'set -euo pipefail\ncd "{root / "cmux-tui"}"\n'
                f'root="{root}"\nchannel_out="{out_dir}"\n'
                "channel_daemon_members() { channel_members=(-p cmux-config --lib); }\n"
                + fn_src
                + "\nchannel_daemon_tests\n"
            )
            res = subprocess.run(["bash", "-c", runner], env=env, capture_output=True, text=True, check=False)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            records = [json.loads(ln) for ln in cr_env_log.read_text(encoding="utf-8").splitlines()]
            self.assertEqual([r["mode"] for r in records], ["plan", "post"])
            for rec in records:
                self.assertEqual(rec["CI_STEP_RESULTS"], "on")
                self.assertEqual(rec["CI_STEP_RESULTS_REPO"], "manaflow-ai/cmux")
                self.assertEqual(rec["CI_STEP_RESULTS_RUN_URL"], "channel:step-abc")
            # Must stay scoped to crate_results.py and not leak into cargo test.
            self.assertIsNone(json.loads(cargo_env_log.read_text(encoding="utf-8"))["CI_STEP_RESULTS"])

    def test_channel_prune_targets_runs_debug_and_musl_concurrently(self) -> None:
        src = SCRIPT.read_text(encoding="utf-8")
        s1 = src.index("channel_daemon_test_setup() {")
        e1 = src.index("\nchannel_daemon_tests() {", s1)
        s2 = src.index("channel_prune_deps_dir() {")
        e2 = src.index("\nchannel_candidate() {", s2)
        fn_src = src[s1:e1] + "\n" + src[s2:e2]

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "scripts/ci").mkdir(parents=True)
            (root / "cmux-tui").mkdir(parents=True)
            (root / "bin").mkdir(parents=True)
            target = root / ".build/cmux-tui-rust-target"
            musl = root / ".build/cmux-tui-channel-musl-target"
            (target / "fast-test/deps").mkdir(parents=True)
            (musl / "x86_64-unknown-linux-musl/release/deps").mkdir(parents=True)
            (musl / "release/deps").mkdir(parents=True)
            (root / "cmux-tui/Cargo.toml").write_text("[profile.fast-test]\ninherits = \"dev\"\n", encoding="utf-8")
            (root / "scripts/ci/acpmux-build-features.sh").write_text("#!/bin/sh\necho ''\n", encoding="utf-8")
            (root / "scripts/ci/acpmux-build-features.sh").chmod(0o755)

            # Use a rendezvous barrier: debug and musl cargo calls must overlap in time or deadlock/timeout.
            barrier_dir = root / "barrier"
            barrier_dir.mkdir()
            fake_cargo = root / "bin/cargo"
            fake_cargo.write_text(
                f"""#!/usr/bin/env python3
import os, pathlib, sys, time
if sys.argv[1:3] == ["zigbuild", "--version"]:
    sys.exit(1)
b = pathlib.Path({str(barrier_dir)!r})
kind = "debug" if sys.argv[1] == "test" else "musl"
(b / kind).write_text("here")
other = "musl" if kind == "debug" else "debug"
if os.environ["PRUNE_PARALLEL"] == "1":
    assert "CARGO_BUILD_JOBS" not in os.environ
    assert "--jobserver-auth=fifo:" in os.environ["CARGO_MAKEFLAGS"]
    deadline = time.monotonic() + 3.0
    while not (b / other).exists() and time.monotonic() < deadline:
        time.sleep(0.02)
    assert (b / other).exists(), "prune did not overlap"
else:
    assert os.environ["CARGO_BUILD_JOBS"] == os.environ["PRUNE_BUDGET"]
    if kind == "musl":
        assert (b / "debug-done").exists(), "serial prune overlapped"
    else:
        assert not (b / "musl").exists(), "serial prune overlapped"
(b / (kind + "-done")).touch()
""",
                encoding="utf-8",
            )
            fake_cargo.chmod(0o755)
            fake_git = root / "bin/git"
            fake_git.write_text("#!/bin/sh\necho 0123456789abcdef0123456789abcdef01234567\n", encoding="utf-8")
            fake_git.chmod(0o755)

            env = {k: v for k, v in os.environ.items() if k not in (
                "MAKEFLAGS", "MFLAGS", "CARGO_MAKEFLAGS", "CMUX_RUST_CHECK_KEEP_TARGET_DIR")}
            env["PATH"] = f"{root / 'bin'}:{env.get('PATH', '')}"
            env["CARGO_TARGET_DIR"] = str(target)
            runner = (
                f'set -euo pipefail\ncd "{root / "cmux-tui"}"\n'
                f'root="{root}"\nchannel_triple=x86_64-unknown-linux-musl\n'
                f'channel_musl_target="{musl}"\nchannel_build_rc=0\n'
                'channel_daemon_tests_ran=1\nchannel_daemon_members_ran=(-p acpmux --lib)\n'
                + fn_src
                + "\nchannel_prune_targets\n"
            )
            for budget, inherited, parallel in ((1, False, False), (2, False, True),
                                                  (8, False, True), (8, True, False)):
                with self.subTest(budget=budget, inherited=inherited):
                    for marker in barrier_dir.iterdir():
                        marker.unlink()
                    case_env = dict(env, CARGO_BUILD_JOBS=str(budget), PRUNE_BUDGET=str(budget),
                                    PRUNE_PARALLEL=str(int(parallel)))
                    if inherited:
                        case_env["MAKEFLAGS"] = "--jobserver-auth=3,4"
                    res = subprocess.run(["bash", "-c", runner], env=case_env, capture_output=True,
                                         text=True, timeout=10, check=False)
                    self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                    self.assertTrue((barrier_dir / "debug-done").exists(), res.stdout + res.stderr)
                    self.assertTrue((barrier_dir / "musl-done").exists(), res.stdout + res.stderr)
                    self.assertIn("channel prune (prefix-only)", res.stdout)
                    self.assertIn("channel prune (exact)", res.stdout)
                    self.assertLess(res.stdout.index("channel prune (prefix-only)"),
                                    res.stdout.index("channel prune (exact)"))

    def test_uses_init_submodule_script_when_present(self) -> None:
        src = SCRIPT.read_text(encoding="utf-8")
        self.assertIn('elif [[ -f "$root/scripts/ci/init-submodule.sh" && -f "$root/.gitmodules" ]]; then', src)
        self.assertIn('INIT_SUBMODULE_CACHE_URL="${INIT_SUBMODULE_CACHE_URL:-https://ci-cache-next.cmux.com}"', src)


    def test_channel_daemon_tests_avoids_polluted_tmp_git_and_caps_test_threads(self) -> None:
        src = SCRIPT.read_text(encoding="utf-8")
        start = src.index("channel_daemon_test_setup() {")
        end = src.index("\nchannel_build_acpmux() {", start)
        fn_src = src[start:end]

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "scripts/ci").mkdir(parents=True)
            (root / "cmux-tui").mkdir(parents=True)
            (root / "bin").mkdir(parents=True)
            out_dir = root / "out"
            out_dir.mkdir()
            polluted = root / "polluted-tmp"
            (polluted / ".git").mkdir(parents=True)
            clean_fallback = root / "clean-var-tmp"
            clean_fallback.mkdir()
            (root / "cmux-tui/Cargo.toml").write_text("[profile.fast-test]\nopt-level = 0\n", encoding="utf-8")
            cap = root / "cargo-env.json"
            fake_cargo = root / "bin/cargo"
            fake_cargo.write_text(
                f"""#!/usr/bin/env python3
import json, os
with open({str(cap)!r}, "w", encoding="utf-8") as fh:
    json.dump({{
        "TMPDIR": os.environ.get("TMPDIR", ""),
        "GIT_CEILING_DIRECTORIES": os.environ.get("GIT_CEILING_DIRECTORIES", ""),
        "RUST_TEST_THREADS": os.environ.get("RUST_TEST_THREADS", ""),
        "CARGO_BUILD_JOBS": os.environ.get("CARGO_BUILD_JOBS"),
        "CARGO_MAKEFLAGS": os.environ.get("CARGO_MAKEFLAGS", ""),
    }}, fh)
print("test result: ok. 3 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.01s")
""",
                encoding="utf-8",
            )
            fake_cargo.chmod(0o755)
            runner = (
                "set -euo pipefail\n"
                f"cd {str(root / 'cmux-tui')!r}\n"
                f"CARGO_TARGET_DIR={str(root / 'target')!r}\n"
                f"channel_out={str(out_dir)!r}\n"
                "channel_daemon_members() { channel_members=(-p acpmux --lib); }\n"
                + fn_src
                + "\nchannel_daemon_tests\n"
            )
            base_env = {k: v for k, v in os.environ.items() if k not in (
                "RUST_TEST_THREADS", "CMUX_CHANNEL_TEST_THREADS", "CARGO_BUILD_JOBS",
                "GIT_CEILING_DIRECTORIES", "CMUX_CHANNEL_TESTS_TMP_BASE", "CMUX_CHANNEL_TESTS_TMP_FALLBACK",
            )}
            base_env["PATH"] = f"{root / 'bin'}{os.pathsep}{base_env.get('PATH', '')}"

            # 1. Polluted /tmp with stray .git switches TMPDIR to fallback, sets GIT_CEILING_DIRECTORIES,
            #    and clamps CARGO_BUILD_JOBS=32 down to RUST_TEST_THREADS=8.
            env1 = {
                **base_env,
                "CMUX_CHANNEL_TESTS_TMP_BASE": str(polluted),
                "CMUX_CHANNEL_TESTS_TMP_FALLBACK": str(clean_fallback),
                "CARGO_BUILD_JOBS": "32",
            }
            res1 = subprocess.run(["bash", "-c", runner], env=env1, capture_output=True, text=True, check=False)
            self.assertEqual(res1.returncode, 0, res1.stdout + res1.stderr)
            self.assertIn("stray", res1.stderr)
            got1 = json.loads(cap.read_text(encoding="utf-8"))
            self.assertTrue(got1["TMPDIR"].startswith(str(clean_fallback) + "/channel-tests."), got1)
            self.assertIn("/tmp:/var/tmp", got1["GIT_CEILING_DIRECTORIES"])
            self.assertEqual(got1["RUST_TEST_THREADS"], "8")

            # 2. Explicit RUST_TEST_THREADS is preserved untouched; small CARGO_BUILD_JOBS=1 clamps to 2.
            env2 = {
                **base_env,
                "CMUX_CHANNEL_TESTS_TMP_BASE": str(clean_fallback),
                "RUST_TEST_THREADS": "12",
            }
            res2 = subprocess.run(["bash", "-c", runner], env=env2, capture_output=True, text=True, check=False)
            self.assertEqual(res2.returncode, 0, res2.stdout + res2.stderr)
            got2 = json.loads(cap.read_text(encoding="utf-8"))
            self.assertEqual(got2["RUST_TEST_THREADS"], "12")

            env3 = {
                **base_env,
                "CMUX_CHANNEL_TESTS_TMP_BASE": str(clean_fallback),
                "CARGO_BUILD_JOBS": "1",
            }
            res3 = subprocess.run(["bash", "-c", runner], env=env3, capture_output=True, text=True, check=False)
            self.assertEqual(res3.returncode, 0, res3.stdout + res3.stderr)
            got3 = json.loads(cap.read_text(encoding="utf-8"))
            self.assertEqual(got3["RUST_TEST_THREADS"], "2")

            # Under the shared jobserver, the shell budget remains available
            # for libtest even though Cargo must not inherit CARGO_BUILD_JOBS.
            wrapper_start = src.index("channel_jobserver_run() {")
            wrapper_end = src.index("\nchannel_jobserver_build() {", wrapper_start)
            wrapped_runner = (
                runner[: -len("\nchannel_daemon_tests\n")]
                + "\n" + src[wrapper_start:wrapper_end]
                + '\nchannel_jobserver_flag="--jobserver-auth=fifo:/unused -j"\n'
                + "exec 9>/dev/null\n"
                + "channel_jobserver_run channel_daemon_tests\n"
                + 'test "$(printenv CARGO_BUILD_JOBS)" = 2\n'
            )
            env4 = {**base_env, "CMUX_CHANNEL_TESTS_TMP_BASE": str(clean_fallback),
                    "CARGO_BUILD_JOBS": "2"}
            res4 = subprocess.run(["bash", "-c", wrapped_runner], env=env4,
                                  capture_output=True, text=True, check=False)
            self.assertEqual(res4.returncode, 0, res4.stdout + res4.stderr)
            got4 = json.loads(cap.read_text(encoding="utf-8"))
            self.assertEqual(got4["RUST_TEST_THREADS"], "2")
            self.assertIsNone(got4["CARGO_BUILD_JOBS"])
            self.assertIn("--jobserver-auth=fifo:", got4["CARGO_MAKEFLAGS"])

    def test_channel_daemon_tests_prismd_l1_ac_hit_and_record_fail_closed(self) -> None:
        src = SCRIPT.read_text(encoding="utf-8")
        start = src.index("channel_daemon_test_setup() {")
        end = src.index("\nchannel_build_acpmux() {", start)
        fn_src = src[start:end]
        p_start = src.index("channel_prune_deps_dir() {")
        p_end = src.index("\nchannel_candidate() {", p_start)
        prune_src = src[p_start:p_end]

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "scripts/ci").mkdir(parents=True)
            (root / "cmux-tui").mkdir(parents=True)
            (root / "bin").mkdir(parents=True)
            out_dir = root / "out"
            out_dir.mkdir()
            target_dir = root / "target"
            (target_dir / "fast-test/deps").mkdir(parents=True)
            (root / "cmux-tui/Cargo.toml").write_text('[profile.fast-test]\ninherits = "dev"\n', encoding="utf-8")
            (root / "scripts/ci/acpmux-test-shards.py").write_text('print("rest")\n', encoding="utf-8")

            calls_log = root / "calls.jsonl"
            fake_cargo = root / "bin/cargo"
            fake_cargo.write_text(
                f"#!/usr/bin/env python3\nimport json, os, sys\n"
                f"with open({str(calls_log)!r}, 'a', encoding='utf-8') as fh:\n"
                f"    fh.write(json.dumps({{'tool': 'cargo', 'argv': sys.argv[1:]}}) + '\\n')\n"
                "if os.environ.get('FAKE_CARGO_FAIL') == '1':\n"
                "    sys.exit(1)\n"
                "print('test result: ok. 3 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out')\n",
                encoding="utf-8",
            )
            fake_cargo.chmod(0o755)

            (root / "scripts/ci/crate_results.py").write_text(
                f"import json, os, sys\n"
                f"with open({str(calls_log)!r}, 'a', encoding='utf-8') as fh:\n"
                f"    fh.write(json.dumps({{'tool': 'crate_results', 'argv': sys.argv[1:]}}) + '\\n')\n"
                "if sys.argv[1] == 'plan': print('REUSED_ALL' if os.environ.get('FAKE_REUSED_ALL') == '1' else '-p acpmux --lib')\n",
                encoding="utf-8",
            )

            (root / "scripts/ci/cargo_test_verdict.py").write_text(
                f"import json, os, pathlib, sys\n"
                f"cmd = sys.argv[1]\n"
                f"with open({str(calls_log)!r}, 'a', encoding='utf-8') as fh:\n"
                f"    fh.write(json.dumps({{'tool': 'prism', 'cmd': cmd, 'argv': sys.argv[1:], "
                f"'shard': os.environ.get('ACPMUX_TEST_SHARD'), "
                f"'dev_debug': os.environ.get('CARGO_PROFILE_DEV_DEBUG'), "
                f"'fast_debug': os.environ.get('CARGO_PROFILE_FAST_TEST_DEBUG')}}) + '\\n')\n"
                "if cmd == 'prism-check':\n"
                "    idx = sys.argv.index('--state')\n"
                "    pathlib.Path(sys.argv[idx + 1]).write_text('{\"key\":\"k\"}\\n', encoding='utf-8')\n"
                "    sys.exit(0 if os.environ.get('FAKE_PRISM_HIT') == '1' else 1)\n"
                "sys.exit(0)\n",
                encoding="utf-8",
            )

            runner = (
                f'set -euo pipefail\ncd "{root / "cmux-tui"}"\n'
                f'root="{root}"\nchannel_out="{out_dir}"\nchannel_triple=x86_64-unknown-linux-musl\n'
                f'channel_musl_target="{root / "musl"}"\nchannel_build_rc=1\n'
                "channel_daemon_members() { channel_members=(-p acpmux --lib); }\n"
                + fn_src + "\n" + prune_src
                + "\nchannel_daemon_tests\nchannel_prune_targets\n"
                + 'printf "ran=%s reused=%s\\n" "$channel_daemon_tests_ran" "$channel_daemon_tests_reused"\n'
            )
            base_env = {
                **os.environ,
                "PATH": f"{root / 'bin'}:{os.environ.get('PATH', '')}",
                "CARGO_TARGET_DIR": str(target_dir),
                "CMUX_CHANNEL_TESTS_TMP_BASE": td,
                "TMPDIR": td,
                "CI_STEP_RESULTS": "on",
                "FAKE_REUSED_ALL": "0",
                "FAKE_CARGO_FAIL": "0",
            }

            # 1. prismd L1 AC hit skips crate_results, cargo test, and debug prune.
            res1 = subprocess.run(["bash", "-c", runner], env={**base_env, "FAKE_PRISM_HIT": "1"},
                                  capture_output=True, text=True, check=False)
            self.assertEqual(res1.returncode, 0, res1.stdout + res1.stderr)
            self.assertIn("ran=0 reused=1", res1.stdout)
            self.assertIn("prismd L1 AC", (out_dir / "daemon-tests.txt").read_text(encoding="utf-8"))
            events1 = [json.loads(ln) for ln in calls_log.read_text(encoding="utf-8").splitlines()]
            self.assertEqual([e["tool"] for e in events1], ["prism"])
            self.assertEqual(events1[0]["cmd"], "prism-check")
            self.assertEqual(events1[0]["shard"], "rest")
            self.assertEqual(events1[0]["dev_debug"], "0")
            self.assertEqual(events1[0]["fast_debug"], "0")

            # 2. Miss + green cargo test records via prism-record.
            calls_log.unlink()
            res2 = subprocess.run(["bash", "-c", runner], env={**base_env, "FAKE_PRISM_HIT": "0"},
                                  capture_output=True, text=True, check=False)
            self.assertEqual(res2.returncode, 0, res2.stdout + res2.stderr)
            self.assertIn("ran=1 reused=0", res2.stdout)
            events2 = [json.loads(ln) for ln in calls_log.read_text(encoding="utf-8").splitlines()]
            prism_cmds2 = [e["cmd"] for e in events2 if e["tool"] == "prism"]
            self.assertEqual(prism_cmds2, ["prism-check", "prism-record"])

            # 3. Miss + red cargo test fails closed and NEVER calls prism-record.
            calls_log.unlink()
            res3 = subprocess.run(
                ["bash", "-c", runner],
                env={**base_env, "FAKE_PRISM_HIT": "0", "FAKE_CARGO_FAIL": "1"},
                capture_output=True, text=True, check=False,
            )
            self.assertNotEqual(res3.returncode, 0)
            events3 = [json.loads(ln) for ln in calls_log.read_text(encoding="utf-8").splitlines()]
            prism_cmds3 = [e["cmd"] for e in events3 if e["tool"] == "prism"]
            self.assertEqual(prism_cmds3, ["prism-check"])

            # 4. A complete per-crate reuse hit records without invoking Cargo.
            calls_log.unlink()
            res4 = subprocess.run(
                ["bash", "-c", runner],
                env={**base_env, "FAKE_PRISM_HIT": "0", "FAKE_REUSED_ALL": "1"},
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(res4.returncode, 0, res4.stdout + res4.stderr)
            self.assertIn("ran=0 reused=1", res4.stdout)
            events4 = [json.loads(ln) for ln in calls_log.read_text(encoding="utf-8").splitlines()]
            self.assertEqual([e["tool"] for e in events4], ["prism", "crate_results", "prism"])
            self.assertEqual(events4[-1]["cmd"], "prism-record")
            self.assertFalse(list(root.glob("channel-daemon-prism-state.*")))

            # 5. All log-write failures fail the conditional scheduler invocation,
            # including a Prism hit and a per-crate REUSED_ALL hit. Never record.
            (out_dir / "daemon-tests.txt").unlink()
            (out_dir / "daemon-tests.txt").mkdir()
            conditional_runner = runner.replace(
                "\nchannel_daemon_tests\nchannel_prune_targets\n",
                '\nif channel_daemon_tests; then rc=0; else rc=$?; fi\n'
                'printf "rc=%s reused=%s\\n" "$rc" "$channel_daemon_tests_reused"\n'
                'exit "$rc"\n',
            )
            self.assertNotEqual(conditional_runner, runner)
            for hit, all_reused in (("1", "0"), ("0", "1"), ("0", "0")):
                with self.subTest(prism_hit=hit, all_reused=all_reused):
                    calls_log.unlink()
                    result = subprocess.run(
                        ["bash", "-c", conditional_runner],
                        env={**base_env, "FAKE_PRISM_HIT": hit, "FAKE_REUSED_ALL": all_reused},
                        capture_output=True, text=True, check=False,
                    )
                    self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                    self.assertIn("rc=1 reused=0", result.stdout)
                    events = [json.loads(ln) for ln in calls_log.read_text(encoding="utf-8").splitlines()]
                    self.assertNotIn("prism-record", [e.get("cmd") for e in events])
                    self.assertFalse(any(e["tool"] == "crate_results" and e["argv"][0] == "post" for e in events))
                    self.assertFalse(list(root.glob("channel-daemon-prism-state.*")))


def _run_pool_case(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    result = unittest.TestResult()
    cls(method_name).run(result)
    return (
        cls_name,
        method_name,
        result.testsRun,
        [(str(t), tb) for t, tb in result.failures],
        [(str(t), tb) for t, tb in result.errors],
        [(str(t), r) for t, r in result.skipped],
    )


def _maybe_run_parallel():
    import multiprocessing as mp  # noqa: PLC0415
    import os as _os  # noqa: PLC0415
    import sys as _sys  # noqa: PLC0415
    import time as _time  # noqa: PLC0415
    if (
        len(_sys.argv) > 1
        or _os.environ.get("TEST_CMUX_TUI_RUST_CHECK_CHANNEL_SERIAL") == "1"
        or _sys.platform == "win32"
    ):
        return
    loader = unittest.defaultTestLoader
    items = []
    for name, obj in sorted(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if (
                obj.setUpClass.__func__ is not unittest.TestCase.setUpClass.__func__
                or obj.tearDownClass.__func__ is not unittest.TestCase.tearDownClass.__func__
            ):
                return
            for m in loader.getTestCaseNames(obj):
                items.append((name, m))
    workers = min(8, _os.cpu_count() or 1, len(items))
    if workers <= 1:
        return
    t0 = _time.monotonic()
    ctx = mp.get_context("fork")
    with ctx.Pool(processes=workers) as pool:
        rows = list(pool.imap_unordered(_run_pool_case, items, chunksize=1))
    dt = _time.monotonic() - t0
    total = sum(r[2] for r in rows)
    fails = [f for r in rows for f in r[3]]
    errs = [e for r in rows for e in r[4]]
    skips = [s for r in rows for s in r[5]]
    for label, tb in errs:
        _sys.stderr.write("=" * 70 + f"\nERROR: {label}\n" + "-" * 70 + f"\n{tb}")
    for label, tb in fails:
        _sys.stderr.write("=" * 70 + f"\nFAIL: {label}\n" + "-" * 70 + f"\n{tb}")
    _sys.stderr.write("-" * 70 + f"\nRan {total} tests in {dt:.3f}s\n\n")
    if fails or errs:
        parts = []
        if fails:
            parts.append(f"failures={len(fails)}")
        if errs:
            parts.append(f"errors={len(errs)}")
        if skips:
            parts.append(f"skipped={len(skips)}")
        joined = ", ".join(parts)
        _sys.stderr.write(f"FAILED ({joined})\n")
        _sys.exit(1)
    suffix = f" (skipped={len(skips)})" if skips else ""
    _sys.stderr.write(f"OK{suffix}\n")
    _sys.exit(0)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
