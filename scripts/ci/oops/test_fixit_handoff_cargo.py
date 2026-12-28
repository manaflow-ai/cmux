#!/usr/bin/env python3
"""fixit_handoff.py check=cargo: a Rust compile red on feat-cmux-next gets a fixer.

Leo, 2026-11-29: "this is lint level stuff you would've seen block scompiles and thereforeshouldnt merge". #67401 left
`error[E0365]: ChatName is private` on feat-cmux-next for 3 h 2 min with no fixer (webviews and web were the only
checks). Here: what counts as a cargo red (a compiler error, not a build script or a missing zig), the machine patch
tried on the tip before any revert, land committing that patch, and an E0365 private re-export history in a real
cargo crate (skipped without cargo on PATH).

Run: python3 -I scripts/ci/oops/test_fixit_handoff_cargo.py"""
from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from argparse import Namespace
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import fixit_handoff as fh  # noqa: E402
import multiprocessing
import threading
import time

ENV = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "t",
       "GIT_COMMITTER_EMAIL": "t@example.com"}
# A red as rustc prints one (RED_MARK needs the error and its `-->` line).
FAKE_CHECK = "! grep -rq BROKEN . || { printf 'error[E0365]: private\\n  --> lib.rs:1:1\\n' >&2; exit 101; }"
# A patcher that does what a machine fix does: an edit on the tip, nothing else.
FAKE_PATCHER = ("fake-fix", "grep -rl BROKEN . | xargs -r sed -i s/BROKEN/fixed/")


def git(cwd: Path, *argv: str) -> str:
    return subprocess.run(["git", *argv], cwd=cwd, check=True, capture_output=True, text=True, env=ENV).stdout.strip()


class History:
    def __init__(self, root: Path, files: dict[str, str]):
        self.repo = root / "repo"
        self.repo.mkdir()
        git(self.repo, "init", "-q", "-b", "feat-cmux-next")
        self.shas: list[str] = []
        self.commit(files, "start")

    def commit(self, files: dict[str, str], subject: str) -> str:
        for path, text in files.items():
            file = self.repo / path
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_text(text)
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-q", "-m", subject)
        self.shas.append(git(self.repo, "rev-parse", "HEAD"))
        return self.shas[-1]


class RedMarkTest(unittest.TestCase):
    """A cargo check that exits nonzero is a red only when rustc reported an error at a source line."""

    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.h = History(Path(self.tmp.name), {"cmux-tui/out.txt": "x\n"})

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def probe(self, output: str) -> fh.Prober:
        text = Path(self.tmp.name) / "out.txt"
        text.write_text(output)
        return fh.Prober(self.h.repo, "cmux-tui", f"cat {text} >&2; exit 101", "", fh.RED_MARK["cargo"])

    def test_e0365_is_red(self) -> None:
        with self.probe("error[E0365]: `ChatName` is private, and cannot be re-exported\n"
                        "  --> crates/cmux-tui-lib/src/lib.rs:3:9\n") as prober:
            self.assertFalse(prober.green(self.h.shas[0]))

    def test_build_script_failure_is_a_probe_error(self) -> None:
        # The first probe at 7b8aad9577 on a VM with no zig: ghostty-vt-sys's build script, not the code.
        with self.probe("error: ghostty-vt-sys@0.1.0: ghostty-next pins Zig 0.17.0 and no zig of that series was "
                        "found.\nerror: build script logged errors\n") as prober:
            with self.assertRaises(fh.ProbeError):
                prober.green(self.h.shas[0])

    def test_failed_custom_build_is_a_probe_error(self) -> None:
        with self.probe("error: failed to run custom build command for `ghostty-vt-sys v0.1.0`\n") as prober:
            with self.assertRaises(fh.ProbeError):
                prober.green(self.h.shas[0])

    def test_the_cargo_check_and_its_setup_stay_apart(self) -> None:
        check_dir, setup, command = fh.CHECKS["cargo"]
        self.assertEqual(check_dir, "cmux-tui")
        self.assertEqual(command, "cargo check --locked -p cmux-tui-lib --lib --tests")
        self.assertIn("init-submodule.sh ghostty-next", setup)
        self.assertIn("cargo fetch --locked", setup)
        self.assertEqual([name for name, _ in fh.PATCHERS["cargo"]], ["fixit-compile", "clippy-fix"])


class PatchFirstTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.h = History(self.root, {"cmux-tui/a.rs": "ok\n"})
        self.h.commit({"cmux-tui/g.rs": "fine\n"}, "green (#10)")
        self.culprit = self.h.commit({"cmux-tui/chat.rs": "BROKEN\n"}, "Chat name re-export (#67401)")
        self.tip = self.h.commit({"cmux-tui/b.rs": "fine\n"}, "later (#67410)")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def find(self, patchers) -> dict:
        return fh.find(self.h.repo, self.tip, self.tip, "cargo", FAKE_CHECK, 8, setup="",
                       patchers=patchers, patch_out=self.root / "fix.patch")

    def test_a_patch_that_clears_the_tip_is_kept_and_the_culprit_named(self) -> None:
        result = self.find((("no-op", "true"), FAKE_PATCHER))
        self.assertEqual(result["patcher"], "fake-fix")
        self.assertEqual(result["clear"], "true")
        self.assertIn("+fixed", (self.root / "fix.patch").read_text())
        self.assertEqual(result["culprit"], self.culprit)
        self.assertEqual(result["pr"], "67401")

    def test_no_patch_falls_back_to_the_revert(self) -> None:
        result = self.find((("no-op", "true"),))
        self.assertEqual(result["patch"], "")
        self.assertEqual(result["culprit"], self.culprit)
        self.assertEqual(result["clear"], "true")
        self.assertIn("revert", result["reason"])

    def test_a_patch_that_leaves_it_red_is_not_kept(self) -> None:
        result = self.find((("half", "echo more >> cmux-tui/b.rs"),))
        self.assertEqual(result["patch"], "")
        self.assertEqual(result["culprit"], self.culprit)

    def test_land_commits_the_patch_on_the_tip(self) -> None:
        result = self.find((FAKE_PATCHER,))
        remote = self.root / "remote.git"
        git(self.root, "clone", "-q", "--bare", str(self.h.repo), str(remote))
        calls: list[tuple[str, str]] = []

        def api(path, *, method="GET", fields=None, **_):
            calls.append((method, path))
            if "/commits/" in path:
                return {"author": {"login": "someone"}}
            return [] if method == "GET" else {"html_url": "https://github.com/o/r/pull/9"}

        args = Namespace(repo="o/r", repo_dir=str(self.h.repo), branch="feat-cmux-next", check="cargo",
                         culprit=result["culprit"], tip=self.tip, good=result["good"], clear="true", verified="true",
                         reason=result["reason"], origin="", push_url=str(remote), github_output=None, summary=None,
                         patch=result["patch"], patcher=result["patcher"])
        old = os.environ.pop("FIXIT_HANDOFF", None)
        try:
            out = fh.land(args, api=api, start=lambda *a: None, push_branch=lambda *a: None)
        finally:
            if old is not None:
                os.environ["FIXIT_HANDOFF"] = old
        self.assertEqual(out["action"], "pushed", out)
        head = git(remote, "rev-parse", "feat-cmux-next")
        self.assertEqual(git(remote, "rev-parse", f"{head}^"), self.tip)
        self.assertEqual(git(remote, "show", f"{head}:cmux-tui/chat.rs"), "fixed")
        message = git(remote, "log", "-1", "--format=%B", head)
        self.assertIn("#67401", message)
        self.assertIn("fake-fix", message)
        self.assertNotIn("Revert", message)


LIB_GREEN = "mod inner {\n    pub struct ChatName;\n}\npub use inner::ChatName;\n"
# #67401's shape: a re-export of an item the module keeps private. rustc: error[E0365] (E0364 for a fn); no fix
# rustc marks MachineApplicable, so the hand-off reverts.
LIB_RED = "mod inner {\n    struct ChatName;\n}\npub use inner::ChatName;\n"


@unittest.skipUnless(shutil.which("cargo"), "cargo is not on PATH")
class PrivateReexportTest(unittest.TestCase):
    """The ChatName red end to end, in a real crate named cmux-tui-lib under cmux-tui/."""

    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        files = {"cmux-tui/Cargo.toml": '[workspace]\nmembers = ["lib"]\nresolver = "2"\n',
                 "cmux-tui/lib/Cargo.toml": '[package]\nname = "cmux-tui-lib"\nversion = "0.1.0"\nedition = "2021"\n',
                 "cmux-tui/lib/src/lib.rs": LIB_GREEN, "cmux-tui/.gitignore": "target/\n",
                 "webviews/a.ts": "ok\n"}
        self.h = History(self.root, files)
        subprocess.run(["cargo", "generate-lockfile", "--offline"], cwd=self.h.repo / "cmux-tui", check=True,
                       capture_output=True, env=ENV)
        self.h.commit({}, "lockfile (#10)")
        self.culprit = self.h.commit({"cmux-tui/lib/src/lib.rs": LIB_RED}, "chat: ChatName (#67401)")
        self.tip = self.h.commit({"webviews/b.ts": "fine\n"}, "later (#67410)")
        self.env = {**os.environ, "CARGO_TARGET_DIR": str(self.root / "target")}

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_before_the_web_checks_see_nothing(self) -> None:
        # Before this change the hand-off had only webviews and web: the base stayed red with no fixer.
        result = fh.find(self.h.repo, self.tip, self.tip, "webviews", "! grep -rq BROKEN .", 8, setup="")
        self.assertEqual(result["culprit"], "")
        self.assertIn("green at the tip", result["reason"])

    def test_after_the_cargo_check_names_the_culprit_and_reverts(self) -> None:
        old = os.environ.get("CARGO_TARGET_DIR")
        os.environ["CARGO_TARGET_DIR"] = self.env["CARGO_TARGET_DIR"]
        try:
            result = fh.find(self.h.repo, self.tip, self.tip, "cargo", "cargo check --offline -p cmux-tui-lib --lib",
                             8, setup="", patchers=fh.PATCHERS["cargo"][:1], patch_out=self.root / "fix.patch")
        finally:
            if old is None:
                os.environ.pop("CARGO_TARGET_DIR", None)
            else:
                os.environ["CARGO_TARGET_DIR"] = old
        self.assertEqual(result["patch"], "", result)  # E0365 has no MachineApplicable fix
        self.assertEqual(result["culprit"], self.culprit, result)
        self.assertEqual(result["pr"], "67401")
        self.assertEqual(result["clear"], "true", result)



def _available_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        pass
    return max(1, cpus)


def _run_one_parallel_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TestResult()
    suite.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main():
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    work = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))
    work.sort()
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_parallel_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite test methods
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite test methods

    elapsed = time.monotonic() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get('TEST_FIXIT_HANDOFF_CARGO_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
