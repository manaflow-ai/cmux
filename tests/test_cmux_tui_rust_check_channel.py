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

            # Case 3: CI_STEP_RESULTS=off/0/false bypasses crate_results.py and runs all members.
            for off_val in ("off", "0", "false"):
                if cargo_calls.exists():
                    cargo_calls.unlink()
                if post_log.exists():
                    post_log.unlink()
                env3 = dict(base_env, FAKE_PLAN="REUSED_ALL", CI_STEP_RESULTS=off_val, CMUX_FLEET_WORKER_TRUSTED="1")
                res3 = subprocess.run(["bash", "-c", runner], env=env3, capture_output=True, text=True, check=False)
                self.assertEqual(res3.returncode, 0, res3.stdout + res3.stderr)
                self.assertIn("ran=1 reused=0", res3.stdout)
                calls3 = cargo_calls.read_text(encoding="utf-8").splitlines()
                self.assertIn("-p acpmux -p cmux-config --lib", calls3[0])
                self.assertFalse(post_log.exists())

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
            target = root / "target"
            musl = root / "musl"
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
import pathlib, sys, time
if sys.argv[1:3] == ["zigbuild", "--version"]:
    sys.exit(1)
b = pathlib.Path({str(barrier_dir)!r})
kind = "debug" if sys.argv[1] == "test" else "musl"
(b / kind).write_text("here")
other = "musl" if kind == "debug" else "debug"
deadline = time.monotonic() + 3.0
while not (b / other).exists() and time.monotonic() < deadline:
    time.sleep(0.02)
if not (b / other).exists():
    sys.stderr.write(f"prune did not overlap: {{kind}} never saw {{other}}\\n")
    sys.exit(42)
""",
                encoding="utf-8",
            )
            fake_cargo.chmod(0o755)
            fake_git = root / "bin/git"
            fake_git.write_text("#!/bin/sh\necho 0123456789abcdef0123456789abcdef01234567\n", encoding="utf-8")
            fake_git.chmod(0o755)

            env = os.environ.copy()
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
            res = subprocess.run(["bash", "-c", runner], env=env, capture_output=True, text=True, timeout=10, check=False)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertTrue((barrier_dir / "debug").exists() and (barrier_dir / "musl").exists())
            self.assertIn("channel prune (prefix-only)", res.stdout)
            self.assertIn("channel prune (exact)", res.stdout)
            self.assertLess(res.stdout.index("channel prune (prefix-only)"), res.stdout.index("channel prune (exact)"))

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
                f"import json, sys\n"
                f"with open({str(calls_log)!r}, 'a', encoding='utf-8') as fh:\n"
                f"    fh.write(json.dumps({{'tool': 'crate_results', 'argv': sys.argv[1:]}}) + '\\n')\n"
                "if sys.argv[1] == 'plan': print('-p acpmux --lib')\n",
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
