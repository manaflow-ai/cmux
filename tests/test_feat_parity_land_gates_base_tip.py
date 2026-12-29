# test-category: guard why=A land-gates red at the recorded base is judged at the base's moved tip, once
"""A land-gates red merged into the recorded base is judged again at the base branch's tip when it moved on.

cmux#78774 at 31106a1c (2026-12-09 23:12Z): the controller's land gates merged it into its recorded base 355fb131,
where tests/test_ci_workflows_registered.py still listed workflows #76734 deleted; #78666 fixed that list on
feat-cmux-next at 22:25Z, so the PR read red for a base red the land would never merge into. After: the red is
re-read at the tip; only a red there is the PR's.
"""
from __future__ import annotations

import multiprocessing.util
import os
import shutil
import subprocess
import tempfile
import unittest
import unittest.mock
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "ci" / "feat-parity-check.sh"
STEPS = """import sys
TABLE = "t"
def load(table): return table
def controller_land_gates(table, changed): return ["registered"]
if __name__ == "__main__":
    from pathlib import Path
    print("ci_steps argv:", " ".join(sys.argv[1:]))
    gone = [n for n in Path("listed.txt").read_text().split() if not Path(n).exists()]
    print("registered: gone from the tree:", gone)
    sys.exit(1 if gone else 0)
"""


def git(cwd, *args):
    env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
    return subprocess.run(["git", "-C", str(cwd), "-c", "core.hooksPath=/dev/null", "-c", "user.name=t", "-c", "user.email=t@t", *args],
                          check=True, capture_output=True, text=True, env=env).stdout.strip()


_TEMPLATE_DIR: Path | None = None
_TEMPLATE_RECORDED: str = ""
_GIT_ENV_ON = False
_GIT_ENV = unittest.mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})


def _ensure_template() -> tuple[Path, str]:
    global _TEMPLATE_DIR, _TEMPLATE_RECORDED
    if _TEMPLATE_DIR is not None and _TEMPLATE_DIR.is_dir():
        return _TEMPLATE_DIR, _TEMPLATE_RECORDED
    root = Path(tempfile.mkdtemp(prefix="land-gates-tip-tpl-"))
    owner_pid = os.getpid()
    multiprocessing.util.Finalize(
        None, lambda p=root, pid=owner_pid: os.getpid() == pid and shutil.rmtree(p, ignore_errors=True), exitpriority=0
    )
    origin = root / "origin.git"
    git(root, "init", "-q", "--bare", "-b", "feat-cmux-next", str(origin))
    work = root / "work"
    git(root, "clone", "-q", str(origin), str(work))
    (work / "scripts" / "ci").mkdir(parents=True)
    (work / "scripts" / "ci" / "ci_steps.py").write_text(STEPS)
    (work / "a.yml").write_text("a\n")
    (work / "listed.txt").write_text("a.yml gone.yml\n")  # the recorded base's own red: gone.yml is listed
    git(work, "add", "-A")
    git(work, "commit", "-qm", "base with a stale list")
    recorded = git(work, "rev-parse", "HEAD")
    git(work, "push", "-q", "origin", "HEAD:feat-cmux-next")
    git(origin, "repack", "-adq")
    git(work, "repack", "-adq")
    _TEMPLATE_DIR = root
    _TEMPLATE_RECORDED = recorded
    return root, recorded


def setUpModule():
    global _GIT_ENV_ON
    if _GIT_ENV_ON:
        return
    _GIT_ENV_ON = True
    _GIT_ENV.start()
    _ensure_template()


def tearDownModule():
    global _GIT_ENV_ON
    if not _GIT_ENV_ON:
        return
    _GIT_ENV_ON = False
    _GIT_ENV.stop()


