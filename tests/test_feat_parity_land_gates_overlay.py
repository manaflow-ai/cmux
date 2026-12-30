# test-category: guard why=Land gates and their base replays use ci-stable scripts and guards
"""Land gates lay the ci-stable overlay on their merge and base worktrees (RFD 0284).

cmux#79347 at 3e79c292 (2026-12-10): the pool's land gates laid ci-stable over the checkout, then merged it into
feat-cmux-next's tip in a fresh worktree and ran that tree's own scripts/ci, which lacked command_lines and
apt-retry.sh: 63 test files red that ci-stable passes. After: the overlaid files are laid over the merge tree.
"""
from __future__ import annotations

import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "ci" / "feat-parity-check.sh"


def without_gate_env(env):
    """env less every variable scripts/ci/new_red_only.sh reads or hands its command, and CI_STEP_DEADLINE, which
    ci_steps.py hands the gate. A test run inside the gate's base pass or its run-it-again-alone pass inherits them,
    and the gate fixtures it spawns then take that pass's branch: cmux#85529 (job 153349555317) recorded
    ['base', 'base'] for ['head', 'base', 'recheck']. The names are read from the gate, so a new one is dropped too."""
    gate = (Path(__file__).resolve().parents[1] / "scripts/ci/new_red_only.sh").read_text()
    names = {"CI_STEP_DEADLINE", *re.findall(r"\b(?:CMUX_)?NEW_RED_ONLY_[A-Z0-9_]+", gate),
             *re.findall(r'\b([A-Z][A-Z0-9_]*)="\$', gate)}
    return {key: value for key, value in env.items()
            if key not in names and not re.match(r"(?:CMUX_)?NEW_RED_ONLY_", key)}


REPLAY_STEPS_TEMPLATE = """import subprocess
import sys
TABLE = "t"
def load(table): return table
def controller_land_gates(table, changed): return ["overlaid"]
if __name__ == "__main__":
    check = {check!r}
    sys.exit(subprocess.call(["bash", "scripts/ci/new_red_only.sh", "fixture", "--", "bash", "-c", check]))
"""
REPLAY_STEPS = REPLAY_STEPS_TEMPLATE.format(check="cat scripts/ci/finding; if test -f b.txt; then cat b.txt; fi; exit 1")
GUARD_REPLAY_STEPS = REPLAY_STEPS_TEMPLATE.format(
    check="test ! -e tests/infra-only.py && test ! -e scripts/ci/infra-only.sh || exit 2; exec python3 tests/guard.py",
)
STEPS = """import sys
TABLE = "t"
def load(table): return table
def controller_land_gates(table, changed): return ["overlaid"]
if __name__ == "__main__":
    print("ci_steps: %s" % VERSION)
    sys.exit(0 if VERSION == "ci-stable" else 1)
"""


_GIT_ENV_PATCH = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
_GIT_ENV_ON = False


def setUpModule():
    global _GIT_ENV_ON
    if _GIT_ENV_ON:
        return
    _GIT_ENV_PATCH.start()
    _GIT_ENV_ON = True


def tearDownModule():
    global _GIT_ENV_ON
    if not _GIT_ENV_ON:
        return
    _GIT_ENV_ON = False
    _GIT_ENV_PATCH.stop()


def git(cwd, *args):
    env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
    extra = () if "push" in args else ("-c", "core.hooksPath=/dev/null")
    return subprocess.run(["git", "-C", str(cwd), *extra, "-c", "user.name=t", "-c", "user.email=t@t", *args],
                          check=True, capture_output=True, text=True, env=env).stdout.strip()


