#!/usr/bin/env python3
"""The push gate's calls that send a child bytes on stdin give it files, never pipes, for stdin, stdout and stderr.

On a developer machine under heavy load a new pipe can hold only 512 bytes. Then
`subprocess.run(argv, input=DATA, capture_output=True, timeout=N)` blocks for good inside its write of DATA while the
child blocks in its write of output that nobody reads yet, and the timeout never fires: the gate printed
"scripts/ci/generated_files_guard.py timed out instead of judging the added files" after 22 minutes, and the push
hook's own time limit then lets a push go on with no verdict. That pipe size cannot be set from a test, and on a
healthy machine subprocess.run's selector loop never deadlocks, so this test checks the property that prevents the
hang at each call: a stand-in for the child, first on PATH, refuses (exit 97) when any of its fds 0, 1 or 2 is a
pipe, and otherwise answers as the real tool would. The fast tier's worker gets the pushed refs on stdin; its
stand-in (the supervisor's sys.executable) reports whether that stdin is a pipe.

  python3 tests/test_gate_child_io_not_piped.py
"""
from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import os
import signal
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
GUARD = ROOT / "scripts/ci/generated_files_guard.py"
GATE = ROOT / "scripts/cmux-next/prepush-gate.py"
FAST_TIER = ROOT / "scripts/cmux-next/prepush_fast_tier.py"
sys.path.insert(0, str(ROOT / "tests"))
import git_fixture_env  # noqa: E402
from real_git import real_git  # noqa: E402

# One stand-in for git, rustfmt, ruby and actionlint. git refuses pipes only for `cat-file --batch` (the call under
# test; the gate's other git reads capture through pipes with no input, which cannot deadlock) and runs the real git.
STANDIN = """
import os, stat, sys
name = os.path.basename(sys.argv[0])
piped = [fd for fd in (0, 1, 2) if stat.S_ISFIFO(os.fstat(fd).st_mode)]
if piped and (name != "git" or "--batch" in sys.argv):
    sys.stderr.write(name + ": fds " + str(piped) + " are pipes\\n")
    sys.exit(97)
if name == "git":
    os.execv(REAL_GIT, [REAL_GIT] + sys.argv[1:])
data = sys.stdin.buffer.read()
if name == "rustfmt":
    sys.stdout.buffer.write(data)  # already formatted
elif name == "ruby":
    print("3:1: a problem")
    sys.exit(1)
elif name == "actionlint":
    print(sys.argv[-2] + ":3:1: a problem [syntax-check]")
    sys.exit(1)
"""
# A stand-in for the fast tier's worker (the supervisor starts it as `sys.executable -I prepush_fast_tier.py --worker`):
# it says whether its stdin is a pipe and what refs it read, in the JSON the supervisor folds into its receipt.
WORKER_STANDIN = """
import json, os, stat, sys
fifo = stat.S_ISFIFO(os.fstat(0).st_mode)
print(json.dumps({"checks": [{"name": "stdin", "status": "failed" if fifo else "passed", "detail": ""}],
                  "stdin_fifo": fifo, "stdin_refs": sys.stdin.read()}))
"""
# Larger than one 512-byte pipe on both sides: 40 lines of 100 bytes.
BIG = "".join(f"{i:04d} " + "x" * 94 + "\n" for i in range(40))


def load(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


class GateChildIoNotPipedTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.guard = load("generated_files_guard_io", GUARD)
        cls.gate = load("prepush_gate_io", GATE)

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        work = Path(self.tmp.name)
        bin_dir = work / "bin"
        bin_dir.mkdir()
        body = f"#!{sys.executable} -I\nREAL_GIT = {real_git()!r}\n{STANDIN}"
        for name in ("git", "rustfmt", "ruby", "actionlint"):
            (bin_dir / name).write_text(body)
            (bin_dir / name).chmod(0o755)
        self.bin_dir = bin_dir
        self.repo = work / "repo"
        git_fixture_env.init_repo(self.repo)
        (self.repo / "big.txt").write_text(BIG)
        env = git_fixture_env.fixture_env()
        for args in (["add", "big.txt"], ["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "c"]):
            subprocess.run([real_git(), "-C", str(self.repo), *args], env=env, check=True, capture_output=True,
                           stdin=subprocess.DEVNULL, timeout=60)
        patched = mock.patch.dict(os.environ, {**env, "PATH": f"{bin_dir}{os.pathsep}{os.environ.get('PATH', '')}"})
        patched.start()
        self.addCleanup(patched.stop)

    def tearDown(self):
        self.tmp.cleanup()

    def test_guard_blob_heads(self):
        heads = self.guard.blob_heads(self.repo, "HEAD", ["big.txt"])
        self.assertEqual(heads["big.txt"], BIG.encode()[:self.guard.HEADER_BYTES])

    def test_gate_blob_lines(self):
        self.assertEqual(self.gate._blob_lines(self.repo, "HEAD", ["big.txt", "gone.txt"]),
                         {"big.txt": 40, "gone.txt": None})

    def test_gate_rustfmt(self):
        tree = Path(self.tmp.name) / "tree"
        crate = tree / "cmux-tui/demo"
        (crate / "src").mkdir(parents=True)
        (crate / "Cargo.toml").write_text('[package]\nname = "demo"\nedition = "2021"\n')
        (crate / "src/lib.rs").write_text("// " + BIG)
        config = tree / "rustfmt.toml"
        config.write_text("")
        # The stand-in echoes its input: a clean file, so no finding and no "gave no verdict".
        self.assertEqual(self.gate.rustfmt(tree, config, tree, ["cmux-tui/demo/src/lib.rs"]), "")

    def test_gate_yaml_problem_through_ruby(self):
        with mock.patch.dict(sys.modules, {"yaml": None}):  # no PyYAML: the gate asks Ruby
            self.assertEqual(self.gate.yaml_problem(BIG), (True, "3:1: a problem"))

    def test_gate_actionlint_syntax(self):
        found = self.gate.actionlint_syntax(str(self.bin_dir / "actionlint"), ".github/workflows/x.yml", BIG)
        self.assertEqual(found, {"3:1: a problem [syntax-check]"})

    def test_fast_tier_worker_refs(self):
        tier = load("prepush_fast_tier_io", FAST_TIER)
        worker = self.bin_dir / "worker-python"
        worker.write_text(f"#!{sys.executable} -I\n{WORKER_STANDIN}")
        worker.chmod(0o755)
        sha = "1" * 40
        refs = "".join(f"refs/heads/topic-{i}-{'x' * 60} {sha} refs/heads/topic-{i}-{'x' * 60} {'0' * 40}\n"
                       for i in range(5))
        self.assertGreater(len(refs.encode()), 512)
        os.environ.pop("CMUX_FAST_TIER_DISABLED", None)  # restored with the rest of os.environ (setUp)
        handlers = {s: signal.getsignal(s) for s in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP)}
        printed = io.StringIO()
        try:
            with mock.patch.object(sys, "executable", str(worker)), mock.patch.object(sys, "stdin", io.StringIO(refs)), \
                    contextlib.redirect_stdout(printed):
                tier.main(["--repo", str(self.repo), "--remote", "origin"])
        finally:
            for signum, handler in handlers.items():
                signal.signal(signum, handler)
        receipt = json.loads(printed.getvalue().strip().splitlines()[-1])
        self.assertIs(receipt.get("stdin_fifo"), False, receipt)
        self.assertEqual(receipt.get("stdin_refs"), refs)


if __name__ == "__main__":
    unittest.main()
