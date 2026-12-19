"""scripts/fuzz (fuzzctl.py, regression_pr.py) and scripts/measure/worst-case-bench.py on a throwaway repo.

Leo, 2026-12-15: "there's more wrt optimizing and good code and verification". A fake `cargo` stands in for
cargo-fuzz: its `fuzz run` writes a crash artifact, so the crash -> minimized regression file path runs here
without nightly Rust.
"""
from __future__ import annotations

import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FUZZCTL = ROOT / "scripts/fuzz/fuzzctl.py"
REGRESSION_PR = ROOT / "scripts/fuzz/regression_pr.py"
WORST_CASE = ROOT / "scripts/measure/worst-case-bench.py"

FAKE_CARGO = r"""#!/usr/bin/env python3
import sys, pathlib
args = sys.argv[1:]
if args[:2] != ["+nightly", "fuzz"]:
    sys.exit(3)
cmd = args[2]
if cmd == "build":
    sys.exit(0)
if cmd == "run":
    prefix = next(a.split("=", 1)[1] for a in args if a.startswith("-artifact_prefix="))
    pathlib.Path(prefix, "crash-0123abcd").write_bytes(b"FUZ!raw-input")
    sys.exit(77)
if cmd == "tmin":
    out = next(a.split("=", 1)[1] for a in args if a.startswith("-exact_artifact_path="))
    pathlib.Path(out).write_bytes(b"FUZ!")
    sys.exit(0)
sys.exit(4)
"""


def run(cmd: list[str], cwd: Path, env: dict | None = None) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, cwd=cwd, env=env, capture_output=True, text=True)


class FuzzToolingTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        self.repo = self.tmp / "repo"
        self.write("cmux-tui/crates/fast/Cargo.toml", '[package]\nname = "fast-pkg"\n')
        self.write("cmux-tui/crates/fast/src/lib.rs", "pub fn f() {}\n")
        self.write("cmux-tui/crates/fast/fuzz/Cargo.toml",
                   '[package]\nname = "fast-fuzz"\n\n[workspace]\n\n[dependencies]\nfast-pkg = { path = ".." }\n\n'
                   '[[bin]]\nname = "decode"\npath = "fuzz_targets/decode.rs"\n')
        self.write("cmux-tui/crates/fast/fuzz/fuzz_targets/decode.rs", "// target\n")
        self.write("cmux-tui/crates/vt/Cargo.toml",
                   '[package]\nname = "vt"\n\n[dependencies]\nsys = { path = "../vt-sys", package = "ghostty-vt-sys" }\n')
        self.write("cmux-tui/crates/vt-sys/Cargo.toml", '[package]\nname = "ghostty-vt-sys"\n')
        self.write("cmux-tui/crates/vt/fuzz/Cargo.toml",
                   '[package]\nname = "vt-fuzz"\n\n[workspace]\n\n[dependencies]\nvt = { path = ".." }\n')
        self.write("cmux-tui/crates/vt/fuzz/fuzz_targets/render.rs", "// target\n")
        self.write("cmux-tui/crates/plain/Cargo.toml", '[package]\nname = "plain"\n')
        self.write("scripts/ci/pr_router.json", json.dumps({"callees": {"fuzz-pr.yml": {
            "affects": ["cmux-tui/crates/fast/**", "cmux-tui/crates/*/fuzz/**"]}}}))
        for script in (FUZZCTL, REGRESSION_PR, WORST_CASE):
            dest = self.repo / script.relative_to(ROOT)
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(script, dest)
        run(["git", "init", "-q", "-b", "main"], self.repo)
        run(["git", "-c", "user.name=t", "-c", "user.email=t@example.com", "add", "-A"], self.repo)
        run(["git", "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "base"], self.repo)

    def tearDown(self) -> None:
        shutil.rmtree(self.tmp, ignore_errors=True)

    def write(self, rel: str, text: str) -> None:
        path = self.repo / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def commit(self, message: str = "change") -> None:
        run(["git", "add", "-A"], self.repo)
        run(["git", "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", message], self.repo)

    def fuzzctl(self, *args: str, env: dict | None = None) -> subprocess.CompletedProcess:
        return run([sys.executable, "-I", "scripts/fuzz/fuzzctl.py", *args], self.repo, env)

    def test_list_finds_every_target_and_which_need_ghostty(self) -> None:
        result = self.fuzzctl("list", "--json")
        self.assertEqual(result.returncode, 0, result.stderr)
        plan = json.loads(result.stdout)
        got = {(t["crate"], t["target"], t["needs_ghostty"]) for t in plan["targets"]}
        self.assertEqual(got, {("fast", "decode", False), ("vt", "render", True)})
        self.assertTrue(plan["needs_ghostty"])

    def test_a_change_selects_only_the_crates_it_touches(self) -> None:
        self.write("cmux-tui/crates/fast/src/lib.rs", "pub fn f() { /* faster */ }\n")
        self.commit()
        plan = json.loads(self.fuzzctl("list", "--changed-from", "HEAD^1", "--json").stdout)
        self.assertEqual(plan["crates"], ["fast"])
        self.assertFalse(plan["needs_ghostty"])
        self.write("cmux-tui/crates/plain/src/lib.rs", "pub fn p() {}\n")
        self.commit()
        plan = json.loads(self.fuzzctl("list", "--changed-from", "HEAD^1", "--json").stdout)
        self.assertEqual(plan["targets"], [])

    def test_a_change_to_the_fuzz_tooling_selects_every_target(self) -> None:
        self.write("scripts/fuzz/sanitizers.toml", "[miri]\n")
        self.commit()
        plan = json.loads(self.fuzzctl("list", "--changed-from", "HEAD^1", "--json").stdout)
        self.assertEqual(plan["crates"], ["fast", "vt"])

    def test_check_router_names_a_fuzz_crate_the_router_does_not_start(self) -> None:
        result = self.fuzzctl("check-router")
        self.assertEqual(result.returncode, 1)
        self.assertIn("cmux-tui/crates/vt has fuzz targets", result.stdout)
        self.assertNotIn("crates/fast has", result.stdout)

    def test_a_crash_is_minimized_and_promoted_to_the_regressions_dir(self) -> None:
        bin_dir = self.tmp / "bin"
        bin_dir.mkdir()
        (bin_dir / "cargo").write_text(FAKE_CARGO)
        (bin_dir / "cargo").chmod(0o755)
        env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}")
        env.pop("GITHUB_STEP_SUMMARY", None)
        out = self.tmp / "out"
        result = self.fuzzctl("run", "--seconds", "1", "--promote", "--out", str(out), env=env)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        report = json.loads((out / "findings.json").read_text())
        self.assertEqual(len(report["findings"]), 2)
        sha = hashlib.sha1(b"FUZ!").hexdigest()
        for crate, target in (("fast", "decode"), ("vt", "render")):
            promoted = self.repo / f"cmux-tui/crates/{crate}/tests/fuzz_regressions/{target}/{sha}"
            self.assertEqual(promoted.read_bytes(), b"FUZ!")
        # The nightly's regression PR job groups the downloaded artifact by target.
        dl = self.tmp / "dl" / "fuzz-findings-asan"
        dl.mkdir(parents=True)
        shutil.copy(out / "findings.json", dl / "findings.json")
        shutil.copytree(out / "findings", dl / "findings")
        plan = run([sys.executable, "-I", "scripts/fuzz/regression_pr.py", "plan", str(dl.parent)], self.repo)
        self.assertEqual(plan.stdout.strip(), "count=2", plan.stderr)

    def test_no_target_is_a_pass_with_an_empty_report(self) -> None:
        shutil.rmtree(self.repo / "cmux-tui/crates/fast/fuzz")
        shutil.rmtree(self.repo / "cmux-tui/crates/vt/fuzz")
        out = self.tmp / "out"
        result = self.fuzzctl("run", "--seconds", "1", "--out", str(out))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(json.loads((out / "findings.json").read_text())["findings"], [])


class WorstCaseBenchTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        self.repo = self.tmp / "repo"
        (self.repo / "scripts/measure").mkdir(parents=True)
        shutil.copy(WORST_CASE, self.repo / "scripts/measure/worst-case-bench.py")
        (self.repo / "src").mkdir()
        (self.repo / "src/ms.txt").write_text("3.5\n")
        self.table("`src/**`")
        run(["git", "init", "-q", "-b", "main"], self.repo)
        self.commit()

    def tearDown(self) -> None:
        shutil.rmtree(self.tmp, ignore_errors=True)

    def table(self, paths: str) -> None:
        (self.repo / "scripts/measure/worst-case-inputs.md").write_text(
            "| Fast path | PR | Paths | Input | Base ms | Head ms | Bench command |\n"
            "|---|---|---|---|---|---|---|\n"
            f"| rewrite | #1 | {paths} | full rewrite | 3.5 | 3.5 | `test -f src/ms.txt && echo worst-case-ms=$(cat src/ms.txt)` |\n"
            "| later | #2 | `src/**` | huge | - | - | pending |\n")

    def commit(self) -> None:
        run(["git", "add", "-A"], self.repo)
        run(["git", "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "c"], self.repo)

    def bench(self, *args: str) -> subprocess.CompletedProcess:
        return run([sys.executable, "-I", "scripts/measure/worst-case-bench.py", "--base-ref", "HEAD^1",
                    "--repeats", "1", *args], self.repo)

    def test_head_over_twice_base_is_red(self) -> None:
        (self.repo / "src/ms.txt").write_text("205\n")
        self.commit()
        result = self.bench()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("RED", result.stdout)
        self.assertIn("pending", result.stdout)

    def test_head_within_twice_base_passes(self) -> None:
        (self.repo / "src/ms.txt").write_text("5\n")
        self.commit()
        result = self.bench()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("| ok |", result.stdout)

    def test_a_change_outside_a_rows_paths_runs_nothing(self) -> None:
        (self.repo / "other.txt").write_text("x\n")
        self.commit()
        paths = self.tmp / "paths.txt"
        paths.write_text("other.txt\n")
        result = self.bench("--paths-file", str(paths))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("No row", result.stdout)

    def test_a_bench_missing_at_the_base_is_a_notice(self) -> None:
        (self.repo / "src/ms.txt").unlink()
        self.commit()
        (self.repo / "src/ms.txt").write_text("1\n")
        self.commit()
        # HEAD^1 has no src/ms.txt: the base run fails, which only notes it.
        result = self.bench()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("no base", result.stdout)


if __name__ == "__main__":
    unittest.main()