class LandGatesCarryTheOverlay(unittest.TestCase):
    def setUp(self):
        self.dir = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.dir)
        origin = self.dir / "origin.git"
        git(self.dir, "init", "-q", "--bare", "-b", "feat-cmux-next", str(origin))
        self.work = self.dir / "work"
        git(self.dir, "clone", "-q", str(origin), str(self.work))
        (self.work / "scripts" / "ci").mkdir(parents=True)
        (self.work / "scripts" / "ci" / "ci_steps.py").write_text('VERSION = "stale tree"\n' + STEPS)
        (self.work / "a.txt").write_text("a\n")
        git(self.work, "add", "-A")
        git(self.work, "commit", "-qm", "base")
        self.base = git(self.work, "rev-parse", "HEAD")
        git(self.work, "push", "-q", "origin", "HEAD:feat-cmux-next")
        (self.work / "b.txt").write_text("b\n")
        git(self.work, "add", "-A")
        git(self.work, "commit", "-qm", "the pull request")

    def gates(self):
        env = dict(without_gate_env(os.environ), CMUX_CI_STEP_KEY="test", GITHUB_ACTIONS="",
                   GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
        env.pop("CMUX_CI_STABLE_ROOT", None)
        return subprocess.run(["bash", str(SCRIPT), "land-gates", self.base], cwd=self.work, env=env,
                              capture_output=True, text=True, timeout=120)

    def guard_fixture(self, staged_on):
        root = self.dir / "trusted ci-stable"
        scripts = root / "scripts" / "ci"
        tests = root / "tests"
        staged = root / "staged" / "tests"
        for path in (scripts, tests, staged):
            path.mkdir(parents=True)
        for script in (SCRIPT.name, "new_red_only.sh", "staged_tests.py", "ci_process_tree.py"):
            shutil.copyfile(SCRIPT.with_name(script), scripts / script)
        (scripts / "ci_steps.py").write_text(GUARD_REPLAY_STEPS)
        (scripts / "infra-only.sh").write_text("exit 1\n")
        (tests / "infra-only.py").write_text('raise SystemExit("private guard")\n')
        (root / "infra-only.txt").write_text("# Private paths\nscripts/ci/infra-only.sh\ntests/infra-only.py\n")

        def guard_source(version):
            return f'''print("guard checkout: {version}")
print("FAIL: test_{version} (fixture.Guards)")
raise SystemExit(1)
'''

        (tests / "guard.py").write_text(guard_source("current"))
        (staged / "guard.py").write_text(guard_source("staged"))
        guard = self.work / "tests" / "guard.py"
        git(self.work, "reset", "--hard", self.base)
        guard.parent.mkdir()
        guard.write_text(guard_source("staged" if staged_on == "base" else "stale"))
        git(self.work, "add", "tests")
        git(self.work, "commit", "-qm", "base guard")
        base = git(self.work, "rev-parse", "HEAD")
        git(self.work, "push", "-q", "origin", "HEAD:feat-cmux-next")
        if staged_on is None:
            # The candidate leaves the guard alone: a pull request's own unstaged guard edit fails staged_tests check
            # before any gate runs (test_only_base_matches_staged_guard), so only the base's stale bytes are replaced.
            (self.work / "a.txt").write_text("candidate\n")
            git(self.work, "add", "a.txt")
        else:
            guard.write_text(guard_source("staged" if staged_on == "candidate" else "unstaged"))
            git(self.work, "add", "tests")
        git(self.work, "commit", "-qm", "candidate guard")

        env = dict(without_gate_env(os.environ), CMUX_CI_STEP_KEY="test", GITHUB_ACTIONS="true", CMUX_CI_STABLE_ROOT=str(root))
        got = subprocess.run(["bash", str(scripts / SCRIPT.name), "land-gates", base], cwd=self.work, env=env,
                             capture_output=True, text=True, timeout=120)
        self.assertEqual((tests / "guard.py").read_text(), guard_source("current"))
        self.assertEqual((staged / "guard.py").read_text(), guard_source("staged"))
        self.assertEqual(git(self.work, "status", "--porcelain"), "")
        return got

    def test_trusted_guard_replaces_stale_candidate_and_base_without_private_tests(self):
        got = self.guard_fixture(staged_on=None)
        self.assertEqual(got.returncode, 0, got.stdout + got.stderr)
        self.assertEqual(got.stdout.count("guard checkout: current"), 2)
        self.assertIn("red on the base too", got.stdout)

    def assert_guard_difference(self, got, candidate, base):
        self.assertEqual(got.returncode, 1, got.stdout + got.stderr)
        self.assertIn("the same check on the base", got.stdout)
        before, after = got.stdout.split("the same check on the base", 1)
        self.assertIn(f"guard checkout: {candidate}", before)
        self.assertIn(f"guard checkout: {base}", after)
        self.assertIn("adds failures the base lacks:", after)
        self.assertIn(f"FAIL: test_{candidate}", after.split("adds failures the base lacks:", 1)[1])

    def test_only_candidate_matches_staged_guard(self):
        self.assert_guard_difference(self.guard_fixture(staged_on="candidate"), "staged", "current")

    def test_only_base_matches_staged_guard(self):
        # The candidate edits a staged guard to bytes nobody staged: staged_tests check stops the gate before any run,
        # naming the one-line restage, instead of silently running ci-stable's copy in place of the edit.
        got = self.guard_fixture(staged_on="base")
        self.assertEqual(got.returncode, 1, got.stdout + got.stderr)
        self.assertIn("tests/guard.py:", got.stdout)
        self.assertIn("staged_tests.py stage --pr", got.stdout)
        self.assertNotIn("guard checkout:", got.stdout)

    def test_the_overlay_reaches_the_merge_tree(self):
        (self.work / "scripts" / "ci" / "ci_steps.py").write_text('VERSION = "ci-stable"\n' + STEPS)
        (self.work / "scripts" / "ci" / "apt-retry.sh").write_text("# new in ci-stable\n")
        got = self.gates()
        self.assertEqual(got.returncode, 0, got.stdout + got.stderr)
        self.assertIn("2 scripts/ci file(s) of this checkout's ci-stable overlay laid over it", got.stdout)
        self.assertIn("ci_steps: ci-stable", got.stdout)

    def test_no_overlay_runs_the_tree_as_before(self):
        got = self.gates()
        self.assertEqual(got.returncode, 1, got.stdout + got.stderr)
        self.assertNotIn("overlay laid over it", got.stdout)

    def test_the_overlay_reaches_the_base_replay_and_preserves_a_pr_failure(self):
        ci = self.work / "scripts" / "ci"
        (ci / "ci_steps.py").write_text(REPLAY_STEPS)
        shutil.copyfile(SCRIPT.with_name("new_red_only.sh"), ci / "new_red_only.sh")
        (ci / "finding").write_text("FAIL: test_infra (fixture.Guards)\n")

        inherited = self.gates()
        self.assertEqual(inherited.returncode, 0, inherited.stdout + inherited.stderr)
        self.assertIn("laid the fleet land-gate CI overlay on the base", inherited.stdout)
        self.assertIn("red on the base too", inherited.stdout)

        finding = "FAIL: test_pr_change (fixture.Guards)"
        (self.work / "b.txt").write_text(finding + "\n")
        git(self.work, "add", "b.txt")
        git(self.work, "commit", "-qm", "introduce a new failure")
        own = self.gates()
        self.assertEqual(own.returncode, 1, own.stdout + own.stderr)
        self.assertIn(finding, own.stdout.split("adds failures the base lacks:", 1)[1])
        self.assertNotIn("FAIL: test_infra", own.stdout.split("adds failures the base lacks:", 1)[1])


    def test_egress_scan_guards_sets_head_sha_in_land_gates_and_runs_in_parallel(self):
        egress = SCRIPT.with_name("egress_scan_guards.sh")
        (self.work / "scripts" / "ci" / "egress_scan_guards.sh").write_text(egress.read_text())
        (self.work / "scripts" / "ci" / "new_red_only.sh").write_text(
            "#!/usr/bin/env bash\n"
            "name=$1; shift 2\n"
            "exec \"$@\"\n"
        )
        (self.work / "scripts" / "ci" / "new_red_only.sh").chmod(0o755)
        (self.work / "tests").mkdir(exist_ok=True)
        barrier_dir = self.work / ".egress-barrier"
        barrier_dir.mkdir(exist_ok=True)
        names = ("test_outbound_hosts", "test_network_allowlist", "test_egress_gate", "test_egress_seeded")
        # Deterministic 4-way rendezvous barrier proves true concurrent execution without wall-clock flakes.
        for tname in names:
            (self.work / "tests" / f"{tname}.py").write_text(
                "import os, pathlib, sys, time\n"
                f"b = pathlib.Path({str(barrier_dir)!r})\n"
                f"(b / {tname!r}).write_text('ready')\n"
                f"want = {list(names)!r}\n"
                "deadline = time.monotonic() + 10.0\n"
                "while not all((b / n).exists() for n in want):\n"
                "    if time.monotonic() >= deadline:\n"
                "        sys.exit(f'barrier timeout: {[p.name for p in b.iterdir()]}')\n"
                "    time.sleep(0.02)\n"
                f"print('{tname}: base=' + os.environ.get('CMUX_GUARDS_BASE_SHA', '') + ' head=' + os.environ.get('CMUX_GUARDS_HEAD_SHA', ''))\n"
            )
        head_sha = git(self.work, "rev-parse", "HEAD")
        env = dict(without_gate_env(os.environ), CMUX_LAND_GATE_WORKTREE=str(self.work))
        env.pop("CMUX_GUARDS_BASE_SHA", None)
        env.pop("CMUX_GUARDS_HEAD_SHA", None)
        res = subprocess.run(["bash", "scripts/ci/egress_scan_guards.sh"], cwd=self.work, env=env,
                             capture_output=True, text=True, timeout=30)
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        order = [line for line in res.stdout.splitlines() if line.startswith("::group::")]
        self.assertEqual(order, [
            "::group::test_outbound_hosts",
            "::group::test_network_allowlist",
            "::group::test_egress_gate",
            "::group::test_egress_seeded",
        ])
        self.assertIn(f"test_outbound_hosts: base={self.base} head={head_sha}", res.stdout)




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


    def test_worktree_add_hot_paths_enable_parallel_checkout_and_disable_maintenance(self):
        scripts_dir = Path(__file__).resolve().parents[1] / "scripts" / "ci"
        for name in (
            "feat-parity-check.sh",
            "guards_reached.sh",
            "webviews-tests-new-reds.sh",
            "react-apps-check-fleet.sh",
            "lint-ios-conventions-diff.sh",
        ):
            text = (scripts_dir / name).read_text(encoding="utf-8")
            worktree_lines = [ln for ln in text.splitlines() if "worktree add" in ln and not ln.lstrip().startswith("#")]
            self.assertTrue(worktree_lines, f"{name} must contain git worktree add")
            for ln in worktree_lines:
                self.assertIn("checkout.workers=0", ln, f"{name}: {ln}")
                self.assertIn("gc.auto=0", ln, f"{name}: {ln}")
                self.assertIn("maintenance.auto=false", ln, f"{name}: {ln}")
        for name in ("new_red_only.sh", "cmux-next-ios-sim.sh"):
            text = (scripts_dir / name).read_text(encoding="utf-8")
            self.assertIn("=checkout.workers", text, name)
            self.assertIn("=gc.auto", text, name)
            self.assertIn("=maintenance.auto", text, name)

    def test_single_load_only_land_gates_skips_separate_route_python(self):
        """When ci_steps.py supports --only-land-gates, land-gates loads the table once and relabels summary rows."""
        stub = (
            "import sys\n"
            "from pathlib import Path\n"
            "# supports --only-land-gates --land-gates-names-out\n"
            "if '--only-land-gates' not in sys.argv:\n"
            "    raise SystemExit(99)\n"
            "out_idx = sys.argv.index('--land-gates-names-out') + 1\n"
            "Path(sys.argv[out_idx]).write_text('alpha-gate beta-gate\\n', encoding='utf-8')\n"
            "print('routed land_gate steps: alpha-gate beta-gate')\n"
            "sys.exit(0)\n"
        )
        (self.work / "scripts" / "ci" / "ci_steps.py").write_text(stub, encoding="utf-8")
        r = self.gates()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("routed land_gate steps: alpha-gate beta-gate", r.stdout)
        self.assertIn("land gates (alpha-gate beta-gate)", r.stdout)

    def test_merge_conflict_exits_fast_without_worktree_checkout(self):
        """In-memory git merge-tree detects a conflict immediately before checking out a worktree."""
        # Create a conflicting change on a new base commit while HEAD modifies the same line.
        tip_dir = Path(self.tmp.name) / "tip"
        git(self.work, "clone", "-q", str(self.work), str(tip_dir))
        git(tip_dir, "checkout", "-q", self.base)
        (tip_dir / "app.txt").write_text("tip-conflict\n", encoding="utf-8")
        git(tip_dir, "commit", "-q", "-am", "tip conflict")
        tip_sha = git(tip_dir, "rev-parse", "HEAD").strip()
        git(self.work, "fetch", "-q", str(tip_dir), tip_sha)

        log_file = Path(self.tmp.name) / "git.log"
        real_git = shutil.which("git")
        assert real_git is not None
        fake_bin = Path(self.tmp.name) / "fake-bin"
        fake_bin.mkdir(exist_ok=True)
        (fake_bin / "git").write_text(
            f"#!/usr/bin/env bash\nprintf '%s\n' \"$*\" >> {log_file}\nexec {real_git} \"$@\"\n",
            encoding="utf-8",
        )
        (fake_bin / "git").chmod(0o755)
        env = {**os.environ, "CMUX_CI_STEP_GIT_BASE": "file:///nonexistent", "PATH": f"{fake_bin}:{os.environ['PATH']}"}
        r = subprocess.run(["bash", str(SCRIPT), "land-gates", tip_sha], cwd=self.work, env=env, capture_output=True, text=True)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("FAIL (conflict)", r.stdout)
        git_calls = log_file.read_text(encoding="utf-8").splitlines()
        self.assertTrue(any("merge-tree --write-tree" in ln for ln in git_calls), git_calls)
        self.assertFalse(any("worktree add" in ln for ln in git_calls), f"unexpected worktree add on conflict: {git_calls}")


def _maybe_run_parallel() -> None:
    import concurrent.futures as _cf
    import multiprocessing as _mp
    import os as _os
    import sys as _sys
    import threading as _th
    import time as _time

    if (
        len(_sys.argv) != 1
        or _os.environ.get("CMUX_TEST_FEAT_PARITY_LAND_GATES_OVERLAY_SERIAL") == "1"
        or _th.active_count() != 1
        or _mp.current_process().daemon
        or not hasattr(_os, "fork")
    ):
        return
    loader = unittest.defaultTestLoader
    classes = []
    work = []
    for name, obj in list(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if obj.__module__ != __name__:
                continue
            methods = loader.getTestCaseNames(obj)
            if methods:
                classes.append(obj)
                for method in methods:
                    work.append((name, method))
    workers = min(_os.cpu_count() or 1, 8, len(work))
    if workers <= 1 or len(work) < 4:
        return
    started = _time.monotonic()
    setup_mod = globals().get("setUpModule")
    teardown_mod = globals().get("tearDownModule")
    setup_classes = []
    if callable(setup_mod):
        setup_mod()
    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = total_xfail = total_xpass = 0
    try:
        for cls in classes:
            cls.setUpClass()
            setup_classes.append(cls)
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
        for cls in reversed(setup_classes):
            try:
                cls.tearDownClass()
            finally:
                cls.doClassCleanups()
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