class LandGatesReadAtTheTip(unittest.TestCase):
    def setUp(self):
        env_p = unittest.mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
        env_p.start()
        self.addCleanup(env_p.stop)
        tpl, recorded = _ensure_template()
        self.dir = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.dir, True)
        self.origin = self.dir / "origin.git"
        self.work = self.dir / "work"
        shutil.copytree(tpl / "origin.git", self.origin)
        shutil.copytree(tpl / "work", self.work)
        cfg = self.work / ".git" / "config"
        cfg.write_text(cfg.read_text(encoding="utf-8").replace(str(tpl / "origin.git"), str(self.origin)), encoding="utf-8")
        self.recorded = recorded

    def fix_on_base(self):
        git(self.work, "checkout", "-q", "-b", "fix", self.recorded)
        (self.work / "listed.txt").write_text("a.yml\n")
        git(self.work, "commit", "-qam", "the list fixed on the base (#78666)")
        git(self.work, "push", "-q", "origin", "HEAD:feat-cmux-next")

    def head(self, *, breaks=False):
        git(self.work, "checkout", "-q", "-B", "pr", self.recorded)
        (self.work / "b.txt").write_text("b\n")
        if breaks:
            (self.work / "listed.txt").write_text("a.yml gone.yml\nmine.yml\n")
        git(self.work, "add", "-A")
        git(self.work, "commit", "-qm", "the pull request")

    def gates(self):
        env = dict(os.environ, CMUX_CI_STEP_KEY="test")
        return subprocess.run(["bash", str(SCRIPT), "land-gates", self.recorded], cwd=self.work, env=env,
                              capture_output=True, text=True, timeout=120)

    def test_a_base_red_the_tip_fixed_is_not_the_prs(self):
        self.fix_on_base()
        self.head()
        got = self.gates()
        self.assertEqual(got.returncode, 0, got.stdout + got.stderr)
        self.assertIn("judged once, at the tip", got.stdout)
        self.assertEqual(got.stdout.count("registered: gone from the tree"), 1, got.stdout)  # one pass, not two
        self.assertIn("feat-parity-check: green", got.stdout)

    def test_a_red_at_the_tip_too_is_the_prs(self):
        self.fix_on_base()
        self.head(breaks=True)
        got = self.gates()
        self.assertEqual(got.returncode, 1, got.stdout + got.stderr)
        self.assertEqual(got.stdout.count("registered: gone from the tree"), 1, got.stdout)
        self.assertIn("feat-parity-check: RED", got.stdout)

    def test_no_newer_tip_keeps_the_red(self):
        self.head()
        got = self.gates()
        self.assertEqual(got.returncode, 1, got.stdout + got.stderr)
        self.assertNotIn("judged once, at the tip", got.stdout)
        self.assertIn("--fail-fast", got.stdout)

    def _make_git_spy(self, log_file: Path) -> str:
        import shlex, shutil
        real_git = shutil.which("git", path="/opt/homebrew/bin:/usr/bin:/bin") or shutil.which("git")
        assert real_git is not None
        spy_dir = self.dir / f"spy-{log_file.stem}"
        spy_dir.mkdir(exist_ok=True)
        spy = spy_dir / "git"
        spy.write_text(
            "#!/usr/bin/env bash\n"
            "printf '%s\\n' \"$*\" >> " + shlex.quote(str(log_file)) + "\n"
            f"exec {shlex.quote(real_git)} \"$@\"\n",
            encoding="utf-8",
        )
        spy.chmod(0o755)
        return str(spy_dir) + os.pathsep + "/opt/homebrew/bin:/usr/bin:/bin"

    def _fetch_lines(self, log_file: Path) -> list[str]:
        if not log_file.is_file():
            return []
        return [l for l in log_file.read_text(encoding="utf-8").splitlines() if " fetch " in f" {l} "]

    def test_a_remote_that_does_not_answer_is_said_and_judged_at_the_recorded_base(self):
        self.head()
        git(self.work, "remote", "set-url", "origin", str(self.dir / "gone.git"))
        env = dict(os.environ, CMUX_CI_STEP_KEY="test")
        got = subprocess.run(["bash", str(SCRIPT), "land-gates", self.recorded], cwd=self.work, env=env,
                             capture_output=True, text=True, timeout=120)
        self.assertIn(f"did not answer for feat-cmux-next; judged at the recorded base {self.recorded[:12]}", got.stderr)
        self.assertEqual(got.returncode, 1, got.stdout + got.stderr)

    def test_unchanged_tip_skips_fetch(self):
        self.head()
        log_file = self.dir / "unchanged.log"
        env = dict(os.environ, CMUX_CI_STEP_KEY="test", PATH=self._make_git_spy(log_file))
        got = subprocess.run(["bash", str(SCRIPT), "land-gates", self.recorded], cwd=self.work, env=env,
                             capture_output=True, text=True, timeout=120)
        self.assertEqual(got.returncode, 1, got.stdout + got.stderr)
        self.assertEqual(self._fetch_lines(log_file), [], f"unexpected fetch when tip unchanged: {self._fetch_lines(log_file)}")

    def test_alternates_checkout_fetches_incrementally_without_depth_1000(self):
        # Mirror has recorded + pr head (like /cache/git/manaflow-ai/cmux.git on owned workers).
        self.head()
        pr_head = git(self.work, "rev-parse", "HEAD")
        git(self.work, "push", "-q", "origin", "HEAD:refs/heads/pr-head")
        mirror = self.dir / "mirror.git"
        git(self.dir, "clone", "-q", "--bare", str(self.origin), str(mirror))
        # Now advance origin/feat-cmux-next AFTER the mirror snapshot (fix_on_base).
        self.fix_on_base()
        # Create an alternates-backed detached checkout with no origin remote, matching ci_step.go.
        alt_work = self.dir / "alt-work"
        git(self.dir, "init", "-q", str(alt_work))
        (alt_work / ".git" / "objects" / "info" / "alternates").write_text(str(mirror / "objects") + "\n", encoding="utf-8")
        git(alt_work, "checkout", "-q", "--detach", pr_head)
        log_file = self.dir / "alt-fetch.log"
        env = dict(os.environ, CMUX_CI_STEP_KEY="test", CMUX_CI_STEP_GIT_BASE=str(self.origin),
                   PATH=self._make_git_spy(log_file))
        # Point origin URL at self.origin via remote so feat-parity-check uses it directly.
        git(alt_work, "remote", "add", "origin", str(self.origin))
        got = subprocess.run(["bash", str(SCRIPT), "land-gates", self.recorded], cwd=alt_work, env=env,
                             capture_output=True, text=True, timeout=120)
        self.assertEqual(got.returncode, 0, got.stdout + got.stderr)
        self.assertIn("judged once, at the tip", got.stdout)
        fetches = self._fetch_lines(log_file)
        self.assertTrue(fetches, "expected an incremental fetch for the new tip")
        for line in fetches:
            self.assertNotIn("--depth=", line, f"non-shallow alternates checkout must not pass --depth=: {line}")
            self.assertIn(f"--negotiation-tip={self.recorded}", line, f"expected --negotiation-tip: {line}")
        self.assertEqual(git(alt_work, "rev-parse", "--is-shallow-repository"), "false")

    def test_alternates_checkout_with_tip_in_mirror_skips_fetch(self):
        # Both pr_head and moved feat-cmux-next tip are already in the mirror alternates -> 0 fetches.
        self.head()
        pr_head = git(self.work, "rev-parse", "HEAD")
        git(self.work, "push", "-q", "origin", "HEAD:refs/heads/pr-head")
        self.fix_on_base()
        mirror = self.dir / "mirror-fresh.git"
        git(self.dir, "clone", "-q", "--bare", str(self.origin), str(mirror))
        alt_work = self.dir / "alt-fresh"
        git(self.dir, "init", "-q", str(alt_work))
        (alt_work / ".git" / "objects" / "info" / "alternates").write_text(str(mirror / "objects") + "\n", encoding="utf-8")
        git(alt_work, "checkout", "-q", "--detach", pr_head)
        git(alt_work, "remote", "add", "origin", str(self.origin))
        log_file = self.dir / "alt-fresh.log"
        env = dict(os.environ, CMUX_CI_STEP_KEY="test", PATH=self._make_git_spy(log_file))
        got = subprocess.run(["bash", str(SCRIPT), "land-gates", self.recorded], cwd=alt_work, env=env,
                             capture_output=True, text=True, timeout=120)
        self.assertEqual(got.returncode, 0, got.stdout + got.stderr)
        self.assertIn("judged once, at the tip", got.stdout)
        self.assertEqual(self._fetch_lines(log_file), [], f"expected 0 fetches when tip is in alternates: {self._fetch_lines(log_file)}")

    def test_shallow_checkout_uses_progressive_depth_not_1000(self):
        # Build >55 commits of history via git fast-import so --depth=50 in required_base keeps the repo shallow
        # (matching Blacksmith shallow depth-1 clones of manaflow-ai/cmux).
        def _fi_blob(text: str) -> bytes:
            raw = text.encode("utf-8")
            return f"data {len(raw)}\n".encode("ascii") + raw + b"\n"

        marks_file = self.dir / "deep.marks"
        stream: list[bytes] = []
        ts = 1700000000
        for i in range(55):
            ts += 1
            mark = i + 1
            parent_line = f"from {self.recorded}\n" if i == 0 else f"from :{mark - 1}\n"
            stream.append(
                f"commit refs/heads/feat-cmux-next\nmark :{mark}\n"
                f"author t <t@t> {ts} +0000\ncommitter t <t@t> {ts} +0000\n".encode("ascii")
                + _fi_blob(f"base-{i}")
                + parent_line.encode("ascii")
                + b"M 100644 inline a.yml\n"
                + _fi_blob(f"a-{i}\n")
            )
        deep_mark = 55
        # PR branch from deep_recorded
        ts += 1
        stream.append(
            f"commit refs/heads/pr-shallow\nmark :56\n"
            f"author t <t@t> {ts} +0000\ncommitter t <t@t> {ts} +0000\n".encode("ascii")
            + _fi_blob("pr-shallow")
            + f"from :{deep_mark}\n".encode("ascii")
            + b"M 100644 inline b.txt\n"
            + _fi_blob("b\n")
        )
        # Advance feat-cmux-next by 1 commit fixing the base red
        ts += 1
        stream.append(
            f"commit refs/heads/feat-cmux-next\nmark :57\n"
            f"author t <t@t> {ts} +0000\ncommitter t <t@t> {ts} +0000\n".encode("ascii")
            + _fi_blob("fix-deep")
            + f"from :{deep_mark}\n".encode("ascii")
            + b"M 100644 inline listed.txt\n"
            + _fi_blob("a.yml\n")
        )
        subprocess.run(
            ["git", "-c", "core.hooksPath=/dev/null", "-C", str(self.origin), "fast-import", "--quiet", f"--export-marks={marks_file}"],
            input=b"".join(stream),
            check=True,
            capture_output=True,
            timeout=60,
        )
        marks = {int(ln.split()[0].lstrip(":")): ln.split()[1] for ln in marks_file.read_text(encoding="utf-8").splitlines()}
        deep_recorded = marks[deep_mark]

        shallow = self.dir / "shallow-work"
        git(self.dir, "clone", "-q", "--depth=1", "--branch", "pr-shallow", "file://" + str(self.origin), str(shallow))
        self.assertEqual(git(shallow, "rev-parse", "--is-shallow-repository"), "true")
        log_file = self.dir / "shallow-fetch.log"
        env = dict(os.environ, CMUX_CI_STEP_KEY="test", PATH=self._make_git_spy(log_file))
        got = subprocess.run(["bash", str(SCRIPT), "land-gates", deep_recorded], cwd=shallow, env=env,
                             capture_output=True, text=True, timeout=120)
        self.assertEqual(got.returncode, 0, got.stdout + got.stderr)
        self.assertIn("judged once, at the tip", got.stdout)
        fetches = self._fetch_lines(log_file)
        self.assertTrue(fetches)
        for line in fetches:
            self.assertNotIn("--depth=1000", line, f"shallow fetch escalated unnecessarily to --depth=1000: {line}")
            self.assertNotIn("--unshallow", line, f"shallow fetch escalated unnecessarily to --unshallow: {line}")
        self.assertTrue(
            any(f"--negotiation-tip={deep_recorded}" in line and "--depth=" not in line for line in fetches),
            f"expected negotiated delta fetch without --depth truncation in {fetches}",
        )
        self.assertEqual(git(shallow, "rev-parse", "--is-shallow-repository"), "true")

    def test_shallow_checkout_fetches_moved_tip_without_retruncating_merge_base(self):
        def _fi_blob(text: str) -> bytes:
            raw = text.encode("utf-8")
            return f"data {len(raw)}\n".encode("ascii") + raw + b"\n"

        marks_file = self.dir / "moved-tip.marks"
        stream: list[bytes] = []
        ts = 1700001000
        mark = 0
        for i in range(6):
            ts += 1
            mark += 1
            parent_line = f"from {self.recorded}\n" if i == 0 else f"from :{mark - 1}\n"
            stream.append(
                f"commit refs/heads/feat-cmux-next\nmark :{mark}\n"
                f"author t <t@t> {ts} +0000\ncommitter t <t@t> {ts} +0000\n".encode("ascii")
                + _fi_blob(f"base {i}")
                + parent_line.encode("ascii")
                + f"M 100644 inline base-{i}.txt\n".encode("ascii")
                + _fi_blob(f"{i}\n")
            )
        recorded_mark = mark
        ts += 1
        mark += 1
        pr_mark = mark
        stream.append(
            f"commit refs/heads/pr-shallow\nmark :{pr_mark}\n"
            f"author t <t@t> {ts} +0000\ncommitter t <t@t> {ts} +0000\n".encode("ascii")
            + _fi_blob("pr shallow")
            + f"from {self.recorded}\n".encode("ascii")
            + b"M 100644 inline pr-shallow.txt\n"
            + _fi_blob("ok\n")
        )
        ts += 1
        mark += 1
        stream.append(
            f"commit refs/heads/feat-cmux-next\nmark :{mark}\n"
            f"author t <t@t> {ts} +0000\ncommitter t <t@t> {ts} +0000\n".encode("ascii")
            + _fi_blob("fix on tip")
            + f"from :{recorded_mark}\n".encode("ascii")
            + b"M 100644 inline listed.txt\n"
            + _fi_blob("a.yml\n")
        )
        for i in range(3):
            ts += 1
            mark += 1
            stream.append(
                f"commit refs/heads/feat-cmux-next\nmark :{mark}\n"
                f"author t <t@t> {ts} +0000\ncommitter t <t@t> {ts} +0000\n".encode("ascii")
                + _fi_blob(f"tip {i}")
                + f"from :{mark - 1}\n".encode("ascii")
                + f"M 100644 inline tip-{i}.txt\n".encode("ascii")
                + _fi_blob(f"{i}\n")
            )
        subprocess.run(
            ["git", "-c", "core.hooksPath=/dev/null", "-C", str(self.origin), "fast-import", "--quiet", f"--export-marks={marks_file}"],
            input=b"".join(stream),
            check=True,
            capture_output=True,
            timeout=60,
        )
        marks = {int(ln.split()[0].lstrip(":")): ln.split()[1] for ln in marks_file.read_text(encoding="utf-8").splitlines()}
        recorded_after = marks[recorded_mark]
        pr_head = marks[pr_mark]
        git(self.origin, "config", "uploadpack.allowAnySHA1InWant", "true")

        shallow = self.dir / "shallow-work"
        git(self.dir, "init", "-q", str(shallow))
        git(shallow, "remote", "add", "origin", self.origin.as_uri())
        git(shallow, "fetch", "-q", "--depth=1", "origin", pr_head)
        git(shallow, "checkout", "-q", "--detach", "FETCH_HEAD")
        self.assertEqual(git(shallow, "rev-parse", "--is-shallow-repository"), "true")

        log_file = self.dir / "shallow-fetch.log"
        env = dict(os.environ, CMUX_CI_STEP_KEY="test", PATH=self._make_git_spy(log_file))
        got = subprocess.run(["bash", str(SCRIPT), "land-gates", recorded_after], cwd=shallow, env=env,
                             capture_output=True, text=True, timeout=120)
        self.assertEqual(got.returncode, 0, got.stdout + got.stderr)
        self.assertIn("judged once, at the tip", got.stdout)
        fetches = self._fetch_lines(log_file)
        self.assertFalse(any("--unshallow" in line for line in fetches), f"unexpected --unshallow: {fetches}")
        self.assertFalse(any("--depth=25" in line for line in fetches), f"unexpected --depth=25 truncation: {fetches}")




