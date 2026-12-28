#!/usr/bin/env python3
"""Tests for `scripts/ci/cmux-tui-rust-check.sh channel` jobserver, target guard, and pruning."""
from __future__ import annotations

import json
import os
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
        self.assertIn('channel_jobserver_flag="--jobserver-auth=fifo:$channel_jobserver_fifo"', channel_section)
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

    def test_fifo_jobserver_populates_exact_token_count(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            fifo = Path(td) / "js.fifo"
            os.mkfifo(fifo)
            bash_code = """
set -euo pipefail
fifo="$1"
exec 9<>"$fifo"
python3 -c 'import os, sys; os.write(9, b"+" * int(sys.argv[1]))' 7
got="$(python3 -c 'import os, sys; fd = os.open(sys.argv[1], os.O_RDONLY | os.O_NONBLOCK); data = os.read(fd, 64); os.close(fd); print(len(data))' "$fifo")"
exec 9>&-
printf '%s' "$got"
"""
            out = subprocess.run(
                ["bash", "-c", bash_code, "x", str(fifo)],
                capture_output=True, text=True, check=True,
            ).stdout
            self.assertEqual(out, "7")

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
            target_dir = root / "target"
            (target_dir / "fast-test/deps").mkdir(parents=True)
            (root / "cmux-tui/Cargo.toml").write_text("[profile.fast-test]\ninherits = \"dev\"\n", encoding="utf-8")

            cargo_calls = root / "cargo-calls.txt"
            fake_cargo = root / "bin/cargo"
            fake_cargo.write_text(
                f"#!/usr/bin/env bash\necho \"$*\" >> {cargo_calls}\n"
                "echo 'test result: ok. 2 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out'\n",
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

            base_env = os.environ.copy()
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
                + "\nchannel_daemon_tests\nchannel_prune_targets\n"
                + 'printf "ran=%s reused=%s\\n" "$channel_daemon_tests_ran" "$channel_daemon_tests_reused"\n'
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


if __name__ == "__main__":
    unittest.main()
