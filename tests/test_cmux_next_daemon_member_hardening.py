#!/usr/bin/env python3
"""Unit tests for /tmp/.git isolation, GIT_CEILING_DIRECTORIES, and RUST_TEST_THREADS capping
in cmux-next-daemon-tests.sh and cmux-next-member-tests.sh (Wave 33)."""
from __future__ import annotations

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

CI = Path(__file__).resolve().parents[1] / "scripts" / "ci"
DAEMON_SCRIPT = CI / "cmux-next-daemon-tests.sh"
MEMBER_SCRIPT = CI / "cmux-next-member-tests.sh"


class DaemonAndMemberHardeningTests(unittest.TestCase):
    def _make_fake_repo(self, root: Path, cap: Path) -> tuple[Path, Path]:
        (root / "scripts" / "ci").mkdir(parents=True)
        (root / "cmux-tui" / "crates" / "acpmux").mkdir(parents=True)
        (root / "bin").mkdir(parents=True)
        (root / "cmux-tui" / "rust-toolchain.toml").write_text('channel = "1.95.0"\n', encoding="utf-8")
        (root / "cmux-tui" / "Cargo.toml").write_text("[profile.fast-test]\nopt-level = 0\n", encoding="utf-8")
        (root / "cmux-tui" / "crates" / "acpmux" / "Cargo.toml").write_text('[package]\nname = "acpmux"\n', encoding="utf-8")

        # Copy target scripts into the synthetic repo.
        for name in ("cmux-next-daemon-tests.sh", "cmux-next-member-tests.sh"):
            dst = root / "scripts" / "ci" / name
            dst.write_text((CI / name).read_text(encoding="utf-8"), encoding="utf-8")
            dst.chmod(0o755)

        # Lightweight helper stubs.
        pkg_stub = root / "scripts" / "ci" / "cmux-next-daemon-test-packages.sh"
        pkg_stub.write_text("#!/usr/bin/env bash\necho '-p acpmux --test it'\n", encoding="utf-8")
        pkg_stub.chmod(0o755)

        mem_stub = root / "scripts" / "ci" / "cargo-mem-jobs.sh"
        mem_stub.write_text("#!/usr/bin/env bash\necho 16\n", encoding="utf-8")
        mem_stub.chmod(0o755)

        shard_stub = root / "scripts" / "ci" / "acpmux-test-shards.py"
        shard_stub.write_text('print("rest")\n', encoding="utf-8")

        tgt_stub = root / "scripts" / "ci" / "cmux-tui-test-target.sh"
        tgt_stub.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
        tgt_stub.chmod(0o755)

        fake_rustup = root / "bin" / "rustup"
        fake_rustup.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
        fake_rustup.chmod(0o755)

        fake_cargo = root / "bin" / "cargo"
        fake_cargo.write_text(
            f"""#!/usr/bin/env python3
import json, os, sys
with open({str(cap)!r}, "w", encoding="utf-8") as fh:
    json.dump({{
        "argv": sys.argv[1:],
        "TMPDIR": os.environ.get("TMPDIR", ""),
        "GIT_CEILING_DIRECTORIES": os.environ.get("GIT_CEILING_DIRECTORIES", ""),
        "RUST_TEST_THREADS": os.environ.get("RUST_TEST_THREADS", ""),
    }}, fh)
print("test result: ok. 4 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.01s")
""",
            encoding="utf-8",
        )
        fake_cargo.chmod(0o755)

        subprocess.run(["git", "-C", str(root), "init", "-q"], check=True)
        return root, root / "bin"

    def test_daemon_tests_isolates_polluted_tmp_git_and_caps_threads(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            cap = root / "daemon-cap.json"
            repo, bin_dir = self._make_fake_repo(root / "repo", cap)
            polluted = root / "polluted-tmp"
            (polluted / ".git").mkdir(parents=True)
            fallback = root / "clean-var-tmp"
            fallback.mkdir()

            base_env = {k: v for k, v in os.environ.items() if k not in (
                "RUST_TEST_THREADS", "CMUX_DAEMON_TEST_THREADS", "CARGO_BUILD_JOBS",
                "GIT_CEILING_DIRECTORIES", "PRISM_DAEMON_SOCKET", "TMPDIR",
            )}
            base_env["PATH"] = f"{bin_dir}{os.pathsep}{base_env.get('PATH', '')}"
            base_env["PRISM_DAEMON_SOCKET"] = ""
            base_env["CMUX_NEXT_TESTS_MIN_FREE_GIB"] = "0"
            base_env["CMUX_DAEMON_TESTS_TMP_BASE"] = str(polluted)
            base_env["CMUX_DAEMON_TESTS_TMP_FALLBACK"] = str(fallback)
            base_env["TMPDIR"] = str(polluted)

            res = subprocess.run(
                ["bash", str(repo / "scripts" / "ci" / "cmux-next-daemon-tests.sh")],
                cwd=str(repo),
                env=base_env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn("stray", res.stderr)
            got = json.loads(cap.read_text(encoding="utf-8"))
            self.assertEqual(got["TMPDIR"], str(fallback))
            self.assertIn("/tmp:/var/tmp", got["GIT_CEILING_DIRECTORIES"])
            self.assertEqual(got["RUST_TEST_THREADS"], "8")

            # Explicit RUST_TEST_THREADS wins.
            res2 = subprocess.run(
                ["bash", str(repo / "scripts" / "ci" / "cmux-next-daemon-tests.sh")],
                cwd=str(repo),
                env={**base_env, "RUST_TEST_THREADS": "11"},
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(res2.returncode, 0, res2.stdout + res2.stderr)
            self.assertEqual(json.loads(cap.read_text(encoding="utf-8"))["RUST_TEST_THREADS"], "11")

    def test_member_tests_isolates_polluted_tmp_git_and_caps_threads(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            cap = root / "member-cap.json"
            repo, bin_dir = self._make_fake_repo(root / "repo", cap)
            polluted = root / "polluted-tmp"
            (polluted / ".git").mkdir(parents=True)
            fallback = root / "clean-var-tmp"
            fallback.mkdir()

            base_env = {k: v for k, v in os.environ.items() if k not in (
                "RUST_TEST_THREADS", "CMUX_MEMBER_TEST_THREADS", "CARGO_BUILD_JOBS",
                "GIT_CEILING_DIRECTORIES", "PRISM_DAEMON_SOCKET", "TMPDIR",
            )}
            base_env["PATH"] = f"{bin_dir}{os.pathsep}{base_env.get('PATH', '')}"
            base_env["PRISM_DAEMON_SOCKET"] = ""
            base_env["CARGO_GROUPS_NO_GIANT_LOCK"] = "1"
            base_env["CMUX_MEMBER_TESTS_TMP_BASE"] = str(polluted)
            base_env["CMUX_MEMBER_TESTS_TMP_FALLBACK"] = str(fallback)

            res = subprocess.run(
                ["bash", str(repo / "scripts" / "ci" / "cmux-next-member-tests.sh"), "crates/acpmux"],
                cwd=str(repo),
                env=base_env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn("stray", res.stderr)
            got = json.loads(cap.read_text(encoding="utf-8"))
            self.assertEqual(got["TMPDIR"], str(fallback))
            self.assertIn("/tmp:/var/tmp", got["GIT_CEILING_DIRECTORIES"])
            self.assertEqual(got["RUST_TEST_THREADS"], "8")

            # Clean tmp_base preserves TMPDIR=tmp_base for target fingerprint alignment.
            res2 = subprocess.run(
                ["bash", str(repo / "scripts" / "ci" / "cmux-next-member-tests.sh"), "crates/acpmux"],
                cwd=str(repo),
                env={**base_env, "CMUX_MEMBER_TESTS_TMP_BASE": str(fallback), "RUST_TEST_THREADS": "5"},
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(res2.returncode, 0, res2.stdout + res2.stderr)
            got2 = json.loads(cap.read_text(encoding="utf-8"))
            self.assertEqual(got2["TMPDIR"], str(fallback))
            self.assertEqual(got2["RUST_TEST_THREADS"], "5")

    def test_acpmux_test_shards_indexed_matches_inline_path_inner_and_mod(self) -> None:
        import importlib.util

        spec = importlib.util.spec_from_file_location(
            "acpmux_test_shards", CI / "acpmux-test-shards.py"
        )
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        with tempfile.TemporaryDirectory() as td:
            src = Path(td) / "src"
            (src / "hub").mkdir(parents=True)
            (src / "cli").mkdir(parents=True)
            (src / "misc").mkdir(parents=True)
            # Inline gate
            (src / "misc" / "inline.rs").write_text(
                "#[cfg(all(test, acpmux_tests_server))]\nmod tests {\n  fn cmux_next_inline() {}\n}\n",
                encoding="utf-8",
            )
            # #[path = "..."] gate
            (src / "lib.rs").write_text(
                '#[cfg(all(test, acpmux_tests_hub))]\n#[path = "misc/path_target.rs"]\nmod pt;\n',
                encoding="utf-8",
            )
            (src / "misc" / "path_target.rs").write_text("fn cmux_next_via_path() {}\n", encoding="utf-8")
            # Inner #![cfg(...)]
            (src / "misc" / "inner.rs").write_text(
                "#![cfg(acpmux_tests_cli)]\nfn cmux_next_inner() {}\n", encoding="utf-8"
            )
            # Place fallback under hub/
            (src / "hub" / "plain.rs").write_text("fn cmux_next_place() {}\n", encoding="utf-8")

            texts = mod.read_tree(src)
            idx = mod._build_path_index(texts)
            self.assertEqual(mod.shards_for(src, "cmux_next_inline", texts, _path_index=idx), {"server"})
            self.assertEqual(mod.shards_for(src, "cmux_next_via_path", texts, _path_index=idx), {"hub"})
            self.assertEqual(mod.shards_for(src, "cmux_next_inner", texts, _path_index=idx), {"cli"})
            self.assertEqual(mod.shards_for(src, "cmux_next_place", texts, _path_index=idx), {"hub"})
            self.assertEqual(mod.shards_for(src, "cmux_next_", texts, _path_index=idx), {"server", "hub", "cli"})
            self.assertEqual(mod.shards_for(src, "no_such_test", texts, _path_index=idx), set())

    def test_daemon_test_packages_path_index_resolves_nested_and_suffix_paths(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td) / "repo"
            pkg = repo / "cmux-tui" / "crates" / "demo"
            (pkg / "tests" / "helpers").mkdir(parents=True)
            (pkg / "tests" / "sub").mkdir(parents=True)
            (pkg / "Cargo.toml").write_text('[package]\nname = "demo"\n', encoding="utf-8")
            # Integration test entry referencing nested files via exact and prefixed #[path = "..."]
            (pkg / "tests" / "harness.rs").write_text(
                '#[path = "helpers/case_a.rs"]\nmod a;\n#[path = "../tests/sub/case_b.rs"]\nmod b;\n',
                encoding="utf-8",
            )
            (pkg / "tests" / "helpers" / "case_a.rs").write_text(
                "#[test]\nfn cmux_next_case_a() {}\n", encoding="utf-8"
            )
            (pkg / "tests" / "sub" / "case_b.rs").write_text(
                "#[test]\nfn cmux_next_case_b() {}\n", encoding="utf-8"
            )
            subprocess.run(["git", "-C", str(repo), "init", "-q"], check=True)
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True)
            res = subprocess.run(
                ["bash", str(CI / "cmux-next-daemon-test-packages.sh"), "crates/demo"],
                cwd=str(repo),
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertEqual(res.stdout.strip(), "-p demo --test harness")

    def test_member_tests_dedups_gate_scan_and_skips_installed_rustup(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            cap = root / "member-cap.json"
            repo, bin_dir = self._make_fake_repo(root / "repo", cap)
            pkg_log = root / "pkg-calls.log"
            rustup_log = root / "rustup-calls.log"

            # Record every invocation of cmux-next-daemon-test-packages.sh.
            pkg_stub = repo / "scripts" / "ci" / "cmux-next-daemon-test-packages.sh"
            pkg_stub.write_text(
                f"#!/usr/bin/env bash\necho \"arg:$*\" >> {str(pkg_log)!r}\n"
                "if [[ -n \"${1:-}\" ]]; then echo '-p acpmux --test it'; else echo '-p acpmux -p cmux-tui --test it'; fi\n",
                encoding="utf-8",
            )
            pkg_stub.chmod(0o755)

            # Fake installed toolchain binaries so `rustup which` succeeds.
            fake_tool = bin_dir / "fake-tool"
            fake_tool.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            fake_tool.chmod(0o755)
            fake_rustup = bin_dir / "rustup"
            fake_rustup.write_text(
                f"#!/usr/bin/env bash\necho \"$*\" >> {str(rustup_log)!r}\n"
                f"if [[ \"$1\" == which ]]; then echo {str(fake_tool)!r}; exit 0; fi\n"
                "exit 0\n",
                encoding="utf-8",
            )
            fake_rustup.chmod(0o755)

            base_env = {k: v for k, v in os.environ.items() if k not in (
                "RUST_TEST_THREADS", "CMUX_MEMBER_TEST_THREADS", "CARGO_BUILD_JOBS",
                "GIT_CEILING_DIRECTORIES", "PRISM_DAEMON_SOCKET",
            )}
            base_env["PATH"] = f"{bin_dir}{os.pathsep}{base_env.get('PATH', '')}"
            base_env["PRISM_DAEMON_SOCKET"] = ""
            base_env["CARGO_GROUPS_NO_GIANT_LOCK"] = "1"

            res = subprocess.run(
                [
                    "bash",
                    str(repo / "scripts" / "ci" / "cmux-next-member-tests.sh"),
                    "crates/acpmux",
                    "it",
                    "idle::cmux_next_",
                ],
                cwd=str(repo),
                env=base_env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            # Only ONE member scan + ONE whole-workspace gate scan (previously 2 workspace scans).
            calls = pkg_log.read_text(encoding="utf-8").splitlines()
            self.assertEqual(calls, ["arg:crates/acpmux", "arg:"])
            # Rustup install skipped when all 3 toolchain binaries already exist.
            rcalls = rustup_log.read_text(encoding="utf-8").splitlines()
            self.assertFalse(any(line.startswith("toolchain install") for line in rcalls), rcalls)
            got = json.loads(cap.read_text(encoding="utf-8"))
            self.assertEqual(
                got["argv"],
                ["test", "-p", "acpmux", "-p", "cmux-tui", "--test", "it", "--locked", "idle::cmux_next_"],
            )


if __name__ == "__main__":
    unittest.main()