def _run_one_parallel_case(item):
    cls_name, method_name = item
    case = globals()[cls_name](method_name)
    result = unittest.TestResult()
    case.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _maybe_run_parallel() -> None:
    import concurrent.futures as _cf
    import multiprocessing as _mp
    import os as _os
    import sys as _sys
    import threading as _th
    import time as _time

    if (
        len(_sys.argv) != 1
        or _os.environ.get("CMUX_TEST_FEAT_PARITY_LAND_GATES_BASE_TIP_SERIAL") == "1"
        or _th.active_count() != 1
        or _mp.current_process().daemon
        or not hasattr(_os, "fork")
    ):
        return
    loader = unittest.defaultTestLoader
    work = []
    for name, obj in list(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if obj.__module__ != __name__:
                continue
            for method in loader.getTestCaseNames(obj):
                work.append((name, method))
    workers = min(_os.cpu_count() or 1, 8, len(work))
    if workers <= 1 or len(work) < 4:
        return
    started = _time.monotonic()
    setup_mod = globals().get("setUpModule")
    teardown_mod = globals().get("tearDownModule")
    if callable(setup_mod):
        setup_mod()
    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = total_xfail = total_xpass = 0
    try:
        ctx = _mp.get_context("fork")
        with _cf.ProcessPoolExecutor(max_workers=workers, mp_context=ctx) as pool:
            for ran, fails, errs, sk, xf, xp in pool.map(_run_one_parallel_case, work):
                total_run += ran
                all_failures.extend(fails)
                all_errors.extend(errs)
                total_skipped += sk
                total_xfail += xf
                total_xpass += xp
    finally:
        if callable(teardown_mod):
            teardown_mod()
    elapsed = _time.monotonic() - started
    out = _sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nERROR: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nFAIL: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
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
    _sys.exit(0 if ok else 1)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
