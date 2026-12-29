#!/usr/bin/env python3
"""hot-verify.py plan: which live layers carry a change and whether it needs a build, on any host.

No app, no fleet, no network: a temporary cmux-shaped repository with a bare origin stands in for cmux, its
cmux-tui subtree id stands in for the published tree key, and every tree counts as published.

    python3 -I scripts/cmux-next/tests/test_hot_verify.py
"""
from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import re
import os
import plistlib
import subprocess
import sys
import tempfile
import unittest
import unittest.mock
from pathlib import Path
import functools
import multiprocessing
import threading

HERE = Path(__file__).resolve().parent
ENGINE = HERE.parent / "hot-verify.py"
_spec = importlib.util.spec_from_file_location("git_fixture_env", HERE.parents[2] / "tests" / "git_fixture_env.py")
git_fixture_env = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(git_fixture_env)

hv = sys.modules.get('hot_verify')  # one module object per file, whichever test loads it first (tests/test_script_module_loads.py)
if hv is None:
    _spec = importlib.util.spec_from_file_location('hot_verify', ENGINE)
    hv = importlib.util.module_from_spec(_spec)
    sys.modules['hot_verify'] = hv
    _spec.loader.exec_module(hv)
# The real reader, kept before PlanTest.setUp replaces it so no test reads the live controller.
REAL_POOL_METRICS = hv._linux_pool_metrics
# No test submits a real fleet build: a look that reaches build_swift_app without its own _ci_client patch finds no
# client (LookError). 2026-11-28: once FFI changes took the fleet app path, a refusal test ran the real cmux-ci and
# queued a cmux build on the fleet.
os.environ["CMUX_CI"] = "/nonexistent/cmux-ci-in-tests"

# cmuxterm-hq build-fleet/hot-verify MARKER, copied: the line the PR comment and the NOW metric read.
HQ_MARKER = r"<!-- cmux-hot-verify sha=([0-9a-f]{40}) app=(\S+) layers=([a-z,]+) source=(worktree|pr) -->"

BASE_FILES = {
    "webviews/src/web-abi.json": '{"abi": 3}\n',
    "webviews/src/app.tsx": "export const title = 'Home'\n",
    "cmux-tui/Cargo.toml": '[workspace]\nmembers = ["crates/*"]\n',
    "cmux-tui/crates/cmux-app-ffi/Cargo.toml": '[package]\nname = "cmux-app-ffi"\nversion = "0.0.0"\n',
    "cmux-tui/crates/cmux-app-ffi/src/lib.rs": "pub fn ffi() -> u32 { 1 }\n",
    "cmux-tui/crates/cmux-tui/Cargo.toml": '[package]\nname = "cmux-tui"\nversion = "0.0.0"\n',
    "cmux-tui/crates/cmux-tui/src/main.rs": "fn main() { println!(\"one\"); }\n",
    "Packages/macOS/CmuxNext/Sources/CmuxNextApp/App.swift":
        "struct App {\n    func title() -> String {\n        return \"one\"\n    }\n}\n",
    "cmux.xcodeproj/project.pbxproj": "// no build phase inputs\n",
    "docs/notes.md": "notes\n",
}


class Fixture:
    def __init__(self, root: Path):
        self.origin = root / "origin.git"
        self.repo = root / "repo"
        git_fixture_env.init_repo(self.origin, "--bare", "-q")
        git_fixture_env.init_repo(self.repo, "-q", "-b", "feat-cmux-next")
        self.git("remote", "add", "origin", str(self.origin))
        self.base = self.commit(BASE_FILES, "base")
        self.git("push", "-q", "origin", "HEAD:refs/heads/feat-cmux-next")
        self.git("fetch", "-q", "origin")

    def git(self, *args: str, cwd: Path | None = None) -> str:
        return subprocess.run(["git", "-C", str(cwd or self.repo), *args], check=True, capture_output=True,
                              text=True, env=git_fixture_env.fixture_env()).stdout.strip()

    def commit(self, files: dict, message: str, parent: str | None = None) -> str:
        if parent:
            self.git("checkout", "-q", "--detach", parent)
        for path, text in files.items():
            target = self.repo / path
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(text)
        self.git("add", "-A")
        self.git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", message)
        return self.git("rev-parse", "HEAD")

    def change(self, files: dict) -> str:
        """A commit of FILES on the base, as a pull request's head."""
        return self.commit(files, "change", parent=self.base)




_FORK_CLASSES = {}
_FORK_METHODS = []
_FORK_RESULTS = {}
_FORK_STARTED = False


def _usable_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        with open("/sys/fs/cgroup/cpu.max") as fh:
            quota, period = fh.read().split()[:2]
        if quota != "max":
            cpus = min(cpus, max(1, int(quota) // max(1, int(period))))
    except (OSError, ValueError):
        pass
    return max(1, cpus)


def _fork_case(cls_name):
    def decorator(fn):
        _FORK_METHODS.append((cls_name, fn.__name__))

        @functools.wraps(fn)
        def wrapper(self):
            if not getattr(self, "_running_in_pool", False):
                key = (cls_name, fn.__name__)
                if key in _FORK_RESULTS:
                    outcome = _FORK_RESULTS[key]
                    if outcome is None:
                        return
                    kind, detail = outcome
                    if kind == "skip":
                        self.skipTest(detail)
                    self.fail(detail)
            return fn(self)

        return wrapper

    return decorator


def _replay_fork_result(self, result):
    key = (type(self).__name__, self._testMethodName)
    if getattr(self, "_running_in_pool", False) or key not in _FORK_RESULTS:
        return None
    orig_result = result
    if result is None:
        result = self.defaultTestResult()
        start_run = getattr(result, "startTestRun", None)
        if start_run is not None:
            start_run()
    result.startTest(self)
    try:
        outcome = _FORK_RESULTS[key]
        if outcome is None:
            result.addSuccess(self)
        elif outcome[0] == "skip":
            result.addSkip(self, outcome[1])
        else:
            try:
                self.fail(outcome[1])
            except self.failureException:
                result.addFailure(self, sys.exc_info())
    finally:
        result.stopTest(self)
        if orig_result is None:
            stop_run = getattr(result, "stopTestRun", None)
            if stop_run is not None:
                stop_run()
    return result


def _run_fork_case(item):
    cls_name, method_name = item
    cls = _FORK_CLASSES[cls_name]
    inst = cls(methodName=method_name)
    inst._running_in_pool = True
    res = unittest.TestResult()
    inst.run(res)
    problems = [f"{test}\n{tb}" for test, tb in (*res.failures, *res.errors)]
    if res.unexpectedSuccesses:
        problems.extend(f"unexpected success: {test}" for test in res.unexpectedSuccesses)
    if problems:
        return item, ("fail", "\n".join(problems))
    if res.skipped:
        return item, ("skip", res.skipped[0][1])
    return item, None


def _ensure_fork_pool():
    global _FORK_STARTED
    if _FORK_STARTED or not _FORK_METHODS or sys.platform == "win32" or threading.active_count() != 1:
        return
    if getattr(sys.modules.get(__name__), "_run_fork_case", None) is not _run_fork_case:
        return
    work = [item for item in _FORK_METHODS if not getattr(_FORK_CLASSES.get(item[0]), "__unittest_skip__", False)]
    workers = min(len(work), _usable_cpus(), 8)
    if workers <= 1:
        return
    _FORK_STARTED = True
    try:
        ctx = multiprocessing.get_context("fork")
        pool = ctx.Pool(processes=workers)
        try:
            results = pool.map(_run_fork_case, work, chunksize=1)
        except BaseException:
            pool.terminate()
            pool.join()
            raise
        else:
            pool.close()
            pool.join()
    except (OSError, ValueError):
        return
    for key, outcome in results:
        _FORK_RESULTS[key] = outcome


class PlanTest(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if cls is PlanTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="hot-verify-test-")
        root = Path(self.tmp.name)
        self.env = {k: os.environ.get(k) for k in ("CMUX_HOT_APPLY_STATE_DIR", "CMUX_HOT_VERIFY_CACHE")}
        os.environ["CMUX_HOT_APPLY_STATE_DIR"] = str(root / "hot-apply")
        os.environ["CMUX_HOT_VERIFY_CACHE"] = str(root / "cache")
        self.fx = Fixture(root)
        h = hv.hot()
        self.saved = (h.tree_key, h.published)
        h.tree_key = lambda repo, sha: self.fx.git("rev-parse", f"{sha}:cmux-tui", cwd=Path(repo))
        h.published = lambda key: True
        # No test reads the live controller: the app build's wait reads no pool metrics unless a test gives some.
        metrics = unittest.mock.patch.object(hv, "_linux_pool_metrics", return_value=None)
        metrics.start()
        self.addCleanup(metrics.stop)

    def tearDown(self):
        h = hv.hot()
        h.tree_key, h.published = self.saved
        for key, value in self.env.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value
        self.tmp.cleanup()

    def plan(self, head: str, base: str | None = None) -> dict:
        return hv.plan(self.fx.repo, f"sha:{head}", None, base or self.fx.base)

    @_fork_case("PlanTest")
    def test_exact_commit_plan_does_not_prepare_layer_rules(self):
        with unittest.mock.patch.dict(os.environ, {"CMUX_HOT_VERIFY_LEAN_PLAN": "1"}), \
                unittest.mock.patch.object(hv, "rules_for",
                                           side_effect=AssertionError("no layers need classification")):
            planned = self.plan(self.fx.base)
        self.assertEqual(planned["head"], self.fx.base)
        self.assertEqual(planned["layers"], [])
        self.assertFalse(planned["needs_build"])

    @_fork_case("PlanTest")
    def test_web_only(self):
        planned = self.plan(self.fx.change({"webviews/src/app.tsx": "export const title = 'Home 2'\n"}))
        self.assertEqual(planned["layers"], ["web"])
        self.assertFalse(planned["needs_build"])
        self.assertEqual(planned["build"], {})

    @_fork_case("PlanTest")
    def test_daemon_only(self):
        planned = self.plan(self.fx.change({"cmux-tui/crates/cmux-tui/src/main.rs": "fn main() {}\n"}))
        self.assertEqual(planned["layers"], ["rust"])
        self.assertFalse(planned["needs_build"])

    @_fork_case("PlanTest")
    def test_a_daemon_plan_says_whether_the_head_s_tree_is_published(self):
        # The worker builds the head's daemon (look --rust-binary-head) only when CI published none (a lane head).
        head = self.fx.change({"cmux-tui/crates/cmux-tui/src/main.rs": "fn main() {}\n"})
        self.assertTrue(self.plan(head)["tree_published"])
        hv.hot().published = lambda key: False
        self.assertFalse(self.plan(head)["tree_published"])

    @_fork_case("PlanTest")
    def test_web_and_daemon(self):
        planned = self.plan(self.fx.change({"webviews/src/app.tsx": "export const title = 'x'\n",
                                            "cmux-tui/crates/cmux-tui/src/main.rs": "fn main() {}\n"}))
        self.assertEqual(planned["layers"], ["web", "rust"])
        self.assertFalse(planned["needs_build"])

    def advance_base(self, files: dict) -> str:
        """FILES merged on feat-cmux-next after the app's commit (the nightly lags the branch)."""
        tip = self.fx.commit(files, "merged after the nightly", parent=self.fx.base)
        self.fx.git("push", "-q", "origin", f"{tip}:refs/heads/feat-cmux-next")
        self.fx.git("fetch", "-q", "origin")
        return tip

    def land(self, files: dict, parent: str) -> str:
        """FILES landed on feat-cmux-next on top of PARENT (a PR's merge commit, looked at after it landed)."""
        landed = self.fx.commit(files, "landed", parent=parent)
        self.fx.git("push", "-q", "-f", "origin", f"{landed}:refs/heads/feat-cmux-next")
        self.fx.git("fetch", "-q", "origin")
        return landed

    @_fork_case("PlanTest")
    def test_a_landed_commit_is_planned_from_its_first_parent(self):
        # A look at a PR's merge commit on feat-cmux-next (its tree published, the nightly behind it): the change is
        # the commit's own diff. Before, own == head, so the 33-file Swift drift since the nightly counted as it.
        tip = self.advance_base({"Packages/macOS/CmuxNext/Sources/CmuxNextApp/App.swift":
                                 "struct App {\n    func title() -> String {\n        return \"drift\"\n"
                                 "    }\n}\n"})
        landed = self.land({"webviews/src/app.tsx": "export const title = 'Home 4'\n"}, tip)
        planned = self.plan(landed)
        self.assertEqual(planned["layers"], ["web"])
        self.assertFalse(planned["needs_build"], planned["build"])
        self.assertEqual(planned["fork"], tip)
        self.assertTrue(any("behind" in note for note in planned["notes"]), planned["notes"])

    @_fork_case("PlanTest")
    def test_a_landed_daemon_change_over_the_app_s_newer_rust_swaps_the_daemon(self):
        # The class a PR head cannot take ("Rust the app has and the change lacks", 8 of 90 looks on 2026-11-16):
        # the nightly carries cmux-tui changes the PR branched before. Its merge commit has both, so its daemon
        # takes the app's changes along.
        nightly = self.advance_base({"cmux-tui/crates/cmux-tui/src/main.rs": "fn main() { println!(\"night\"); }\n"})
        landed = self.land({"cmux-tui/crates/cmux-tui/src/main.rs": "fn main() { println!(\"mine\"); }\n"}, nightly)
        planned = self.plan(landed, base=nightly)
        self.assertEqual(planned["layers"], ["rust"])
        self.assertFalse(planned["needs_build"], planned["build"])

    @_fork_case("PlanTest")
    def test_a_landed_commit_with_no_app_is_planned_from_its_first_parent(self):
        # The workflow's merged half plans the merge commit with no app: its merge base with feat-cmux-next is
        # itself, so head..head was empty and cmux#44971 (Rust in cmux-tui) planned as "nothing in the app changes".
        tip = self.advance_base({"docs/notes.md": "drift\n"})
        landed = self.land({"cmux-tui/crates/cmux-tui/src/main.rs": "fn main() { println!(\"mine\"); }\n"}, tip)
        planned = hv.plan(self.fx.repo, f"sha:{landed}", hv.NO_APP, None)
        self.assertEqual(planned["base"], tip)
        self.assertEqual(planned["fork"], tip)
        self.assertEqual(planned["layers"], ["rust"])
        self.assertFalse(planned["needs_build"], planned["build"])

    @_fork_case("PlanTest")
    def test_a_branch_merged_in_as_second_parent_keeps_all_its_commits(self):
        # Review of the first-parent rule: 161 first-parent merges in 30 days landed real branches as second parents.
        # A look at such a branch's last commit after it landed must still count the branch's earlier Swift.
        tip = self.advance_base({"docs/notes.md": "drift\n"})
        swift = self.fx.commit({"Packages/macOS/CmuxNext/Sources/CmuxNextApp/App.swift":
                                "struct App {\n    func title() -> String {\n        return \"mine\"\n"
                                "    }\n}\n"}, "branch: swift", parent=self.fx.base)
        last = self.fx.commit({"webviews/src/app.tsx": "export const title = 'branch'\n"}, "branch: web", parent=swift)
        self.fx.git("checkout", "-q", "--detach", tip)
        self.fx.git("-c", "user.name=t", "-c", "user.email=t@t", "merge", "-q", "--no-ff", "-m", "merge branch", last)
        merged = self.fx.git("rev-parse", "HEAD")
        self.fx.git("push", "-q", "-f", "origin", f"{merged}:refs/heads/feat-cmux-next")
        self.fx.git("fetch", "-q", "origin")
        planned = self.plan(last)
        self.assertTrue(planned["needs_build"], planned)
        self.assertIn("Swift", planned["build"])

    @_fork_case("PlanTest")
    def test_a_change_branched_after_the_app_is_planned_from_its_own_fork(self):
        # The fleet looked at cmux#43773 (4 Rust files) on a nightly 25 commits behind feat-cmux-next and said
        # "needs a build" for 33 Swift files merged after that nightly, none of them the PR's.
        tip = self.advance_base({"Packages/macOS/CmuxNext/Sources/CmuxNextApp/App.swift":
                                 "struct App {\n    func title() -> String {\n        return \"drift\"\n"
                                 "    }\n}\n"})
        head = self.fx.commit({"webviews/src/app.tsx": "export const title = 'Home 3'\n"}, "change", parent=tip)
        planned = self.plan(head)
        self.assertEqual(planned["layers"], ["web"])
        self.assertFalse(planned["needs_build"], planned["build"])
        self.assertEqual(planned["fork"], tip)
        self.assertTrue(any("behind" in note for note in planned["notes"]), planned["notes"])

    @_fork_case("PlanTest")
    def test_an_app_newer_than_the_change_s_fork_is_noted(self):
        # cmux#64758: a look of a PR forked before the nightly overlaid its older web bundle on the newer app and
        # drew a blank New Tab with no note saying the app was ahead of the change's fork.
        head = self.fx.change({"webviews/src/app.tsx": "export const title = 'Home 4'\n"})
        app = self.advance_base({"webviews/src/newtab.tsx": "export const newTab = 2\n", "docs/notes.md": "x\n"})
        planned = self.plan(head, base=app)
        self.assertEqual(planned["fork"], self.fx.base)
        self.assertEqual(planned["base"], app)
        ahead = [note for note in planned["notes"] if "ahead of the change's fork" in note]
        self.assertEqual(len(ahead), 1, planned["notes"])
        self.assertIn("1 commits ahead", ahead[0])
        self.assertIn("(1 of them in webviews/)", ahead[0])

    @_fork_case("PlanTest")
    def test_an_app_that_already_has_the_head_has_no_gap_note(self):
        # A merged PR looked at on a nightly that ships it: "the app already contains" it, not "ahead of its fork".
        head = self.fx.change({"webviews/src/app.tsx": "export const title = 'Home 6'\n"})
        app = self.fx.commit({"docs/notes.md": "later\n"}, "after the change", parent=head)
        planned = self.plan(head, base=app)
        self.assertFalse([note for note in planned["notes"] if "ahead of the change's fork" in note],
                         planned["notes"])

    @_fork_case("PlanTest")
    def test_an_app_at_the_change_s_fork_has_no_gap_note(self):
        planned = self.plan(self.fx.change({"webviews/src/app.tsx": "export const title = 'Home 5'\n"}))
        self.assertFalse([note for note in planned["notes"] if "ahead" in note or "behind" in note], planned["notes"])

    @_fork_case("PlanTest")
    def test_the_change_s_own_swift_still_needs_a_build_after_drift(self):
        tip = self.advance_base({"docs/notes.md": "drift\n"})
        head = self.fx.commit({"Packages/macOS/CmuxNext/Sources/CmuxNextApp/App.swift":
                               "struct App {\n    func title() -> String {\n        return \"mine\"\n"
                               "    }\n}\n"}, "change", parent=tip)
        planned = self.plan(head)
        self.assertTrue(planned["needs_build"])
        self.assertIn("Swift", planned["build"])

    @_fork_case("PlanTest")
    def test_a_daemon_change_after_rust_drift_swaps_the_daemon(self):
        # The change has the drift's cmux-tui changes (it forked later): not "Rust the app has and the change lacks".
        tip = self.advance_base({"cmux-tui/crates/cmux-tui/src/main.rs": "fn main() { println!(\"drift\"); }\n"})
        head = self.fx.commit({"cmux-tui/crates/cmux-tui/src/main.rs": "fn main() { println!(\"mine\"); }\n"},
                              "change", parent=tip)
        planned = self.plan(head)
        self.assertEqual(planned["layers"], ["rust"])
        self.assertFalse(planned["needs_build"], planned["build"])

    PIN = ('{"url": "https://github.com/manaflow-ai/cmux/releases/download/'
           'cmux-app-ffi-%s/CCmuxAppFFI.xcframework.zip", "checksum": "%s"}\n')

    @_fork_case("PlanTest")
    def test_ffi_drift_under_the_same_pin_swaps_the_daemon(self):
        # cmux#44125's look (2026-11-16): the nightly 4dde96d6e699 and the PR's fork f2186cbc8970 both pinned
        # cmux-app-ffi-0a02f56030ef, yet 4 FFI source files in the 33 commits between them made it "need a build".
        # An app links its pinned release, so an app at the fork links the same library this one has.
        pin = self.PIN % ("a" * 40, "0" * 64)
        self.fx.base = self.fx.commit({hv.FFI_PIN_FILE: pin}, "pin", parent=self.fx.base)
        tip = self.advance_base({"cmux-tui/crates/cmux-app-ffi/src/lib.rs": "pub fn ffi() -> u32 { 2 }\n"})
        head = self.fx.commit({"cmux-tui/crates/cmux-tui/src/main.rs": "fn main() { println!(\"mine\"); }\n"},
                              "change", parent=tip)
        planned = self.plan(head)
        self.assertEqual(planned["layers"], ["rust"])
        self.assertFalse(planned["needs_build"], planned["build"])

    @_fork_case("PlanTest")
    def test_ffi_drift_that_moves_the_pin_swaps_the_daemon_applied_onto_the_app(self):
        # Before cmuxterm-hq#13435 this needed a build; the change's own commits on the app's commit keep its pin.
        pin = self.PIN % ("a" * 40, "0" * 64)
        self.fx.base = self.fx.commit({hv.FFI_PIN_FILE: pin}, "pin", parent=self.fx.base)
        tip = self.advance_base({"cmux-tui/crates/cmux-app-ffi/src/lib.rs": "pub fn ffi() -> u32 { 2 }\n",
                                 hv.FFI_PIN_FILE: self.PIN % ("b" * 40, "1" * 64)})
        head = self.fx.commit({"cmux-tui/crates/cmux-tui/src/main.rs": "fn main() { println!(\"mine\"); }\n"},
                              "change", parent=tip)
        planned = self.plan(head)
        self.assert_onto_app(planned, self.fx.base, {hv.FFI_PIN_FILE: pin,
                                                     "cmux-tui/crates/cmux-app-ffi/src/lib.rs": "pub fn ffi() -> u32 { 1 }\n"})

    @_fork_case("PlanTest")
    def test_a_repin_the_app_lacks_puts_the_fork_s_release_in_first(self):
        # 2026-11-17: 7 of the 8 Rust looks that failed planned `rust` here, then ended `hot-apply.py apply --parts
        # rust exited 3`: the NIGHTLY pinned an older app FFI release than the fork, and no FFI source changed in
        # the commits between, so the plan saw nothing while hot-apply held the daemon back for the repin.
        self.fx.base = self.fx.commit({hv.FFI_PIN_FILE: self.PIN % ("a" * 40, "0" * 64)}, "pin",
                                      parent=self.fx.base)
        tip = self.advance_base({hv.FFI_PIN_FILE: self.PIN % ("b" * 40, "1" * 64)})
        head = self.fx.commit({"cmux-tui/crates/cmux-tui/src/main.rs": "fn main() { println!(\"mine\"); }\n"},
                              "change", parent=tip)
        h = hv.hot()
        with unittest.mock.patch.object(h.ffi_part, "additive", return_value=[]):
            planned = self.plan(head)
        self.assertEqual(planned["layers"], ["rust"])
        self.assertFalse(planned["needs_build"], planned["build"])
        self.assertEqual(planned["ffi_baseline"]["source"], "b" * 40)
        self.assertEqual(planned["ffi_baseline"]["app_pin_source"], "a" * 40)
        with unittest.mock.patch.object(h.ffi_part, "additive", return_value=["drops ffi_old()"]):
            planned = self.plan(head)
        # The app cannot take the fork's release: since cmuxterm-hq#13435 the change's own commits go onto the app's
        # commit, which keeps the app's release, instead of needing a build.
        self.assert_onto_app(planned, self.fx.base, {hv.FFI_PIN_FILE: self.PIN % ("a" * 40, "0" * 64)})
        self.assertNotIn("ffi_baseline", planned)
        self.assertTrue(any("drops ffi_old()" in note for note in planned["notes"]), planned["notes"])

    @_fork_case("PlanTest")
    def test_a_repin_the_app_lacks_with_rust_the_swift_build_reads_goes_onto_the_app(self):
        # Review of cmux#46195: the fork's release brings the library up, not what the Swift build reads itself;
        # hot-apply leaves that, then holds the daemon back, so the look would end in exit 3 again.
        self.fx.base = self.fx.commit({hv.FFI_PIN_FILE: self.PIN % ("a" * 40, "0" * 64)}, "pin",
                                      parent=self.fx.base)
        tip = self.advance_base({hv.FFI_PIN_FILE: self.PIN % ("b" * 40, "1" * 64)})
        head = self.fx.commit({"cmux-tui/crates/cmux-tui/src/main.rs": "fn main() { println!(\"mine\"); }\n"},
                              "change", parent=tip)
        h = hv.hot()
        with unittest.mock.patch.object(h.ffi_part, "additive", return_value=[]), \
                unittest.mock.patch.object(h, "swift_read_rust", return_value=["cmux-tui/include/cmux.h"]):
            planned = self.plan(head)
        # Since cmuxterm-hq#13435 the change's own commits go onto the app's commit instead: its header and pin.
        self.assert_onto_app(planned, self.fx.base, {hv.FFI_PIN_FILE: self.PIN % ("a" * 40, "0" * 64)})
        self.assertNotIn("ffi_baseline", planned)

    @_fork_case("PlanTest")
    def test_a_repin_of_the_same_release_is_no_release_change(self):
        # Review of cmux#46195: a pin file that only rewrites the checksum names the library the app has; hot-apply
        # compares the release's commit, so the plan does too.
        self.fx.base = self.fx.commit({hv.FFI_PIN_FILE: self.PIN % ("a" * 40, "0" * 64)}, "pin",
                                      parent=self.fx.base)
        tip = self.advance_base({hv.FFI_PIN_FILE: self.PIN % ("a" * 40, "1" * 64)})
        head = self.fx.commit({"cmux-tui/crates/cmux-tui/src/main.rs": "fn main() { println!(\"mine\"); }\n"},
                              "change", parent=tip)
        planned = self.plan(head)
        self.assertEqual(planned["layers"], ["rust"], planned)
        self.assertFalse(planned["needs_build"], planned["build"])
        self.assertNotIn("ffi_baseline", planned)

    @_fork_case("PlanTest")
    def test_a_change_branched_before_an_app_a_repin_ahead_goes_onto_the_app(self):
        # cmux#44876's look: the change forked before the NIGHTLY, which pinned a newer release; hot-apply holds the
        # daemon back (an older release does not go in), so the plan must not say `rust`.
        self.fx.base = self.fx.commit({hv.FFI_PIN_FILE: self.PIN % ("a" * 40, "0" * 64)}, "pin",
                                      parent=self.fx.base)
        self.fx.git("push", "-q", "-f", "origin", f"{self.fx.base}:refs/heads/feat-cmux-next")
        self.fx.git("fetch", "-q", "origin")
        head = self.fx.change({"cmux-tui/crates/cmux-tui/src/main.rs": "fn main() { println!(\"mine\"); }\n"})
        app = self.fx.commit({hv.FFI_PIN_FILE: self.PIN % ("b" * 40, "1" * 64)}, "repin", parent=self.fx.base)
        with unittest.mock.patch.object(hv.hot().ffi_part, "additive", return_value=["drops ffi_new()"]):
            planned = self.plan(head, base=app)
        # Since cmuxterm-hq#13435 the change's own commits go onto the app's commit: the app's newer release.
        self.assert_onto_app(planned, app, {hv.FFI_PIN_FILE: self.PIN % ("b" * 40, "1" * 64)})

    @_fork_case("PlanTest")
    def test_a_checkout_without_the_xcode_project_reads_the_rules_root(self):
        # The 2026-11-18 swap-vs-dev-build sample planned from such a checkout: with no project file every cmux-tui
        # path read as a bundled helper's input, and 28-36% of PR heads "needed a build" (2-5% with the project).
        tree = Path(self.tmp.name) / "sparse"
        (tree / "cmux-tui").mkdir(parents=True)
        (tree / "cmux-tui/Cargo.toml").write_text("[workspace]\n")
        self.assertTrue(hv.needs_rules_root(tree))
        (tree / "cmux.xcodeproj").mkdir()
        (tree / "cmux.xcodeproj/project.pbxproj").write_text("// project\n")
        self.assertEqual(hv.needs_rules_root(tree), not (hv.ROOT / hv.ROUTE).is_file())

    @_fork_case("PlanTest")
    def test_a_daemon_change_after_resource_drift_swaps_the_daemon(self):
        # The fleet's looks on cmux#43653 and cmux#43683 crashed here ("module 'hot_apply' has no attribute
        # 'NATIVE_IN_TUI'", removed by #43797): a resource, manifest or non-live Swift file in the commits the app
        # lacks lands in classify's rebuild bucket, which the FFI check read with that pattern.
        tip = self.advance_base({"Packages/macOS/CmuxNext/Sources/CmuxNextApp/Resources/Localizable.xcstrings":
                                 "{\"sourceLanguage\": \"en\", \"strings\": {}}\n"})
        head = self.fx.commit({"cmux-tui/crates/cmux-tui/src/main.rs": "fn main() { println!(\"mine\"); }\n"},
                              "change", parent=tip)
        planned = self.plan(head)
        self.assertEqual(planned["layers"], ["rust"])
        self.assertFalse(planned["needs_build"], planned["build"])

    @_fork_case("PlanTest")
    def test_drift_that_changes_the_web_abi_still_needs_a_build(self):
        tip = self.advance_base({"webviews/src/web-abi.json": '{"abi": 4}\n'})
        head = self.fx.commit({"webviews/src/app.tsx": "export const title = 'x'\n"}, "change", parent=tip)
        planned = self.plan(head)
        self.assertTrue(planned["needs_build"])
        self.assertIn("web ABI", planned["build"])

    @_fork_case("PlanTest")
    def test_swift_needs_build(self):
        planned = self.plan(self.fx.change({"Packages/macOS/CmuxNext/Sources/CmuxNextApp/App.swift":
                                            "struct App {\n    func title() -> String {\n        return \"two\"\n"
                                            "    }\n}\n"}))
        self.assertTrue(planned["needs_build"])
        self.assertIn("Swift", planned["build"])
        self.assertEqual(planned["layers"], [])

    @_fork_case("PlanTest")
    def test_web_abi_file_needs_build(self):
        planned = self.plan(self.fx.change({"webviews/src/web-abi.json": '{"abi": 4}\n'}))
        self.assertTrue(planned["needs_build"])
        self.assertEqual(planned["build"]["web ABI"], ["webviews/src/web-abi.json"])
        self.assertNotIn("web", planned["layers"])

    @_fork_case("PlanTest")
    def test_app_linked_rust_needs_build(self):
        planned = self.plan(self.fx.change({"cmux-tui/crates/cmux-app-ffi/src/lib.rs": "pub fn ffi() -> u32 { 2 }\n"}))
        self.assertTrue(planned["needs_build"])
        self.assertEqual(planned["build"]["Rust the app links (FFI)"], ["cmux-tui/crates/cmux-app-ffi/src/lib.rs"])
        self.assertNotIn("rust", planned["layers"])

    @_fork_case("PlanTest")
    def test_rust_only_bundled_helpers_use_needs_build(self):
        # cmux#43713 review: a change to a crate only a bundled helper builds from (the diff sidecar, cmux-git)
        # moves the cmux-tui tree key, but hot-apply leaves the helper on the app's build; a daemon-only look
        # would show the change without it, so it is not hot.
        h = hv.hot()
        saved = h.helper_rust
        h.helper_rust = lambda repo, paths: [p for p in paths if "/cmux-git/" in p]
        try:
            planned = self.plan(self.fx.change({"cmux-tui/crates/cmux-git/src/lib.rs": "pub fn diff() {}\n"}))
        finally:
            h.helper_rust = saved
        self.assertTrue(planned["needs_build"])
        self.assertEqual(planned["build"]["Rust only bundled helpers use"], ["cmux-tui/crates/cmux-git/src/lib.rs"])

    @_fork_case("PlanTest")
    def test_docs_only_has_no_layer(self):
        planned = self.plan(self.fx.change({"docs/notes.md": "more notes\n"}))
        self.assertEqual(planned["layers"], [])
        self.assertFalse(planned["needs_build"])

    def assert_onto_app(self, planned: dict, app: str, files: dict) -> str:
        """PLANNED swaps in the daemon of the change's own commits applied onto APP: a commit whose parent is APP
        and whose FILES read as given (the app's other Rust, the change's own)."""
        self.assertEqual(planned["layers"], ["rust"])
        self.assertFalse(planned["needs_build"], planned["build"])
        onto = planned["daemon_from"]
        self.assertRegex(onto, r"^[0-9a-f]{40}$")
        self.assertEqual(self.fx.git("rev-parse", f"{onto}^1"), app)
        for path, text in files.items():
            self.assertEqual(self.fx.git("show", f"{onto}:{path}") + "\n", text, path)
        self.assertEqual(planned["tree_key"], hv.hot().tree_key(self.fx.repo, onto))
        self.assertEqual(planned["head"], planned["marker_sha"])
        self.assertTrue(any("applied onto the app's commit" in note for note in planned["notes"]), planned["notes"])
        return onto

    @_fork_case("PlanTest")
    def test_rust_branched_before_newer_app_rust_swaps_the_daemon_applied_onto_the_app(self):
        # cmuxterm-hq#13435: 73 of 132 needs-build steps in a week were this class, and none for the PR's own paths.
        head = self.fx.change({"cmux-tui/crates/cmux-tui/src/main.rs": "fn main() {}\n"})
        newer = '[package]\nname = "cmux-tui"\nversion = "1.0.0"\n'
        app = self.fx.commit({"cmux-tui/crates/cmux-tui/Cargo.toml": newer}, "the app's newer Rust",
                             parent=self.fx.base)
        planned = self.plan(head, base=app)
        self.assertEqual(planned["fork"], self.fx.base)
        onto = self.assert_onto_app(planned, app, {"cmux-tui/crates/cmux-tui/Cargo.toml": newer,
                                                   "cmux-tui/crates/cmux-tui/src/main.rs": "fn main() {}\n"})
        self.assertEqual(self.plan(head, base=app)["daemon_from"], onto, "the same change plans the same commit")

    @_fork_case("PlanTest")
    def test_rust_branched_before_conflicting_app_rust_still_needs_a_build(self):
        head = self.fx.change({"cmux-tui/crates/cmux-tui/src/main.rs": "fn main() { println!(\"mine\"); }\n"})
        app = self.fx.commit({"cmux-tui/crates/cmux-tui/src/main.rs": "fn main() { println!(\"theirs\"); }\n"},
                             "the app's newer Rust", parent=self.fx.base)
        planned = self.plan(head, base=app)
        self.assertTrue(planned["needs_build"])
        self.assertIn("Rust the app has and the change lacks", planned["build"])
        self.assertNotIn("daemon_from", planned)
        self.assertTrue(any("do not apply cleanly" in note for note in planned["notes"]), planned["notes"])

    @_fork_case("PlanTest")
    def test_ffi_drift_swaps_the_daemon_applied_onto_the_app(self):
        # cmuxterm-hq#13435: 59 of 132. The head's daemon would speak FFI changes merged after the nightly; the
        # change's own commits applied onto the nightly's commit speak the FFI the nightly links.
        tip = self.advance_base({"cmux-tui/crates/cmux-app-ffi/src/lib.rs": "pub fn ffi() -> u32 { 2 }\n"})
        head = self.fx.commit({"cmux-tui/crates/cmux-tui/src/main.rs": "fn main() { println!(\"mine\"); }\n"},
                              "change", parent=tip)
        planned = self.plan(head)
        self.assert_onto_app(planned, self.fx.base, {
            "cmux-tui/crates/cmux-app-ffi/src/lib.rs": "pub fn ffi() -> u32 { 1 }\n",
            "cmux-tui/crates/cmux-tui/src/main.rs": "fn main() { println!(\"mine\"); }\n"})

    @_fork_case("PlanTest")
    def test_the_change_s_own_ffi_still_needs_a_build_after_drift(self):
        tip = self.advance_base({"cmux-tui/crates/cmux-tui/src/main.rs": "fn main() { println!(\"drift\"); }\n",
                                 "cmux-tui/crates/cmux-app-ffi/src/lib.rs": "pub fn ffi() -> u32 { 2 }\n"})
        head = self.fx.commit({"cmux-tui/crates/cmux-app-ffi/src/lib.rs": "pub fn ffi() -> u32 { 3 }\n"},
                              "change", parent=tip)
        planned = self.plan(head)
        self.assertTrue(planned["needs_build"])
        self.assertIn("Rust the app links (FFI)", planned["build"])
        self.assertNotIn("rust", planned["layers"])

    @_fork_case("PlanTest")
    def test_web_branched_before_the_app_stays_hot(self):
        head = self.fx.change({"webviews/src/app.tsx": "export const title = 'y'\n"})
        app = self.fx.commit({"cmux-tui/crates/cmux-tui/src/main.rs": "fn main() { /* newer */ }\n"},
                             "the app's newer Rust", parent=self.fx.base)
        planned = self.plan(head, base=app)
        self.assertEqual((planned["layers"], planned["needs_build"]), (["web"], False))

    @_fork_case("PlanTest")
    def test_no_app_plans_against_the_merge_base(self):
        head = self.fx.change({"webviews/src/app.tsx": "export const title = 'z'\n"})
        planned = hv.plan(self.fx.repo, f"sha:{head}", hv.NO_APP, None)
        self.assertEqual(planned["base"], self.fx.base)
        self.assertEqual(planned["layers"], ["web"])

    @_fork_case("PlanTest")
    def test_pr_source_fetches_the_head_with_git(self):
        head = self.fx.change({"webviews/src/app.tsx": "export const title = 'pr'\n"})
        self.fx.git("push", "-q", "origin", f"{head}:refs/pull/7/head")
        planned = hv.plan(self.fx.repo, "pr:7", hv.NO_APP, None)
        self.assertEqual((planned["head"], planned["source"], planned["pr"]), (head, "pr", 7))
        self.assertEqual(planned["layers"], ["web"])

    @_fork_case("PlanTest")
    def test_dir_source_takes_the_working_tree(self):
        self.fx.git("checkout", "-q", "--detach", self.fx.base)
        (self.fx.repo / "webviews/src/app.tsx").write_text("export const title = 'edited'\n")
        planned = hv.plan(self.fx.repo, f"dir:{self.fx.repo}", hv.NO_APP, None)
        self.assertEqual(planned["source"], "worktree")
        self.assertNotEqual(planned["head"], self.fx.base)
        self.assertEqual(planned["layers"], ["web"])
        self.assertTrue(any("working tree has changes" in note for note in planned["notes"]))
        self.assertEqual(self.fx.git("status", "--porcelain"), "M webviews/src/app.tsx")  # nothing staged

    @_fork_case("PlanTest")
    def test_a_repeat_snapshot_reuses_its_kept_index_and_follows_every_change(self):
        # team-dev-build-swap's 18:50Z 2026-11-28 row: the swap's second `app try` of an unchanged tree spent 4.0 s
        # planning, through a throwaway index copy. The kept copy must give the same commit a fresh copy would.
        repo = self.fx.repo
        app = repo / "webviews/src/app.tsx"
        app.write_text("export const title = 'one'\n")
        first = hv.snapshot(repo)
        slot = next((Path(os.environ["CMUX_HOT_VERIFY_CACHE"]) / "index").iterdir())
        kept = (slot / "index").stat().st_mtime_ns
        tree = lambda commit: self.fx.git("rev-parse", f"{commit}^{{tree}}")
        self.assertEqual(tree(hv.snapshot(repo)), tree(first))  # unchanged: the same tree, through the kept copy
        self.assertTrue((slot / "stamp").is_file())
        self.assertGreaterEqual((slot / "index").stat().st_mtime_ns, kept)
        # An edit, a new file, a deleted new file: each read as a fresh copy reads it.
        app.write_text("export const title = 'two'\n")
        (repo / "webviews/src/new.ts").write_text("export {}\n")
        second = hv.snapshot(repo)
        self.assertEqual(self.fx.git("show", f"{second}:webviews/src/app.tsx"), "export const title = 'two'")
        self.assertEqual(self.fx.git("show", f"{second}:webviews/src/new.ts"), "export {}")
        (repo / "webviews/src/new.ts").unlink()
        third = hv.snapshot(repo)
        self.assertNotIn("new.ts", self.fx.git("ls-tree", "-r", "--name-only", third))
        # A file an earlier snapshot added that a .gitignore now ignores is left out, as a fresh copy leaves it.
        (repo / "scratch.log").write_text("x\n")
        self.assertIn("scratch.log", self.fx.git("ls-tree", "-r", "--name-only", hv.snapshot(repo)))
        (repo / ".git/info").mkdir(exist_ok=True)
        (repo / ".git/info/exclude").write_text("*.log\n")
        self.assertNotIn("scratch.log", self.fx.git("ls-tree", "-r", "--name-only", hv.snapshot(repo)))
        # A commit moves HEAD and the real index: the copy is made again, and a clean tree is HEAD itself.
        app.write_text("export const title = 'one'\n")
        self.fx.git("add", "webviews/src/app.tsx")
        self.fx.git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "one")
        self.assertEqual(hv.snapshot(repo), self.fx.git("rev-parse", "HEAD"))
        self.assertEqual(self.fx.git("status", "--porcelain", "--untracked-files=no"), "")  # nothing staged

    @_fork_case("PlanTest")
    def test_the_lean_plan_plans_as_the_one_call_per_question_plan(self):
        # team-dev-build-swap's probe: a repeat `app try` of a clean checkout at the app's commit ran 17 git
        # processes in its plan. The lean plan must give every field the before arm gives, with fewer spawns.
        repo = self.fx.repo
        app = Path(self.tmp.name) / "Fake.app"
        (app / "Contents").mkdir(parents=True)
        plist = {"CMUXCommit": self.fx.base[:9]}
        with open(app / "Contents/Info.plist", "wb") as fh:
            plistlib.dump(plist, fh)
        self.fx.git("checkout", "-q", "--detach", self.fx.base)
        real = subprocess.run
        # A dirty tree's snapshot is a new commit each time: one date makes the two arms' the same commit.
        same_date = {"GIT_AUTHOR_DATE": "2026-11-29T00:00:00Z", "GIT_COMMITTER_DATE": "2026-11-29T00:00:00Z"}

        def planned(arm: str) -> tuple[dict, int]:
            spawned = []

            def counted(cmd, *args, **kwargs):
                spawned.append(cmd)
                return real(cmd, *args, **kwargs)
            with unittest.mock.patch.dict(os.environ, {"CMUX_HOT_VERIFY_LEAN_PLAN": arm, **same_date}), \
                    unittest.mock.patch.object(subprocess, "run", counted):
                return hv.plan(repo, f"dir:{repo}", str(app), None), len(spawned)
        for case in ("clean at the app's commit", "a dirty tree", "a commit on the app's"):
            if case == "a dirty tree":
                (repo / "webviews/src/app.tsx").write_text("export const title = 'dirty'\n")
            elif case == "a commit on the app's":
                self.fx.git("add", "-A")
                self.fx.git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "on the app")
            (before, spawned_before), (after, spawned_after) = planned("0"), planned("1")
            self.assertEqual(after, before, case)
            self.assertLess(spawned_after, spawned_before, case)
            if case == "clean at the app's commit":
                self.assertEqual(after["head"], self.fx.base)
                self.assertEqual(after["layers"], [])
                self.assertFalse(after["needs_build"])
                self.assertIn("the app already contains SHA", after["notes"])
            else:
                self.assertNotEqual(after["head"], self.fx.base, case)
                self.assertTrue(after["needs_build"], (case, after))  # the web change planned in full: a web ABI check

    @_fork_case("PlanTest")
    def test_the_status_led_add_stages_what_a_bare_add_all_stages(self):
        # team-dev-build-swap's 01:20Z 2026-11-29 row: a repeat try's plan was 2.6 s, add -A's untracked walk,
        # which git's untracked cache never serves. Status finds the paths; the tree must match a bare add -A's.
        repo = self.fx.repo
        tracked = self.fx.git("ls-files").splitlines()
        (repo / tracked[0]).write_text("edited\n")
        (repo / tracked[1]).unlink()
        for name in (" lead.txt", "a*b.txt", "[x].txt", "sp ace.txt", "nested/deep/er/one.txt", "nested/two.txt"):
            (repo / name).parent.mkdir(parents=True, exist_ok=True)
            (repo / name).write_text(name + "\n")
        (repo / "ab.txt").write_text("not matched by a*b as a glob\n")
        (repo / ".git/info").mkdir(exist_ok=True)
        (repo / ".git/info/exclude").write_text("*.log\n")
        (repo / "nested/skip.log").write_text("ignored\n")
        cache = Path(os.environ["CMUX_HOT_VERIFY_CACHE"])
        trees = {}
        for arm in ("0", "1"):
            with unittest.mock.patch.dict(os.environ, {"CMUX_HOT_VERIFY_STATUS_ADD": arm,
                                              "CMUX_HOT_VERIFY_CACHE": str(cache / arm)}):
                trees[arm] = [self.fx.git("rev-parse", f"{hv.snapshot(repo)}^{{tree}}") for _ in range(2)]
        self.assertEqual(trees["1"], trees["0"])
        names = self.fx.git("ls-tree", "-r", "--name-only", trees["1"][0])
        self.assertIn("nested/deep/er/one.txt", names)
        self.assertNotIn("skip.log", names)
        self.assertNotIn(tracked[1], names.splitlines())
        # Nothing changed: no add at all, HEAD itself.
        self.fx.git("checkout", "-q", "--", ".")
        self.fx.git("clean", "-q", "-fd")
        with unittest.mock.patch.dict(os.environ, {"CMUX_HOT_VERIFY_CACHE": str(cache / "clean")}):
            self.assertEqual(hv.snapshot(repo), self.fx.git("rev-parse", "HEAD"))

    @_fork_case("PlanTest")
    def test_a_held_kept_index_falls_back_to_a_throwaway_copy(self):
        repo = self.fx.repo
        app = repo / "webviews/src/app.tsx"
        app.write_text("export const title = 'held'\n")
        st = app.stat()
        os.utime(app, ns=(st.st_atime_ns, st.st_mtime_ns + 2_000_000_000))
        index = Path(self.fx.git("rev-parse", "--path-format=absolute", "--git-path", "index"))
        head = self.fx.git("rev-parse", "HEAD")
        with hv.kept_index(index, head) as (held, fresh):
            self.assertTrue(fresh)
            made = hv.snapshot(repo)  # a second snapshot while the first holds the slot
        self.assertEqual(self.fx.git("show", f"{made}:webviews/src/app.tsx"), "export const title = 'held'")

    @_fork_case("PlanTest")
    def test_a_clone_with_no_working_tree_reads_the_rules_from_feat_cmux_next(self):
        # The fleet's engine is an export of scripts/cmux-next over a blob-less clone with no checkout: the FFI
        # inputs come from a sparse worktree of origin/feat-cmux-next, so FFI-linked Rust still needs a build.
        ci = HERE.parents[1] / "ci"
        tools = {f"scripts/ci/{name}": (ci / name).read_text() for name in
                 ("cmux_next_route.py", "app_ffi_pin.py", "select_package_tests.py", "gh_expressions.py")}
        tip = self.fx.commit(tools, "tools", parent=self.fx.base)
        self.fx.git("push", "-q", "origin", "HEAD:refs/heads/feat-cmux-next")
        ffi = self.fx.commit({"cmux-tui/crates/cmux-app-ffi/src/lib.rs": "pub fn ffi() -> u32 { 9 }\n"}, "ffi")
        daemon = self.fx.commit({"cmux-tui/crates/cmux-tui/src/main.rs": "fn main() {}\n"}, "daemon", parent=tip)
        self.fx.git("push", "-q", "origin", f"{ffi}:refs/pull/8/head", f"{daemon}:refs/pull/9/head")
        bare = Path(self.tmp.name) / "no-checkout"
        git_fixture_env.clone_repo(self.fx.origin, bare, "-q", "--no-checkout")
        h = hv.hot()
        root = h.ROOT
        try:
            planned = hv.plan(bare, "pr:8", None, tip)
            self.assertTrue(planned["needs_build"])
            self.assertIn("Rust the app links (FFI)", planned["build"])
            self.assertEqual(hv.plan(bare, "pr:9", None, tip)["layers"], ["rust"])
            cached = list((hv.cache_dir() / "rules").glob(f"{tip}-*"))
            self.assertEqual(len(cached), 1)
            self.assertTrue((cached[0] / hv.ROUTE).is_file())
            self.assertTrue(hv.same_store(cached[0], bare))
        finally:
            h.ROOT = root

    @_fork_case("PlanTest")
    def test_bad_sources_are_usage_errors(self):
        for source in ("pr:x", "sha:zz", "branch:main"):
            with self.assertRaises(hv.Usage):
                hv.resolve_source(self.fx.repo, source)

    def cli(self, *args: str) -> tuple[int, str]:
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            code = hv.main(list(args))
        return code, out.getvalue()

    @_fork_case("PlanTest")
    def test_json_form(self):
        head = self.fx.change({"webviews/src/app.tsx": "export const title = 'j'\n"})
        code, text = self.cli("plan", "--source", f"sha:{head}", "--repo", str(self.fx.repo), "--base",
                              self.fx.base, "--json")
        self.assertEqual(code, 0)
        planned = json.loads(text)
        for key in ("layers", "needs_build", "build", "notes", "head", "base", "marker_sha"):
            self.assertIn(key, planned)
        self.assertEqual((planned["head"], planned["marker_sha"]), (head, head))

    @_fork_case("PlanTest")
    def test_text_form_reads_as_hq_parses_it(self):
        head = self.fx.change({"Packages/macOS/CmuxNext/Sources/CmuxNextApp/App.swift": "struct App { let x = 1 }\n"})
        code, text = self.cli("plan", "--source", f"sha:{head}", "--repo", str(self.fx.repo), "--base", self.fx.base)
        self.assertEqual(code, 0)
        lines = text.splitlines()
        self.assertIn("layers: none", lines)
        self.assertIn("needs_build: true", lines)
        # cmuxterm-hq ci-client.py hot_verify_parse, line for line.
        parsed = {"layers": None, "needs_build": None}
        for line in lines:
            key, _, value = line.partition(":")
            if key.strip() == "layers":
                parsed["layers"] = [p for p in value.strip().split(",") if p and p != "none"]
            elif key.strip() == "needs_build":
                parsed["needs_build"] = value.strip() == "true"
        self.assertEqual(parsed, {"layers": [], "needs_build": True})

    @_fork_case("PlanTest")
    def test_look_on_an_ffi_change_goes_to_the_fleet_app_build(self):
        # The app links the FFI, so the change needs a build: the fleet app of the head carries it (built from
        # source when the pin is stale). Here no client is reachable, so the look fails at that build, not exit 3.
        head = self.fx.change({"cmux-tui/crates/cmux-app-ffi/src/lib.rs": "pub fn ffi() -> u32 { 3 }\n"})
        app = Path(self.tmp.name) / "cmux NIGHTLY.app"
        (app / "Contents").mkdir(parents=True)
        import plistlib
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps({"CMUXCommit": self.fx.base,
                                                                  "CFBundleVersion": "1"}))
        out = Path(self.tmp.name) / "look"
        code, _ = self.cli("look", "--source", f"sha:{head}", "--app", str(app), "--repo", str(self.fx.repo),
                           "--out", str(out), "--no-video")
        receipt = json.loads((out / "receipt.json").read_text())
        self.assertEqual(receipt["schema"], 1)
        self.assertTrue(receipt["plan"]["needs_build"])
        self.assertTrue(receipt["plan"]["fleet_app"])
        self.assertIn("plan", receipt["phases"])
        self.assertNotEqual(code, 3)

    def fake_app(self, commit: str) -> Path:
        import plistlib
        app = Path(self.tmp.name) / "cmux NIGHTLY.app"
        (app / "Contents").mkdir(parents=True, exist_ok=True)
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps({"CMUXCommit": commit, "CFBundleVersion": "1"}))
        return app

    def fake_web_app(self, commit: str) -> Path:
        """A fake app that declares the fixture's web ABI, so a web-only change plans no build."""
        app = self.fake_app(commit)
        abi = app / hv.hot().APP_ABI
        abi.parent.mkdir(parents=True, exist_ok=True)
        abi.write_text('{"abi": 3}\n')
        return app

    @_fork_case("PlanTest")
    def test_run_on_uncarried_app_change_exits_3_with_its_plan_and_makes_no_copy(self):
        """A resource or manifest change still needs a complete build and makes no copy."""
        head = self.fx.change({"Packages/macOS/CmuxNext/Resources/Info.plist": "plist\n"})
        app = self.fake_app(self.fx.base)
        made = []
        with unittest.mock.patch.object(hv.Side, "run", lambda side, *a, **k: made.append(a) or ""):
            code, text = self.cli("run", "--source", f"sha:{head}", "--app", str(app), "--repo", str(self.fx.repo),
                                  "--side", "try-test")
        self.assertEqual(code, 3)
        result = json.loads(text.strip().splitlines()[-1])
        self.assertTrue(result["plan"]["needs_build"])
        self.assertTrue(any("Swift" in why for why in result["plan"]["build"]), result["plan"]["build"])
        self.assertEqual((result["side"], result["copy"]), ("try-test", None))
        self.assertEqual(made, [])

    @_fork_case("PlanTest")
    def test_failed_run_plan_preserves_the_existing_copy(self):
        app = self.fake_app(self.fx.base)
        with unittest.mock.patch.object(hv, "plan", side_effect=hv.LookError("plan unavailable")), \
                unittest.mock.patch.object(hv.Side, "exists", return_value=True), \
                unittest.mock.patch.object(hv.Side, "stop", return_value=[]) as stop:
            code, text = self.cli("run", "--source", f"sha:{self.fx.base}", "--app", str(app),
                                  "--repo", str(self.fx.repo), "--side", "try-test")
        self.assertEqual(code, hv.EXIT_FAILED)
        self.assertIn("plan unavailable", text)
        stop.assert_not_called()

    @_fork_case("PlanTest")
    def test_failed_copy_inspection_preserves_the_existing_copy(self):
        app = self.fake_web_app(self.fx.base)
        head = self.fx.change({"webviews/src/app.tsx": "export const title = 'new'\n"})
        with unittest.mock.patch.object(hv, "rules_for", return_value=self.fx.repo), \
                unittest.mock.patch.object(hv, "resolve_tree", return_value=None), \
                unittest.mock.patch.object(hv.Side, "exists", return_value=True), \
                unittest.mock.patch.object(hv.Side, "state", side_effect=OSError("state unavailable")), \
                unittest.mock.patch.object(hv.Side, "stop", return_value=[]) as stop, \
                unittest.mock.patch.object(hv.sys, "platform", "darwin"):
            code, text = self.cli("run", "--source", f"sha:{head}", "--app", str(app),
                                  "--repo", str(self.fx.repo), "--side", "try-test")
        self.assertEqual(code, hv.EXIT_FAILED)
        self.assertIn("state unavailable", text)
        stop.assert_not_called()

    @_fork_case("PlanTest")
    def test_failed_existing_copy_stop_aborts_replacement(self):
        app = self.fake_web_app(self.fx.base)
        head = self.fx.change({"webviews/src/app.tsx": "export const title = 'new'\n"})
        for remake in (None, "another golden app"):
            for raises in (False, True):
                with self.subTest(remake=remake, raises=raises):
                    side = unittest.mock.Mock()
                    side.name = "try-test"
                    side.exists.return_value = True
                    side.state.return_value = {}
                    side.running_pid.return_value = None
                    side.run.return_value = "try-test: pid 123"
                    side.app.return_value = app
                    side.socket.return_value = "/tmp/try-test.sock"
                    if raises:
                        side.stop.side_effect = [OSError("stop failed"), []]
                    else:
                        side.stop.return_value = ["stop failed"]
                    with unittest.mock.patch.object(hv, "Side", return_value=side), \
                            unittest.mock.patch.object(hv, "rules_for", return_value=self.fx.repo), \
                            unittest.mock.patch.object(hv, "resolve_tree", return_value=None), \
                            unittest.mock.patch.object(hv, "reusable_copy", return_value=remake), \
                            unittest.mock.patch.object(hv, "copy_socket", return_value="/tmp/try-test.sock"), \
                            unittest.mock.patch.object(hv, "apply_web", return_value={}) as apply_web, \
                            unittest.mock.patch.object(hv.sys, "platform", "darwin"):
                        code, text = self.cli("run", "--source", f"sha:{head}", "--app", str(app),
                                              "--repo", str(self.fx.repo), "--side", "try-test")
                    self.assertEqual(code, hv.EXIT_FAILED)
                    self.assertIn("stop failed", text)
                    side.stop.assert_called_once()
                    side.run.assert_not_called()
                    side.remember.assert_not_called()
                    apply_web.assert_not_called()

    @_fork_case("PlanTest")
    def test_swift_app_fallback_is_only_for_the_carried_swift_layer(self):
        self.assertTrue(hv.can_build_swift_app({"needs_build": True, "build": {"Swift": ["App.swift"]}}))
        self.assertFalse(hv.can_build_swift_app({
            "needs_build": True,
            "build": {"Swift, resources or manifests": ["Resources/Info.plist"]},
        }))
        self.assertTrue(hv.can_build_swift_app({
            "needs_build": True, "build": {"Swift, resources or manifests": ["App.swift"]},
        }))

    @_fork_case("PlanTest")
    def test_a_fleet_app_carries_a_checked_generator_output(self):
        # cmux#78596 (2026-12-09): the regenerated inspector page alone planned this reason and --record refused.
        page = "Native/OptChat/optchat-chief/inspector/index.html"
        self.assertTrue(hv.can_build_swift_app({"needs_build": True,
                                                "build": {"Swift, resources or manifests": [page]}}))
        self.assertTrue(hv.can_build_swift_app({"needs_build": True,
                                                "build": {"Swift, resources or manifests": [page, "App.swift"]}}))
        # Only a listed output: an unrelated file stays a build.
        self.assertFalse(hv.can_build_swift_app({"needs_build": True, "build": {
            "Swift, resources or manifests": ["docs/other.html"]}}))

    @_fork_case("PlanTest")
    def test_checked_outputs_match_the_ui_proof_gate(self):
        gate = HERE.parents[2] / "scripts" / "ci" / "ui_proof_verdict.py"
        spec = importlib.util.spec_from_file_location("ui_proof_verdict_for_hv", gate)
        mod = importlib.util.module_from_spec(spec)
        sys.path.insert(0, str(gate.parent))
        try:
            spec.loader.exec_module(mod)
        finally:
            sys.path.remove(str(gate.parent))
        if not hasattr(mod, "CHECKED_OUTPUTS") or not mod.CHECKED_OUTPUTS:
            self.skipTest("this base gate carries no checked-output entries")
        listed = tuple(out for entry in mod.CHECKED_OUTPUTS for out in entry["outputs"])
        self.assertEqual(listed, hv.CHECKED_OUTPUTS)
        for path in hv.CHECKED_OUTPUTS:
            self.assertTrue((HERE.parents[2] / path).is_file(), path)

    @_fork_case("PlanTest")
    def test_a_fleet_app_covers_manifests_and_an_ffi_the_nightly_cannot_take(self):
        def fleet(build):
            return hv.can_build_swift_app({"needs_build": True, "build": build})

        # 2026-11-28, cmux#62151's plan: Swift beside a Package.swift edit, its FFI not additive to the NIGHTLY's.
        self.assertTrue(fleet({"Swift": ["Packages/macOS/CmuxNext/Sources/CmuxNextApp/Usage/AppResourceSource.swift"],
                               "Swift, resources or manifests": ["Packages/macOS/CmuxNext/Package.swift"]}))
        self.assertTrue(fleet({"Swift, resources or manifests": ["Packages/App/Package.resolved"]}))
        self.assertTrue(fleet({"Swift": ["App.swift"], "Rust the app links (FFI)": ["pin.json"]}))
        self.assertTrue(fleet({"Rust the app links (FFI): the app's release is not the change's": ["pin.json"]}))
        self.assertTrue(fleet({"Rust the app links (FFI), in the commits the app lacks": ["lib.rs"]}))
        self.assertTrue(fleet({"web ABI": ["the change's web needs ABI 5, the app has 4"]}))
        # cmux#78616: a bundled helper's source the app builds from Native/ (optchat-chief's inspector page).
        self.assertTrue(fleet({"Swift, resources or manifests": ["Native/OptChat/optchat-chief/inspector/index.html"]}))
        self.assertTrue(fleet({"Swift, resources or manifests": ["Native/DiffSidecar/src/lib.rs"]}))
        self.assertFalse(fleet({"Swift, resources or manifests": ["Native/OptChat/run.sh"]}))
        # What changes what the app is, or has no NIGHTLY before, stays a build.
        self.assertFalse(fleet({"Swift, resources or manifests": ["Resources/Info.plist"]}))
        self.assertFalse(fleet({"Swift, resources or manifests": ["Resources/cmux.entitlements"]}))
        self.assertFalse(fleet({"Swift": ["App.swift"], "unrelated history": ["x"]}))
        self.assertFalse(fleet({"Swift": []}))

    @_fork_case("PlanTest")
    def test_a_fleet_app_covers_a_regenerated_web_bundle_output(self):
        def fleet(build):
            return hv.can_build_swift_app({"needs_build": True, "build": build})

        # 2026-12-09, cmux#78596's plan: only the regenerated Chief inspector page, which every app build rebuilds
        # (web-bundle-key.py OUTPUTS); it was refused a look, so cmux/ui-proof stayed pending.
        page = "Native/OptChat/optchat-chief/inspector/index.html"
        self.assertIn(page, hv.web_bundle_outputs())
        self.assertTrue(fleet({"Swift, resources or manifests": [page]}))
        self.assertTrue(fleet({"Swift, resources or manifests": ["Resources/markdown-viewer/webviews-app/index.html"]}))
        # A neighbour of an output is not one, and an app-defining file beside the page still needs a build.
        self.assertFalse(fleet({"Swift, resources or manifests": ["Native/OptChat/optchat-chief/inspector/x.sh"]}))
        self.assertFalse(fleet({"Swift, resources or manifests": [page, "Resources/Info.plist"]}))

    @_fork_case("PlanTest")
    def test_a_fleet_app_covers_the_app_packages_it_bundles(self):
        def fleet(build):
            return hv.can_build_swift_app({"needs_build": True, "build": build})

        # 2026-12-10, cmux#79316's plan: a STORE widget's source, dist and preview beside web; every app build copies
        # the package into the bundle (sync-app-runtime.sh --store), so a fleet app of the head carries it.
        self.assertTrue(fleet({"Swift, resources or manifests": [
            "first-party-apps/widget-projects/dist/main.js", "first-party-apps/widget-projects/preview/scenes.json",
            "first-party-apps/widget-projects/src/main.ts", "first-party-apps/widget-projects/src/projects.ts"]}))
        self.assertTrue(fleet({"Swift, resources or manifests": ["samples/apps/hello/cmux-app.json"]}))
        # A script in a package, or a file beside the packages, still needs a build.
        self.assertFalse(fleet({"Swift, resources or manifests": ["first-party-apps/widget-projects/run.sh"]}))
        self.assertFalse(fleet({"Swift, resources or manifests": ["first-party-apps/build.ts"]}))

    @_fork_case("PlanTest")
    def test_fleet_zip_fallback_preserves_app_archive_with_ditto(self):
        for code in (3, 1):
            with self.subTest(bundle_exit=code):
                self.zip_fallback(code)

    def zip_fallback(self, code):
        # Exit 1 too: a Linux-pool build's bundle fetch answered 404 (cmux#47278) while its zip was there.
        scratch = Path(self.tmp.name) / f"zip-fallback-{code}"
        calls = []

        def run(argv, **kwargs):
            calls.append(argv)
            if argv[1:3] == ["build", "cmux"]:
                return subprocess.CompletedProcess(argv, 0, '{"id":"zip-job"}', "")
            if "--bundle" in argv:
                Path(argv[3]).mkdir(parents=True, exist_ok=True)
                (Path(argv[3]) / "partial").write_text("partial")
                return subprocess.CompletedProcess(argv, code, "", "no bundle")
            if argv[0] == "ditto":
                bundle = Path(argv[-1])
                self.assertFalse((bundle / "partial").exists())
                app = bundle / "cmux DEV.app/Contents"
                app.mkdir(parents=True)
                (app / "Info.plist").write_text("plist")
            return subprocess.CompletedProcess(argv, 0, "", "")

        with unittest.mock.patch.object(hv, "_ci_client", return_value="/fake/cmux-ci"), \
                unittest.mock.patch.object(hv.subprocess, "run", side_effect=run):
            app = hv.build_swift_app(self.fx.repo, {"head": self.fx.base}, f"sha:{self.fx.base}", scratch)
        self.assertEqual(app.name, "cmux DEV.app")
        self.assertEqual(calls[-1][:3], ["ditto", "-x", "-k"])

    @_fork_case("PlanTest")
    def test_fleet_artifact_selects_outer_app_not_embedded_helpers(self):
        bundle = Path(self.tmp.name) / "bundle"
        outer = bundle / "App.app"
        contents = outer / "Contents"
        nested = contents / "Frameworks/Helper.app/Contents"
        nested.mkdir(parents=True)
        (nested / "Info.plist").write_text("plist")
        (contents / "Info.plist").write_text("plist")
        self.assertEqual(hv._artifact_app(bundle), outer)

    @_fork_case("PlanTest")
    def test_failed_fleet_steps_say_why_instead_of_crashing(self):
        scratch = Path(self.tmp.name) / "scratch"

        def fails_on(step, code, out):
            def run(argv, **kwargs):
                if argv[1] == step:
                    return subprocess.CompletedProcess(argv, code, out, "")
                if argv[1:3] == ["build", "cmux"]:
                    return subprocess.CompletedProcess(argv, 0, '{"id":"job-9"}', "")
                return subprocess.CompletedProcess(argv, 0, "", "")
            return run

        for step, code, out, said in (("build", 1, "builder refused\n", "builder refused"),
                                      ("build", 0, "not json", "no job id: not json"),
                                      ("wait", 4, "job timed out\n", "job timed out"),
                                      ("artifact", 2, "no artifact\n", "cmux-ci artifact job-9: no artifact"),
                                      # A step that failed and said nothing: each of the 3 messages says so, and
                                      # does not end at its colon.
                                      ("build", 1, "", "app-try:%s: no output" % self.fx.base),
                                      ("build", 0, "", "no job id: no output"),
                                      ("artifact", 2, "", "cmux-ci artifact job-9: no output")):
            with self.subTest(step=step, code=code), \
                    unittest.mock.patch.object(hv, "_ci_client", return_value="/fake/cmux-ci"), \
                    unittest.mock.patch.object(hv.subprocess, "run", side_effect=fails_on(step, code, out)):
                with self.assertRaises(hv.LookError) as raised:
                    hv.build_swift_app(self.fx.repo, {"head": self.fx.base}, f"sha:{self.fx.base}", scratch)
                self.assertIn(said, str(raised.exception))

    @_fork_case("PlanTest")
    def test_a_failed_fleet_app_build_says_its_error_not_the_waits_progress(self):
        # 2026-11-28, cmux#63536: the build had failed on a link error, the look said "... still waiting".
        scratch = Path(self.tmp.name) / "scratch"
        progress = ("cmux-ci: job job-9 running on cmux-linux-pool-1 after 11m05s; still waiting "
                    "(deadline 2026-11-28T08:17Z)\n")
        failed = json.dumps({"id": "job-9", "state": "failed", "error": "exit status 1; rust_compile: tui-fetch: "
                             "error: could not compile `cmux-tui`"})

        def run(argv, **kwargs):
            if argv[1:3] == ["build", "cmux"]:
                return subprocess.CompletedProcess(argv, 0, '{"id":"job-9"}', "")
            if argv[1] == "wait":
                return subprocess.CompletedProcess(argv, 1, "", progress)
            if argv[1] == "status":
                return subprocess.CompletedProcess(argv, 0, failed + "\n", "")
            return subprocess.CompletedProcess(argv, 0, "", "")

        with unittest.mock.patch.object(hv, "_ci_client", return_value="/fake/cmux-ci"), \
                unittest.mock.patch.object(hv.subprocess, "run", side_effect=run):
            with self.assertRaises(hv.LookError) as raised:
                hv.build_swift_app(self.fx.repo, {"head": self.fx.base}, f"sha:{self.fx.base}", scratch)
        said = str(raised.exception)
        self.assertIn("fleet app build job-9 failed: exit status 1; rust_compile", said)
        self.assertIn("cmux-ci log job-9", said)
        self.assertNotIn("still waiting", said)

    @_fork_case("PlanTest")
    def test_swift_app_fallback_builds_a_clean_ref_with_cmux_ci(self):
        head = self.fx.change({"Packages/macOS/CmuxNext/Sources/CmuxNextApp/App.swift": "struct App { let x = 3 }\n"})
        scratch = Path(self.tmp.name) / "scratch"
        planned = {"head": head}
        ci = "/fake/cmux-ci"
        calls = []

        def run(argv, **kwargs):
            calls.append((argv, kwargs))
            if argv[1:3] == ["build", "cmux"]:
                return subprocess.CompletedProcess(argv, 0, '{"id":"job-1"}\n', "")
            if argv[1] == "wait":
                return subprocess.CompletedProcess(argv, 0, "done\n", "")
            bundle = Path(argv[3])
            app = bundle / "cmux DEV.app/Contents"
            (app / "Resources").mkdir(parents=True)
            (app / "Info.plist").write_bytes(b"plist")
            return subprocess.CompletedProcess(argv, 0, "", "")

        with unittest.mock.patch.object(hv, "_ci_client", return_value=ci), \
                unittest.mock.patch.object(hv.subprocess, "run", side_effect=run):
            built = hv.build_swift_app(self.fx.repo, planned, f"sha:{head}", scratch)
        self.assertEqual(built.name, "cmux DEV.app")
        self.assertEqual(calls[0][0], [ci, "build", "cmux", "--builder", "linux", "--backend-mode", "local",
                                      "--tag", f"app-try-{head[:12]}", "--ref", head, "--workspace", f"app-try:{head}"])
        self.assertEqual(calls[0][1]["cwd"], self.fx.repo)
        self.assertEqual(calls[1][0], [ci, "wait", "--timeout", str(hv.APP_BUILD_UNREAD), "job-1"])

    @_fork_case("PlanTest")
    def test_the_app_builds_wait_follows_the_pools_measured_p90_queue_and_run(self):
        # 2026-11-27 from 12Z: the pool's cmux builds ran 2672 s at p90 after a 593 s p90 queue, past the old fixed
        # 900 s wait (APPLY_SECONDS), so every Swift look stopped waiting mid-build.
        today = {"done": 160, "queue_p90": 593.0, "run_p90": 2672.0}
        self.assertEqual(hv.app_build_seconds(today), 4082)  # (593 + 2672) * 1.25, rounded up
        self.assertGreater(hv.app_build_seconds(today), 593 + 3331)  # past that day's slowest build after a p90 queue
        self.assertEqual(hv.app_build_seconds({"done": 9, "queue_p90": 10.0, "run_p90": 300.0}), hv.APP_BUILD_FLOOR)
        self.assertEqual(hv.app_build_seconds({"done": 9, "queue_p90": 9000.0, "run_p90": 9000.0}), hv.APP_BUILD_CAP)
        for unread in (None, {}, {"done": 0, "queue_p90": 0, "run_p90": 0}, {"done": 3, "queue_p90": "x"},
                       {"done": 3, "queue_p90": float("nan"), "run_p90": 1.0}, {"done": 3, "run_p90": 2000.0}):
            with self.subTest(metrics=unread):
                self.assertEqual(hv.app_build_seconds(unread), hv.APP_BUILD_UNREAD)
        self.assertEqual(hv.app_build_seconds({"done": 3, "queue_p90": float("inf"), "run_p90": 1.0}), hv.APP_BUILD_CAP)
        self.assertGreaterEqual(hv.APP_BUILD_UNREAD, 593 + 2672)

        scratch = Path(self.tmp.name) / "scratch"
        calls = []

        def run(argv, **kwargs):
            calls.append((argv, kwargs))
            if argv[1:3] == ["build", "cmux"]:
                return subprocess.CompletedProcess(argv, 0, '{"id":"job-p90"}\n', "")
            if argv[1] == "wait":
                return subprocess.CompletedProcess(argv, 0, "done\n", "")
            app = Path(argv[3]) / "cmux DEV.app/Contents"
            app.mkdir(parents=True)
            (app / "Info.plist").write_bytes(b"plist")
            return subprocess.CompletedProcess(argv, 0, "", "")

        with unittest.mock.patch.object(hv, "_ci_client", return_value="/fake/cmux-ci"), \
                unittest.mock.patch.object(hv, "_linux_pool_metrics", return_value=today), \
                unittest.mock.patch.object(hv.subprocess, "run", side_effect=run):
            hv.build_swift_app(self.fx.repo, {"head": self.fx.base}, f"sha:{self.fx.base}", scratch)
        wait = next((argv, kwargs) for argv, kwargs in calls if argv[1] == "wait")
        self.assertEqual(wait[0], ["/fake/cmux-ci", "wait", "--timeout", "4082", "job-p90"])
        self.assertEqual(wait[1]["timeout"], 4082 + 30)

    @_fork_case("PlanTest")
    def test_the_pool_metrics_come_from_the_configured_controller(self):
        seen = []

        class Answer(io.BytesIO):
            def __enter__(self):
                return self

            def __exit__(self, *exc):
                return False

        def urlopen(request, timeout):
            seen.append((request.full_url, timeout))
            return Answer(json.dumps({"metrics_24h": {"done": 4, "queue_p90": 1.0, "run_p90": 2.0}}).encode())

        config = Path(self.tmp.name) / "client.json"
        config.write_text(json.dumps({"controller": "http://controller.test:1/"}))
        with unittest.mock.patch.dict(os.environ, {"CMUX_CI_CONTROLLER": ""}), \
                unittest.mock.patch.object(hv, "FLEET_CLIENT_CONFIG", config), \
                unittest.mock.patch.object(hv.urllib.request, "urlopen", side_effect=urlopen):
            got = REAL_POOL_METRICS()
        self.assertEqual(got, {"done": 4, "queue_p90": 1.0, "run_p90": 2.0})
        self.assertEqual(seen, [("http://controller.test:1/v1/linux-pool", 10)])
        with unittest.mock.patch.dict(os.environ, {"CMUX_CI_CONTROLLER": "http://env.test:2"}), \
                unittest.mock.patch.object(hv.urllib.request, "urlopen", side_effect=OSError("down")):
            self.assertIsNone(REAL_POOL_METRICS())

    @_fork_case("PlanTest")
    def test_swift_app_fallback_uses_the_exact_dirty_working_tree(self):
        head = self.fx.change({"Packages/macOS/CmuxNext/Sources/CmuxNextApp/App.swift": "struct App { let x = 5 }\n"})
        (self.fx.repo / "Packages/macOS/CmuxNext/Sources/CmuxNextApp/App.swift").write_text("struct App { let x = 6 }\n")
        scratch = Path(self.tmp.name) / "scratch"
        calls = []

        def run(argv, **kwargs):
            calls.append((argv, kwargs))
            if argv[1:3] == ["build", "cmux"]:
                return subprocess.CompletedProcess(argv, 0, '{"id":"job-2"}\n', "")
            if argv[1] == "wait":
                return subprocess.CompletedProcess(argv, 0, "done\n", "")
            bundle = Path(argv[3]); app = bundle / "cmux DEV.app/Contents"
            app.mkdir(parents=True); (app / "Info.plist").write_bytes(b"plist")
            return subprocess.CompletedProcess(argv, 0, "", "")

        planned = {"head": head}
        with unittest.mock.patch.object(hv, "_ci_client", return_value="/fake/cmux-ci"), \
                unittest.mock.patch.object(hv, "resolve_tree", return_value=self.fx.repo), \
                unittest.mock.patch.object(hv.subprocess, "run", side_effect=run):
            hv.build_swift_app(self.fx.repo, planned, f"dir:{self.fx.repo}", scratch)
        self.assertIn("--working-tree", calls[0][0])
        self.assertNotIn("--ref", calls[0][0])
        self.assertEqual(calls[0][1]["cwd"], self.fx.repo)

    @_fork_case("PlanTest")
    def test_run_on_swift_uses_the_fleet_app_before_launch(self):
        self.assert_run_app_case(swift=True)

    @_fork_case("PlanTest")
    def test_run_without_swift_keeps_scratch_for_live_overlays(self):
        self.assert_run_app_case(swift=False)

    @_fork_case("PlanTest")
    def test_reusable_copy_only_when_nothing_of_the_last_try_stays(self):
        app = self.fake_app(self.fx.base)
        kept = {"try_from": str(app), "try_app": hv.app_info(app), "try_label": "cmux t", "try_layers": ["web"]}
        self.assertIsNone(hv.reusable_copy(kept, app, "cmux t", ["rust", "web"]))
        self.assertEqual(hv.reusable_copy(kept, app, "cmux t", ["rust"]), "the last try's web would stay")
        self.assertEqual(hv.reusable_copy({**kept, "try_from": "/other.app"}, app, "cmux t", ["web"]),
                         "another golden app")
        self.assertEqual(hv.reusable_copy({**kept, "try_app": {"built": "abc"}}, app, "cmux t", ["web"]),
                         "the golden app changed")
        self.assertEqual(hv.reusable_copy({k: v for k, v in kept.items() if k != "try_app"}, app, "cmux t",
                                          ["web"]), "the golden app changed")
        self.assertEqual(hv.reusable_copy(kept, app, "cmux u", ["web"]), "another label")

    @_fork_case("PlanTest")
    def test_a_second_run_reuses_the_kept_copy(self):
        self.assert_run_app_case(swift=False, kept=True)

    @_fork_case("PlanTest")
    def test_a_second_run_replaces_the_previous_owner(self):
        self.assert_run_app_case(swift=False, kept=True, owner_pid_env="4321", expected_owner_pid=4321)

    @_fork_case("PlanTest")
    def test_a_second_run_clears_an_invalid_owner(self):
        self.assert_run_app_case(swift=False, kept=True, owner_pid_env="2147483648")

    @_fork_case("PlanTest")
    def test_a_second_run_from_another_app_clones_afresh(self):
        self.assert_run_app_case(swift=False, kept=True, kept_from="/Applications/cmux OLD.app")

    @_fork_case("PlanTest")
    def test_a_second_run_into_a_running_copy_of_web_only_keeps_it_running(self):
        # goal team-dev-build-is-swap: a web-only re-try reloads the running copy's pages, no stop or relaunch.
        stops = self.assert_run_app_case(swift=False, kept=True, running=True)
        self.assertEqual(stops, [])

    @_fork_case("PlanTest")
    def test_a_second_run_into_a_running_copy_with_nothing_to_put_in_keeps_it_running(self):
        stops = self.assert_run_app_case(swift=False, kept=True, running=True, nothing=True)
        self.assertEqual(stops, [])

    @_fork_case("PlanTest")
    def test_a_second_run_into_a_stopped_copy_stops_and_launches_as_before(self):
        stops = self.assert_run_app_case(swift=False, kept=True, running=False)
        self.assertEqual(len(stops), 1)

    @_fork_case("PlanTest")
    def test_a_second_run_into_a_stopped_copy_with_nothing_to_put_in_launches_it(self):
        stops = self.assert_run_app_case(swift=False, kept=True, running=False, nothing=True)
        self.assertEqual(len(stops), 1)

    @_fork_case("PlanTest")
    def test_run_applies_rust_into_stopped_copy_before_launch(self):
        app = self.fake_app(self.fx.base)
        head = self.fx.change({"cmux-tui/crates/cmux-tui/src/lib.rs": "pub fn changed() {}\n"})
        order = []
        tmp = self.tmp.name

        class FakeSide:
            def __init__(self, name):
                self.name = name

            def exists(self):
                return False

            def run(self, *args, **kwargs):
                order.append(("side", args[0]))
                return "try-test: pid 123" if args[0] == "launch" else ""

            def remember(self, **fields):
                order.append(("remember", fields["try_layers"]))

            def socket(self):
                return "/tmp/try-test.sock"

            def app(self):
                return Path(tmp) / "try-test.app"

            def stop(self, keep_dev_server_of=None):
                order.append(("stop",))
                return []

        def fake_apply_rust(rules, planned, src_tree, side, scratch, given=None, head_binary=None,
                            restart_acpmux=True):
            order.append(("apply_rust", restart_acpmux))
            return {"how": "published tree build", "acpmux_left_on_old_build": []}

        with unittest.mock.patch.object(hv, "Side", FakeSide), \
                unittest.mock.patch.object(hv, "rules_for", return_value=self.fx.repo), \
                unittest.mock.patch.object(hv, "resolve_tree", return_value=None), \
                unittest.mock.patch.object(hv, "apply_rust", side_effect=fake_apply_rust), \
                unittest.mock.patch.object(hv, "control_socket", return_value="/tmp/try-test.sock"), \
                unittest.mock.patch.object(hv.sys, "platform", "darwin"):
            code, text = self.cli("run", "--source", f"sha:{head}", "--app", str(app),
                                  "--repo", str(self.fx.repo), "--side", "try-test")
        self.assertEqual(code, 0, text)
        self.assertEqual(order, [
            ("side", "make"),
            ("remember", ["rust"]),
            ("apply_rust", False),
            ("side", "launch"),
        ])

    @_fork_case("PlanTest")
    def test_run_does_not_launch_when_pre_launch_rust_apply_fails(self):
        app = self.fake_app(self.fx.base)
        head = self.fx.change({"cmux-tui/crates/cmux-tui/src/lib.rs": "pub fn broken() {}\n"})
        launched = []
        stopped = []
        tmp = self.tmp.name

        class FakeSide:
            def __init__(self, name):
                self.name = name

            def exists(self):
                return False

            def run(self, *args, **kwargs):
                if args[0] == "launch":
                    launched.append(args)
                return ""

            def remember(self, **fields):
                pass

            def app(self):
                return Path(tmp) / "try-test.app"

            def stop(self, keep_dev_server_of=None):
                stopped.append(self.name)
                return []

        with unittest.mock.patch.object(hv, "Side", FakeSide), \
                unittest.mock.patch.object(hv, "rules_for", return_value=self.fx.repo), \
                unittest.mock.patch.object(hv, "resolve_tree", return_value=None), \
                unittest.mock.patch.object(hv, "apply_rust", side_effect=hv.LookError("no published daemon")), \
                unittest.mock.patch.object(hv.sys, "platform", "darwin"):
            code, text = self.cli("run", "--source", f"sha:{head}", "--app", str(app),
                                  "--repo", str(self.fx.repo), "--side", "try-test")
        self.assertEqual(code, hv.EXIT_FAILED)
        self.assertEqual(launched, [])
        self.assertEqual(stopped, ["try-test"])
        self.assertIn("no published daemon", text)
        result = json.loads(text.strip().splitlines()[-1])
        self.assertIsNone(result["run_to_socket_s"])
        self.assertIsNone(result["run_to_apply_complete_s"])

    @_fork_case("PlanTest")
    def test_run_receipt_retains_socket_time_when_web_apply_fails(self):
        self.assert_run_app_case(swift=False, fail_overlay=True)

    def assert_run_app_case(self, swift, kept=False, kept_from=None, running=False, nothing=False,
                            owner_pid_env="", expected_owner_pid=None, fail_overlay=False):
        app = self.fake_app(self.fx.base)
        abi = app / hv.hot().APP_ABI
        abi.parent.mkdir(parents=True, exist_ok=True)
        abi.write_text('{"abi": 3}\n')
        files = {"webviews/src/app.tsx": "export const title = 'new'\n"}
        if swift:
            files["Packages/macOS/CmuxNext/Sources/CmuxNextApp/App.swift"] = "struct App { let x = 4 }\n"
        head = self.fx.base if nothing else self.fx.change(files)
        layers = [] if nothing else ["web"]
        built = Path(self.tmp.name) / "cmux DEV.app"
        (built / "Contents").mkdir(parents=True)
        calls = []
        stops = []
        clock_s = [100.0]

        tmp = self.tmp.name
        class FakeSide:
            def __init__(self, name):
                self.name = name

            def exists(self):
                return kept

            def state(self):
                return {"try_from": kept_from or str(app), "try_app": hv.app_info(app), "try_label": "cmux try-test",
                        "try_layers": layers, "owner_pid": 9876}

            def run(self, *args, **kwargs):
                calls.append(args)
                if args[0] == "make":
                    clock_s[0] += 4
                if args[0] == "launch":
                    clock_s[0] += 2
                return "try-test: pid 123" if args[0] == "launch" else ""

            def remember(self, **fields):
                calls.append(("remember", fields))

            def socket(self):
                return "/tmp/try-test.sock"

            def app(self):
                return Path(tmp) / "try-test.app"

            def stop(self, keep_dev_server_of=None):
                stops.append(keep_dev_server_of)
                return []

            def running_pid(self):
                return 123 if running else None

        scratch_paths = []

        def apply_overlay(rules, planned, src_tree, side, scratch, settle=True, kept=None, prefetch=None):
            self.assertIsInstance(scratch, Path)
            self.assertTrue(scratch.is_dir())
            (scratch / "overlay-input").write_text("payload")
            scratch_paths.append(scratch)
            clock_s[0] += 7
            if fail_overlay:
                raise hv.LookError("test overlay failed")
            return {"how": "test overlay"}

        def answer_socket(*args):
            clock_s[0] += 3
            return "/tmp/try-test.sock"

        with unittest.mock.patch.dict(os.environ, {"CMUX_HOT_VERIFY_LEAN_PLAN": "1"}), \
                unittest.mock.patch.object(hv, "time", wraps=hv.time) as clock, \
                unittest.mock.patch.object(hv, "Side", FakeSide), \
                unittest.mock.patch.object(hv, "build_swift_app", return_value=built) as app_build, \
                unittest.mock.patch.object(hv, "rules_for", return_value=self.fx.repo) as rules_for, \
                unittest.mock.patch.object(hv, "resolve_tree", return_value=None), \
                unittest.mock.patch.object(hv, "apply_web", side_effect=apply_overlay) as apply_web, \
                unittest.mock.patch.object(hv, "control_socket", side_effect=answer_socket), \
                unittest.mock.patch.dict(os.environ, {"CMUX_SIDE_TRY_OWNER_PID": owner_pid_env}), \
                unittest.mock.patch.object(hv.sys, "platform", "darwin"):
            clock.monotonic.side_effect = lambda: clock_s[0]
            code, text = self.cli("run", "--source", f"sha:{head}", "--app", str(app),
                                  "--repo", str(self.fx.repo), "--side", "try-test")
        result = json.loads(text.strip().splitlines()[-1])
        socket_s = 5 + (4 if any(call[0] == "make" for call in calls) else 0)
        self.assertEqual(result["run_to_socket_s"], socket_s)
        if fail_overlay:
            self.assertEqual(code, hv.EXIT_FAILED)
            self.assertIsNone(result["run_to_apply_complete_s"])
            self.assertIsNone(result["edit_to_live_s"])
            self.assertIn("test overlay failed", text)
            return stops
        self.assertEqual(code, 0)
        if nothing:
            rules_for.assert_not_called()
        else:
            rules_for.assert_called()
        apply_s = 0 if swift or nothing else 7
        self.assertEqual(result["run_to_apply_complete_s"], socket_s + apply_s)
        self.assertEqual(result["edit_to_live_s"], apply_s)
        self.assertLessEqual(result["run_to_apply_complete_s"], result["phases"]["total"])
        if swift:
            self.assertEqual(result["applied"]["app"]["how"], "fleet app build (re-sealed side instance)")
            self.assertEqual(calls[0][:3], ("make", "--from", str(built)))
            app_build.assert_called_once()
            apply_web.assert_not_called()
        elif kept and not kept_from:
            self.assertTrue(result["copy_reused"])
            self.assertEqual(result.get("copy_kept_running", False), running)
            self.assertIn("launch", [c[0] for c in calls])
            self.assertNotIn("make", [c[0] for c in calls])
            self.assertNotIn("remove", [c[0] for c in calls])
            self.assertEqual(calls[0][0], "remember")
            self.assertEqual(calls[0][1]["try_layers"], layers)
            self.assertEqual(calls[0][1]["owner_pid"], expected_owner_pid)
            self.assertEqual(apply_web.call_count, 0 if nothing else 1)
        elif kept:
            self.assertFalse(result["copy_reused"])
            self.assertEqual(result["remade_because"], "another golden app")
            self.assertEqual(calls[0][:2], ("remove", "--keep-sign-in"))
            self.assertNotIn("--force", calls[0], "a person's try may be refused")
            self.assertEqual(calls[1][:3], ("make", "--from", str(app)))
        else:
            self.assertEqual(calls[0][:3], ("make", "--from", str(app)))
            app_build.assert_not_called()
            apply_web.assert_called_once()
            self.assertFalse(scratch_paths[0].exists())
        return stops

    @_fork_case("PlanTest")
    def test_look_takes_a_prebuilt_fleet_app(self):
        src = Path(hv.__file__).read_text()
        self.assertIn('"--prebuilt-fleet-app"', src)
        self.assertIn('args.prebuilt_fleet_app', src)

    @_fork_case("PlanTest")
    def test_run_needs_an_app(self):
        code, _ = self.cli("run", "--source", f"dir:{self.fx.repo}", "--app", hv.NO_APP, "--repo", str(self.fx.repo),
                           "--side", "try-test")
        self.assertEqual(code, 2)

    @_fork_case("PlanTest")
    def test_extract_keeps_the_swapped_code_as_a_branch_and_a_patch(self):
        self.fx.git("checkout", "-q", "--detach", self.fx.base)
        app = self.fx.repo / "webviews/src/app.tsx"
        app.write_text("export const title = 'kept'\n")
        st = app.stat()
        os.utime(app, ns=(st.st_atime_ns, st.st_mtime_ns + 2_000_000_000))
        head = hv.resolve_source(self.fx.repo, f"dir:{self.fx.repo}")["head"]
        state = {"try_head": head, "try_fork": self.fx.base, "try_repo": str(self.fx.repo)}
        out = Path(self.tmp.name) / "kept.patch"
        with unittest.mock.patch.object(hv.Side, "exists", lambda side: True), \
                unittest.mock.patch.object(hv.Side, "state", lambda side: state):
            code, text = self.cli("extract", "--side", "try-test", "--out", str(out))
        self.assertEqual(code, 0)
        result = json.loads(text.strip().splitlines()[-1])
        self.assertEqual(result["branch"], "cmux-try/try-test")
        self.assertEqual(self.fx.git("rev-parse", "refs/heads/cmux-try/try-test"), head)
        self.assertEqual(result["files"], ["webviews/src/app.tsx"])
        self.assertIn("+export const title = 'kept'", out.read_text())
        self.assertEqual(self.fx.git("status", "--porcelain"), "M webviews/src/app.tsx")  # working tree as it was

    @_fork_case("PlanTest")
    def test_extract_without_a_run_is_a_usage_error(self):
        with unittest.mock.patch.object(hv.Side, "exists", lambda side: True), \
                unittest.mock.patch.object(hv.Side, "state", lambda side: {}):
            code, _ = self.cli("extract", "--side", "try-test")
        self.assertEqual(code, 2)

    @_fork_case("PlanTest")
    def test_stop_remove_deletes_the_copy(self):
        calls = []
        with unittest.mock.patch.object(hv.Side, "stop", lambda side: []), \
                unittest.mock.patch.object(hv.Side, "exists", lambda side: True), \
                unittest.mock.patch.object(hv.Side, "run", lambda side, *a, **k: calls.append(a) or ""):
            self.assertEqual(self.cli("stop", "--side", "try-test", "--remove")[0], 0)
            self.assertEqual(calls, [("remove",)])
            calls.clear()
            self.assertEqual(self.cli("stop", "--side", "try-test")[0], 0)
            self.assertEqual(calls, [])

    @_fork_case("PlanTest")
    def test_only_a_look_forces_its_copy_to_stop(self):
        """`cmux app try .` and its --stop are a person's: side-instance.sh may refuse while macOS asks to sign in."""
        calls = []
        with unittest.mock.patch.object(hv.Side, "exists", lambda side: True), \
                unittest.mock.patch.object(hv.Side, "state", lambda side: {}), \
                unittest.mock.patch.object(hv.Side, "remember", lambda side, **k: None), \
                unittest.mock.patch.object(hv.Side, "run", lambda side, *a, **k: calls.append(a) or ""):
            self.assertEqual(self.cli("stop", "--side", "try-test", "--remove")[0], 0)
            self.assertEqual(calls, [("stop",), ("remove",)])
            calls.clear()
            self.assertEqual(hv.Side("look").stop(force=True), [])
            self.assertEqual(calls, [("stop", "--force")])


class PublishOntoTreeTest(unittest.TestCase):
    """publish_onto_tree: the plan's onto tree pushed to a scratch branch and published by CI, with stubbed git/gh."""

    @classmethod
    def setUpClass(cls):
        if cls is PublishOntoTreeTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    ONTO = "2" * 40

    def setUp(self):
        self.calls: list[list[str]] = []
        self.refuse: str | None = None
        self.now = 0.0
        self.polls = 0

    def fake_run(self, argv, **kw):
        argv = [str(a) for a in argv]
        self.calls.append(argv)
        if self.refuse and self.refuse in argv:
            return subprocess.CompletedProcess(argv, 1, stdout="", stderr="error: refused\n")
        out = {"log": "2026-12-12T10:00:00+00:00\n", "commit-tree": "ab" * 20 + "\n"}.get(argv[1], "")
        return subprocess.CompletedProcess(argv, 0, stdout=out, stderr="")

    def publish(self, ready_after: int):
        def published(key):
            self.polls += 1
            return self.polls > ready_after
        def sleep(seconds):
            self.now += seconds
        return hv.publish_onto_tree(Path("/repo"), self.ONTO, "k" * 12, run=self.fake_run, published=published,
                                    sleep=sleep, clock=lambda: self.now)

    @_fork_case("PublishOntoTreeTest")
    def test_pushes_the_tree_to_a_scratch_branch_dispatches_and_waits(self):
        branch = self.publish(ready_after=3)
        self.assertEqual(branch, "scratch/hot-verify-" + "ab" * 6)
        verbs = [argv[1] for argv in self.calls]
        self.assertEqual(verbs, ["log", "commit-tree", "push", "workflow"])
        commit_tree = self.calls[1]
        self.assertEqual(commit_tree[2:5], [f"{self.ONTO}^{{tree}}", "-p", f"{self.ONTO}^"])
        push = self.calls[2]
        self.assertNotIn("--force", " ".join(push))
        self.assertEqual(push[-1], "ab" * 20 + ":refs/heads/" + branch)
        self.assertEqual(self.calls[3][3:], [hv.ONTO_PUBLISH_WORKFLOW, "-R", hv.ONTO_PUBLISH_REPO, "--ref", branch])

    @_fork_case("PublishOntoTreeTest")
    def test_an_already_published_tree_after_the_push_is_not_dispatched(self):
        self.publish(ready_after=0)
        self.assertNotIn("workflow", [argv[1] for argv in self.calls])

    @_fork_case("PublishOntoTreeTest")
    def test_a_refused_push_names_the_step(self):
        self.refuse = "push"
        with self.assertRaisesRegex(hv.LookError, "pushing it to scratch/hot-verify-"):
            self.publish(ready_after=0)

    @_fork_case("PublishOntoTreeTest")
    def test_the_wait_is_bounded(self):
        with self.assertRaisesRegex(hv.LookError, "was not published within"):
            self.publish(ready_after=10 ** 9)
        self.assertGreaterEqual(self.now, hv.ONTO_PUBLISH_WAIT_S)


class ApplyRustTest(unittest.TestCase):
    """apply_rust over a plan whose daemon is the change applied onto the app's commit (daemon_from)."""

    @classmethod
    def setUpClass(cls):
        if cls is ApplyRustTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    HEAD, ONTO = "1" * 40, "2" * 40

    class StubSide:
        def __init__(self, root: Path):
            self.root = root

        def app(self) -> Path:
            return self.root / "copy.app"

        def dir(self) -> Path:
            return self.root / "side"

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="hot-verify-apply-")
        self.root = Path(self.tmp.name)
        self.calls: list[list[str]] = []
        h = hv.hot()
        self.saved = h.published
        self.published = False
        h.published = lambda key: self.published
        self.publishes: list[tuple[str, str]] = []

    def publish(self, rules, onto, key):
        # The CI publish of the tree (publish_onto_tree), stubbed: the tree is then published.
        self.publishes.append((onto, key))
        self.published = True
        return "scratch/hot-verify-x"

    def tearDown(self):
        hv.hot().published = self.saved
        self.tmp.cleanup()

    def apply(self, planned: dict, src_tree: Path | None = None, binary: Path | None = None,
              head_binary: Path | None = None) -> dict:
        def run(argv, **kw):
            self.calls.append([str(a) for a in argv])
            return subprocess.CompletedProcess(argv, 0, stdout='{"phases": {}}\n', stderr="")
        with unittest.mock.patch.object(hv.subprocess, "run", run), \
                unittest.mock.patch.object(hv, "publish_onto_tree", self.publish), \
                unittest.mock.patch.object(hv.shutil, "which", lambda name: "/usr/bin/" + name):
            return hv.apply_rust(self.root, planned, src_tree, self.StubSide(self.root), self.root, binary,
                                 head_binary)

    @_fork_case("ApplyRustTest")
    def test_an_unpublished_head_takes_the_binary_built_from_the_head(self):
        # 2026-11-23: CI publishes no cmux-tui tree for a lane head, so a rust look of one failed on the fetch.
        built = self.root / "head-cmux-tui"
        applied = self.apply({"head": self.HEAD, "tree_key": "k"}, head_binary=built)
        (argv,) = self.calls
        self.assertIn(self.HEAD, argv)
        self.assertEqual(argv[argv.index("--binary") + 1], str(built))
        self.assertEqual(applied["how"], "given binary built from the head")

    @_fork_case("ApplyRustTest")
    def test_a_published_head_tree_wins_over_a_head_binary(self):
        self.published = True
        applied = self.apply({"head": self.HEAD, "tree_key": "k"}, head_binary=self.root / "head-cmux-tui")
        (argv,) = self.calls
        self.assertNotIn("--binary", argv)
        self.assertEqual(applied["how"], "published tree build")

    @_fork_case("ApplyRustTest")
    def test_a_head_binary_never_goes_in_for_a_daemon_onto_the_app(self):
        self.apply({"head": self.HEAD, "daemon_from": self.ONTO, "tree_key": "k"},
                   head_binary=self.root / "head-cmux-tui")
        (argv,) = self.calls
        self.assertIn(self.ONTO, argv)
        self.assertNotIn("--binary", argv)

    @_fork_case("ApplyRustTest")
    def test_an_unpublished_daemon_onto_the_app_is_published_by_ci_then_fetched(self):
        # #81136 on an agent Mac, 2026-12-12: every app try of a PR forked behind the NIGHTLY ended at "is not
        # published: build that commit's cmux-tui and pass it as --rust-binary". CI publishes that tree instead.
        planned = {"head": self.HEAD, "daemon_from": self.ONTO, "tree_key": "k"}
        applied = self.apply(planned)
        self.assertEqual(self.publishes, [(self.ONTO, "k")])
        (argv,) = self.calls
        self.assertIn(self.ONTO, argv)
        self.assertNotIn(self.HEAD, argv, "never the head's daemon")
        self.assertNotIn("--binary", argv)
        self.assertEqual(applied["how"], "published tree build of the change applied onto the app's commit")

    @_fork_case("ApplyRustTest")
    def test_a_published_daemon_onto_the_app_is_not_published_again(self):
        self.published = True
        self.apply({"head": self.HEAD, "daemon_from": self.ONTO, "tree_key": "k"})
        self.assertEqual(self.publishes, [])

    @_fork_case("ApplyRustTest")
    def test_a_given_binary_goes_in_for_the_commit_onto_the_app(self):
        binary = self.root / "cmux-tui"
        applied = self.apply({"head": self.HEAD, "daemon_from": self.ONTO, "tree_key": "k"}, binary=binary)
        (argv,) = self.calls
        self.assertIn(self.ONTO, argv)
        self.assertNotIn(self.HEAD, argv)
        self.assertEqual(argv[argv.index("--binary") + 1], str(binary))
        self.assertEqual(applied["how"], "given binary of the change applied onto the app's commit")

    @_fork_case("ApplyRustTest")
    def test_a_published_daemon_onto_the_app_is_fetched_by_its_commit(self):
        self.published = True
        self.apply({"head": self.HEAD, "daemon_from": self.ONTO, "tree_key": "k"})
        (argv,) = self.calls
        self.assertIn(self.ONTO, argv)
        self.assertNotIn("--binary", argv)

    @_fork_case("ApplyRustTest")
    def test_a_working_tree_is_not_built_for_a_daemon_onto_the_app(self):
        # A dir: source's working tree is the head's: building it would bring the skew back.
        tree = self.root / "tree"
        (tree / "cmux-tui").mkdir(parents=True)
        (tree / "cmux-tui/Cargo.toml").write_text("[workspace]\n")
        self.apply({"head": self.HEAD, "daemon_from": self.ONTO, "tree_key": "k"}, src_tree=tree)
        self.assertFalse(any(argv[0] == "cargo" for argv in self.calls))
        self.assertEqual(self.publishes, [(self.ONTO, "k")])

    @_fork_case("ApplyRustTest")
    def test_a_given_binary_without_daemon_from_is_refused(self):
        # Review: a binary the worker built for its plan's daemon_from, given to a look whose own plan has none,
        # would go in labelled as the head's daemon.
        with self.assertRaisesRegex(hv.LookError, "daemon_from"):
            self.apply({"head": self.HEAD, "tree_key": "k"}, binary=self.root / "cmux-tui")
        self.assertEqual(self.calls, [])

    @_fork_case("ApplyRustTest")
    def test_a_plan_without_daemon_from_applies_the_head_as_before(self):
        self.published = True
        self.apply({"head": self.HEAD, "tree_key": "k"})
        (argv,) = self.calls
        self.assertIn(self.HEAD, argv)

    @_fork_case("ApplyRustTest")
    def test_the_copy_s_acpmux_daemons_take_the_change_and_the_receipt_says_which(self):
        # 2026-11-21 hot-swap end to end: an acpmux change's look left the copy's acpmux daemon on the old build,
        # and the look's receipt kept only hot-apply's phases, so nothing said so.
        self.published = True
        left = [{"home": "/h/old", "pid": 7, "why": "its launch environment is unreadable"}]
        stdout = json.dumps({"phases": {"swap": 1.0}, "steps": {
            "rust": {"to": "x", "acpmux_left_on_old_build": left},
            "acpmux": [{"home": "/h/new", "from_pid": 5, "pid": 6}]}}) + "\n"

        def run(argv, **kw):
            self.calls.append([str(a) for a in argv])
            return subprocess.CompletedProcess(argv, 0, stdout=stdout, stderr="")
        with unittest.mock.patch.object(hv.subprocess, "run", run):
            applied = hv.apply_rust(self.root, {"head": self.HEAD, "tree_key": "k"}, None,
                                    self.StubSide(self.root), self.root)
        for planned in ({"head": self.HEAD, "tree_key": "k"}, {"head": self.HEAD, "daemon_from": self.ONTO,
                                                               "tree_key": "k"}):
            self.calls.clear()
            self.apply(planned)
            (argv,) = self.calls
            self.assertIn("--restart-acpmux", argv)
        self.assertEqual(applied["acpmux"], [{"home": "/h/new", "from_pid": 5, "pid": 6}])
        self.assertEqual(applied["acpmux_left_on_old_build"], left)
        self.assertEqual(applied["phases"], {"swap": 1.0})


class PublishedPullRequestWebTest(unittest.TestCase):
    """look --pr N: a pull request's web layer comes from the bundles CI published for its head."""

    @classmethod
    def setUpClass(cls):
        if cls is PublishedPullRequestWebTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    HEAD = "92019c2684f5a22820837a020c520a9122f57b5a"  # cmux#45917's head, on no branch once it merged
    KEY = "8c95ee2270c26fe36d1c127cdc1061570026b045223f1d160c23b4a7f9b316ff"

    def pointer(self, url):
        return {"head": self.HEAD, "key": self.KEY} if url.endswith("/pr/45917/latest.json") else None

    @_fork_case("PublishedPullRequestWebTest")
    def test_a_merged_head_on_no_branch_on_a_worker_with_no_bun_looks_from_its_published_layer(self):
        # 2026-11-18 own looks: cmux#45917 (cmux18) ended "is on no branch of origin" and cmux#46028 (cmux21)
        # "no bun here serves its webviews"; both heads' pointers named them. Neither check runs on that path.
        planned = {"head": self.HEAD, "pr": 45917, "layers": ["web"]}
        ran = []

        def run(argv, **_kw):
            ran.append(Path(argv[1] if argv[0] == "bash" else argv[0]).name)
            return subprocess.CompletedProcess(argv, 0, "", "")

        side = unittest.mock.Mock(env=lambda: {})
        with unittest.mock.patch.object(hv, "fetch_json", side_effect=self.pointer), \
                unittest.mock.patch.object(hv.shutil, "which", side_effect=AssertionError("asked for bun")), \
                unittest.mock.patch.object(hv, "git", side_effect=AssertionError("checked the branches")), \
                unittest.mock.patch.object(hv.subprocess, "run", side_effect=run), \
                unittest.mock.patch.object(hv, "fetch_bundles", side_effect=lambda key: ran.append("fetch") or Path("/b")), \
                unittest.mock.patch.object(hv.time, "sleep"):
            done = hv.apply_web(Path("/nonexistent"), planned, None, side, Path("/nonexistent"))
        self.assertEqual(set(done.pop("steps_ms")), {"key", "fetch", "install"})
        self.assertEqual(done, {"how": "published bundles", "key": self.KEY})
        self.assertEqual(ran, ["fetch", "web-overlay.sh"])

    @_fork_case("PublishedPullRequestWebTest")
    def test_a_squash_merged_head_with_no_published_layer_is_landed_code_not_a_fork(self):
        # cmux#62289 (2026-11-27): head 19e26fb9 is an ancestor of nothing once squashed and its branch is deleted,
        # so apply_web raised "is on no branch of origin" and the look kept only the default scene.
        planned = {"head": self.HEAD, "pr": 62289}

        def run(argv, **_kw):
            if "ls-remote" in argv:
                return subprocess.CompletedProcess(argv, origin_exit, "", "")
            if "merge-base" in argv:
                return subprocess.CompletedProcess(argv, 1, "", "")
            if "log" in argv:
                return subprocess.CompletedProcess(argv, 0, "Fix hat deck (#62289)\n", "")
            return subprocess.CompletedProcess(argv, 0, "", "")

        side = unittest.mock.Mock(env=lambda: {}, state=lambda: {})
        side.name = "side"  # the pooled web tree's folder (web_checkout's pool)
        with unittest.mock.patch.object(hv, "published_web_key", return_value=None), \
                unittest.mock.patch.object(hv.shutil, "which", return_value="/bin/bun"), \
                unittest.mock.patch.object(hv, "base_tip", return_value="origin/feat-cmux-next"), \
                unittest.mock.patch.object(hv, "web_checkout", return_value=Path("/tree")), \
                unittest.mock.patch.object(hv, "free_port", return_value=1), \
                unittest.mock.patch.object(hv.subprocess, "run", side_effect=run):
            for origin_exit in (0, 128):
                with self.subTest(origin_exit=origin_exit):
                    done = hv.apply_web(Path("/nonexistent"), planned, None, side, Path("/nonexistent"))
                    self.assertEqual(done["how"], "dev server")

    @_fork_case("PublishedPullRequestWebTest")
    def test_untrusted_head_distinguishes_failed_origin_query_from_no_branches(self):
        planned = {"head": self.HEAD, "pr": 62289}

        def run(argv, **_kw):
            if "ls-remote" in argv:
                return subprocess.CompletedProcess(argv, origin_exit, "", origin_stderr)
            return subprocess.CompletedProcess(argv, 1 if "merge-base" in argv else 0, "", "")

        side = unittest.mock.Mock(env=lambda: {})
        with unittest.mock.patch.object(hv, "published_web_key", return_value=None), \
                unittest.mock.patch.object(hv.shutil, "which", return_value="/bin/bun"), \
                unittest.mock.patch.object(hv, "base_tip", return_value="origin/feat-cmux-next"), \
                unittest.mock.patch.object(hv, "web_checkout") as web_checkout, \
                unittest.mock.patch.object(hv.subprocess, "run", side_effect=run):
            for origin_exit, origin_stderr, reason in (
                (0, "", "is on no branch of origin"),
                (128, "fatal: could not read from private origin", "could not list origin branches"),
            ):
                with self.subTest(origin_exit=origin_exit):
                    with self.assertRaisesRegex(hv.LookError, reason) as error:
                        hv.apply_web(Path("/nonexistent"), planned, None, side, Path("/nonexistent"))
                    self.assertNotIn("private origin", str(error.exception))
            web_checkout.assert_not_called()

    @_fork_case("PublishedPullRequestWebTest")
    def test_stop_ends_a_dev_server_still_starting_before_server_off(self):
        side = hv.Side("t")
        order = []
        with unittest.mock.patch.object(hv.Side, "exists", return_value=True), \
                unittest.mock.patch.object(hv.Side, "state", return_value={"dev_server": True,
                                                                           "dev_server_starter_pid": 99}), \
                unittest.mock.patch.object(hv.Side, "env", return_value={}), \
                unittest.mock.patch.object(hv.Side, "run", return_value=""), \
                unittest.mock.patch.object(hv.Side, "remember") as remember, \
                unittest.mock.patch.object(hv, "starting_dev_server", return_value=True), \
                unittest.mock.patch.object(hv.os, "killpg", side_effect=lambda pid, sig: order.append(("kill", pid))), \
                unittest.mock.patch.object(hv.subprocess, "run",
                                           side_effect=lambda argv, **_kw: order.append(tuple(argv[2:4]))):
            self.assertEqual(side.stop(), [])
        self.assertEqual(order, [("kill", 99), ("server", "off")])
        self.assertIsNone(remember.call_args.kwargs["dev_server_starter_pid"])

    @_fork_case("PublishedPullRequestWebTest")
    def test_a_pointer_for_another_head_is_not_used(self):
        planned = {"head": "1" * 40, "pr": 45917}
        with unittest.mock.patch.object(hv, "fetch_json", side_effect=self.pointer), \
                unittest.mock.patch.object(hv.hot(), "web_key", return_value="f" * 64):
            self.assertIsNone(hv.published_web_key(Path("/nonexistent"), planned))


NIGHTLY_FEED_XML = """<?xml version="1.0" encoding="utf-8"?>
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0"
     xmlns:cmux="https://cmux.com/xml-namespaces/cmux"><channel>
<item><title>1.0.0-nightly.2</title><sparkle:shortVersionString>1.0.0-nightly.2</sparkle:shortVersionString>
<enclosure url="https://files-next.cmux.com/nightly-next/n2.dmg" length="1" type="application/octet-stream"/>
<cmux:sourceCommit>{nightly}</cmux:sourceCommit></item>
<item><title>no commit</title><enclosure url="https://files-next.cmux.com/nightly-next/n0.dmg"/></item>
</channel></rss>"""
TIP_FEED_XML = """<?xml version="1.0" standalone="yes"?>
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0"><channel>
<item><title>1.0.0-tip.9</title><sparkle:shortVersionString>1.0.0-tip.9</sparkle:shortVersionString>
<sparkle:fullReleaseNotesLink>https://github.com/manaflow-ai/cmux/commit/{tip}</sparkle:fullReleaseNotesLink>
<enclosure url="https://files.cmux.com/nightly-next/tip/t9.dmg" length="1" type="application/octet-stream"/></item>
<item><title>plain http</title>
<sparkle:fullReleaseNotesLink>https://github.com/manaflow-ai/cmux/commit/{tip}</sparkle:fullReleaseNotesLink>
<enclosure url="http://example.com/t.dmg"/></item>
</channel></rss>"""


class ZigProvisionTest(unittest.TestCase):
    # goal team-dev-build-is-swap, probe row 2026-11-29 01:37Z: the head's cmux-tui tree was unpublished, app try
    # built it here, and the probe Mac had no Zig 0.17: "LookError: cargo build cmux-tui: ... Install it with ...".

    @classmethod
    def setUpClass(cls):
        if cls is ZigProvisionTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    UNMET = ("error: ghostty-vt-sys@0.1.0: ghostty-next pins Zig 0.17.0 (build.zig.zon minimum_zig_version) and no "
             "zig of that series was found. Tried:\n  zig: 0.16.0\n Install it with `ZIG_FORCE_LOCAL_INSTALL=1 "
             "ZIG_INSTALL_ROOT=$HOME/.local/zig-ci GHOSTTY_ZIG_SOURCE=ghostty-next scripts/install-zig-ci.sh`")

    def tree(self):
        held = tempfile.TemporaryDirectory()
        self.addCleanup(held.cleanup)
        root = Path(held.name)
        (root / "scripts").mkdir()
        (root / "scripts/install-zig-ci.sh").write_text("#!/bin/bash\n")
        return root

    def runner(self, answers):
        calls = []

        def run(argv, **kw):
            calls.append((argv, kw))
            code, err = answers.pop(0)
            return subprocess.CompletedProcess(argv, code, "", err)
        return run, calls

    @_fork_case("ZigProvisionTest")
    def test_a_build_missing_the_pinned_zig_installs_it_and_builds_once_more(self):
        tree = self.tree()
        run, calls = self.runner([(101, self.UNMET), (0, "installed"), (0, "")])
        with unittest.mock.patch.dict(os.environ, {"GITHUB_ENV": "/x", "GITHUB_PATH": "/y"}):
            binary, zig_s = hv.cargo_build_daemon(tree, run=run)
        self.assertEqual(binary, tree / "cmux-tui/target/release/cmux-tui")
        self.assertIsInstance(zig_s, float)
        self.assertEqual([c[0][0] for c in calls], ["cargo", "bash", "cargo"])
        env = calls[1][1]["env"]
        self.assertEqual(env["ZIG_FORCE_LOCAL_INSTALL"], "1")
        self.assertEqual(env["GHOSTTY_ZIG_SOURCE"], "ghostty-next")
        self.assertTrue(env["ZIG_INSTALL_ROOT"].endswith(".local/zig-ci"))
        self.assertNotIn("GITHUB_ENV", env)
        self.assertNotIn("GITHUB_PATH", env)
        self.assertEqual(calls[1][1]["timeout"], hv.ZIG_PROVISION_S)

    @_fork_case("ZigProvisionTest")
    def test_a_build_that_needs_no_zig_installs_nothing(self):
        run, calls = self.runner([(0, "")])
        _, zig_s = hv.cargo_build_daemon(self.tree(), run=run)
        self.assertIsNone(zig_s)
        self.assertEqual(len(calls), 1)

    @_fork_case("ZigProvisionTest")
    def test_another_build_error_is_not_retried(self):
        run, calls = self.runner([(101, "error[E0308]: mismatched types")])
        with self.assertRaisesRegex(hv.LookError, "cargo build cmux-tui"):
            hv.cargo_build_daemon(self.tree(), run=run)
        self.assertEqual(len(calls), 1)

    @_fork_case("ZigProvisionTest")
    def test_a_failed_or_slow_install_says_so_and_builds_no_more(self):
        run, calls = self.runner([(101, self.UNMET), (1, "download failed")])
        with self.assertRaisesRegex(hv.LookError, "install-zig-ci.sh exited 1"):
            hv.cargo_build_daemon(self.tree(), run=run)
        self.assertEqual(len(calls), 2)

        def slow(argv, **kw):
            if argv[0] == "bash":
                raise subprocess.TimeoutExpired(argv, kw["timeout"])
            return subprocess.CompletedProcess(argv, 101, "", self.UNMET)
        with self.assertRaisesRegex(hv.LookError, "ran past"):
            hv.cargo_build_daemon(self.tree(), run=slow)


class WebTreeCratesTest(unittest.TestCase):
    """A look's web tree carries every cmux-tui crate a webviews generator builds. bun install runs
    gen-github-refs-wasm.mjs, which reads cmux-tui/crates/cmux-github-refs; WEB_SPARSE left out all of
    cmux-tui/crates/, so the look of cmux#78138 died at `ENOENT: scandir .../cmux-github-refs/src` (2026-12-10)
    and its githubRefs.wasm.ts (gitignored, generated) could never exist in a look's tree."""

    @classmethod
    def setUpClass(cls):
        if cls is WebTreeCratesTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    def generator_crates(self) -> list[str]:
        crates = set()
        for script in sorted((HERE.parents[2] / "webviews" / "scripts").rglob("*.mjs")):
            crates.update(re.findall(r"""join\(\s*tui\s*,\s*["']crates["']\s*,\s*["']([^"']+)["']""", script.read_text()))
        return sorted(crates)

    @_fork_case("WebTreeCratesTest")
    def test_every_crate_a_webviews_generator_builds_is_in_the_look_tree(self):
        crates = self.generator_crates()
        self.assertIn("cmux-github-refs", crates)  # the detector still finds the generator's crate
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            repo = tmp / "repo"
            files = {"webviews/package.json": "{}", "cmux-tui/rust-toolchain.toml": "[toolchain]\n"}
            files.update({f"cmux-tui/crates/{c}/src/lib.rs": "\n" for c in crates})
            files.update({f"cmux-tui/crates/{c}/Cargo.toml": "[package]\n" for c in crates})
            for rel, text in files.items():
                (repo / rel).parent.mkdir(parents=True, exist_ok=True)
                (repo / rel).write_text(text)
            git_fixture_env.init_repo(repo, "-q")
            env = git_fixture_env.fixture_env({**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t",
                                               "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t"})
            for argv in (["add", "-A"], ["commit", "-qm", "head"]):
                subprocess.run(["git", "-C", str(repo), *argv], check=True, capture_output=True, env=env)
            head = subprocess.run(["git", "-C", str(repo), "rev-parse", "HEAD"], check=True, capture_output=True,
                                  text=True).stdout.strip()
            real = subprocess.run

            def run(argv, *a, **k):  # web-bundle-key.py (absent here) names no extra input
                if any(str(arg).endswith("web-bundle-key.py") for arg in argv):
                    return subprocess.CompletedProcess(argv, 0, "", "")
                return real(argv, *a, **k)
            self.addCleanup(hv.HELD.close)  # before the call: a raise must not leave its locks held
            with unittest.mock.patch.object(hv.subprocess, "run", side_effect=run):
                tree = hv.web_checkout(repo, head, tmp / "scratch")
            for c in crates:
                self.assertTrue((tree / f"cmux-tui/crates/{c}/src/lib.rs").exists(), f"{c} is not in the look's tree")
            self.assertTrue((tree / "cmux-tui/rust-toolchain.toml").exists())


    @_fork_case("WebTreeCratesTest")
    def test_the_generator_builds_the_crate_from_the_look_trees_files(self):
        # The crate alone is not enough when the generator builds through the cmux-tui workspace: cargo loads every
        # member manifest (~240 crates the look's tree leaves out) and the wasm is never written (cmux#79800 review).
        gen = (HERE.parents[2] / "webviews" / "scripts" / "gen-github-refs-wasm.mjs").read_text()
        workspace = re.search(r"""["']--manifest-path["']\s*,\s*join\(\s*tui\s*,\s*["']Cargo\.toml["']\s*\)""", gen)
        self.assertIsNone(workspace, "gen-github-refs-wasm.mjs builds through the workspace manifest a look's tree cannot load")


class RecycledCheckoutTest(unittest.TestCase):
    """rules_root and web_checkout move an existing worktree to the new commit instead of writing a new tree: fseventsd
    counts every file a fresh checkout writes (2026-12-01)."""

    @classmethod
    def setUpClass(cls):
        if cls is RecycledCheckoutTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    def make_repo(self, root: Path) -> tuple[Path, list[str]]:
        repo = root / "repo"
        repo.mkdir()
        env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
               "GIT_COMMITTER_EMAIL": "t@t"}
        def run(*a):
            return subprocess.run(["git", "-C", str(repo), *a], check=True, capture_output=True, text=True,
                                  env=env).stdout.strip()
        git_fixture_env.init_repo(repo)
        (repo / ".gitignore").write_text("node_modules/\n")
        heads = []
        for n in range(3):
            (repo / "scripts/ci").mkdir(parents=True, exist_ok=True)
            (repo / "webviews").mkdir(exist_ok=True)
            (repo / hv.ROUTE).write_text(f"# {n}\n")
            (repo / "other.txt").write_text(f"{n}\n")
            (repo / "webviews/bun.lock").write_text("a\n" if n < 2 else "b\n")  # the third head changes the lockfile
            run("add", "-A")
            run("commit", "-qm", str(n))
            heads.append(run("rev-parse", "HEAD"))
        return repo, heads

    def setUp(self):
        self.addCleanup(hv.HELD.close)  # the in-use and pool locks a call takes for the rest of the process

    def rules_trees(self, repo: Path, heads: list[str], sparse=None) -> list[Path]:
        """rules_root for each head in turn, as separate processes: each one's locks go when it ends."""
        trees = []
        for n, head in enumerate(heads):
            with unittest.mock.patch.object(hv, "base_tip", return_value=head), \
                    unittest.mock.patch.object(hv, "RULES_SPARSE", sparse[n] if sparse else hv.RULES_SPARSE):
                trees.append(hv.rules_root(repo))
            hv.HELD.close()
            os.utime(trees[-1], (len(trees) * 1000, len(trees) * 1000))
        return trees

    def web(self, *args, **kw) -> Path:
        """web_checkout with web-bundle-key.py (absent from the test repo) naming no extra input."""
        real = subprocess.run

        def run(argv, *a, **k):
            if any(str(arg).endswith("web-bundle-key.py") for arg in argv):
                return subprocess.CompletedProcess(argv, 0, "", "")
            return real(argv, *a, **k)
        with unittest.mock.patch.object(hv, "WEB_SPARSE", ["/*"]), \
                unittest.mock.patch.object(hv.subprocess, "run", side_effect=run):
            return hv.web_checkout(*args, **kw)

    def other_fd_lock(self, path: Path, how: int):
        """PATH locked from another open file, as another process's look or rules read would hold it."""
        path.parent.mkdir(parents=True, exist_ok=True)
        held = open(path, "a")
        self.addCleanup(held.close)
        hv.fcntl.flock(held, how | hv.fcntl.LOCK_NB)

    @_fork_case("RecycledCheckoutTest")
    def test_rules_trees_for_the_same_tip_use_their_own_git_objects(self):
        with tempfile.TemporaryDirectory() as tmp, \
                unittest.mock.patch.dict(os.environ, {"CMUX_HOT_VERIFY_CACHE": str(Path(tmp) / "cache")}):
            root = Path(tmp)
            repo, heads = self.make_repo(root)
            clone = root / "clone"
            git_fixture_env.clone_repo(str(repo), str(clone), "--no-local", cwd=root)
            (clone / "other.txt").write_text("only in the clone\n")
            hv.git(clone, "add", "other.txt")
            hv.git(clone, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "clone head")
            clone_head = hv.git(clone, "rev-parse", "HEAD")
            with unittest.mock.patch.object(hv, "base_tip", return_value=heads[-1]):
                first = hv.rules_root(repo)
                second = hv.rules_root(clone)
            self.assertTrue(hv.same_store(first, repo))
            self.assertTrue(hv.same_store(second, clone))
            self.assertTrue(hv.has_commit(second, clone_head))
            self.assertFalse(hv.has_commit(first, clone_head))

    @_fork_case("RecycledCheckoutTest")
    def test_rules_tree_is_recreated_when_its_git_directory_is_replaced(self):
        with tempfile.TemporaryDirectory() as tmp, \
                unittest.mock.patch.dict(os.environ, {"CMUX_HOT_VERIFY_CACHE": str(Path(tmp) / "cache")}):
            root = Path(tmp)
            repo, heads = self.make_repo(root)
            tree = self.rules_trees(repo, heads[-1:])[0]
            repo.rename(root / "original")
            git_fixture_env.clone_repo(str(root / "original"), str(repo), "--no-local", cwd=root)
            new_tree = self.rules_trees(repo, heads[-1:])[0]
            self.assertEqual(new_tree, tree)
            self.assertTrue(hv.same_store(new_tree, repo))
            self.assertEqual((new_tree / hv.ROUTE).read_text(), "# 2\n")
            self.assertEqual(hv.git(new_tree, "rev-parse", "HEAD"), heads[-1])

    @_fork_case("RecycledCheckoutTest")
    def test_rules_root_reuses_the_oldest_tree_for_a_third_tip(self):
        with tempfile.TemporaryDirectory() as tmp, \
                unittest.mock.patch.dict(os.environ, {"CMUX_HOT_VERIFY_CACHE": str(Path(tmp) / "cache")}):
            repo, heads = self.make_repo(Path(tmp))
            trees = self.rules_trees(repo, heads)
            self.assertTrue(trees[2].name.startswith(f"{heads[2]}-"))
            self.assertEqual((trees[2] / hv.ROUTE).read_text(), "# 2\n")
            self.assertFalse(trees[0].exists())
            self.assertTrue(trees[1].exists())

    @_fork_case("RecycledCheckoutTest")
    def test_a_recycled_rules_tree_takes_todays_sparse_patterns(self):
        # Side effect 3: a tree made under older RULES_SPARSE kept them after `worktree move` + checkout.
        with tempfile.TemporaryDirectory() as tmp, \
                unittest.mock.patch.dict(os.environ, {"CMUX_HOT_VERIFY_CACHE": str(Path(tmp) / "cache")}):
            repo, heads = self.make_repo(Path(tmp))
            old, new = ["/scripts/"], ["/scripts/", "/other.txt"]
            trees = self.rules_trees(repo, heads, sparse=[old, old, new])
            self.assertFalse((trees[1] / "other.txt").exists())
            self.assertFalse(trees[0].exists())  # the third tree is the first one, moved
            self.assertEqual((trees[2] / "other.txt").read_text(), "2\n")

    @_fork_case("RecycledCheckoutTest")
    def test_a_rules_tree_another_process_reads_is_never_moved_or_removed(self):
        # Side effect 4: rules_root's flock covered the move, not the callers reading a tree after it returned.
        with tempfile.TemporaryDirectory() as tmp, \
                unittest.mock.patch.dict(os.environ, {"CMUX_HOT_VERIFY_CACHE": str(Path(tmp) / "cache")}):
            repo, heads = self.make_repo(Path(tmp))
            trees = self.rules_trees(repo, heads[:2])
            self.other_fd_lock(hv.rules_use(trees[0].parent, trees[0].name), hv.fcntl.LOCK_SH)
            trees += self.rules_trees(repo, heads[2:])
            self.assertEqual((trees[0] / hv.ROUTE).read_text(), "# 0\n")
            self.assertFalse(trees[1].exists())  # the oldest tree no one reads went to the new tip
            self.assertEqual((trees[2] / hv.ROUTE).read_text(), "# 2\n")

    @_fork_case("RecycledCheckoutTest")
    def test_web_checkout_moves_a_pooled_tree_without_the_last_heads_leftovers(self):
        # Side effect 2: a plain checkout carried edits to tracked files and left untracked files for the next head.
        with tempfile.TemporaryDirectory() as tmp:
            repo, heads = self.make_repo(Path(tmp))
            pool, scratch = Path(tmp) / "pool", Path(tmp) / "s"
            first = self.web(repo, heads[0], scratch, pool)
            (first / "marker").write_text("x")
            (first / "other.txt").write_text("edited\n")
            (first / "webviews/node_modules").mkdir()
            second = self.web(repo, heads[1], scratch, pool)
            self.assertEqual(first, second)
            self.assertFalse((second / "marker").exists())
            self.assertEqual((second / "other.txt").read_text(), "1\n")
            self.assertTrue((second / "webviews/node_modules").is_dir())  # same lockfile: the packages stay

    @_fork_case("RecycledCheckoutTest")
    def test_a_head_with_another_lockfile_gets_its_packages_again(self):
        # Side effect 2: web-overlay.sh installs only when node_modules is missing, so a moved tree kept the old ones.
        with tempfile.TemporaryDirectory() as tmp:
            repo, heads = self.make_repo(Path(tmp))
            pool, scratch = Path(tmp) / "pool", Path(tmp) / "s"
            first = self.web(repo, heads[1], scratch, pool)
            (first / "webviews/node_modules").mkdir()
            with unittest.mock.patch.object(hv.shutil, "which", return_value=None):
                third = self.web(repo, heads[2], scratch, pool)
            self.assertFalse((third / "webviews/node_modules").exists())  # the dev server's start installs anew
            installs = []
            (third / "webviews/node_modules").mkdir()
            real = subprocess.run
            with unittest.mock.patch.object(hv.shutil, "which", return_value="/bin/bun"), \
                    unittest.mock.patch.object(hv.subprocess, "run", side_effect=lambda argv, *a, **k: (
                        installs.append((argv, k.get("cwd"))) or subprocess.CompletedProcess(argv, 0, "", ""))
                    if argv[0] == "bun" else real(argv, *a, **k)):
                hv.refresh_packages(third, heads[0], heads[2])
            self.assertEqual(installs, [(["bun", "install", "--frozen-lockfile"], third / "webviews")])

    @_fork_case("RecycledCheckoutTest")
    def test_a_pooled_tree_a_dev_server_still_serves_is_not_moved(self):
        # Side effect 1: a kept or --watch dev server serves the pooled tree's files; moving it changes its head.
        with tempfile.TemporaryDirectory() as tmp:
            repo, heads = self.make_repo(Path(tmp))
            pool, scratch = Path(tmp) / "pool", Path(tmp) / "s"
            first = self.web(repo, heads[0], scratch, pool)
            state = {"dev_server_tree": str(first), "dev_server_port": 5173, "dev_server_head": heads[0]}
            with unittest.mock.patch.object(hv, "dev_server_answers", return_value=True):
                second = self.web(repo, heads[1], scratch, pool, state)
            self.assertEqual(second, scratch / "web-tree")
            self.assertEqual((first / "other.txt").read_text(), "0\n")
            self.assertEqual((second / "other.txt").read_text(), "1\n")
            with unittest.mock.patch.object(hv, "dev_server_answers", return_value=False):
                self.assertEqual(self.web(repo, heads[1], Path(tmp) / "s2", pool, state), first)

    @_fork_case("RecycledCheckoutTest")
    def test_another_look_of_the_side_holding_the_pool_gets_a_scratch_tree(self):
        # Side effect 4: two looks of one side could check out two heads in one pooled tree at once.
        with tempfile.TemporaryDirectory() as tmp:
            repo, heads = self.make_repo(Path(tmp))
            pool, scratch = Path(tmp) / "pool", Path(tmp) / "s"
            self.other_fd_lock(pool / ".lock", hv.fcntl.LOCK_EX)
            tree = self.web(repo, heads[0], scratch, pool)
            self.assertEqual(tree, scratch / "web-tree")
            self.assertFalse((pool / "web-tree").exists())

    @_fork_case("RecycledCheckoutTest")
    def test_a_pooled_trees_dev_server_is_kept_only_for_its_own_head(self):
        # Side effect 1: the pooled path is the same for every head, so the path alone named the wrong head's server.
        with tempfile.TemporaryDirectory() as tmp, \
                unittest.mock.patch.dict(os.environ, {"CMUX_HOT_VERIFY_CACHE": tmp}), \
                unittest.mock.patch.object(hv, "dev_server_answers", return_value=True):
            tree = Path(tmp) / "web-trees/side/web-tree"
            state = {"dev_server_tree": str(tree), "dev_server_port": 5173, "dev_server_head": "a" * 40}
            self.assertEqual(hv.kept_dev_server(state, tree, "a" * 40), 5173)
            self.assertIsNone(hv.kept_dev_server(state, tree, "b" * 40))
            self.assertIsNone(hv.kept_dev_server(state, tree))
            # A person's own checkout: its path is its identity (its server serves its files live).
            own = {**state, "dev_server_tree": "/tree"}
            self.assertEqual(hv.kept_dev_server(own, Path("/tree"), "b" * 40), 5173)


class KeptWebTest(unittest.TestCase):
    # goal team-dev-build-is-swap, probe run 46182881121 (2026-11-28): a repeat `app try dir:` of the same tree
    # read apply 9.1 s, hashing the tree and copying in the bundles phase A had put into the same copy.

    @classmethod
    def setUpClass(cls):
        if cls is KeptWebTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    HEAD = "59518be6c8a5142d5ae42f49f1ef09175bf40340"
    TREE = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
    KEY = "8c95ee2270c26fe36d1c127cdc1061570026b045223f1d160c23b4a7f9b316ff"

    def side(self):
        remembered = []
        return unittest.mock.Mock(env=lambda: {}, remember=lambda **kw: remembered.append(kw)), remembered

    @_fork_case("KeptWebTest")
    def test_a_reused_copy_holding_this_trees_bundles_takes_no_key_and_no_install(self):
        side, remembered = self.side()
        kept = {"how": "published bundles", "key": self.KEY, "tree": self.TREE}
        with unittest.mock.patch.object(hv, "git", return_value=self.TREE), \
                unittest.mock.patch.object(hv, "tree_web_key", side_effect=AssertionError("hashed the tree")), \
                unittest.mock.patch.object(hv.subprocess, "run", side_effect=AssertionError("installed again")), \
                unittest.mock.patch.object(hv, "start_dev_server_behind", return_value=7) as behind:
            done = hv.apply_web(Path("/rules"), {"head": self.HEAD}, Path("/tree"), side, Path("/s"), settle=False,
                                kept=kept)
        self.assertEqual(done["key"], self.KEY)
        self.assertEqual(done["dev_server_starter_pid"], 7)
        self.assertIn("reused", done)
        behind.assert_called_once()
        self.assertEqual(remembered, [])

    @_fork_case("KeptWebTest")
    def test_another_tree_or_no_kept_apply_installs_and_records_the_tree(self):
        for kept in (None, {"how": "published bundles", "key": self.KEY, "tree": "0" * 40},
                     {"how": "dev server", "tree": self.TREE}):
            side, remembered = self.side()
            ran = []

            def run(argv, **_kw):
                ran.append(Path(argv[1] if argv[0] == "bash" else argv[0]).name)
                return subprocess.CompletedProcess(argv, 0, "", "")
            with unittest.mock.patch.object(hv, "git", return_value=self.TREE), \
                    unittest.mock.patch.object(hv, "tree_web_key", return_value=self.KEY), \
                    unittest.mock.patch.object(hv, "fetch_bundles", return_value=Path("/b")), \
                    unittest.mock.patch.object(hv.subprocess, "run", side_effect=run), \
                    unittest.mock.patch.object(hv, "start_dev_server_behind", return_value=None):
                done = hv.apply_web(Path("/rules"), {"head": self.HEAD}, Path("/tree"), side, Path("/s"),
                                    settle=False, kept=kept)
            self.assertNotIn("reused", done)
            self.assertEqual(ran, ["web-overlay.sh"])
            self.assertEqual(remembered, [{"web_applied": None},
                                          {"web_applied": {"how": "published bundles", "key": self.KEY,
                                                           "tree": self.TREE}}])

    @_fork_case("KeptWebTest")
    def test_a_look_never_reuses(self):
        side, _ = self.side()
        kept = {"how": "published bundles", "key": self.KEY, "tree": self.TREE}
        with unittest.mock.patch.object(hv, "git", side_effect=AssertionError("read the tree")), \
                unittest.mock.patch.object(hv.shutil, "which", return_value=None):
            with self.assertRaises(hv.LookError):
                hv.apply_web(Path("/rules"), {"head": self.HEAD}, Path("/tree"), side, Path("/s"), kept=kept)


class WebPrefetchTest(unittest.TestCase):
    # goal team-dev-build-is-swap, team-dev-build-swap row of probe run 49038764636 (2026-12-12): apply 3.4 s of a
    # 7.3 s swap, the key and the 22 MB bundle fetch read in turn after a 0.7 s plan.

    @classmethod
    def setUpClass(cls):
        if cls is WebPrefetchTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    HEAD = "59518be6c8a5142d5ae42f49f1ef09175bf40340"
    KEY = "8c95ee2270c26fe36d1c127cdc1061570026b045223f1d160c23b4a7f9b316ff"

    def setUp(self):
        self.dir = Path(tempfile.mkdtemp())
        self.addCleanup(lambda: __import__("shutil").rmtree(self.dir, ignore_errors=True))

    def side(self):
        return unittest.mock.Mock(env=lambda: {}, remember=lambda **kw: None)

    @_fork_case("WebPrefetchTest")
    def test_the_apply_takes_the_prefetched_key_and_bundles(self):
        tree = self.dir / "tree"
        tree.mkdir()
        with unittest.mock.patch.object(hv, "published_tree_key", return_value=self.KEY), \
                unittest.mock.patch.object(hv, "fetch_bundles", return_value=Path("/b")) as fetched:
            prefetch = hv.WebPrefetch(tree)
            prefetch.thread.join(10)
        self.assertEqual(fetched.call_count, 1)
        ran = []

        def run(argv, **_kw):
            ran.append(argv)
            return subprocess.CompletedProcess(argv, 0, "", "")
        (tree / "scripts/cmux-next").mkdir(parents=True)
        (tree / "scripts/cmux-next/web-bundle-key.py").write_text("")
        with unittest.mock.patch.object(hv, "git", return_value="0" * 40), \
                unittest.mock.patch.object(hv, "published_tree_key", side_effect=AssertionError("read the key again")), \
                unittest.mock.patch.object(hv, "fetch_bundles", side_effect=AssertionError("fetched again")), \
                unittest.mock.patch.object(hv.subprocess, "run", side_effect=run), \
                unittest.mock.patch.object(hv, "start_dev_server_behind", return_value=None):
            done = hv.apply_web(Path("/rules"), {"head": self.HEAD}, tree, self.side(), Path("/s"), settle=False,
                                prefetch=prefetch)
        self.assertEqual(done["key"], self.KEY)
        self.assertEqual(ran[0][:4], ["bash", str(hv.HERE / "web-overlay.sh"), "install", "/b"])
        self.assertTrue({"key", "fetch", "waited", "install"} <= set(done["steps_ms"]), done["steps_ms"])

    @_fork_case("WebPrefetchTest")
    def test_no_published_pointer_hashes_without_reading_the_pointers_again(self):
        tree = self.dir / "tree"
        (tree / "scripts/cmux-next").mkdir(parents=True)
        (tree / "scripts/cmux-next/web-bundle-key.py").write_text("")
        with unittest.mock.patch.object(hv, "published_tree_key", return_value=None):
            prefetch = hv.WebPrefetch(tree)
            prefetch.thread.join(10)
        with unittest.mock.patch.object(hv, "published_tree_key", side_effect=AssertionError("read again")), \
                unittest.mock.patch.object(hv, "tree_source_key", return_value=None) as hashed:
            self.assertIsNone(hv.tree_web_key(tree, cheap=prefetch.key))
        hashed.assert_called_once()

    @_fork_case("WebPrefetchTest")
    def test_a_failed_prefetch_or_another_tree_is_not_taken(self):
        tree = self.dir / "tree"
        tree.mkdir()
        with unittest.mock.patch.object(hv, "published_tree_key", side_effect=OSError("offline")):
            prefetch = hv.WebPrefetch(tree)
            prefetch.thread.join(10)
        self.assertIsInstance(prefetch.error, OSError)
        self.assertIsNone(prefetch.take(self.dir))
        self.assertIsNone(hv.WebPrefetch(None).take(tree))
        self.assertIs(prefetch.take(tree), prefetch)

    def serve(self, files: dict[str, bytes]):
        import http.server
        import threading

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):  # noqa: N802
                body = files.get(self.path)
                self.send_response(200 if body is not None else 404)
                self.end_headers()
                if body is not None:
                    self.wfile.write(body)

            def log_message(self, *_args):
                pass
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True).start()
        self.addCleanup(server.shutdown)
        return f"http://127.0.0.1:{server.server_port}"

    def published(self, key: str, sha: str | None = None) -> dict[str, bytes]:
        import hashlib
        out = self.dir / "out"
        (out / "webviews/dist").mkdir(parents=True)
        (out / "webviews/dist/index.html").write_text("<html>")
        archive = self.dir / "a.tar.gz"
        hv.bundle_archive_module().pack(str(out), str(archive))
        data = archive.read_bytes()
        real = hashlib.sha256(data).hexdigest()
        name = f"web-bundles-{real}.tar.gz"
        manifest = json.dumps({"schema": 1, "key": key, "archive": name, "sha256": sha or real}).encode()
        return {f"/{key}/manifest.json": manifest, f"/{key}/{name}": data}

    @_fork_case("WebPrefetchTest")
    def test_fetch_bundles_unpacks_a_checked_archive_in_process(self):
        base = self.serve(self.published(self.KEY))
        cache = self.dir / "cache"
        with unittest.mock.patch.object(hv, "WEB_BASE", base), \
                unittest.mock.patch.dict(os.environ, {"CMUX_HOT_VERIFY_CACHE": str(cache)}), \
                unittest.mock.patch.object(hv.subprocess, "run", side_effect=AssertionError("spawned")):
            got = hv.fetch_bundles(self.KEY)
            self.assertEqual(got, cache / "web-bundles" / self.KEY)
            self.assertEqual((got / "webviews/dist/index.html").read_text(), "<html>")
            self.assertEqual(json.loads((got / ".manifest.json").read_text())["key"], self.KEY)
            self.assertEqual(hv.fetch_bundles(self.KEY), got)
        self.assertEqual(sorted(p.name for p in got.parent.iterdir()), [self.KEY], "no stage or archive left")

    @_fork_case("WebPrefetchTest")
    def test_fetch_bundles_refuses_a_bad_sha_and_says_unpublished(self):
        base = self.serve(self.published(self.KEY, sha="0" * 64))
        cache = self.dir / "cache"
        with unittest.mock.patch.object(hv, "WEB_BASE", base), \
                unittest.mock.patch.dict(os.environ, {"CMUX_HOT_VERIFY_CACHE": str(cache)}):
            with self.assertRaisesRegex(hv.LookError, "sha256"):
                hv.fetch_bundles(self.KEY)
            with self.assertRaisesRegex(hv.LookError, "no bundle published"):
                hv.fetch_bundles("e" * 64)
            with self.assertRaisesRegex(hv.LookError, "bad key"):
                hv.fetch_bundles("../x")
        self.assertEqual(list((cache / "web-bundles").iterdir()), [], "a failed fetch leaves nothing")


class KeptDevServerTest(unittest.TestCase):
    # goal team-dev-build-is-swap, probe run 46229652160 (2026-11-29, first run after a Nightly update): no published
    # bundles for the head, so both tries applied a dev server; the repeat try started it again (apply 9.3 s).

    @classmethod
    def setUpClass(cls):
        if cls is KeptDevServerTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    TREE = Path("/tree")

    @_fork_case("KeptDevServerTest")
    def test_kept_only_for_the_same_checkout_while_it_answers(self):
        state = {"dev_server_tree": str(self.TREE), "dev_server_port": 5173}
        with unittest.mock.patch.object(hv, "dev_server_answers", return_value=True):
            self.assertEqual(hv.kept_dev_server(state, self.TREE), 5173)
            self.assertIsNone(hv.kept_dev_server(state, Path("/other")))
            self.assertIsNone(hv.kept_dev_server(state, None))
            self.assertIsNone(hv.kept_dev_server({}, self.TREE))
        with unittest.mock.patch.object(hv, "dev_server_answers", return_value=False):
            self.assertIsNone(hv.kept_dev_server(state, self.TREE))

    @_fork_case("KeptDevServerTest")
    def test_a_run_reuses_the_kept_server_port_and_records_a_new_one(self):
        remembered, ran = [], []
        side = unittest.mock.Mock(env=lambda: {}, remember=lambda **kw: remembered.append(kw),
                                  state=lambda: {"dev_server_tree": str(self.TREE), "dev_server_port": 5173})

        def run(argv, **_kw):
            ran.append(argv)
            return subprocess.CompletedProcess(argv, 0, "", "")
        with unittest.mock.patch.object(hv, "tree_web_key", return_value=None), \
                unittest.mock.patch.object(hv.shutil, "which", return_value="/bin/bun"), \
                unittest.mock.patch.object(hv, "widen_sparse"), \
                unittest.mock.patch.object(hv, "dev_server_answers", return_value=True), \
                unittest.mock.patch.object(hv, "free_port", side_effect=AssertionError("a new port")), \
                unittest.mock.patch.object(hv.subprocess, "run", side_effect=run):
            done = hv.apply_web(Path("/rules"), {"head": "a" * 40}, self.TREE, side, Path("/s"), settle=False)
        self.assertEqual(done["port"], 5173)
        self.assertIn("reused", done)
        served = [argv for argv in ran if argv[0] == "bash" and Path(argv[1]).name == "web-overlay.sh"]
        self.assertEqual(len(served), 1)
        self.assertEqual(served[0][-1], "5173")
        self.assertIn({"dev_server_tree": str(self.TREE), "dev_server_port": 5173, "dev_server_head": "a" * 40},
                      remembered)


class GoldenCopyTest(unittest.TestCase):
    """`cmux app try .` copied only the installed NIGHTLY: a checkout at the feat-cmux-next tip exited 3 against a
    nightly 354 commits behind it whose app FFI pin the commits since had moved (2026-11-18). `run --pick` takes the
    nearest published build the tree goes into instead."""

    @classmethod
    def setUpClass(cls):
        if cls is GoldenCopyTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="hot-verify-golden-")
        self.root = Path(self.tmp.name)
        self.fx = Fixture(self.root)
        self.c1 = self.fx.commit({"docs/notes.md": "one\n"}, "c1", parent=self.fx.base)
        self.c2 = self.fx.commit({"docs/notes.md": "two\n"}, "c2")
        self.fx.git("push", "-q", "origin", f"{self.c2}:refs/heads/feat-cmux-next")
        self.fx.git("fetch", "-q", "origin")
        self.ahead = self.fx.commit({"docs/notes.md": "three\n"}, "after the tree")

    def tearDown(self):
        self.tmp.cleanup()

    def feeds(self, nightly: str, tip: str):
        texts = {hv.NIGHTLY_FEED: NIGHTLY_FEED_XML.format(nightly=nightly), hv.TIP_FEED: TIP_FEED_XML.format(tip=tip)}
        return unittest.mock.patch.object(hv, "fetch_text", side_effect=texts.get)

    @_fork_case("GoldenCopyTest")
    def test_feeds_name_their_commits_both_ways(self):
        nightly = hv.appcast_builds(NIGHTLY_FEED_XML.format(nightly="abc1234"), "nightly")
        self.assertEqual([(b["commit"], b["label"]) for b in nightly], [("abc1234", "1.0.0-nightly.2")])
        tip = hv.appcast_builds(TIP_FEED_XML.format(tip="d" * 40), "tip")
        self.assertEqual([b["url"] for b in tip], ["https://files.cmux.com/nightly-next/tip/t9.dmg"])
        self.assertEqual(hv.appcast_builds("not xml", "tip"), [])

    @_fork_case("GoldenCopyTest")
    def test_candidates_are_nearest_first_and_never_ahead_of_the_tree(self):
        with self.feeds(self.fx.base, self.c1), unittest.mock.patch.object(hv, "cmux_ci", return_value=None):
            found = hv.golden_candidates(self.fx.repo, self.c2, None, [])
        self.assertEqual([(b["kind"], b["commit"], b["behind"]) for b in found],
                         [("tip", self.c1, 1), ("nightly", self.fx.base, 2)])
        with self.feeds(self.ahead, self.c1), unittest.mock.patch.object(hv, "cmux_ci", return_value=None):
            found = hv.golden_candidates(self.fx.repo, self.c2, self.c1, [])
        self.assertEqual(found, [], "a build after the tree and the installed app's commit are not candidates")

    @_fork_case("GoldenCopyTest")
    def test_a_nightly_wins_a_tie_with_a_dev_build(self):
        with self.feeds(self.c1, self.c1[:9]), unittest.mock.patch.object(hv, "cmux_ci", return_value=None):
            found = hv.golden_candidates(self.fx.repo, self.c2, None, [])
        self.assertEqual([b["kind"] for b in found], ["nightly"], "the same commit is one candidate")

    @_fork_case("GoldenCopyTest")
    def test_the_nearest_finished_fleet_build(self):
        tool = self.root / "cmux-ci"
        jobs = {self.c1: [{"kind": "cmux", "state": "running", "artifact": "sha256:x", "id": "j0"},
                          {"kind": "cmux", "state": "done", "artifact": "sha256:y", "id": "j1", "tag": "ahead-c1"}]}
        tool.write_text("#!/usr/bin/env python3\nimport json, sys\n"
                        f"jobs = {json.dumps(jobs)}\nprint(json.dumps(jobs.get(sys.argv[3], [])))\n")
        tool.chmod(0o755)
        with unittest.mock.patch.object(hv, "cmux_ci", return_value=str(tool)):
            found = hv.fleet_build(self.fx.repo, self.c2, [])
        self.assertEqual(found, {"kind": "fleet", "commit": self.c1, "job": "j1", "label": "ahead-c1"})

    @_fork_case("GoldenCopyTest")
    def test_pick_keeps_the_installed_app_when_it_fits_and_moves_off_it_when_it_does_not(self):
        app = self.root / "cmux NIGHTLY.app"
        (app / "Contents").mkdir(parents=True)
        (app / "Contents/Info.plist").write_bytes(b"")

        def fake_plan(repo, source, the_app, base):
            commit = base or self.fx.base
            return {"head": self.c2, "base": commit, "fork": commit, "layers": ["rust"],
                    "needs_build": commit != self.c1 or self.fit_installed is False and the_app is not None,
                    "build": {} if commit == self.c1 else {"Rust the app links (FFI)": ["pin"]}, "notes": []}

        self.fit_installed = False
        found = [{"kind": "nightly", "commit": self.fx.base, "behind": 2, "identity": "nightly", "label": "n"},
                 {"kind": "fleet", "commit": self.c1, "behind": 1, "identity": "dev", "label": "ahead", "job": "j"}]
        with unittest.mock.patch.object(hv, "plan", side_effect=fake_plan), \
                unittest.mock.patch.object(hv, "golden_candidates", return_value=found):
            chosen = hv.pick_golden(self.fx.repo, "dir:.", app)
        self.assertEqual((chosen["kind"], chosen["commit"], chosen["job"]), ("fleet", self.c1, "j"))
        self.assertIn("1 commit behind", chosen["why"])
        self.assertIn("needs one (Rust the app links (FFI))", chosen["why"])
        self.assertEqual(len(chosen["tried"]), 2)
        with unittest.mock.patch.object(hv, "plan", side_effect=fake_plan), \
                unittest.mock.patch.object(hv, "golden_candidates", return_value=found[:1]):
            chosen = hv.pick_golden(self.fx.repo, "dir:.", app)
        self.assertEqual(chosen["kind"], "installed")
        self.assertTrue(chosen["plan"]["needs_build"])
        self.assertTrue(chosen["why"].startswith("no published build takes this tree"))

    @_fork_case("GoldenCopyTest")
    def test_a_fleet_dev_build_is_stamped_with_its_commit(self):
        import plistlib
        app = self.root / "cmux DEV ahead.app"
        (app / "Contents").mkdir(parents=True)
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": "com.cmuxterm.app.debug.x"}))
        hv.stamp_commit(app, self.c1)
        self.assertEqual(hv.app_info(app)["commit"], self.c1)
        hv.stamp_commit(app, self.c2)
        self.assertEqual(hv.app_info(app)["commit"], self.c1, "a commit the app names is kept")

    @_fork_case("GoldenCopyTest")
    def test_apply_web_sleeps_for_no_page_reload(self):
        # A look waits for the reload on the window's own pixels (Repaint), never a fixed sleep in apply_web.
        tree = self.root / "tree"
        (tree / "webviews").mkdir(parents=True)
        side = unittest.mock.Mock(env=lambda: {})
        ok = subprocess.CompletedProcess([], 0, "", "")
        for settle, waits in ((False, []), (True, [])):
            slept = []
            with unittest.mock.patch.object(hv.shutil, "which", return_value="/bin/bun"), \
                    unittest.mock.patch.object(hv.subprocess, "run", return_value=ok), \
                    unittest.mock.patch.object(hv.time, "sleep", side_effect=slept.append):
                done = hv.apply_web(self.fx.repo, {"head": self.c2}, tree, side, self.root, settle=settle)
            self.assertEqual(done["how"], "dev server")
            self.assertEqual(slept, waits)

    @_fork_case("GoldenCopyTest")
    def test_a_run_of_a_checkout_whose_web_is_published_takes_the_bundles_and_starts_its_server_behind(self):
        """team-dev-build-is-swap cut 3: `cmux app try dir:CHECKOUT` of a clone CI published the web of waits for
        no cold dev server; the server still starts, unwaited, so later edits hot reload."""
        tree = self.root / "tree"
        (tree / "scripts/cmux-next").mkdir(parents=True)
        (tree / "scripts/cmux-next/web-bundle-key.py").write_text("")
        key = "c" * 64
        cache = self.root / "cache"
        (cache / "web-bundles" / key).mkdir(parents=True)
        (cache / "web-bundles" / key / ".manifest.json").write_text("{}")
        side = unittest.mock.Mock(env=lambda: {}, name="t")
        side.name = "t"
        ran, slept = [], []

        def run(argv, **_kw):
            ran.append(Path(argv[1] if argv[0] in (sys.executable, "bash") else argv[0]).name)
            return subprocess.CompletedProcess(argv, 0, key + "\n" if argv[0] == sys.executable else "", "")

        with unittest.mock.patch.dict(os.environ, {"CMUX_HOT_VERIFY_CACHE": str(cache)}), \
                unittest.mock.patch.object(hv, "fetch_json", return_value={"key": key}), \
                unittest.mock.patch.object(hv.shutil, "which", return_value="/bin/bun"), \
                unittest.mock.patch.object(hv.subprocess, "run", side_effect=run), \
                unittest.mock.patch.object(hv.subprocess, "Popen") as popen, \
                unittest.mock.patch.object(hv.time, "sleep", side_effect=slept.append):
            popen.return_value.pid = 4242
            done = hv.apply_web(self.fx.repo, {"head": self.c2}, tree, side, self.root, settle=False)
        self.assertEqual(set(done.pop("steps_ms")), {"key", "fetch", "install"})
        self.assertEqual(done, {"how": "published bundles", "key": key, "dev_server_starter_pid": 4242})
        # The leading git is kept_web's `rev-parse HEAD^{tree}` (on the base since the kept-bundles apply fix): the
        # tree id the apply records for a repeat try. Not added by the kept dev server change.
        self.assertEqual(ran, ["git", "web-bundle-key.py", "web-overlay.sh"], "the cached bundles are not fetched again")
        self.assertEqual(slept, [])
        self.assertEqual(popen.call_args.args[0][:5], ["bash", str(hv.HERE / "web-overlay.sh"), "server", "--local", "--worktree"])
        side.remember.assert_any_call(dev_server=True)
        side.remember.assert_called_with(dev_server_starter_pid=4242)

    @_fork_case("GoldenCopyTest")
    def test_a_repeat_try_of_an_unchanged_checkout_keys_its_web_once(self):
        """team-dev-build-swap 2026-11-28 22:01Z: the timed re-try of an unchanged checkout re-hashed its whole web
        (apply 9.1 s against a 5 s budget). A clean tree's key is kept by HEAD; an edit keys the tree again."""
        tree = self.root / "keyed"
        (tree / "scripts/cmux-next").mkdir(parents=True)
        counter = self.root / "keyed-runs"
        script = tree / "scripts/cmux-next/web-bundle-key.py"
        script.write_text(
            "import hashlib, pathlib, sys\n"
            f"with open({str(counter)!r}, 'a') as f: f.write('x')\n"
            "root = pathlib.Path(sys.argv[1])\n"
            "print(hashlib.sha256((root / 'webviews/page.ts').read_bytes()).hexdigest())\n")
        (tree / "webviews").mkdir()
        (tree / "webviews/page.ts").write_text("one\n")
        git_fixture_env.init_repo(tree)
        subprocess.run(["git", "-C", str(tree), "add", "-A"], check=True)
        subprocess.run(["git", "-C", str(tree), "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "c"],
                       check=True)
        runs = lambda: len(counter.read_text()) if counter.exists() else 0
        with unittest.mock.patch.dict(os.environ, {"CMUX_HOT_VERIFY_CACHE": str(self.root / "cache")}), \
                unittest.mock.patch.object(hv, "fetch_json", return_value={"published": True}):
            first = hv.tree_web_key(tree)
            self.assertRegex(first, r"^[0-9a-f]{64}$")
            self.assertEqual(hv.tree_web_key(tree), first)
            self.assertEqual(runs(), 1, "the unchanged tree was keyed again")
            (tree / "webviews/page.ts").write_text("two\n")
            edited = hv.tree_web_key(tree)
            self.assertNotEqual(edited, first)
            self.assertEqual(hv.tree_web_key(tree), edited)
            self.assertEqual(runs(), 3, "an edited tree is keyed every time")
            (tree / "webviews/page.ts").write_text("one\n")
            (tree / "webviews/new.ts").write_text("untracked\n")
            hv.tree_web_key(tree)
            self.assertEqual(runs(), 4, "an untracked file keys the tree again")

    @_fork_case("GoldenCopyTest")
    def test_a_clean_published_commit_reads_its_key_from_head_pointer(self):
        """team-dev-build-swap 2026-12-07: web-bundle-key.py --source took 6-11 s for a landed commit against a 5 s
        budget. A clean checkout of a commit CI published reads head/<sha>.json in one fetch and hashes nothing; an
        edited tree, or a pointer naming another commit, is hashed as before."""
        tree = self.root / "pointed"
        (tree / "scripts/cmux-next").mkdir(parents=True)
        counter = self.root / "pointed-runs"
        (tree / "scripts/cmux-next/web-bundle-key.py").write_text(
            f"with open({str(counter)!r}, 'a') as f: f.write('x')\nprint('{'e' * 64}')\n")
        (tree / "webviews").mkdir()
        (tree / "webviews/page.ts").write_text("one\n")
        git_fixture_env.init_repo(tree)
        subprocess.run(["git", "-C", str(tree), "add", "-A"], check=True)
        subprocess.run(["git", "-C", str(tree), "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "c"],
                       check=True)
        head = subprocess.run(["git", "-C", str(tree), "rev-parse", "HEAD"], capture_output=True, text=True,
                              check=True).stdout.strip()
        runs = lambda: len(counter.read_text()) if counter.exists() else 0
        asked = []

        def published(url, timeout=60):
            asked.append((url, timeout))
            if url.endswith(f"/head/{head}.json"):
                return {"schema": 1, "head": pointed_head, "key": "f" * 64}
            return {"published": True}
        pointed_head = head
        with unittest.mock.patch.dict(os.environ, {"CMUX_HOT_VERIFY_CACHE": str(self.root / "cache")}), \
                unittest.mock.patch.object(hv, "fetch_json", side_effect=published):
            self.assertEqual(hv.tree_web_key(tree), "f" * 64)
            self.assertEqual(runs(), 0, "a published head was hashed")
            self.assertEqual(asked, [(f"{hv.WEB_BASE}/head/{head}.json", hv.HEAD_KEY_SECONDS)])
            pointed_head = "0" * 40
            self.assertEqual(hv.tree_web_key(tree), "e" * 64)
            self.assertEqual(runs(), 1, "a pointer naming another commit was trusted")
            pointed_head = head
            (tree / "webviews/page.ts").write_text("two\n")
            asked.clear()
            self.assertEqual(hv.tree_web_key(tree), "e" * 64)
            self.assertFalse([u for u, _ in asked if "/head/" in u], "an edited tree asked for its head's key")
            with unittest.mock.patch.dict(os.environ, {"CMUX_WEB_BUN_VERSION": "9.9.9"}):
                (tree / "webviews/page.ts").write_text("one\n")
                self.assertIsNone(hv.head_web_key(tree))

    @_fork_case("GoldenCopyTest")
    def test_an_unshipped_edit_reads_the_last_bundle_input_commits_key(self):
        """team-dev-build-swap probe run 48491866490, 2026-12-10: a webviews benchmark fixture edited on the Nightly's
        commit (which changed no bundle input, so CI wrote no head pointer for it) hashed the tree, found no manifest
        and cold-started a dev server: apply 18.5 s. The newest first-parent commit that changed a bundle input is
        read instead, when the tree differs from it only in tests, benchmarks and their fixtures."""
        tree = self.root / "unshipped"
        (tree / "scripts/cmux-next").mkdir(parents=True)
        (tree / ".github/workflows").mkdir(parents=True)
        counter = self.root / "unshipped-runs"
        (tree / "scripts/cmux-next/web-bundle-key.py").write_text(
            f"with open({str(counter)!r}, 'a') as f: f.write('x')\nprint('{'e' * 64}')\n")
        (tree / hv.WEB_PUBLISH_WORKFLOW).write_text(
            "on:\n  push:\n    branches: [feat-cmux-next]\n    paths:\n      - \"webviews/**\"\n"
            "      # a comment\n\n      - \"schemas/settings/**\"\n  workflow_dispatch:\n")
        (tree / "webviews/bench").mkdir(parents=True)
        (tree / "webviews/page.ts").write_text("one\n")
        (tree / "webviews/bench/fixture.json").write_text("{}\n")
        (tree / "README.md").write_text("one\n")
        git_fixture_env.init_repo(tree)

        def commit(message):
            subprocess.run(["git", "-C", str(tree), "add", "-A"], check=True)
            subprocess.run(["git", "-C", str(tree), "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm",
                            message], check=True)
            return subprocess.run(["git", "-C", str(tree), "rev-parse", "HEAD"], capture_output=True, text=True,
                                  check=True).stdout.strip()
        base = commit("web")
        (tree / "README.md").write_text("two\n")
        head = commit("not web")
        runs = lambda: len(counter.read_text()) if counter.exists() else 0
        asked = []

        def published(url, timeout=60):
            asked.append(url)
            if url.endswith(f"/head/{base}.json"):
                return {"schema": 1, "head": base, "key": "f" * 64}
            return None
        with unittest.mock.patch.dict(os.environ, {"CMUX_HOT_VERIFY_CACHE": str(self.root / "cache")}), \
                unittest.mock.patch.object(hv, "fetch_json", side_effect=published):
            self.assertEqual(hv.tree_web_key(tree), "f" * 64, "a clean commit that changed no bundle input")
            self.assertEqual(runs(), 0)
            self.assertIn(f"{hv.WEB_BASE}/head/{head}.json", asked)
            (tree / "webviews/bench/fixture.json").write_text('{"marker": 1}\n')
            (tree / "webviews/bench/new.json").write_text("{}\n")
            (tree / "webviews/page.test.ts").write_text("test\n")
            self.assertEqual(hv.tree_web_key(tree), "f" * 64, "benchmark and test edits ship nothing")
            self.assertEqual(runs(), 0)
            (tree / "webviews/page.ts").write_text("two\n")
            self.assertIsNone(hv.tree_web_key(tree), "a shipped edit takes the hashed key")
            self.assertEqual(runs(), 1)
            (tree / "webviews/page.ts").write_text("one\n")
            (tree / "webviews/shipped.ts").write_text("new\n")
            self.assertIsNone(hv.unshipped_edit_key(tree), "an untracked shipped file")
            (tree / "webviews/shipped.ts").unlink()
            with unittest.mock.patch.dict(os.environ, {"CMUX_WEB_BUN_VERSION": "9.9.9"}):
                self.assertIsNone(hv.unshipped_edit_key(tree))
            (tree / hv.WEB_PUBLISH_WORKFLOW).write_text(
                "on:\n  push:\n    paths:\n      - \"webviews/**\"\n      - \"!webviews/x/**\"\n")
            commit("a negation")
            self.assertIsNone(hv.unshipped_edit_key(tree), "a path list this reader does not know trusts nothing")

    @_fork_case("GoldenCopyTest")
    def test_a_squash_merged_commit_with_no_head_pointer_reads_its_pr_layer(self):
        """team-dev-build-swap 23:40Z 2026-12-09: 0a84d075c9db (#78374) landed before head/<sha>.json existed, so
        its re-try hashed the tree (about 5 s of a 7.2 s apply). Its PR's merged layer, pr/78374/latest.json, names
        it as head with its key: that is read instead. A layer naming another commit is not trusted."""
        tree = self.root / "squashed"
        (tree / "scripts/cmux-next").mkdir(parents=True)
        counter = self.root / "squashed-runs"
        (tree / "scripts/cmux-next/web-bundle-key.py").write_text(
            f"with open({str(counter)!r}, 'a') as f: f.write('x')\nprint('{'e' * 64}')\n")
        (tree / "webviews").mkdir()
        (tree / "webviews/page.ts").write_text("one\n")
        git_fixture_env.init_repo(tree)
        subprocess.run(["git", "-C", str(tree), "add", "-A"], check=True)
        subprocess.run(["git", "-C", str(tree), "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm",
                        "Update NEXT WebView esbuild (#78374)"], check=True)
        head = subprocess.run(["git", "-C", str(tree), "rev-parse", "HEAD"], capture_output=True, text=True,
                              check=True).stdout.strip()
        runs = lambda: len(counter.read_text()) if counter.exists() else 0
        asked = []
        layer = {"head": head}

        def published(url, timeout=60):
            asked.append((url, timeout))
            if url.endswith("/pr/78374/latest.json"):
                return {"schema": 1, "head": layer["head"], "merge": layer["head"], "key": "d" * 64,
                        "state": "merged"}
            if "/head/" in url:
                return None
            return {"published": True}
        with unittest.mock.patch.dict(os.environ, {"CMUX_HOT_VERIFY_CACHE": str(self.root / "cache")}), \
                unittest.mock.patch.object(hv, "fetch_json", side_effect=published):
            self.assertEqual(hv.tree_web_key(tree), "d" * 64)
            self.assertEqual(runs(), 0, "a squash-merged commit with a published PR layer was hashed")
            self.assertEqual(sorted(asked), sorted([(f"{hv.WEB_BASE}/head/{head}.json", hv.HEAD_KEY_SECONDS),
                                                    (f"{hv.WEB_BASE}/pr/78374/latest.json", hv.HEAD_KEY_SECONDS)]))
            layer["head"] = "0" * 40
            self.assertEqual(hv.tree_web_key(tree), "e" * 64)
            self.assertEqual(runs(), 1, "a PR layer naming another commit was trusted")

    @_fork_case("GoldenCopyTest")
    def test_a_look_of_a_checkout_keeps_its_dev_server_first(self):
        tree = self.root / "tree"
        (tree / "webviews").mkdir(parents=True)
        side = unittest.mock.Mock(env=lambda: {})
        ok = subprocess.CompletedProcess([], 0, "", "")
        with unittest.mock.patch.object(hv, "tree_web_key", side_effect=AssertionError("keyed the tree")), \
                unittest.mock.patch.object(hv.shutil, "which", return_value="/bin/bun"), \
                unittest.mock.patch.object(hv.subprocess, "run", return_value=ok), \
                unittest.mock.patch.object(hv.time, "sleep"):
            self.assertEqual(hv.apply_web(self.fx.repo, {"head": self.c2}, tree, side, self.root)["how"], "dev server")

    @_fork_case("GoldenCopyTest")
    def test_an_edited_or_unpublished_checkout_web_is_served_by_its_dev_server(self):
        tree = self.root / "tree"
        (tree / "scripts/cmux-next").mkdir(parents=True)
        (tree / "scripts/cmux-next/web-bundle-key.py").write_text("")
        done = subprocess.CompletedProcess([], 0, "d" * 64 + "\n", "")
        with unittest.mock.patch.object(hv.subprocess, "run", return_value=done), \
                unittest.mock.patch.object(hv, "fetch_json", return_value=None):
            self.assertIsNone(hv.tree_web_key(tree))
        self.assertIsNone(hv.tree_web_key(self.root / "no-script"))

    @_fork_case("GoldenCopyTest")
    def test_no_published_daemon_and_no_cargo_says_so(self):
        """A fleet Mac (2026-11-19) has no cargo, and the tree's daemon was not published: hot-apply said only
        `exited 1: apply 4.0 s: key 3.2, plan 0.4, fetch 0.3`."""
        tree = self.root / "tree"
        (tree / "cmux-tui").mkdir(parents=True)
        side = unittest.mock.Mock(app=lambda: self.root / "copy.app", dir=lambda: self.root)
        with unittest.mock.patch.object(hv.shutil, "which", return_value=None), \
                unittest.mock.patch.object(hv.hot(), "published", return_value=False), \
                unittest.mock.patch.object(hv.subprocess, "run", side_effect=AssertionError("ran hot-apply")):
            with self.assertRaisesRegex(hv.LookError, "no cargo on this Mac"):
                hv.apply_rust(self.root, {"head": self.c2, "tree_key": "k" * 40}, tree, side, self.root)

    @_fork_case("GoldenCopyTest")
    def test_a_local_cargo_build_says_how_long_first(self):
        tree = self.root / "tree"
        cold = hv.cargo_note("k" * 64, tree)
        self.assertIn("about 10 min (cold", cold)
        self.assertIn("cmux-ci build cmux", cold)
        (tree / "cmux-tui/target/release").mkdir(parents=True)
        (tree / "cmux-tui/target/release/cmux-tui").write_text("")
        self.assertIn("about 4 min (warm)", hv.cargo_note(None, tree))

    @_fork_case("GoldenCopyTest")
    def test_cleanup_keeps_a_golden_app_another_try_is_cloning(self):
        """fetch_golden let the cache lock go before the try cloned its app, so another try's cleanup could delete
        the app mid-clone (review on #46939). A try now holds the app's in-use lock until its clone is made."""
        import fcntl
        root = self.root / "golden"
        root.mkdir()
        names = [f"nightly-{n:012d}" for n in range(hv.GOLDEN_KEEP + 1)]
        for age, name in enumerate(names):
            (root / name).mkdir()
            (root / name / hv.GOLDEN_READY).write_text("{}\n")
            os.utime(root / name, (1000 - age, 1000 - age))
        oldest = names[-1]
        held = contextlib.ExitStack()
        build = {"kind": "nightly", "commit": oldest.split("-", 1)[1]}
        with unittest.mock.patch.object(hv, "golden_root", return_value=root), \
                unittest.mock.patch.object(hv, "golden_app", side_effect=lambda p: p):
            self.assertEqual(hv.fetch_golden(build, held), root / oldest)
            # The held app is now the newest, and that fetch's cleanup left GOLDEN_KEEP apps. Add one and age the held
            # app, so it is the one past GOLDEN_KEEP.
            (root / "nightly-extra").mkdir()
            (root / "nightly-extra" / hv.GOLDEN_READY).write_text("{}\n")
            os.utime(root / oldest, (1, 1))
            other = {"kind": "nightly", "commit": names[0].split("-", 1)[1]}
            hv.fetch_golden(other)
            self.assertTrue((root / oldest).is_dir(), "an app a try holds is never removed")
            held.close()
            hv.fetch_golden(other)
            self.assertFalse((root / oldest).exists(), "once let go, the cleanup removes it")
        with hv.golden_use_lock(root, oldest) as free:
            fcntl.flock(free, fcntl.LOCK_EX | fcntl.LOCK_NB)


class MarkerTest(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if cls is MarkerTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    @_fork_case("MarkerTest")
    def test_marker_matches_hq(self):
        import re
        head = "a" * 40
        for source in ("pr", "worktree"):
            line = hv.marker(head, "3f2a1b9c0", ["web", "rust"], source)
            self.assertRegex(line, "^" + HQ_MARKER + "$")
            self.assertEqual(re.fullmatch(HQ_MARKER, line).groups(), (head, "3f2a1b9c0", "web,rust", source))

    @_fork_case("MarkerTest")
    def test_marker_refuses_what_hq_cannot_read(self):
        with self.assertRaises(ValueError):
            hv.marker("abc", "x", ["web"], "pr")
        self.assertIn("app=1.2-345", hv.marker("a" * 40, "1.2 345", ["web"], "pr"))

    @_fork_case("MarkerTest")
    def test_a_look_with_no_layers_writes_none_that_hq_reads(self):
        # 2026-12-03: nightly-look.sh's look at the NIGHTLY's own commit (no layers) stopped at the marker, 0 shots.
        import re
        line = hv.marker("a" * 40, "99ac949", [], "pr")
        self.assertEqual(re.fullmatch(HQ_MARKER, line).group(3), "none")


class WhyFailedTest(unittest.TestCase):
    # The stderr of `cargo build --release -p cmux-tui` that `cmux app try .` ran on cmux17 (2026-11-19), cut.

    @classmethod
    def setUpClass(cls):
        if cls is WhyFailedTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    ZIG_TOO_OLD = """warning: `cmux-supervise-core` (lib) generated 2 warnings
error: failed to run custom build command for `ghostty-vt-sys v0.1.0 (/Users/cmux/try-bench/bench/cmux-tui/crates/ghostty-vt-sys)`

Caused by:
  process didn't exit successfully: `.../build-script-build` (exit status: 101)
  --- stderr
  src/build/Config.zig:132:17: error: invalid builtin function: '@backingInt'
                  @backingInt(std.Target.wasm.Feature.simd128),
  build.zig:28:45: error: no field named 'root' in struct 'Build'
  src/build/zig.zig:13:9: error: Your Zig version v0.16.0 does not meet the required build version of v0.17.0
          @compileError(std.fmt.comptimePrint(
      4 reference(s) hidden; use '-freference-trace=6' to see all references

  thread 'main' (10585823) panicked at crates/ghostty-vt-sys/build.rs:148:9:
  zig build of libghostty-vt failed with exit status: 2
  note: run with `RUST_BACKTRACE=1` environment variable to display a backtrace
warning: build failed, waiting for other jobs to finish...
"""

    @_fork_case("WhyFailedTest")
    def test_a_failed_build_says_its_cause_not_its_last_lines(self):
        old = self.ZIG_TOO_OLD.strip()[-300:]
        self.assertNotIn("Your Zig version", old)  # what the engine printed before
        said = hv.why_failed(self.ZIG_TOO_OLD, 300)
        self.assertIn("Your Zig version v0.16.0 does not meet the required build version of v0.17.0", said)
        self.assertIn("zig build of libghostty-vt failed", said)
        self.assertLessEqual(len(said), 300)

    @_fork_case("WhyFailedTest")
    def test_a_build_script_panic_keeps_its_message(self):
        out = ("error: failed to run custom build command for `ghostty-vt-sys v0.1.0`\n"
               "  thread 'main' panicked at crates/ghostty-vt-sys/build.rs:30:9:\n"
               "  ghostty-next is not a checkout of manaflow-ai/ghostty-next. Run `git submodule update --init "
               "ghostty-next` at the cmux repo root, or set CMUX_GHOSTTY_SRC to a manaflow-ai/ghostty-next checkout.\n"
               "  note: run with `RUST_BACKTRACE=1` environment variable to display a backtrace\n"
               "warning: build failed, waiting for other jobs to finish...\n")
        self.assertIn("git submodule update --init ghostty-next", hv.why_failed(out, 300))

    @_fork_case("WhyFailedTest")
    def test_output_with_no_error_line_keeps_its_end(self):
        self.assertEqual(hv.why_failed("one\ntwo\nthree", 5), "three")
        self.assertEqual(hv.why_failed("", 300), "")
        self.assertEqual(hv.why_failed(None, 300), "")

    @_fork_case("WhyFailedTest")
    def test_rustc_and_git_errors_count(self):
        self.assertEqual(hv.why_failed("ok\nerror[E0425]: cannot find value `x`\n  --> a.rs:1:1", 300),
                         "error[E0425]: cannot find value `x`")
        self.assertEqual(hv.why_failed("fatal: not a git repository\n", 300), "fatal: not a git repository")

    @_fork_case("WhyFailedTest")
    def test_a_thrown_script_error_is_kept_beside_bun_s_summary(self):
        out = ("ENOENT: no such file or directory, scandir '/t/release-notes/next/highlights'\n"
               "    at generatedTips (/t/webviews/scripts/pages/gen-feature-tips.mjs:59:6)\n"
               "error: postinstall script from \"@cmux/webviews\" exited with 1\n")
        said = hv.why_failed(out, 300)
        self.assertIn("ENOENT: no such file or directory, scandir", said)
        self.assertIn("TypeError: x is not a function", hv.why_failed("a\nTypeError: x is not a function\nb", 300))

    @_fork_case("WhyFailedTest")
    def test_a_step_that_printed_nothing_still_says_why(self):
        done = subprocess.CompletedProcess(["web-overlay.sh"], 1, stdout="", stderr="")
        self.assertEqual(hv.why_exited(done), "exited 1 and printed nothing")
        done = subprocess.CompletedProcess(["web-overlay.sh"], 1, stdout="no webviews/ in /t\n", stderr="")
        self.assertEqual(hv.why_exited(done), "no webviews/ in /t")


class GitRetryTest(unittest.TestCase):
    """cmux#72362's ui-proof (2026-12-02 12:41Z) got 0 screens: the web checkout's lazy blob fetch died with
    "curl 18 ... early EOF" once and the look failed with it. A git call the network cut short runs again."""

    @classmethod
    def setUpClass(cls):
        if cls is GitRetryTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    def run_git(self, results):
        calls = []

        def fake(argv, **kwargs):
            calls.append(argv)
            code, err = results[min(len(calls), len(results)) - 1]
            return subprocess.CompletedProcess(argv, code, stdout="ok\n" if code == 0 else "", stderr=err)

        with unittest.mock.patch.object(hv.subprocess, "run", side_effect=fake), \
                unittest.mock.patch.object(hv.time, "sleep") as slept, \
                contextlib.redirect_stderr(io.StringIO()):
            try:
                out = hv.git(Path("/repo"), "checkout", "-q", "d1a7d874")
            except hv.Usage as error:
                out = error
        return out, calls, slept

    @_fork_case("GitRetryTest")
    def test_a_dropped_transfer_runs_again_and_succeeds(self):
        cut = "error: RPC failed; curl 18 Transferred a partial file\nfatal: early EOF\n"
        out, calls, slept = self.run_git([(128, cut), (0, "")])
        self.assertEqual((out, len(calls), slept.call_count), ("ok", 2, 1))

    @_fork_case("GitRetryTest")
    def test_a_network_failure_stops_after_its_tries(self):
        out, calls, _ = self.run_git([(128, "fatal: the remote end hung up unexpectedly\n")])
        self.assertIsInstance(out, hv.Usage)
        self.assertEqual(len(calls), hv.GIT_TRIES)

    @_fork_case("GitRetryTest")
    def test_any_other_failure_is_final_at_once(self):
        out, calls, slept = self.run_git([(128, "fatal: reference is not a tree: d1a7d874\n")])
        self.assertIsInstance(out, hv.Usage)
        self.assertEqual((len(calls), slept.call_count), (1, 0))


class FetchRemotesTest(unittest.TestCase):
    """2026-12-02: the NIGHTLY read-back on cmux-austin-mini-0 fetched afaeee23 straight from GitHub (no origin in a
    step's source), stalled 600 s and took no shot. A step with no origin goes through the fleet git cache
    (CMUX_CI_GIT_PROXY) first, then GitHub, each attempt bounded."""

    @classmethod
    def setUpClass(cls):
        if cls is FetchRemotesTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    def fetches(self, origin, proxy, fail, shallow=False, one_commit=False, argvs=None):
        seen = []

        def fake(argv, **kwargs):
            args = argv[3:]
            if args[:2] == ["remote", "get-url"]:
                return subprocess.CompletedProcess(argv, 0 if origin else 2, stdout="x\n" if origin else "", stderr="")
            if args[:2] == ["rev-parse", "--is-shallow-repository"]:
                return subprocess.CompletedProcess(argv, 0, stdout="true\n" if shallow else "false\n", stderr="")
            if args[0] == "fetch":
                remote = next(a for a in args[1:] if not a.startswith("-"))
                if argvs is not None:
                    argvs.append(args)
                seen.append((remote, kwargs.get("timeout"), kwargs["env"].get("GIT_HTTP_LOW_SPEED_TIME")))
                code = 128 if any(f in remote for f in fail) else 0
                return subprocess.CompletedProcess(argv, code, stdout="", stderr="fatal: bad\n" if code else "")
            raise AssertionError(argv)

        with unittest.mock.patch.dict(os.environ, {"CMUX_CI_GIT_PROXY": proxy}), \
                unittest.mock.patch.object(hv.subprocess, "run", side_effect=fake), \
                contextlib.redirect_stderr(io.StringIO()):
            try:
                hv.fetch_upstream(Path("/repo"), "afaeee23", one_commit=one_commit)
                error = None
            except hv.Usage as caught:
                error = caught
        return seen, error

    @_fork_case("FetchRemotesTest")
    def test_a_step_with_no_origin_fetches_through_the_fleet_cache_first(self):
        seen, error = self.fetches(False, "http://cache:18765/v1/git/", [])
        self.assertIsNone(error)
        self.assertEqual([s[0] for s in seen], ["http://cache:18765/v1/git/manaflow-ai/cmux.git"])
        self.assertEqual((seen[0][1], seen[0][2]), (hv.FETCH_SECONDS, hv.FETCH_STALL_S))

    @_fork_case("FetchRemotesTest")
    def test_github_is_the_fallback_when_the_cache_fails(self):
        seen, error = self.fetches(False, "http://cache:18765/v1/git", ["cache"])
        self.assertIsNone(error)
        self.assertEqual([s[0] for s in seen], ["http://cache:18765/v1/git/manaflow-ai/cmux.git", hv.PUBLIC_URL])

    @_fork_case("FetchRemotesTest")
    def test_every_remote_failing_names_each(self):
        seen, error = self.fetches(False, "http://cache:18765/v1/git", ["cache", "github"])
        self.assertEqual(len(seen), 2)
        self.assertIn("every remote failed", str(error))

    @_fork_case("FetchRemotesTest")
    def test_a_clone_with_origin_uses_origin(self):
        seen, error = self.fetches(True, "http://cache:18765/v1/git", [])
        self.assertEqual(([s[0] for s in seen], error), (["origin"], None))

    @_fork_case("FetchRemotesTest")
    def test_no_cache_named_goes_to_github(self):
        seen, _ = self.fetches(False, "", [])
        self.assertEqual([s[0] for s in seen], [hv.PUBLIC_URL])

    @_fork_case("FetchRemotesTest")
    def test_one_commit_in_a_shallow_source_fetches_that_commit_alone(self):
        # 2026-12-02 cmux26: def23940 fetched into a shallow step source with no depth ran out its 600 s.
        argvs = []
        _, error = self.fetches(False, "http://cache:18765/v1/git", [], shallow=True, one_commit=True, argvs=argvs)
        self.assertIsNone(error)
        self.assertIn("--depth=1", argvs[0])

    @_fork_case("FetchRemotesTest")
    def test_a_full_clone_or_a_ref_fetch_keeps_its_history(self):
        for shallow, one in ((False, True), (True, False)):
            argvs = []
            self.fetches(False, "http://cache:18765/v1/git", [], shallow=shallow, one_commit=one, argvs=argvs)
            self.assertNotIn("--depth=1", argvs[0])


class WidenSparseTest(unittest.TestCase):
    """`cmux app try .` from a wt checkout (sparse: /scripts/ and /webviews/ only) stopped at bun's postinstall,
    which read release-notes/ and schemas/ the checkout did not have (2026-11-22): the engine adds them."""

    @classmethod
    def setUpClass(cls):
        if cls is WidenSparseTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    @_fork_case("WidenSparseTest")
    def test_a_sparse_checkout_gets_what_its_web_reads_and_keeps_what_it_had(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d) / "repo"
            files = {"scripts/cmux-next/web-bundle-key.py": "import sys\nprint('webviews\\n:(glob)release-notes/next/*.md')\n",
                     "webviews/package.json": "{}\n", "release-notes/next/a.md": "x\n",
                     "schemas/gallery/fixtures.json": "{}\n", "docs/big.md": "x\n"}
            for name, text in files.items():
                (root / name).parent.mkdir(parents=True, exist_ok=True)
                (root / name).write_text(text)
            env = git_fixture_env.fixture_env()
            run = lambda *a: subprocess.run(["git", "-C", str(root), *a], check=True, capture_output=True, env=env)
            git_fixture_env.init_repo(root, "-q")
            run("add", "-A")
            run("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "init")
            run("sparse-checkout", "set", "--no-cone", "/*", "!/*/", "/scripts/", "/webviews/")
            self.assertFalse((root / "release-notes/next/a.md").exists())
            with contextlib.redirect_stderr(io.StringIO()), unittest.mock.patch.dict(os.environ, env, clear=True):
                hv.widen_sparse(root)
            self.assertTrue((root / "release-notes/next/a.md").exists())
            self.assertTrue((root / "schemas/gallery/fixtures.json").exists())
            self.assertTrue((root / "webviews/package.json").exists())
            self.assertFalse((root / "docs/big.md").exists())

    @_fork_case("WidenSparseTest")
    def test_a_full_checkout_is_left_alone(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            git_fixture_env.init_repo(root, "-q")
            with unittest.mock.patch.object(hv.subprocess, "run", wraps=subprocess.run) as ran, \
                    unittest.mock.patch.dict(os.environ, git_fixture_env.fixture_env(), clear=True):
                hv.widen_sparse(root)
            self.assertFalse(any("web-bundle-key.py" in " ".join(map(str, c.args[0])) for c in ran.call_args_list))


class BrowserEngineTest(unittest.TestCase):
    """The copy starts on WebKit unless the steps file says chromium: a Chromium-default NEXT nightly turns
    uncapturable 10-25 s after launch (the kit's CHROMIUM_UNCAPTURABLE), which failed the first fleet look."""

    @classmethod
    def setUpClass(cls):
        if cls is BrowserEngineTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    @_fork_case("BrowserEngineTest")
    def test_steps_engine_defaults_to_webkit(self):
        with tempfile.TemporaryDirectory() as d:
            self.assertEqual(hv.steps_engine(None), "webkit")
            path = Path(d) / "steps.json"
            path.write_text(json.dumps({"steps": [{"shot": "a"}]}))
            self.assertEqual(hv.steps_engine(str(path)), "webkit")
            path.write_text(json.dumps({"steps": [{"shot": "a"}], "engine": "chromium"}))
            self.assertEqual(hv.steps_engine(str(path)), "chromium")
            path.write_text(json.dumps({"steps": [{"shot": "a"}], "engine": "gecko"}))
            with self.assertRaises(hv.Usage):
                hv.steps_engine(str(path))

    @_fork_case("BrowserEngineTest")
    def test_set_browser_engine_keeps_other_settings(self):
        with tempfile.TemporaryDirectory() as d:
            config = Path(d) / "config" / "cmux-next.json"
            hv.set_browser_engine(config, "webkit")
            self.assertEqual(json.loads(config.read_text()), {"browser": {"defaultEngine": "webkit"}})
            config.write_text(json.dumps({"browser": {"homePage": "x"}, "ui": {"density": "compact"}}))
            hv.set_browser_engine(config, "chromium")
            self.assertEqual(json.loads(config.read_text()),
                             {"browser": {"homePage": "x", "defaultEngine": "chromium"}, "ui": {"density": "compact"}})

    @_fork_case("BrowserEngineTest")
    def test_set_browser_engine_never_overwrites_an_unreadable_file(self):
        with tempfile.TemporaryDirectory() as d:
            config = Path(d) / "cmux-next.json"
            config.write_text("{ // a comment\n}")
            with self.assertRaises(hv.LookError):
                hv.set_browser_engine(config, "webkit")
            self.assertEqual(config.read_text(), "{ // a comment\n}")


class SideRecordTest(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if cls is SideRecordTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    @_fork_case("SideRecordTest")
    def test_remember_publishes_a_complete_record_atomically(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            record = root / hv.STATE_FILE
            record.write_text('{"owner_pid": 17, "try_head": "old"}')
            side = hv.Side("try-record")
            original_replace = os.replace

            def inspect_replace(partial, target):
                self.assertEqual(target, record)
                self.assertEqual(json.loads(record.read_text()), {"owner_pid": 17, "try_head": "old"})
                self.assertEqual(json.loads(Path(partial).read_text()), {"owner_pid": 17, "try_head": "new"})
                original_replace(partial, target)

            with unittest.mock.patch.object(side, "dir", return_value=root), \
                    unittest.mock.patch.object(hv.os, "replace", side_effect=inspect_replace) as replace:
                side.remember(try_head="new")
                replace.assert_called_once()
            self.assertEqual(json.loads(record.read_text()), {"owner_pid": 17, "try_head": "new"})
            self.assertEqual(list(root.iterdir()), [record])

    @_fork_case("SideRecordTest")
    def test_failed_record_publish_preserves_previous_record(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            record = root / hv.STATE_FILE
            record.write_text('{"try_head": "old"}')
            side = hv.Side("try-record")
            with unittest.mock.patch.object(side, "dir", return_value=root), \
                    unittest.mock.patch.object(hv.os, "replace", side_effect=OSError("rename failed")):
                with self.assertRaises(OSError):
                    side.remember(try_head="new")
            self.assertEqual(json.loads(record.read_text()), {"try_head": "old"})
            self.assertEqual(list(root.iterdir()), [record])


class InspectSideTest(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if cls is InspectSideTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    def setUp(self):
        self.side = unittest.mock.Mock()
        self.side.name = "try-child"
        self.side.exists.return_value = True
        self.side.running_pid.return_value = 123
        self.side.socket.return_value = "/tmp/try-child.sock"
        platform = unittest.mock.patch.object(hv.sys, "platform", "darwin")
        self.addCleanup(platform.stop)
        platform.start()
        rpc = unittest.mock.patch.object(hv, "rpc", return_value={"pid": 123})
        self.addCleanup(rpc.stop)
        self.rpc = rpc.start()
        window = unittest.mock.patch.object(hv, "window_id", return_value=42)
        self.addCleanup(window.stop)
        self.window = window.start()

    @_fork_case("InspectSideTest")
    def test_missing_and_stopped_children_do_not_probe(self):
        self.side.exists.return_value = False
        self.assertEqual(hv.inspect_side(self.side)["state"], "unavailable")
        self.side.exists.return_value = True
        self.side.running_pid.return_value = None
        self.assertEqual(hv.inspect_side(self.side)["state"], "stopped")
        self.rpc.assert_not_called()
        self.window.assert_not_called()

    @_fork_case("InspectSideTest")
    def test_waiting_for_named_control_endpoint(self):
        self.side.socket.return_value = None
        self.assertEqual(hv.inspect_side(self.side)["state"], "waiting_for_control")
        self.rpc.assert_not_called()
        self.side.socket.return_value = "/tmp/try-child.sock"
        self.rpc.return_value = {"pid": 999}
        self.assertEqual(hv.inspect_side(self.side)["state"], "waiting_for_control")
        self.rpc.assert_called_once_with("/tmp/try-child.sock", "system.identify", timeout=2)
        self.window.assert_not_called()

    @_fork_case("InspectSideTest")
    def test_control_can_answer_before_the_window_exists(self):
        self.window.return_value = None
        self.assertEqual(hv.inspect_side(self.side)["state"], "waiting_for_window")
        self.window.return_value = 42
        self.assertEqual(hv.inspect_side(self.side), {
            "schema": 1, "side": "try-child", "state": "window_observed",
        })
        self.window.assert_called_with(123)

    @_fork_case("InspectSideTest")
    def test_relaunch_invalidates_the_observation(self):
        self.side.running_pid.side_effect = [123, 456]
        self.assertEqual(hv.inspect_side(self.side)["state"], "instance_changed")

    @_fork_case("InspectSideTest")
    def test_other_platform_never_queries_the_side(self):
        with unittest.mock.patch.object(hv.sys, "platform", "linux"):
            self.assertEqual(hv.inspect_side(self.side)["state"], "unsupported_platform")
        self.side.exists.assert_not_called()
        self.rpc.assert_not_called()


class ControlSocketTest(unittest.TestCase):
    """The copy's socket is the one side-instance.sh named, asked once: no scan of every cmux socket (each a 5 s
    timeout) while it launches."""

    @classmethod
    def setUpClass(cls):
        if cls is ControlSocketTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    def serve(self, path: str, pid: int):
        import socket
        import threading
        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        server.bind(path)
        server.listen(4)
        self.addCleanup(server.close)

        def answer():
            with contextlib.suppress(OSError):
                while True:
                    conn, _ = server.accept()
                    with conn:
                        conn.recv(1 << 16)
                        conn.sendall((json.dumps({"id": 1, "ok": True, "result": {"pid": pid}}) + "\n").encode())

        threading.Thread(target=answer, daemon=True).start()

    @_fork_case("ControlSocketTest")
    def test_named_socket_answering_with_the_pid(self):
        with tempfile.TemporaryDirectory(prefix="hv-") as d:
            sock = os.path.join(d, "c.sock")
            self.serve(sock, 4242)
            self.assertEqual(hv.control_socket(4242, sock), sock)
            self.assertIsNone(hv.control_socket(4243, sock))  # another app's socket at that path

    @_fork_case("ControlSocketTest")
    def test_no_socket_at_the_named_path_falls_back_to_the_scan(self):
        # An app older than CMUX_NEXT_SOCKET_PATH never makes the named socket; it puts one by its key hash.
        from unittest import mock
        with tempfile.TemporaryDirectory(prefix="hv-") as d:
            hashed = os.path.join(d, "cmux-abc.sock")
            self.serve(hashed, 4242)
            with mock.patch("glob.glob", lambda pattern: [hashed] if pattern.startswith("/tmp/") else []):
                self.assertEqual(hv.control_socket(4242, os.path.join(d, "missing.sock")), hashed)



class VideoTest(unittest.TestCase):
    """The look's video: with the kit, the kit's Recorder (CuaDriver's Screen Recording grant) records it, never
    record-window, which has no grant on a fleet worker (2026-11-15/16: every fleet look said "no Screen Recording
    grant" while CuaDriver held it on the same minis)."""

    @classmethod
    def setUpClass(cls):
        if cls is VideoTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    class FakeRecorder:
        def __init__(self):
            self.process, self.calls = None, []

        @property
        def running(self):
            return self.process is not None

        def start(self, out, clip):
            self.calls.append(("start", clip))
            self.process = type("P", (), {"pid": 4242})()
            return {"clip": f"clips/{clip}.mp4", "recording": True}

        def stop(self, out):
            self.calls.append(("stop",))
            self.cap_at_stop = self.kit.MAX_CLIP_BYTES
            self.process = None
            dest = Path(out) / "clips" / f"{hv.LOOK_CLIP}.mp4"
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_bytes(b"\0" * 8192)
            return {"clip": f"clips/{hv.LOOK_CLIP}.mp4", "bytes": 8192}

        def close(self):
            self.calls.append(("close",))
            self.process = None

    def kit(self):
        """A stand-in for the kit module: its Recorder and the steps-clip cap (nightly_steps.MAX_CLIP_BYTES)."""
        recorder = self.FakeRecorder()
        kit = type("Kit", (), {"Recorder": staticmethod(lambda: recorder), "MAX_CLIP_BYTES": 30 << 20})()
        recorder.kit = kit
        return kit, recorder

    @_fork_case("VideoTest")
    def test_a_look_lifts_the_steps_clip_cap_for_its_own_stop_only(self):
        kit, recorder = self.kit()
        with tempfile.TemporaryDirectory() as tmp:
            video = hv.Video(Path(tmp), kit)
            video.start(1)
            with unittest.mock.patch.object(hv, "window_frame", return_value=None), \
                    unittest.mock.patch.object(hv, "main_display_points", return_value=None):
                video.stop()
        self.assertEqual(recorder.cap_at_stop, hv.RAW_VIDEO_MAX_BYTES)
        self.assertEqual(kit.MAX_CLIP_BYTES, 30 << 20)

    @_fork_case("VideoTest")
    def test_fit_video_keeps_a_video_that_fits(self):
        with tempfile.TemporaryDirectory() as tmp:
            mp4 = Path(tmp) / "video.mp4"
            mp4.write_bytes(b"x" * 100)
            hv.fit_video(mp4, most=100)
            self.assertEqual(mp4.stat().st_size, 100)

    @_fork_case("VideoTest")
    def test_fit_video_removes_a_video_too_big_to_bring_back(self):
        with tempfile.TemporaryDirectory() as tmp:
            mp4 = Path(tmp) / "video.mp4"
            mp4.write_bytes(b"x" * (2 << 20))
            with unittest.mock.patch.object(hv.shutil, "which", return_value=None), \
                    unittest.mock.patch.object(hv, "crop_video", return_value="no frames"), \
                    self.assertRaisesRegex(hv.LookError, "over the 1 MiB a look brings back"):
                hv.fit_video(mp4, most=1 << 20)
            self.assertFalse(mp4.exists())

    @_fork_case("VideoTest")
    def test_fit_video_shrinks_through_avfoundation_without_ffmpeg(self):
        """No display worker has ffmpeg: a video over the cap is scaled down by media/crop-video.swift instead."""
        calls = []

        def crop(mp4, box, scale, dest):
            calls.append((box, scale))
            dest.write_bytes(b"s" * (100 if scale <= 0.25 else 300))
            return None

        with tempfile.TemporaryDirectory() as tmp:
            mp4 = Path(tmp) / "video.mp4"
            mp4.write_bytes(b"x" * 1000)
            with unittest.mock.patch.object(hv.shutil, "which", return_value=None), \
                    unittest.mock.patch.object(hv, "crop_video", side_effect=crop):
                hv.fit_video(mp4, most=200)
            self.assertEqual(mp4.read_bytes(), b"s" * 100)
        self.assertEqual(calls, [((0.0, 0.0, 1.0, 1.0), 0.5), ((0.0, 0.0, 1.0, 1.0), 0.25)])

    @_fork_case("VideoTest")
    def test_a_failed_move_is_a_look_error(self):
        kit, recorder = self.kit()
        with tempfile.TemporaryDirectory() as tmp:
            video = hv.Video(Path(tmp), kit)
            video.start(1)
            with unittest.mock.patch.object(hv, "window_frame", return_value=None), \
                    unittest.mock.patch.object(hv.os, "replace", side_effect=OSError("disk full")), \
                    self.assertRaisesRegex(hv.LookError, "did not become video.mp4"):
                video.stop()

    @_fork_case("VideoTest")
    def test_the_kit_records_through_cua_driver_and_the_clip_becomes_video_mp4(self):
        kit, recorder = self.kit()
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            video = hv.Video(out, kit)
            self.assertEqual(video.name, "cua-driver")
            with unittest.mock.patch.object(hv.Video, "binary", side_effect=AssertionError("record-window ran")):
                self.assertEqual(video.start(123), 4242)
            self.assertTrue(video.running)
            with unittest.mock.patch.object(hv, "window_frame", return_value=None), \
                    unittest.mock.patch.object(hv, "main_display_points", return_value=(1920.0, 1080.0)):
                mp4 = video.stop()
            self.assertEqual(mp4, out / "video.mp4")
            self.assertTrue(mp4.is_file())
            self.assertFalse((out / "clips").exists())
            self.assertFalse(video.facts["window"])
            self.assertIn("display", video.facts)
            self.assertEqual(recorder.calls, [("start", hv.LOOK_CLIP), ("stop",)])

    @_fork_case("VideoTest")
    def test_a_refused_start_is_a_look_error_naming_cua_driver(self):
        kit, recorder = self.kit()
        recorder.start = lambda out, clip: (_ for _ in ()).throw(RuntimeError("cua-driver start_recording: no"))
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaisesRegex(hv.LookError, "CuaDriver's recording did not start"):
                hv.Video(Path(tmp), kit).start(1)

    @_fork_case("VideoTest")
    def test_abandon_closes_a_running_cua_recording(self):
        kit, recorder = self.kit()
        with tempfile.TemporaryDirectory() as tmp:
            video = hv.Video(Path(tmp), kit)
            video.start(1)
            video.abandon()
            self.assertFalse(video.running)
            self.assertIn(("close",), recorder.calls)

    @_fork_case("VideoTest")
    def test_the_look_clip_name_is_one_a_steps_file_cannot_take(self):
        self.assertIsNone(hv.SHOT_NAME.fullmatch(hv.LOOK_CLIP))

    class FakeCopy:
        """A copy answering window.record (WindowRecordControl.swift): start writes the movie and its frames."""

        def __init__(self, has_method=True):
            self.has_method = has_method
            self.calls = []
            self.state = {"capturing": False, "written": False}
            self.path = None

        def rpc(self, sock, method, params=None, timeout=None):
            if method != hv.SELF_RECORD or not self.has_method:
                return {"error": "unknown method"}
            action = (params or {}).get("action")
            self.calls.append(action)
            if action == "start":
                self.path = Path(params["path"])
                self.state = {"capturing": True, "written": False}
                return {"starting": True, "width": 3840, "height": 2400, "windows": "app", "fps": params["fps"]}
            if action == "stop":
                self.path.write_bytes(b"movie")
                frames = [[10.0 + i / 120, "complete", True] for i in range(241)]
                Path(str(self.path) + ".frames.json").write_text(json.dumps({"frames": frames}))
                Path(str(self.path) + ".scan").write_bytes(b"scan")
                self.state = {"capturing": False, "written": True, "complete": 241, "same_tick": 0}
            return dict(self.state)

    @_fork_case("VideoTest")
    def test_a_copy_with_window_record_films_itself_at_120_fps(self):
        """Leo, 2026-12-14: 120 Hz videos on every UI PR. The copy films its own windows; no recorder process runs."""
        kit, recorder = self.kit()
        copy = self.FakeCopy()
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            with unittest.mock.patch.object(hv, "rpc", side_effect=copy.rpc), \
                    unittest.mock.patch.object(hv.shutil, "which", return_value=None):
                video = hv.Video(out, kit, sock="/tmp/copy.sock")
                self.assertIsNone(video.start(123))
                self.assertEqual(video.name, hv.SELF_RECORD)
                self.assertTrue(video.running)
                mp4 = video.stop()
            self.assertEqual(mp4, out / "video.mp4")
            self.assertEqual(mp4.read_bytes(), b"movie")
            self.assertEqual(sorted(p.name for p in out.iterdir()), ["video.mp4"])
        self.assertEqual(recorder.calls, [])
        self.assertFalse(video.running)
        self.assertTrue(video.facts["window"])
        self.assertEqual(video.facts["fps"], 120)
        self.assertEqual(video.facts["frames_per_s"], 120.0)
        self.assertEqual(copy.calls[:2], ["read", "start"])

    @_fork_case("VideoTest")
    def test_start_self_stops_and_retries_when_a_recording_is_running(self):
        kit, recorder = self.kit()
        copy = self.FakeCopy()
        first_start = [True]
        orig_rpc = copy.rpc

        def busy_once(sock, method, params=None, timeout=None):
            action = (params or {}).get("action")
            if method == hv.SELF_RECORD and action == "start" and first_start[0]:
                first_start[0] = False
                copy.calls.append("start")
                copy.path = Path(params["path"])
                copy.state = {"capturing": True, "written": False}
                return {"error": "a recording is running"}
            return orig_rpc(sock, method, params, timeout)

        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            with unittest.mock.patch.object(hv, "rpc", side_effect=busy_once), \
                    unittest.mock.patch.object(hv.shutil, "which", return_value=None):
                video = hv.Video(out, kit, sock="/tmp/copy.sock")
                self.assertIsNone(video.start(123))
                self.assertEqual(video.name, hv.SELF_RECORD)
                self.assertNotIn("self_record", video.facts)
                mp4 = video.stop()
            self.assertEqual(mp4, out / "video.mp4")
            self.assertEqual(mp4.read_bytes(), b"movie")
        self.assertEqual(recorder.calls, [])
        self.assertEqual(copy.calls[:6], ["read", "start", "stop", "read", "start", "read"])

    @_fork_case("VideoTest")
    def test_start_self_waits_and_retries_when_last_recording_is_still_being_written(self):
        kit, recorder = self.kit()
        calls = []
        state = {"stage": "writing"}

        def fake_rpc(sock, method, params=None, timeout=None):
            action = (params or {}).get("action")
            calls.append(action)
            if action == "read":
                if state["stage"] == "writing":
                    state["stage"] = "draining"
                    return {"capturing": False, "written": False}
                if state["stage"] == "draining":
                    state["stage"] = "idle"
                    return {"capturing": False, "written": True}
                if state["stage"] == "capturing":
                    return {"capturing": True, "written": False}
                return {"capturing": False, "written": True}
            if action == "stop":
                return {"error": "no recording"}
            if action == "start":
                if state["stage"] != "idle":
                    return {"error": "the last recording is still being written (read until written)"}
                state["stage"] = "capturing"
                return {"starting": True, "width": 1280, "height": 800, "windows": "app", "fps": params["fps"]}
            return {}

        with tempfile.TemporaryDirectory() as tmp:
            with unittest.mock.patch.object(hv, "rpc", side_effect=fake_rpc), \
                    unittest.mock.patch.object(hv.time, "sleep"):
                video = hv.Video(Path(tmp), kit, sock="/tmp/copy.sock")
                self.assertIsNone(video.start(123))
                self.assertEqual(video.name, hv.SELF_RECORD)
                self.assertNotIn("self_record", video.facts)
        self.assertEqual(recorder.calls, [])
        self.assertEqual(calls, ["read", "start", "stop", "read", "start", "read"])

    @_fork_case("VideoTest")
    def test_start_self_does_not_stop_on_non_busy_error_and_falls_back(self):
        kit, recorder = self.kit()
        calls = []

        def fake_rpc(sock, method, params=None, timeout=None):
            action = (params or {}).get("action")
            calls.append(action)
            if action == "read":
                return {"capturing": False}
            if action == "start":
                return {"error": "no such window"}
            return {}

        with tempfile.TemporaryDirectory() as tmp:
            with unittest.mock.patch.object(hv, "rpc", side_effect=fake_rpc):
                video = hv.Video(Path(tmp), kit, sock="/tmp/copy.sock")
                self.assertEqual(video.start(123), 4242)
        self.assertEqual(video.name, "cua-driver")
        self.assertIn("no such window", video.facts["self_record"])
        self.assertEqual(calls, ["read", "start"])

    @_fork_case("VideoTest")
    def test_start_self_falls_back_when_busy_persists_after_retries(self):
        kit, recorder = self.kit()
        calls = []

        def fake_rpc(sock, method, params=None, timeout=None):
            action = (params or {}).get("action")
            calls.append(action)
            if action == "read":
                return {"capturing": False, "written": True}
            if action == "stop":
                return {"capturing": False}
            if action == "start":
                return {"error": "a recording is running"}
            return {}

        with tempfile.TemporaryDirectory() as tmp:
            with unittest.mock.patch.object(hv, "rpc", side_effect=fake_rpc), \
                    unittest.mock.patch.object(hv.time, "sleep"):
                video = hv.Video(Path(tmp), kit, sock="/tmp/copy.sock")
                self.assertEqual(video.start(123), 4242)
        self.assertEqual(video.name, "cua-driver")
        self.assertIn("a recording is running", video.facts["self_record"])
        self.assertEqual(calls.count("start"), 1 + hv.SELF_RECORD_START_RETRIES)
        self.assertEqual(calls.count("stop"), hv.SELF_RECORD_START_RETRIES)

    @_fork_case("VideoTest")
    def test_stop_self_returns_immediately_when_no_recording_is_active(self):
        calls = []

        def fake_rpc(sock, method, params=None, timeout=None):
            action = (params or {}).get("action")
            calls.append(action)
            if action == "stop":
                return {"error": "no recording"}
            return {"capturing": False}

        with tempfile.TemporaryDirectory() as tmp:
            with unittest.mock.patch.object(hv, "rpc", side_effect=fake_rpc), \
                    unittest.mock.patch.object(hv.time, "sleep") as sleep_mock:
                video = hv.Video(Path(tmp), sock="/tmp/copy.sock")
                got = video.stop_self()
        self.assertEqual(got, {"capturing": False})
        self.assertEqual(calls, ["stop", "read"])
        sleep_mock.assert_not_called()

    @_fork_case("VideoTest")
    def test_should_stop_video_before_steps_stops_self_recording_before_flow_after(self):
        self_video = type("V", (), {"self_recording": True, "recorder": object()})()
        cua_video = type("V", (), {"self_recording": False, "recorder": object()})()
        self.assertTrue(hv.should_stop_video_before_steps(self_video, {"name": "f"}, []))
        self.assertTrue(hv.should_stop_video_before_steps(cua_video, {"name": "f"}, []))
        self.assertFalse(hv.should_stop_video_before_steps(self_video, None, [{"recording": "r"}]))
        self.assertTrue(hv.should_stop_video_before_steps(cua_video, None, [{"recording": "r"}]))
        self.assertFalse(hv.should_stop_video_before_steps(cua_video, None, [{"shot": "s"}]))
        self.assertFalse(hv.should_stop_video_before_steps(None, {"name": "f"}, []))

    @_fork_case("VideoTest")
    def test_a_copy_without_window_record_keeps_the_kit_recorder(self):
        kit, recorder = self.kit()
        copy = self.FakeCopy(has_method=False)
        with tempfile.TemporaryDirectory() as tmp:
            with unittest.mock.patch.object(hv, "rpc", side_effect=copy.rpc):
                video = hv.Video(Path(tmp), kit, sock="/tmp/copy.sock")
                self.assertEqual(video.start(123), 4242)
        self.assertEqual(video.name, "cua-driver")
        self.assertNotIn("self_record", video.facts)

    @_fork_case("VideoTest")
    def test_without_a_kit_record_window_records(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(hv.Video(Path(tmp)).name, "record-window")

    @_fork_case("VideoTest")
    def test_window_crop_is_in_the_videos_own_pixels(self):
        crop = hv.window_crop({"X": 480.0, "Y": 270.0, "Width": 960.0, "Height": 540.0}, (1920.0, 1080.0))
        self.assertEqual(crop, "crop=trunc(iw*0.5/2)*2:trunc(ih*0.5/2)*2:trunc(iw*0.25/2)*2:trunc(ih*0.25/2)*2")

    @_fork_case("VideoTest")
    def test_window_crop_refuses_a_window_off_the_main_display(self):
        self.assertIsNone(hv.window_crop({"X": 2000.0, "Y": 0.0, "Width": 800.0, "Height": 600.0}, (1920.0, 1080.0)))
        self.assertIsNone(hv.window_crop({"X": -10.0, "Y": 0.0, "Width": 800.0, "Height": 600.0}, (1920.0, 1080.0)))
        self.assertIsNone(hv.window_crop(None, (1920.0, 1080.0)))
        self.assertIsNone(hv.window_crop({"X": 0.0, "Y": 0.0, "Width": 800.0, "Height": 600.0}, None))

    def fake_crop_tool(self, folder: Path, code: int = 0) -> tuple[Path, Path]:
        """A stand-in for the compiled media/crop-video.swift: it logs its argv and writes OUT (exit 0) or fails."""
        log = folder / "crop-args.json"
        tool = folder / "crop-video"
        tool.write_text("#!/usr/bin/env python3\nimport json, sys\n"
                        f"json.dump(sys.argv[1:], open({str(log)!r}, 'w'))\n"
                        + ("open(sys.argv[2], 'wb').write(b'window')\n" if code == 0 else
                           "sys.stderr.write('the export ended 4')\nsys.exit(1)\n"))
        tool.chmod(0o755)
        return tool, log

    @_fork_case("VideoTest")
    def test_cut_to_window_without_ffmpeg_cuts_with_avfoundation(self):
        """2026-11-16: no display worker has ffmpeg, so every fleet look's video was the whole display, which showed
        other steps' system dialogs; the window is cut out by media/crop-video.swift (AVFoundation) instead."""
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            mp4 = folder / "video.mp4"
            mp4.write_bytes(b"display")
            tool, log = self.fake_crop_tool(folder)
            with unittest.mock.patch.object(hv.shutil, "which", return_value=None), \
                    unittest.mock.patch.object(hv, "swift_tool", return_value=tool) as compiled:
                why = hv.cut_to_window(mp4, {"X": 480.0, "Y": 270.0, "Width": 960.0, "Height": 540.0},
                                       (1920.0, 1080.0))
            self.assertIsNone(why)
            self.assertEqual(mp4.read_bytes(), b"window")
            compiled.assert_called_once_with(hv.HERE / "media/crop-video.swift")
            argv = json.loads(log.read_text())
            self.assertEqual(argv[0], str(mp4))
            self.assertEqual(argv[2:], ["0.250000", "0.250000", "0.500000", "0.500000", "1"])
            self.assertFalse((folder / ".video-window.mp4").exists())

    @_fork_case("VideoTest")
    def test_cut_to_window_keeps_the_display_when_avfoundation_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            mp4 = folder / "video.mp4"
            mp4.write_bytes(b"display")
            tool, _ = self.fake_crop_tool(folder, code=1)
            with unittest.mock.patch.object(hv.shutil, "which", return_value=None), \
                    unittest.mock.patch.object(hv, "swift_tool", return_value=tool):
                why = hv.cut_to_window(mp4, {"X": 0.0, "Y": 0.0, "Width": 800.0, "Height": 600.0}, (1920.0, 1080.0))
            self.assertIn("AVFoundation could not cut the window out: the export ended 4", why)
            self.assertEqual(mp4.read_bytes(), b"display")
            self.assertFalse((folder / ".video-window.mp4").exists())

    @_fork_case("VideoTest")
    def test_the_stopped_cua_video_is_the_window_without_ffmpeg(self):
        """The receipt says window: true when the AVFoundation cut ran (it said "no ffmpeg here" on every fleet look)."""
        kit, _ = self.kit()
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            tool, _ = self.fake_crop_tool(out)
            video = hv.Video(out, kit)
            video.start(123)
            with unittest.mock.patch.object(hv, "window_frame",
                                            return_value={"X": 0.0, "Y": 25.0, "Width": 1280.0, "Height": 800.0}), \
                    unittest.mock.patch.object(hv, "main_display_points", return_value=(1920.0, 1080.0)), \
                    unittest.mock.patch.object(hv.shutil, "which", return_value=None), \
                    unittest.mock.patch.object(hv, "swift_tool", return_value=tool):
                mp4 = video.stop()
            self.assertEqual(mp4.read_bytes(), b"window")
            self.assertEqual(video.facts, {"by": "cua-driver", "window": True})

    @_fork_case("VideoTest")
    def test_every_swift_tool_source_is_a_literal_join_a_fleet_export_follows(self):
        """A fleet worker runs the engine from an export holding only the files its text joins to its folder as a
        literal (cmuxterm-hq build-fleet/ci-client.py hot_verify_refs: `HERE / "media/x.swift"`). A source path
        built from a name (f"media/{name}.swift") was not exported, so crop-video.swift was missing on the worker
        and the video stayed the whole display (2026-11-16, cmux19)."""
        import re
        text = ENGINE.read_text()
        calls = re.findall(r"swift_tool\(([^)]*)\)", text)
        sources = [c.split(",")[0].strip() for c in calls if not c.startswith("source")]
        self.assertGreaterEqual(len(sources), 2, calls)
        for source in sources:
            found = re.fullmatch(r'HERE / "(media/[\w.-]+\.swift)"', source)
            self.assertIsNotNone(found, f"swift_tool({source}): not a literal HERE join the export follows")
            self.assertTrue((ENGINE.parent / found.group(1)).is_file(), found.group(1))

    @_fork_case("VideoTest")
    def test_the_looks_copy_has_a_neutral_shell(self):
        """The copy's terminals said `cmux@cmux23 ~ %`, and the privacy check withheld the new-tab shot and the video
        for the worker's name (2026-11-16): the look makes its copy with side-instance.sh --neutral-shell."""
        args = hv.side_make_args(Path("/Apps/cmux NIGHTLY.app"))
        self.assertEqual(args[:3], ["make", "--from", "/Apps/cmux NIGHTLY.app"])
        self.assertIn("--neutral-shell", args)


class LookKitErrorTest(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if cls is LookKitErrorTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    @_fork_case("LookKitErrorTest")
    def test_a_kit_runtime_error_still_writes_a_failed_receipt(self):
        """The kit's window_shot raises a plain RuntimeError when CuaDriver is stopped or its grants are pending: the
        look ends EXIT_FAILED with a receipt naming it (the CI posts that), never an escaped error and no receipt
        (2026-11-22: 11 fleet looks on cmuxs-Mac-mini-3 and ultra2 posted nothing)."""
        class FakeSide:
            name = "look-test"

            def exists(self):
                return False

            def run(self, *args, **kwargs):
                return "look-test: pid 123" if args[0] == "launch" else ""

            def env(self):
                return {"CMUX_NEXT_CONFIG_FILE": "/nonexistent/config.json"}

            def socket(self):
                return "/tmp/look-test.sock"

            def app(self):
                # A look with no route runs LOOK_START through the copy's own CLI; there is none here, so they fail.
                return Path("/nonexistent/look-test.app")

            def remember(self, **fields):
                pass

            def stop(self, force=False):
                assert force, "a look ends its copy whatever macOS asks"
                return []

        def shooter(kit):
            def shoot(pid, dest):
                raise RuntimeError("window 7; CuaDriver: daemon is not running")
            return shoot

        args = type("Args", (), {"kit": None, "state": None, "watch": False, "no_video": True, "source": "sha:x"})()
        planned = {"layers": ["web"], "head": "x"}
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "out"
            receipt = {"errors": [], "app": {}}
            with unittest.mock.patch.object(hv, "prepare_kit_home",
                                            return_value=({}, unittest.mock.Mock(notes={}))), \
                    unittest.mock.patch.object(hv, "kit_launch_args", return_value=[]), \
                    unittest.mock.patch.object(hv, "load_kit", return_value=unittest.mock.Mock(__file__="/kit/nightly_steps.py")), \
                    unittest.mock.patch.object(hv, "load_steps", return_value=[]), \
                    unittest.mock.patch.object(hv, "steps_engine", return_value="webkit"), \
                    unittest.mock.patch.object(hv, "Shooter", side_effect=shooter), \
                    unittest.mock.patch.object(hv, "rules_for", return_value=None), \
                    unittest.mock.patch.object(hv, "resolve_tree", return_value=None), \
                    unittest.mock.patch.object(hv, "set_browser_engine"), \
                    unittest.mock.patch.object(hv, "set_theme"), \
                    unittest.mock.patch.object(hv, "control_socket", return_value="/tmp/look-test.sock"), \
                    unittest.mock.patch.object(hv.time, "sleep"):
                code = hv.look(args, None, planned, FakeSide(), Path(tmp) / "app", out, receipt,
                               hv.hot().Phases(), 0.0)
            self.assertEqual(code, hv.EXIT_FAILED)
            written = json.loads((out / "receipt.json").read_text())
        self.assertIn("RuntimeError: window 7; CuaDriver: daemon is not running", written["errors"])


class FlowCleanupTest(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if cls is FlowCleanupTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    def run_flow(self, cleanup_results):
        steps = [{"name": "interaction"}]
        cleanup = [{"name": "close child"}, {"name": "read back"}]
        main_results = [{"name": "interaction", "ok": True}]
        kit = unittest.mock.Mock()
        kit.validate.return_value = cleanup
        info = {"errors": []}
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ctx = {"out": root / "out", "scratch": root, "kit": kit, "pid": 123,
                   "no_video": True, "sock": "/unused", "app": root / "copy.app",
                   "env": {}, "prepared": None}
            with unittest.mock.patch.object(hv, "run_kit_steps",
                                            side_effect=[main_results, cleanup_results]):
                self.assertEqual(hv.flow_pass("before", {"cleanup": cleanup}, steps, info, ctx), main_results)
        return [error for error in info["errors"] if "cleanup" in error]

    @_fork_case("FlowCleanupTest")
    def test_cleanup_failure_is_reported(self):
        errors = self.run_flow([{"name": "close child", "ok": False, "answer": "child still running"},
                                {"name": "read back", "ok": True}])
        self.assertEqual(errors, ["flow before cleanup step 0 (close child): child still running"])

    @_fork_case("FlowCleanupTest")
    def test_incomplete_cleanup_is_reported(self):
        errors = self.run_flow([{"name": "close child", "ok": True}])
        self.assertEqual(errors, ["flow before cleanup: 1 of 2 steps ran"])

    @_fork_case("FlowCleanupTest")
    def test_successful_cleanup_has_no_error(self):
        self.assertEqual(self.run_flow([{"name": "close child", "ok": True},
                                        {"name": "read back", "ok": True}]), [])


class LookBeforeCopyTest(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if cls is LookBeforeCopyTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    @_fork_case("LookBeforeCopyTest")
    def test_a_nightly_copy_that_cannot_be_driven_does_not_end_a_built_look(self):
        """cmux#78225's look (2026-12-10): NIGHTLY's copy never connected its settings writer, so the before
        shots failed and the look ended with no record, though the head's own built app was never tried. The
        before failure is recorded and the head's copy still makes the after shots."""
        class FakeSide:
            name = "look-test"
            launches = 0

            def exists(self):
                return False

            def run(self, *args, **kwargs):
                if args[0] == "launch":
                    FakeSide.launches += 1
                    return f"look-test: pid {100 + FakeSide.launches}"
                return ""

            def env(self):
                return {"CMUX_NEXT_CONFIG_FILE": "/nonexistent/config.json"}

            def socket(self):
                return "/tmp/look-test.sock"

            def app(self):
                return Path("/nonexistent/copy.app")

            def remember(self, **fields):
                pass

            def stop(self, force=False):
                assert force, "a look ends its copy whatever macOS asks"
                return []

        current_theme = "light"

        def shooter(kit):
            def shoot(pid, dest):
                Path(dest).parent.mkdir(parents=True, exist_ok=True)
                # Model the successfully applied theme, as the pixel guard expects.
                Path(dest).write_bytes(current_theme.encode())
            return shoot

        def theme(sock, mode, side=None, pid=None):
            nonlocal current_theme
            if pid == 101:
                raise hv.LookError("settings.set appearance.theme: unavailable (after 56 tries, 60.6 s)")
            current_theme = mode

        args = type("Args", (), {"kit": None, "state": None, "watch": False, "no_video": True, "source": "sha:x",
                                 "prebuilt_fleet_app": "/nonexistent/head.app", "head_app": None})()
        planned = {"layers": [], "head": "x"}
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "out"
            receipt = {"errors": [], "app": {}}
            with unittest.mock.patch.object(hv, "prepare_kit_home",
                                            return_value=({}, unittest.mock.Mock(notes={}))), \
                    unittest.mock.patch.object(hv, "kit_launch_args", return_value=[]), \
                    unittest.mock.patch.object(hv, "load_kit", return_value=unittest.mock.Mock(__file__="/kit/nightly_steps.py")), \
                    unittest.mock.patch.object(hv, "load_steps", return_value=[]), \
                    unittest.mock.patch.object(hv, "steps_engine", return_value="webkit"), \
                    unittest.mock.patch.object(hv, "Shooter", side_effect=shooter), \
                    unittest.mock.patch.object(hv, "Repaint"), \
                    unittest.mock.patch.object(hv, "rules_for", return_value=None), \
                    unittest.mock.patch.object(hv, "resolve_tree", return_value=None), \
                    unittest.mock.patch.object(hv, "real_app", side_effect=lambda p: Path(p)), \
                    unittest.mock.patch.object(hv, "commit_time", return_value=None), \
                    unittest.mock.patch.object(hv, "run_kit_steps", return_value=[]), \
                    unittest.mock.patch.object(hv, "set_browser_engine"), \
                    unittest.mock.patch.object(hv, "set_theme", side_effect=theme), \
                    unittest.mock.patch.object(hv, "control_socket", return_value="/tmp/look-test.sock"), \
                    unittest.mock.patch.object(hv, "copy_socket", return_value="/tmp/look-test.sock"), \
                    unittest.mock.patch.object(hv.time, "sleep"):
                code = hv.look(args, None, planned, FakeSide(), Path(tmp) / "app", out, receipt,
                               hv.hot().Phases(), 0.0, built=True)
            written = json.loads((out / "receipt.json").read_text())
            self.assertEqual(code, hv.EXIT_LOOKED, written["errors"])
            self.assertTrue((out / "after" / "dark.png").is_file())
            self.assertFalse((out / "before" / "light.png").exists())
        self.assertIn("settings.set appearance.theme", written["before_skipped"])
        self.assertTrue(any(e.startswith("before (NIGHTLY's copy, not the change)") for e in written["errors"]))


class SetThemeTest(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if cls is SetThemeTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    UNAVAILABLE = {"error": {"code": "unavailable", "message": "settings are not available"}}

    @_fork_case("SetThemeTest")
    def test_a_build_that_takes_debug_appearance_keeps_its_shots_when_settings_never_connect(self):
        """cmux#78469's gesture look (2026-12-10): bench builds of the base and the head answered every settings.set
        with "unavailable"; debug.appearance had already put the copy in the mode, so the look goes on."""
        def rpc(sock, method, params=None, timeout=0):
            return {"ok": True} if method == "debug.appearance" else self.UNAVAILABLE
        with unittest.mock.patch.object(hv, "rpc", side_effect=rpc), \
                unittest.mock.patch.object(hv.control_settings, "settings_set",
                                           return_value={**self.UNAVAILABLE, "attempts": 3, "waited_s": 60.0}):
            hv.set_theme("/tmp/s.sock", "dark")

    @_fork_case("SetThemeTest")
    def test_a_release_build_still_fails_when_settings_never_connect(self):
        def rpc(sock, method, params=None, timeout=0):
            return {"error": {"code": "method_not_found"}} if method == "debug.appearance" else self.UNAVAILABLE
        with unittest.mock.patch.object(hv, "rpc", side_effect=rpc), \
                unittest.mock.patch.object(hv.control_settings, "settings_set",
                                           return_value={**self.UNAVAILABLE, "attempts": 3, "waited_s": 60.0}):
            with self.assertRaises(hv.LookError):
                hv.set_theme("/tmp/s.sock", "dark")


class ScreenshotFreshnessTest(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if cls is ScreenshotFreshnessTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    @_fork_case("ScreenshotFreshnessTest")
    def test_screencapture_success_without_new_file_refuses_stale_shot(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "shot.png"
            path.write_bytes(b"old shot")
            with unittest.mock.patch.object(hv, "window_id", return_value=123), \
                    unittest.mock.patch.object(hv.subprocess, "run",
                                               return_value=subprocess.CompletedProcess([], 0, "", "")):
                with self.assertRaises(hv.LookError):
                    hv.Shooter()(42, path)
            self.assertFalse(path.exists())

    @_fork_case("ScreenshotFreshnessTest")
    def test_missing_window_does_not_leave_stale_shot(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "shot.png"
            path.write_bytes(b"old shot")
            with unittest.mock.patch.object(hv, "window_id", return_value=None):
                with self.assertRaises(hv.LookError):
                    hv.Shooter()(42, path)
            self.assertFalse(path.exists())

    @_fork_case("ScreenshotFreshnessTest")
    def test_kit_success_without_new_file_refuses_stale_shot(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "shot.png"
            path.write_bytes(b"old shot")
            kit = unittest.mock.Mock()
            kit.window_shot.return_value = "kit"
            with self.assertRaises(hv.LookError):
                hv.Shooter(kit)(42, path)
            self.assertFalse(path.exists())

    @_fork_case("ScreenshotFreshnessTest")
    def test_kit_accepts_fresh_shot(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "shot.png"
            path.write_bytes(b"old shot")
            kit = unittest.mock.Mock()

            def capture(pids, dest):
                dest.write_bytes(b"fresh shot")
                return "kit"

            kit.window_shot.side_effect = capture
            self.assertEqual(hv.Shooter(kit)(42, path), "kit")
            self.assertEqual(path.read_bytes(), b"fresh shot")

    @_fork_case("ScreenshotFreshnessTest")
    def test_screencapture_accepts_fresh_shot(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "shot.png"
            path.write_bytes(b"old shot")

            def capture(*args, **kwargs):
                path.write_bytes(b"fresh shot")
                return subprocess.CompletedProcess([], 0, "", "")

            with unittest.mock.patch.object(hv, "window_id", return_value=123), \
                    unittest.mock.patch.object(hv.subprocess, "run", side_effect=capture):
                self.assertEqual(hv.Shooter()(42, path), "screencapture")
            self.assertEqual(path.read_bytes(), b"fresh shot")

    @_fork_case("ScreenshotFreshnessTest")
    def test_failed_first_theme_leaves_no_previous_pair(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            stage = out / "after"
            stage.mkdir()
            for mode in ("light", "dark"):
                (stage / f"{mode}.png").write_bytes(b"old shot")
            with unittest.mock.patch.object(hv, "set_theme", side_effect=hv.LookError("theme unavailable")):
                with self.assertRaises(hv.LookError):
                    hv.theme_pair("after", out, "/unused", 42, unittest.mock.Mock(),
                                  unittest.mock.Mock(), {"errors": []})
            self.assertEqual(list(stage.glob("*.png")), [])

    @_fork_case("ScreenshotFreshnessTest")
    def test_failed_second_theme_keeps_only_fresh_first_shot(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            stage = out / "after"
            stage.mkdir()
            for mode in ("light", "dark"):
                (stage / f"{mode}.png").write_bytes(b"old shot")

            def shoot(pid, dest):
                dest.write_bytes(b"fresh shot")

            with unittest.mock.patch.object(hv, "set_theme", side_effect=[[], hv.LookError("theme unavailable")]):
                with self.assertRaises(hv.LookError):
                    hv.theme_pair("after", out, "/unused", 42, unittest.mock.Mock(), shoot, {"errors": []})
            self.assertEqual((stage / "light.png").read_bytes(), b"fresh shot")
            self.assertFalse((stage / "dark.png").exists())


class ShooterFallbackTest(unittest.TestCase):
    """cmux#78469's look (2026-12-10): `screencapture -l` failed on a Mac without the Screen Recording grant, so the
    look took no still; a bench copy's own `debug.window_snapshot` takes it instead."""

    @classmethod
    def setUpClass(cls):
        if cls is ShooterFallbackTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    def failing_screencapture(self, *args, **kwargs):
        return subprocess.CompletedProcess(args[0], 1, "", "could not create image from window")

    @_fork_case("ShooterFallbackTest")
    def test_a_failed_screencapture_takes_the_copys_own_snapshot(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "after/light.png"
            path.parent.mkdir()
            path.write_bytes(b"stale")  # a scratch shot left from before must not pass for this one
            calls = []

            def rpc(sock, method, params=None, timeout=0):
                calls.append((sock, method, params))
                self.assertFalse(path.exists())
                Path(params["path"]).write_bytes(b"\x89PNG fresh")
                return {"path": params["path"]}
            shoot = hv.Shooter()
            shoot.sockets[42] = "/tmp/copy.sock"
            with unittest.mock.patch.object(hv, "window_id", return_value=605), \
                    unittest.mock.patch.object(hv.subprocess, "run", side_effect=self.failing_screencapture), \
                    unittest.mock.patch.object(hv, "rpc", side_effect=rpc):
                self.assertEqual(shoot(42, path), "debug.window_snapshot")
            self.assertEqual(path.read_bytes(), b"\x89PNG fresh")
            self.assertEqual(calls, [("/tmp/copy.sock", "debug.window_snapshot", {"path": str(path)})])

    @_fork_case("ShooterFallbackTest")
    def test_a_release_copy_fails_with_both_reasons(self):
        with tempfile.TemporaryDirectory() as tmp:
            shoot = hv.Shooter()
            shoot.sockets[42] = "/tmp/copy.sock"
            with unittest.mock.patch.object(hv, "window_id", return_value=605), \
                    unittest.mock.patch.object(hv.subprocess, "run", side_effect=self.failing_screencapture), \
                    unittest.mock.patch.object(hv, "rpc", return_value={"error": {"code": "method_not_found"}}):
                with self.assertRaises(hv.LookError) as raised:
                    shoot(42, Path(tmp) / "light.png")
            self.assertIn("could not create image from window", str(raised.exception))
            self.assertIn("debug.window_snapshot", str(raised.exception))

    @_fork_case("ShooterFallbackTest")
    def test_without_a_known_socket_the_screencapture_error_stands(self):
        with tempfile.TemporaryDirectory() as tmp:
            with unittest.mock.patch.object(hv, "window_id", return_value=605), \
                    unittest.mock.patch.object(hv.subprocess, "run", side_effect=self.failing_screencapture), \
                    unittest.mock.patch.object(hv, "rpc") as rpc:
                with self.assertRaises(hv.LookError):
                    hv.Shooter()(42, Path(tmp) / "light.png")
            rpc.assert_not_called()


class IsolatedHarnessTest(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if cls is IsolatedHarnessTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    @_fork_case("IsolatedHarnessTest")
    def test_watched_copy_restores_preparation_from_its_saved_kit(self):
        from types import SimpleNamespace
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "capture/keychain").mkdir(parents=True)
            (root / "capture/keychain/state.json").write_text("{}")
            prepared = SimpleNamespace(notes={}, home=None, keychain=None)
            prepared.finish = lambda: prepared.notes.update(keychain_restored=True)
            keychain = object()
            kit = SimpleNamespace(Prepared=lambda: prepared, rig_keychain=lambda *a: keychain)
            side = SimpleNamespace(dir=lambda: root, exists=lambda: True,
                                   state=lambda: {"capture_kit": "/kit"}, run=unittest.mock.Mock(),
                                   remember=unittest.mock.Mock())
            with unittest.mock.patch.object(hv, "load_kit", return_value=kit):
                self.assertEqual(hv.Side.stop(side), [])
            self.assertEqual(prepared.home, str(root / "capture/home"))
            self.assertIs(prepared.keychain, keychain)
            side.remember.assert_any_call(capture_kit=None)

            prepared.finish = lambda: prepared.notes.update(keychain_restored=False)
            side.remember.reset_mock()
            with unittest.mock.patch.object(hv, "load_kit", return_value=kit):
                self.assertIn("keychain was not restored", hv.Side.stop(side)[0])
            self.assertNotIn(unittest.mock.call(capture_kit=None), side.remember.call_args_list)

    @_fork_case("IsolatedHarnessTest")
    def test_failed_native_stop_preserves_worktree_for_retry(self):
        for failure in (hv.LookError("stop failed"), subprocess.TimeoutExpired("side-instance.sh stop", 120)):
            with self.subTest(failure=type(failure).__name__):
                side = unittest.mock.Mock()
                side.exists.return_value = True
                side.state.return_value = {"worktree": "/scratch/child", "repo": "/repo"}
                side.run.side_effect = [failure, ""]
                with unittest.mock.patch.object(hv, "pooled_web_tree", return_value=False), \
                        unittest.mock.patch.object(hv, "git") as git:
                    self.assertEqual(hv.Side.stop(side), [str(failure)])
                    git.assert_not_called()
                    side.remember.assert_not_called()

                    self.assertEqual(hv.Side.stop(side), [])
                    git.assert_called_once_with(Path("/repo"), "worktree", "remove", "--force",
                                                "/scratch/child", check=False)
                    self.assertIsNone(side.remember.call_args.kwargs["worktree"])

    @_fork_case("IsolatedHarnessTest")
    def test_failed_stop_does_not_remove_the_copy_or_its_cleanup_state(self):
        from types import SimpleNamespace
        side = unittest.mock.Mock()
        side.stop.return_value = ["capture keychain was not restored"]
        with unittest.mock.patch.object(hv, "Side", return_value=side):
            self.assertEqual(hv.command_stop(SimpleNamespace(side="copy", remove=True)), hv.EXIT_FAILED)
        side.run.assert_not_called()

    @_fork_case("IsolatedHarnessTest")
    def test_runner_receives_the_apps_environment_and_preparation(self):
        from types import SimpleNamespace
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            prepared = object()
            env = git_fixture_env.fixture_env({"HOME": str(out / "home"), "CFFIXED_USER_HOME": str(out / "home")})
            seen = {}
            class Runner:
                def __init__(self, *args):
                    pass
                def __call__(self, process, sock, actual_env, app, output, report):
                    seen.update(env=actual_env, prepared=self.prepared)
                    (output / "result.json").write_text('{"steps": []}')
            kit = SimpleNamespace(Steps=Runner, RESULT="result.json", __file__=str(out / "nightly_steps.py"))
            hv.run_kit_steps(kit, [], 123, "/tmp/copy.sock", out / "copy.app", out,
                             env=env, prepared=prepared)
            self.assertEqual(seen["env"], env)
            self.assertIs(seen["prepared"], prepared)

    @_fork_case("IsolatedHarnessTest")
    def test_kit_ocr_compiles_the_kits_reader_once_and_hands_it_to_the_runner(self):
        from types import SimpleNamespace
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "ocr.swift").write_text("print(1)\n")
            kit = SimpleNamespace(__file__=str(root / "nightly_steps.py"))
            calls = []

            def run(argv, **_):
                calls.append(argv)
                Path(argv[-1]).write_text("#!/bin/sh\n")
                Path(argv[-1]).chmod(0o755)
                return SimpleNamespace(returncode=0, stderr="")

            with unittest.mock.patch.dict(os.environ, {"CMUX_HOT_VERIFY_CACHE": str(root / "cache")}):
                first = hv.kit_ocr(kit, run=run)
                second = hv.kit_ocr(kit, run=run)
            self.assertNotEqual(first, hv.NO_OCR)
            self.assertTrue(first.startswith(str(root / "cache" / "ocr-")))
            self.assertEqual(first, second)
            self.assertEqual(len(calls), 1)
            self.assertEqual(calls[0][:2], ["swiftc", "-O"])

    @_fork_case("IsolatedHarnessTest")
    def test_kit_ocr_without_a_source_or_a_compile_is_the_missing_reader(self):
        from types import SimpleNamespace
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            kit = SimpleNamespace(__file__=str(root / "nightly_steps.py"))
            with unittest.mock.patch.dict(os.environ, {"CMUX_HOT_VERIFY_CACHE": str(root / "cache")}):
                self.assertEqual(hv.kit_ocr(kit), hv.NO_OCR)
                (root / "ocr.swift").write_text("x\n")
                failed = hv.kit_ocr(kit, run=lambda argv, **_: SimpleNamespace(returncode=1, stderr="error: x"))
            self.assertEqual(failed, hv.NO_OCR)

    @_fork_case("IsolatedHarnessTest")
    def test_state_chat_uses_a_single_offline_agent_without_modifying_source(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            state = root / "steps.json"
            data = {"steps": [{"chat": {"prompt": "until-cancel", "harness": "codex"}},
                              {"chat": {"prompt": "subagents: 3"}}],
                    "tunables": {"sidebar.bottomControls": "accountRow"}}
            original = json.dumps(data)
            state.write_text(original)
            cleanup = [{"chat": {"prompt": "done", "harness": "claude"}}]
            path = hv.fake_chat_state(data["steps"], root, str(state), {"cleanup": cleanup})
            saved = json.loads(Path(path).read_text())
            self.assertEqual(state.read_text(), original)
            self.assertEqual(saved["tunables"], data["tunables"])
            self.assertEqual(saved["fakeHarness"]["id"], "codex")
            self.assertEqual(saved["fakeHarness"]["env"]["FAKE_STABLE_IDS"], hv.LOOK_ID_SEED)
            self.assertTrue(all(s["chat"]["harness"] == "codex" for s in data["steps"] + cleanup))

    @_fork_case("IsolatedHarnessTest")
    def test_chat_scenarios_preserve_custom_fake_options_and_bind_steps(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for explicit in (True, False):
                with self.subTest(explicit=explicit):
                    steps = [{"chat": {"prompt": "hi", "harness": "codex"}}]
                    flow = {"fakeHarness": {"id": "fixture", "family": "claude",
                                            "env": {"FAKE_STABLE_IDS": "scene"}}}
                    state = root / "input.json"
                    state.write_text(json.dumps({**flow, "steps": steps}))
                    path = hv.fake_chat_state(steps, root, str(state) if explicit else None,
                                              None if explicit else flow)
                    self.assertEqual(json.loads(Path(path).read_text())["fakeHarness"], flow["fakeHarness"])
                    self.assertEqual(steps[0]["chat"]["harness"], "fixture")

    @_fork_case("IsolatedHarnessTest")
    def test_no_chat_state_passes_through_and_disabled_fake_cannot_send_live(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            state = root / "input.json"
            state.write_text(json.dumps({"fakeHarness": False}))
            self.assertEqual(hv.fake_chat_state([{"shot": "one"}], root, str(state)), str(state))
            steps = [{"chat": {"prompt": "hello"}}]
            path = hv.fake_chat_state(steps, root, str(state))
            self.assertEqual(json.loads(Path(path).read_text())["fakeHarness"]["id"], "claude")
            state.write_text(json.dumps({"fakeHarness": True}))
            path = hv.fake_chat_state(steps, root, str(state))
            self.assertEqual(json.loads(Path(path).read_text())["fakeHarness"]["id"], "fake")
            self.assertEqual(steps[0]["chat"]["harness"], "fake")

    @_fork_case("IsolatedHarnessTest")
    def test_unprepared_or_mismatched_chat_cannot_reach_the_runner(self):
        from types import SimpleNamespace
        for notes in ({}, {"fake_harness": {"id": "other"}}, {"fake_harness": "failed"}):
            with self.subTest(notes=notes), self.assertRaisesRegex(hv.LookError, "fakeHarness"):
                hv.run_kit_steps(None, [{"chat": {"harness": "codex", "prompt": "hello"}}],
                                 123, "socket", Path("copy.app"), Path("out"),
                                 prepared=SimpleNamespace(notes=notes))

    @_fork_case("IsolatedHarnessTest")
    def test_look_cannot_enable_the_fake_agents_http_integration_mode(self):
        from types import SimpleNamespace
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            side = SimpleNamespace(dir=lambda: root)
            kit = SimpleNamespace(__file__=str(root / "kit/nightly_steps.py"),
                                  _load=lambda *a: SimpleNamespace(normalize=lambda value: value))
            upstream = {"FAKE_UPSTREAM_URL": "https://unused.invalid"}
            for inherited in (True, False):
                profile = {"id": "demo", "env": {} if inherited else upstream}
                with unittest.mock.patch.dict(os.environ, upstream if inherited else {}, clear=True), \
                        self.assertRaisesRegex(hv.LookError, "FAKE_UPSTREAM_URL"):
                    hv.prepare_kit_home(kit, None, root, "head", side, "webkit", flow_fake=profile)

    @_fork_case("IsolatedHarnessTest")
    def test_fake_harness_needs_a_kit_instead_of_silently_using_a_real_model(self):
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp) / "steps.json"
            state.write_text(json.dumps({"fakeHarness": True, "steps": [{"shot": "chat"}]}))
            with self.assertRaisesRegex(hv.Usage, "fakeHarness.*kit"):
                hv.load_steps(str(state), None)


    @_fork_case("IsolatedHarnessTest")
    def test_a_look_flows_fake_harness_reaches_the_kit_without_a_steps_file(self):
        # cmux#74932: a flow-picked look has no --state, so a flow's fakeHarness must come from the flow.
        from types import SimpleNamespace
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            side = SimpleNamespace(dir=lambda: root, app=lambda: root / "copy.app",
                                   env=lambda: {"CMUX_NEXT_CONFIG_FILE": str(root / "config.json")})
            asked = []
            fake = SimpleNamespace(normalize=lambda value: asked.append(value) or (dict(value) if value else None),
                                   AGENT_PATH="tests/fake_agent.py", SIBLINGS=())
            prepared = SimpleNamespace(notes={"fake_harness": {"id": "claude"}}, finish=unittest.mock.Mock())
            def prepare(env, bundle, capture, **kw):
                config = capture / "settings.json"
                config.write_text("{}")
                env["CMUX_NEXT_CONFIG_FILE"] = str(config)
                return prepared
            kit = SimpleNamespace(__file__=str(root / "kit/nightly_steps.py"), _load=lambda *a: fake,
                                  prepare_home=prepare, acpmux_home=lambda env, app: (env["HOME"] + "/.acpmux", False),
                                  acpmux_socket=lambda env, app: env["ACPMUX_HOME"] + "/socket")
            with unittest.mock.patch.object(hv, "git", return_value="agent at head"):
                hv.prepare_kit_home(kit, None, root, "head", side, "webkit", flow_fake={"id": "claude"})
            self.assertEqual(asked, [{"id": "claude"}])
            self.assertEqual(json.loads((root / "capture/kit/fake_harness.json").read_text()), {"id": "claude"})


    @_fork_case("IsolatedHarnessTest")
    def test_preparation_keeps_profiles_and_trust_inside_the_copy(self):
        from types import SimpleNamespace
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            state = root / "steps.json"
            state.write_text(json.dumps({"fakeHarness": {"id": "claude"}, "steps": [],
                                         "tunables": {"sidebar.bottomControls": "accountRow"}}))
            side = SimpleNamespace(dir=lambda: root, app=lambda: root / "copy.app",
                                   env=lambda: {"CMUX_NEXT_CONFIG_FILE": str(root / "config.json")})
            spec = {"id": "claude"}
            fake = SimpleNamespace(normalize=lambda value: spec, AGENT_PATH="tests/fake_agent.py", SIBLINGS=("data.json",))
            prepared = SimpleNamespace(notes={"fake_harness": {"id": "claude"}}, finish=unittest.mock.Mock())
            def prepare(env, bundle, capture, **kw):
                self.assertEqual(kw["account_home"], env["HOME"])
                self.assertEqual(env["CFFIXED_USER_HOME"], env["HOME"])
                self.assertNotIn("ACPMUX_HOME", env)
                self.assertNotIn("ACPMUX_SOCKET", env)
                self.assertNotIn("XDG_CONFIG_HOME", env)
                self.assertTrue(Path(env["HOME"]).is_relative_to(capture))
                # The steps file's tunables reach the kit (cmux#79251's accountRow look shot the default without).
                self.assertEqual(kw["tunables"], {"sidebar.bottomControls": "accountRow"})
                env["CMUX_NEXT_DEBUG_TUNABLES_FILE"] = str(capture / "debug-tunables.json")
                files = kw["fake_dir"]
                self.assertEqual((files / "fake_agent.py").read_text(), "agent at head\n")
                self.assertEqual((files / "data.json").read_text(), "data at head\n")
                self.assertEqual(json.loads((files / "fake_harness.json").read_text()), spec)
                config = capture / "settings.json"
                config.write_text('{"agents": {"trust": {"autoTrust": true}}}')
                env["CMUX_NEXT_CONFIG_FILE"] = str(config)
                return prepared
            kit = SimpleNamespace(__file__=str(root / "kit/nightly_steps.py"), _load=lambda *a: fake,
                                  prepare_home=prepare, acpmux_home=lambda env, app: (env["HOME"] + "/.acpmux", False),
                                  acpmux_socket=lambda env, app: env["ACPMUX_HOME"] + "/socket")
            def git(repo, *args, **kw):
                self.assertTrue(args[-1].startswith("exact-head:"))
                return "blob" if args[0] == "cat-file" else ("data at head" if args[-1].endswith("data.json") else "agent at head")
            with unittest.mock.patch.object(hv, "git", side_effect=git), unittest.mock.patch.dict(os.environ, {
                    "ACPMUX_HOME": "/account/daemon", "ACPMUX_SOCKET": "/account/socket", "XDG_CONFIG_HOME": "/account/config"}):
                env, actual = hv.prepare_kit_home(kit, str(state), root, "exact-head", side, "webkit")
            self.assertIs(actual, prepared)
            self.assertEqual(json.loads((root / "config.json").read_text())["agents"]["trust"]["autoTrust"], True)
            self.assertEqual(env["ACPMUX_SOCKET"], env["HOME"] + "/.acpmux/socket")
            args = hv.kit_launch_args(env)
            self.assertIn("HOME=" + env["HOME"], args)
            self.assertIn("CFFIXED_USER_HOME=" + env["HOME"], args)
            self.assertIn("ACPMUX_SOCKET=" + env["ACPMUX_SOCKET"], args)
            self.assertIn("CMUX_NEXT_DEBUG_TUNABLES_FILE=" + env["CMUX_NEXT_DEBUG_TUNABLES_FILE"], args)
            self.assertNotIn("CMUX_NEXT_DEBUG_TUNABLES_FILE", " ".join(hv.kit_launch_args(
                {k: v for k, v in env.items() if k != "CMUX_NEXT_DEBUG_TUNABLES_FILE"})))
            prepared.finish.assert_not_called()
            with unittest.mock.patch.object(hv, "git", side_effect=git), \
                    unittest.mock.patch.object(hv.shutil, "copyfile", side_effect=OSError("config unavailable")):
                with self.assertRaisesRegex(OSError, "config unavailable"):
                    hv.prepare_kit_home(kit, str(state), root, "exact-head", side, "webkit")
            prepared.finish.assert_called_once()


class KitLookSkipsOnboarding(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if cls is KitLookSkipsOnboarding:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    @_fork_case("KitLookSkipsOnboarding")
    def test_the_kit_launch_passes_skip_onboarding_to_the_app(self):
        self.assertIn("--skip-onboarding", hv.KIT_APP_ARGS)
        source = Path(hv.__file__).read_text()
        self.assertIn('launch_args = ["--shown", *kit_launch_args(step_env), "--", *KIT_APP_ARGS]', source)


class LaunchBound(unittest.TestCase):
    """side-instance.sh launch waits for the Mac's memory budget before it opens the copy (Air Blue,
    2026-11-23): its bound covers that wait, so the launcher's own "budget stayed full" error reaches the
    person instead of a bare TimeoutExpired."""

    @classmethod
    def setUpClass(cls):
        if cls is LaunchBound:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    @_fork_case("LaunchBound")
    def test_the_launch_bound_covers_the_budget_wait(self):
        self.assertEqual(hv.launch_seconds({}), 1800 + hv.LAUNCH_SECONDS)
        self.assertEqual(hv.launch_seconds({"SIDE_INSTANCE_BUDGET_WAIT_S": "60"}), 60 + hv.LAUNCH_SECONDS)
        self.assertEqual(hv.launch_seconds({"SIDE_INSTANCE_BUDGET_WAIT_S": "0"}), hv.LAUNCH_SECONDS)
        self.assertEqual(hv.launch_seconds({"SIDE_INSTANCE_BUDGET_WAIT_S": "soon"}), 1800 + hv.LAUNCH_SECONDS)

    @_fork_case("LaunchBound")
    def test_every_launch_uses_the_budget_aware_bound(self):
        launches = re.findall(r'side\.run\("launch".*\)', ENGINE.read_text())
        self.assertGreaterEqual(len(launches), 2)
        for call in launches:
            self.assertIn("timeout=launch_seconds()", call)


class LaunchFailureTest(unittest.TestCase):
    """A copy whose control socket never answers says why: whether it still runs, and its own output's end
    (cmuxterm-hq docs/handbook/failure-drops-its-reason.md: the look said only "nothing within 120 s")."""

    @classmethod
    def setUpClass(cls):
        if cls is LaunchFailureTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    @_fork_case("LaunchFailureTest")
    def test_a_dead_copy_names_its_end_and_its_output_redacted(self):
        with tempfile.TemporaryDirectory() as tmp:
            err = Path(tmp) / "app.stderr.log"
            err.write_text("".join(f"line {i}\n" for i in range(200))
                           + "dyld: Library not loaded: @rpath/Foo.framework\n"
                           + "auth token=abcdefgh12345678 bearer: ZZZZZZZZZZZZZZ\n")
            dead = subprocess.Popen([sys.executable, "-c", "pass"])
            dead.wait()
            said = hv.launch_failure(dead.pid, [str(Path(tmp) / "app.stdout.log"), str(err)])
        self.assertIn("app launch: running False", said)
        self.assertIn("dyld: Library not loaded", said)
        self.assertIn("app.stderr.log (last 80 lines)", said)
        self.assertNotIn("line 100\n", said)
        self.assertNotIn("abcdefgh12345678", said)
        self.assertNotIn("ZZZZZZZZZZZZZZ", said)

    @_fork_case("LaunchFailureTest")
    def test_a_dead_copys_crash_line_comes_first_past_a_long_line(self):
        with tempfile.TemporaryDirectory() as tmp:
            err = Path(tmp) / "app.stderr.log"
            err.write_text("cmux: open-file limit 256 -> 61440\n"
                           "cmux: ignored inherited " + " ".join(f"CMUX_CI_{i}" for i in range(400)) + "\n"
                           "CmuxNextHostedChief/HostedChiefRules.swift:15: Fatal error: home rules op chiefs_tab: "
                           "unknownOp\n")
            dead = subprocess.Popen([sys.executable, "-c", "pass"])
            dead.wait()
            said = hv.launch_failure(dead.pid, [str(err)])
        head = said[:300]
        self.assertTrue(head.startswith("app launch: running False\ncrash: "), head)
        self.assertIn("Fatal error: home rules op chiefs_tab: unknownOp", head)

    @_fork_case("LaunchFailureTest")
    def test_no_crash_line_adds_nothing(self):
        with tempfile.TemporaryDirectory() as tmp:
            err = Path(tmp) / "app.stderr.log"
            err.write_text("just slow\n")
            said = hv.launch_failure(os.getpid(), [str(err)])
        self.assertNotIn("crash:", said)

    @_fork_case("LaunchFailureTest")
    def test_a_live_copy_with_no_output_says_so(self):
        said = hv.launch_failure(os.getpid(), [])
        self.assertEqual(said, "app launch: running True\nno output from the copy")

    @_fork_case("LaunchFailureTest")
    def test_a_settings_writer_that_never_connects_names_the_copys_logs(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            err = root / "app.stderr.log"
            err.write_text("cmux: daemon start refused: socket path too long\n")
            home = root / "local" / "home"
            home.mkdir(parents=True)
            (home / "daemon.log").write_text("acpmux: bind /tmp/x.sock: Address already in use\n")
            bundled = root / "cmux.app" / "Contents"
            bundled.mkdir(parents=True)
            (bundled / "daemon.log").write_text("inside the bundle\n")
            side = unittest.mock.Mock()
            side.logs.return_value = [str(err)]
            side.dir.return_value = root
            gave_up = {"error": {"code": "unavailable", "message": "settings are not available"},
                       "attempts": 57, "waited_s": 60.4, "daemon": "debug.daemon: method_not_found"}
            # A release build (the published NIGHTLY): no debug.appearance either, so the give-up fails the look.
            release = {"error": {"code": "method_not_found", "message": "debug.appearance"}}
            with unittest.mock.patch.object(hv, "rpc", return_value=release), \
                    unittest.mock.patch.object(hv.control_settings, "settings_set", return_value=gave_up):
                with self.assertRaises(hv.LookError) as caught:
                    hv.set_theme("/tmp/look.sock", "light", side, os.getpid())
        text = str(caught.exception)
        self.assertIn("settings are not available", text)
        self.assertIn("app launch: running True", text)
        self.assertIn("socket path too long", text)
        self.assertIn("Address already in use", text)
        self.assertNotIn("inside the bundle", text)
        self.assertGreater(hv.error_chars(hv.LookError(text)), 500)

    @_fork_case("LaunchFailureTest")
    def test_the_socket_wait_raises_the_why_and_the_receipt_keeps_it(self):
        side = unittest.mock.Mock()
        side.logs.return_value = []
        with unittest.mock.patch.object(hv, "LAUNCH_SECONDS", 0.01), \
                unittest.mock.patch.object(hv, "control_socket", return_value=None):
            with self.assertRaises(hv.LookError) as caught:
                hv.copy_socket(side, os.getpid(), None)
        text = str(caught.exception)
        self.assertIn("the copy's control socket: nothing within", text)
        self.assertIn("app launch: running True", text)
        long = hv.LookError(text + "x" * 5000)
        self.assertGreater(hv.error_chars(long), 500)
        self.assertEqual(hv.error_chars(hv.LookError("other")), 500)

    @_fork_case("LaunchFailureTest")
    def test_both_launch_sites_use_the_socket_wait_that_says_why(self):
        source = ENGINE.read_text()
        self.assertEqual(source.count("copy_socket(side, pid, named)"), 2)
        self.assertNotIn('until("the copy\'s control socket", LAUNCH_SECONDS, lambda: control_socket(pid, named))\n'
                         '        until(', source)

    @_fork_case("LaunchFailureTest")
    def test_side_instance_keeps_the_copys_output(self):
        script = (ENGINE.parent / "side-instance.sh").read_text()
        self.assertIn('--stdout "$dir/app.stdout.log" --stderr "$dir/app.stderr.log"', script)
        self.assertIn("\n  logs)\n", script)



class FinishLogsErrors(unittest.TestCase):
    """A failed look prints each receipt error, not only its phases: a fleet step keeps no receipt.json when it fails
    (cmux#64610's look, 2026-11-29, said only "look plan 4.5, side 30.1 ... (exit 1)")."""

    @classmethod
    def setUpClass(cls):
        if cls is FinishLogsErrors:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    @_fork_case("FinishLogsErrors")
    def test_errors_reach_stderr(self):
        phases = hv.hot().Phases()
        with tempfile.TemporaryDirectory() as tmp:
            receipt = {"errors": ["LookError: side-instance.sh launch said no pid: boom"], "phases": {}}
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                code = hv.finish(Path(tmp), receipt, phases, 0.0, hv.EXIT_FAILED)
        self.assertEqual(code, hv.EXIT_FAILED)
        self.assertIn("hot-verify: look error: LookError: side-instance.sh launch said no pid: boom", err.getvalue())


class HotApplyWhyTest(unittest.TestCase):
    """A failed hot-apply.py says why in its receipt (stdout's last line); stderr has only its timings."""

    @classmethod
    def setUpClass(cls):
        if cls is HotApplyWhyTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    TIMINGS = "hot-apply: apply 39.8 s: fetch 32.2, plan 3.6, handoff 2.5, verify 0.6, rollback 0.1\n"

    def done(self, stdout: str, stderr: str = TIMINGS) -> subprocess.CompletedProcess:
        return subprocess.CompletedProcess(["hot-apply.py"], 1, stdout, stderr)

    @_fork_case("HotApplyWhyTest")
    def test_the_receipts_error_wins_over_the_timings(self):
        receipt = {"action": "apply", "error": "the daemon did not answer after the swap", "rolled_back": True,
                   "rollback": {"rust": {"ok": True}}}
        said = hv.hot_apply_why(self.done("plan line\n" + json.dumps(receipt) + "\n"))
        self.assertEqual(said, "the daemon did not answer after the swap")
        self.assertNotIn("hot-apply: apply", said)

    @_fork_case("HotApplyWhyTest")
    def test_a_part_the_rollback_left_is_named(self):
        receipt = {"error": "boom", "rollback": {"rust": {"ok": False}, "web": {"ok": True}}}
        self.assertEqual(hv.hot_apply_why(self.done(json.dumps(receipt))), "boom (rollback left rust not put back)")

    @_fork_case("HotApplyWhyTest")
    def test_no_receipt_falls_back_to_the_output(self):
        self.assertIn("fatal: bad object", hv.hot_apply_why(self.done("", "fatal: bad object deadbeef\n")))
        self.assertEqual(hv.hot_apply_why(self.done("", "")), "exited 1 and printed nothing")


class GithubRefsSeedTest(unittest.TestCase):
    """A head whose gen-github-refs-wasm.mjs builds through the cmux-tui workspace manifest (cmux#77990, branched
    before cmux#79487) cannot write githubRefs.wasm.ts in a look's sparse tree: cargo loads every member manifest the
    tree leaves out, the --best-effort postinstall warns, and Vite fails on githubRefsStore.ts's import, so the fleet
    look shot the launch screen (2026-12-10). The look builds the crate on its own and writes the file with the source
    key the head's generator checks, so its postinstall skips."""

    @classmethod
    def setUpClass(cls):
        if cls is GithubRefsSeedTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    WORKSPACE_GEN = ('const PROFILE = { CARGO_PROFILE_RELEASE_STRIP: "true", CARGO_PROFILE_RELEASE_OPT_LEVEL: "3" };\n'
                     'run("cargo", ["build", "--manifest-path", join(tui, "Cargo.toml"), "--release"]);\n')

    def tree(self, root: Path, gen: str) -> Path:
        tree = root / "tree"
        (tree / "webviews/scripts").mkdir(parents=True)
        (tree / "webviews/src").mkdir(parents=True)
        (tree / "webviews/scripts/gen-github-refs-wasm.mjs").write_text(gen)
        crate = tree / "cmux-tui/crates/cmux-github-refs"
        (crate / "src").mkdir(parents=True)
        (crate / "Cargo.toml").write_text('[package]\nname = "cmux-github-refs"\nversion = "0.1.0"\n'
                                          'edition.workspace = true\nrust-version.workspace = true\n'
                                          'license.workspace = true\npublish.workspace = true\n\n'
                                          '[lib]\ncrate-type = ["rlib", "cdylib"]\n\n[lints]\nworkspace = true\n')
        (crate / "src/lib.rs").write_text("pub mod ffi;\n")
        (crate / "src/ffi.rs").write_text("\n")
        (tree / "cmux-tui/Cargo.toml").write_text('[workspace.package]\nedition = "2024"\nrust-version = "1.91"\n')
        (tree / "cmux-tui/rust-toolchain.toml").write_text('[toolchain]\nchannel = "1.95.0"\n')
        return tree

    def seed(self, tree: Path, root: Path, fail: bool = False) -> list:
        calls = []

        def run(cmd, **kw):
            calls.append((cmd, kw))
            if cmd[0] == "cargo":
                manifest = Path(cmd[cmd.index("--manifest-path") + 1])
                calls.append(("manifest", manifest, manifest.read_text()))
                if fail:
                    return subprocess.CompletedProcess(cmd, 101, "", "error: could not compile")
                calls.append(("target", Path(kw["env"]["CARGO_TARGET_DIR"]), manifest.parent))
                wasm = Path(kw["env"]["CARGO_TARGET_DIR"]) / "wasm32-unknown-unknown/release/cmux_github_refs.wasm"
                wasm.parent.mkdir(parents=True, exist_ok=True)
                wasm.write_bytes(b"\0asm")
            return subprocess.CompletedProcess(cmd, 0, "", "")

        with unittest.mock.patch.dict(os.environ, {"CMUX_HOT_VERIFY_CACHE": str(root / "cache")}):
            hv.seed_github_refs_wasm(tree, run=run)
        return calls

    def key(self, tree: Path) -> str:
        import hashlib
        tui = tree / "cmux-tui"
        digest = hashlib.sha256(b'{"CARGO_PROFILE_RELEASE_STRIP":"true","CARGO_PROFILE_RELEASE_OPT_LEVEL":"3"}')
        for rel in ["/crates/cmux-github-refs/Cargo.toml", "/rust-toolchain.toml",
                    "/crates/cmux-github-refs/src/ffi.rs", "/crates/cmux-github-refs/src/lib.rs"]:
            digest.update(rel.encode() + b"\0")
            digest.update((tui / rel.lstrip("/")).read_bytes() + b"\0")
        return digest.hexdigest()[:16]

    @_fork_case("GithubRefsSeedTest")
    def test_a_workspace_generator_head_gets_the_wasm_built_outside_the_workspace(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tree = self.tree(root, self.WORKSPACE_GEN)
            calls = self.seed(tree, root)
            out = (tree / "webviews/src/githubRefs.wasm.ts").read_text().split("\n")
            self.assertEqual(out[1], f"// source {self.key(tree)}", "the head's generator must see its own key and skip")
            self.assertIn('"AGFzbQ=="', out[3])
            _, manifest, text = next(call for call in calls if call[0] == "manifest")
            self.assertNotEqual(manifest, tree / "cmux-tui/Cargo.toml")
            self.assertNotIn("workspace = true", text)
            self.assertNotIn(".workspace", text)
            self.assertFalse(manifest.parent.exists(), "the look's own scratch folder is removed")
            _, target, scratch = next(call for call in calls if call[0] == "target")
            self.assertTrue(target.is_relative_to(scratch), "a shared target lets another look's build swap the wasm")

    @_fork_case("GithubRefsSeedTest")
    def test_a_standalone_generator_head_builds_its_own(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tree = self.tree(root, 'run("cargo", ["build", "--manifest-path", manifest, "--release"]);\n')
            self.assertEqual(self.seed(tree, root), [])
            self.assertFalse((tree / "webviews/src/githubRefs.wasm.ts").exists())

    @_fork_case("GithubRefsSeedTest")
    def test_a_current_file_is_left_alone(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tree = self.tree(root, self.WORKSPACE_GEN)
            out = tree / "webviews/src/githubRefs.wasm.ts"
            out.write_text(f"// x\n// source {self.key(tree)}\nexport const GITHUB_REFS_WASM =\n  \"kept\";\n")
            self.assertEqual(self.seed(tree, root), [])
            self.assertIn('"kept"', out.read_text())

    @_fork_case("GithubRefsSeedTest")
    def test_a_failed_build_writes_nothing_and_the_look_goes_on(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tree = self.tree(root, self.WORKSPACE_GEN)
            with contextlib.redirect_stderr(io.StringIO()):
                self.seed(tree, root, fail=True)
            self.assertFalse((tree / "webviews/src/githubRefs.wasm.ts").exists())

    @_fork_case("GithubRefsSeedTest")
    def test_the_look_tree_carries_the_crate(self):
        # WEB_SPARSE is an explicit allowlist: cmux-github-refs, Cargo.toml, and rust-toolchain.toml must stay in.
        self.assertIn("/cmux-tui/crates/cmux-github-refs/", hv.WEB_SPARSE)
        self.assertIn("/cmux-tui/Cargo.toml", hv.WEB_SPARSE)
        self.assertIn("/cmux-tui/rust-toolchain.toml", hv.WEB_SPARSE)
        crate_idx = hv.WEB_SPARSE.index("/cmux-tui/crates/cmux-github-refs/")
        dropping = [p for p in hv.WEB_SPARSE[crate_idx + 1:]
                    if p.startswith("!") and "/cmux-tui/crates/cmux-github-refs/".startswith(p[1:])]
        self.assertEqual(dropping, [])


class SlimWebSparseTest(unittest.TestCase):
    """WEB_SPARSE checks out only what webviews' dev server, generators, and bundle inputs read, skipping heavy
    non-web trees (Packages Swift sources, cmux-tui workspace crates, tests/, docs/, webviews/test/, etc.)."""

    @classmethod
    def setUpClass(cls):
        if cls is SlimWebSparseTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    @staticmethod
    def _matches(path: str, patterns: list[str]) -> bool:
        def compile_glob(glob: str) -> str:
            i, n, out = 0, len(glob), []
            while i < n:
                if glob[i:i + 3] == "**/":
                    out.append("(?:.*/)?")
                    i += 3
                elif glob[i:i + 2] == "**":
                    out.append(".*")
                    i += 2
                elif glob[i] == "*":
                    out.append("[^/]*")
                    i += 1
                elif glob[i] == "?":
                    out.append("[^/]")
                    i += 1
                else:
                    out.append(re.escape(glob[i]))
                    i += 1
            return "".join(out)

        keep = False
        for raw in patterns:
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            negate = line.startswith("!")
            body = line[1:] if negate else line
            if body == "/*":
                keep = not negate
                continue
            dir_only = body.endswith("/")
            anchored = "/" in body.rstrip("/")
            base = compile_glob(body.lstrip("/").rstrip("/"))
            suffix = "/.*$" if dir_only else r"(?:/.*)?$"
            rx = re.compile(("^" if anchored else "^(?:.*/)?") + base + suffix)
            if rx.match(path):
                keep = not negate
        return keep

    @_fork_case("SlimWebSparseTest")
    def test_web_sparse_keeps_dev_server_reads_and_gen_strings_catalogs(self):
        repo = HERE.parents[2]
        for read in hv.DEV_SERVER_READS:
            probe = f"{read}/probe.txt"
            self.assertTrue(self._matches(probe, hv.WEB_SPARSE), f"WEB_SPARSE excludes DEV_SERVER_READS {read}")
        gs = (repo / "webviews/scripts/pages/gen-strings.mjs").read_text()
        cats = re.findall(r'file:\s*["\'`]([^"\'`]+\.xcstrings(?:\.d)?)["\'`]', gs)
        self.assertGreater(len(cats), 10)
        for cat in cats:
            rel = cat.replace("${sources}", "Packages/macOS/CmuxNext/Sources")
            probe = f"{rel}/key.json" if rel.endswith(".xcstrings.d") else rel
            self.assertTrue(self._matches(probe, hv.WEB_SPARSE), f"WEB_SPARSE excludes gen-strings catalog {rel}")

    @_fork_case("SlimWebSparseTest")
    def test_web_sparse_excludes_heavy_non_web_trees(self):
        excluded = (
            "Packages/macOS/CmuxNext/Sources/CmuxNextApp/App.swift",
            "cmux-tui/crates/cmux-daemon/src/main.rs",
            "cmux-next-ios/App.swift",
            "web/app/page.tsx",
            "webviews/test/foo.test.ts",
            "webviews/bench/diff.bench.ts",
            "webviews/shots/a.png",
            "webviews/src/foo.test.tsx",
            "webviews/src/bar.spec.ts",
            "scripts/ci/check.py",
            "tests/test_something.py",
            "docs/readme.md",
            "backend/main.go",
        )
        for path in excluded:
            self.assertFalse(self._matches(path, hv.WEB_SPARSE), f"WEB_SPARSE unexpectedly includes {path}")

    @_fork_case("SlimWebSparseTest")
    def test_web_sparse_includes_webviews_and_bundle_inputs(self):
        included = (
            ".node-version",
            "webviews/package.json",
            "webviews/src/App.tsx",
            "webviews/dev-server/plugins.ts",
            "webviews/src/agent-session/acpmux/Localizable.xcstrings.d/k.json",
            "schemas/settings/settings-schema.json",
            "config/vite-plus/check.ts",
            "clients/ts/cloud/src/generated.ts",
            "Resources/markdown-viewer/marked.min.js",
            "Resources/cmux-themes/dark",
            "Resources/ghostty/themes/Dracula",
            "Resources/theme-files/default.json",
            "examples/looks/calm/cmux-setup.json",
            "release-notes/next/highlights/tip.md",
            "first-party-apps/widget-calendar/preview/scenes.json",
            "design/icons/neko-candidates/lucide/cat.svg",
            "cmux-tui/Cargo.toml",
            "cmux-tui/rust-toolchain.toml",
            "cmux-tui/crates/cmux-github-refs/src/lib.rs",
            "cmux-tui/crates/acpmux/spec/acpmux-protocol.json",
            "Packages/macOS/CmuxNext/Sources/CmuxNextDesign/Windows/WebTheme.swift",
            "Packages/macOS/CmuxNext/Sources/CmuxNextPages/PageDescriptor.swift",
            "Packages/Shared/CmuxAgentQuestion/Sources/CmuxAgentQuestion/Fixtures/cancelled.json",
            "web/data/model-catalog/snapshot.json",
            "web/services/upstreamError.ts",
        )
        for path in included:
            self.assertTrue(self._matches(path, hv.WEB_SPARSE), f"WEB_SPARSE unexpectedly excludes {path}")

    @_fork_case("SlimWebSparseTest")
    def test_web_sparse_extra_preserves_webviews_exclusions_and_keeps_globs(self):
        extra = hv.web_sparse_extra([
            "webviews",
            ":(glob)release-notes/next/highlights/*.md",
            ":(glob)extra-dir/*.json",
            "other/imported.ts",
            "web/services/upstreamError.ts",
        ])
        self.assertNotIn("/webviews", extra)
        self.assertIn("/extra-dir/*.json", extra)
        self.assertIn("/other/imported.ts", extra)
        self.assertNotIn("/web/services/upstreamError.ts", extra)
        combined = [*hv.WEB_SPARSE, *extra]
        self.assertFalse(self._matches("webviews/test/foo.test.ts", combined))
        self.assertTrue(self._matches("extra-dir/a.json", combined))
        self.assertTrue(self._matches("other/imported.ts", combined))




class WarmCaptureFastPathsTest(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if cls is WarmCaptureFastPathsTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    @_fork_case("WarmCaptureFastPathsTest")
    def test_shooter_caches_window_id_and_refreshes_once_on_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            shoot = hv.Shooter()
            wids = iter([101, 202])
            shots = []

            def fake_run(argv, **kw):
                shots.append(list(argv))
                if "-l101" in argv and len(shots) == 3:
                    return subprocess.CompletedProcess(argv, 1, "", "window closed")
                Path(argv[-1]).write_bytes(b"png")
                return subprocess.CompletedProcess(argv, 0, "", "")

            with unittest.mock.patch.object(hv, "window_id", side_effect=lambda _pid: next(wids)) as wid_mock, \
                    unittest.mock.patch.object(hv.subprocess, "run", side_effect=fake_run):
                self.assertEqual(shoot(42, Path(tmp) / "s1.png"), "screencapture")
                self.assertEqual(shoot(42, Path(tmp) / "s2.png"), "screencapture")
                self.assertEqual(wid_mock.call_count, 1, "second shot reuses cached window id")
                # Third shot fails on stale wid 101 and refreshes once to 202.
                self.assertEqual(shoot(42, Path(tmp) / "s3.png"), "screencapture")
                self.assertEqual(wid_mock.call_count, 2)
                self.assertIn("-l202", shots[-1])

    @_fork_case("WarmCaptureFastPathsTest")
    def test_repaint_wait_skips_extra_stable_poll_on_change_timeout_and_take_reuses_frame(self):
        with tempfile.TemporaryDirectory() as tmp:
            scratch = Path(tmp) / "scratch"
            scratch.mkdir()
            calls = []

            def fake_shoot(_pid, path):
                calls.append(path)
                path.write_bytes(b"frame-bytes")
                return "screencapture"

            repaint = hv.Repaint(fake_shoot, 42, scratch)
            repaint.path.write_bytes(b"frame-bytes")
            repaint.last = hv.png_pixels(repaint.path)

            with unittest.mock.patch.object(hv, "wait_until", return_value=False), \
                    unittest.mock.patch.object(hv, "wait_stable", side_effect=AssertionError("redundant wait_stable")), \
                    unittest.mock.patch.object(hv, "log"):
                repaint.wait("the web reload", 20.0, changed=True)

            self.assertTrue(repaint.settled)
            dest = Path(tmp) / "out/after/light.png"
            self.assertTrue(repaint.take(dest))
            self.assertEqual(dest.read_bytes(), b"frame-bytes")
            self.assertFalse(repaint.take(dest), "settled frame is consumed once")

    @_fork_case("WarmCaptureFastPathsTest")
    def test_theme_pair_reuses_settled_repaint_frame_without_redundant_shoot(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "out"
            scratch = Path(tmp) / "scratch"
            scratch.mkdir()
            colors = [b"light-pixels", b"dark-pixels"]
            mode_idx = [-1]
            shoot_calls = []

            def fake_set_theme(_sock, mode, *_a, **_k):
                mode_idx[0] = 0 if mode == "light" else 1
                return []

            def fake_shoot(_pid, path):
                shoot_calls.append(str(path))
                path.write_bytes(colors[mode_idx[0]])
                return "screencapture"

            repaint = hv.Repaint(fake_shoot, 42, scratch)
            with unittest.mock.patch.object(hv, "set_theme", side_effect=fake_set_theme), \
                    unittest.mock.patch.object(hv, "wait_until", side_effect=lambda fn, *a, **k: bool(fn())), \
                    unittest.mock.patch.object(hv, "wait_stable", side_effect=lambda fn, *a, **k: fn()):
                ok = hv.theme_pair("after", out, "/sock", 42, repaint, fake_shoot, {"errors": []})
            self.assertTrue(ok)
            self.assertEqual((out / "after/light.png").read_bytes(), b"light-pixels")
            self.assertEqual((out / "after/dark.png").read_bytes(), b"dark-pixels")
            # No direct shoot calls to out/after/{light,dark}.png; only repaint.path was captured.
            self.assertTrue(all(p.endswith("repaint.png") for p in shoot_calls), shoot_calls)



class HotVerifySpeedOptimizationsTest(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if cls is HotVerifySpeedOptimizationsTest:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    HEAD = "a" * 40
    KEY_PR = "1" * 64
    KEY_HEAD = "2" * 64
    KEY_REF = "3" * 64

    @_fork_case("HotVerifySpeedOptimizationsTest")
    def test_published_web_key_uses_head_and_ref_pointers_before_worktree(self):
        # Without --pr (e.g., sha: source), head/<sha>.json and ref/<sha>/latest.json resolve without hot().web_key.
        planned = {"head": self.HEAD}
        with unittest.mock.patch.object(
            hv, "fetch_json",
            side_effect=lambda url: {"head": self.HEAD, "key": self.KEY_HEAD} if url.endswith(f"/head/{self.HEAD}.json") else None,
        ), unittest.mock.patch.object(hv.hot(), "web_key", side_effect=AssertionError("should not build worktree")):
            self.assertEqual(hv.published_web_key(Path("/nonexistent"), planned), self.KEY_HEAD)

        with unittest.mock.patch.object(
            hv, "fetch_json",
            side_effect=lambda url: {"head": self.HEAD, "key": self.KEY_REF} if url.endswith(f"/ref/{self.HEAD}/latest.json") else None,
        ), unittest.mock.patch.object(hv.hot(), "web_key", side_effect=AssertionError("should not build worktree")):
            self.assertEqual(hv.published_web_key(Path("/nonexistent"), planned), self.KEY_REF)

    @_fork_case("HotVerifySpeedOptimizationsTest")
    def test_published_web_key_pointer_priority_and_validation(self):
        planned = {"head": self.HEAD, "pr": 86737}

        def all_pointers(url):
            if url.endswith("/pr/86737/latest.json"):
                return {"head": self.HEAD, "key": self.KEY_PR}
            if url.endswith(f"/head/{self.HEAD}.json"):
                return {"head": self.HEAD, "key": self.KEY_HEAD}
            if url.endswith(f"/ref/{self.HEAD}/latest.json"):
                return {"head": self.HEAD, "key": self.KEY_REF}
            return None

        with unittest.mock.patch.object(hv, "fetch_json", side_effect=all_pointers),                 unittest.mock.patch.object(hv.hot(), "web_key", side_effect=AssertionError("should not hash")):
            self.assertEqual(hv.published_web_key(Path("/nonexistent"), planned), self.KEY_PR)

        # Mismatched head on PR pointer falls through to matching head/<sha>.json.
        def stale_pr(url):
            if url.endswith("/pr/86737/latest.json"):
                return {"head": "b" * 40, "key": self.KEY_PR}
            if url.endswith(f"/head/{self.HEAD}.json"):
                return {"head": self.HEAD, "key": self.KEY_HEAD}
            return None

        with unittest.mock.patch.object(hv, "fetch_json", side_effect=stale_pr),                 unittest.mock.patch.object(hv.hot(), "web_key", side_effect=AssertionError("should not hash")):
            self.assertEqual(hv.published_web_key(Path("/nonexistent"), planned), self.KEY_HEAD)

    @_fork_case("HotVerifySpeedOptimizationsTest")
    def test_look_web_prefetch_consumes_bundles_and_falls_back_on_miss(self):
        planned = {"head": self.HEAD, "pr": 86737, "layers": ["web"]}
        side = unittest.mock.Mock(env=lambda: {})
        fetches = []

        def fake_fetch(key):
            fetches.append(key)
            return Path("/cached/bundles")

        def fake_run(argv, **_kw):
            return subprocess.CompletedProcess(argv, 0, "", "")

        with unittest.mock.patch.object(
            hv, "fetch_json",
            side_effect=lambda url: {"head": self.HEAD, "key": self.KEY_PR} if url.endswith("/pr/86737/latest.json") else None,
        ), unittest.mock.patch.object(hv, "fetch_bundles", side_effect=fake_fetch):
            prefetch = hv.LookWebPrefetch(planned)
            self.assertIsNotNone(prefetch.take(self.HEAD))
            self.assertEqual(fetches, [self.KEY_PR])
            with unittest.mock.patch.object(hv, "published_web_key", side_effect=AssertionError("re-queried pointer")),                     unittest.mock.patch.object(hv, "fetch_bundles", side_effect=AssertionError("re-fetched bundles")),                     unittest.mock.patch.object(hv.subprocess, "run", side_effect=fake_run):
                done = hv.apply_web(Path("/nonexistent"), planned, None, side, Path("/scratch"), prefetch=prefetch)
        self.assertEqual(done["how"], "published bundles")
        self.assertEqual(done["key"], self.KEY_PR)
        self.assertIn("waited", done["steps_ms"])

        # Miss during prefetch falls back cleanly to published_web_key + fetch_bundles inside apply_web.
        with unittest.mock.patch.object(hv, "fetch_json", return_value=None):
            missed = hv.LookWebPrefetch(planned)
            self.assertIsNotNone(missed.take(self.HEAD))
            self.assertIsNone(missed.key)
        with unittest.mock.patch.object(hv, "published_web_key", return_value=self.KEY_HEAD) as pub,                 unittest.mock.patch.object(hv, "fetch_bundles", return_value=Path("/b2")) as fb,                 unittest.mock.patch.object(hv.subprocess, "run", side_effect=fake_run):
            done = hv.apply_web(Path("/nonexistent"), planned, None, side, Path("/scratch"), prefetch=missed)
        pub.assert_called_once()
        fb.assert_called_once_with(self.KEY_HEAD)
        self.assertEqual(done["key"], self.KEY_HEAD)

    @_fork_case("HotVerifySpeedOptimizationsTest")
    def test_published_web_key_skips_pointer_with_mismatched_abi(self):
        # 2026-12-27 (PR #90240/#90241): pr/N/latest.json was built from the PR merge commit after feat-cmux-next
        # bumped web-abi 11->12 while the PR head and nightly app were both ABI 11. Selecting that pointer crashed
        # web-overlay.sh install after 125-210s of before-capture.
        planned = {"head": self.HEAD, "pr": 90240}

        def pr_abi12_head_abi11(url):
            if url.endswith("/pr/90240/latest.json"):
                return {"head": self.HEAD, "key": self.KEY_PR, "abi": 12}
            if url.endswith(f"/head/{self.HEAD}.json"):
                return {"head": self.HEAD, "key": self.KEY_HEAD, "abi": 11}
            return None

        with unittest.mock.patch.object(hv, "fetch_json", side_effect=pr_abi12_head_abi11),                 unittest.mock.patch.object(hv.hot(), "web_key", side_effect=AssertionError("should not hash")):
            self.assertEqual(hv.published_web_key(Path("/nonexistent"), planned, app_abi=11), self.KEY_HEAD)
            self.assertEqual(hv.published_web_key(Path("/nonexistent"), planned, app_abi=12), self.KEY_PR)

        # When every published pointer/manifest has mismatched ABI, return None so apply_web falls back cleanly.
        def only_abi12(url):
            if url.endswith("/pr/90240/latest.json"):
                return {"head": self.HEAD, "key": self.KEY_PR, "abi": 12}
            if url.endswith("/manifest.json"):
                return {"key": self.KEY_REF, "abi": 12}
            return None

        with unittest.mock.patch.object(hv, "fetch_json", side_effect=only_abi12),                 unittest.mock.patch.object(hv.hot(), "web_key", return_value=self.KEY_REF):
            self.assertIsNone(hv.published_web_key(Path("/nonexistent"), planned, app_abi=11))

    @_fork_case("HotVerifySpeedOptimizationsTest")
    def test_look_web_prefetch_skips_mismatched_abi_pointer(self):
        planned = {"head": self.HEAD, "pr": 90240, "layers": ["web"]}
        with unittest.mock.patch.object(
            hv, "fetch_json",
            side_effect=lambda url: {"head": self.HEAD, "key": self.KEY_PR, "abi": 12} if url.endswith("/pr/90240/latest.json") else None,
        ), unittest.mock.patch.object(hv, "fetch_bundles", side_effect=AssertionError("must not fetch ABI-mismatched bundles")):
            prefetch = hv.LookWebPrefetch(planned, app_abi=11)
            self.assertIsNotNone(prefetch.take(self.HEAD))
            self.assertIsNone(prefetch.key)
            self.assertIsNone(prefetch.bundles)

    @_fork_case("HotVerifySpeedOptimizationsTest")
    def test_apply_web_falls_back_to_dev_server_when_unpacked_bundle_abi_mismatches_app(self):
        planned = {"head": self.HEAD, "pr": 90240, "layers": ["web"]}
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            app_dir = root / "cmux.app"
            app_abi_file = app_dir / hv.hot().APP_ABI
            app_abi_file.parent.mkdir(parents=True, exist_ok=True)
            app_abi_file.write_text(json.dumps({"abi": 11}))
            bundles_dir = root / "bundles"
            bundle_abi_file = bundles_dir / hv.BUNDLE_PAGES / "web-abi.json"
            bundle_abi_file.parent.mkdir(parents=True, exist_ok=True)
            bundle_abi_file.write_text(json.dumps({"abi": 12}))

            side = unittest.mock.Mock(env=lambda: {}, state=lambda: {}, app=lambda: app_dir)
            side.name = "side"
            cmds = []

            def fake_run(argv, **_kw):
                cmds.append(argv)
                if "ls-remote" in argv:
                    return subprocess.CompletedProcess(argv, 0, f"{self.HEAD}\trefs/heads/pr-branch\n", "")
                return subprocess.CompletedProcess(argv, 0, "", "")

            with unittest.mock.patch.object(hv, "published_web_key", return_value=self.KEY_PR),                     unittest.mock.patch.object(hv, "fetch_bundles", return_value=bundles_dir),                     unittest.mock.patch.object(hv.shutil, "which", return_value="/bin/bun"),                     unittest.mock.patch.object(hv, "base_tip", return_value="origin/feat-cmux-next"),                     unittest.mock.patch.object(hv, "web_checkout", return_value=root / "tree"),                     unittest.mock.patch.object(hv, "free_port", return_value=4321),                     unittest.mock.patch.object(hv.subprocess, "run", side_effect=fake_run):
                done = hv.apply_web(Path("/nonexistent"), planned, None, side, root / "scratch")

        self.assertEqual(done["how"], "dev server")
        self.assertFalse(any("install" in argv for argv in cmds), cmds)
        self.assertTrue(any("server" in argv and "--local" in argv for argv in cmds), cmds)

    @_fork_case("HotVerifySpeedOptimizationsTest")
    def test_make_flow_gif_passes_max_bytes_and_advances_on_early_abort(self):
        calls = []
        with tempfile.TemporaryDirectory() as tmp:
            mp4 = Path(tmp) / "clip.mp4"
            gif = Path(tmp) / "clip.gif"
            mp4.write_bytes(b"mp4")

            def fake_run(argv, **_kw):
                calls.append(argv)
                if len(calls) == 1:
                    # First step aborts early with exit code 2 once streaming bytes cross GIF_MAX_BYTES.
                    return subprocess.CompletedProcess(
                        argv, 2, "", "make-gif: over-limit bytes=9000100 limit=9000000 at=400/3000\n"
                    )
                gif.write_bytes(b"GIF89a-small")
                return subprocess.CompletedProcess(argv, 0, "", "")

            with unittest.mock.patch.object(hv.shutil, "which", return_value=None),                     unittest.mock.patch.object(hv, "swift_tool", return_value=Path("/tmp/make-gif")) as compile_tool,                     unittest.mock.patch.object(hv.subprocess, "run", side_effect=fake_run):
                why = hv.make_flow_gif(mp4, gif)
            self.assertIsNone(why)
            self.assertTrue(gif.is_file())
            compile_tool.assert_called_once()
            self.assertEqual(len(calls), 2)
            self.assertEqual(calls[0][-1], str(hv.look_flow.GIF_MAX_BYTES))
            self.assertEqual(calls[1][-1], str(hv.look_flow.GIF_MAX_BYTES))

    @_fork_case("HotVerifySpeedOptimizationsTest")
    def test_flow_pass_defers_and_finish_flow_gifs_collects_concurrently_in_order(self):
        with tempfile.TemporaryDirectory() as tmp:
            out, scratch = Path(tmp, "out"), Path(tmp, "scratch")
            out.mkdir()
            pending = []
            info = {"errors": [], "gif": False}

            class FakeVideo:
                running = False

                def __init__(self, folder, kit, stage, sock=None):
                    self.folder, self.stage, self.facts = folder, stage, {"window": True}

                def start(self, pid):
                    return 1

                def stop(self):
                    mp4 = self.folder / f"{self.stage}.mp4"
                    mp4.write_bytes(b"mp4")
                    return mp4

            kit = unittest.mock.Mock()
            ctx = {"out": out, "kit": kit, "pid": 1, "sock": "s", "app": Path("/app"), "env": {}, "prepared": None,
                   "scratch": scratch, "no_video": False, "pending_gifs": pending}
            with unittest.mock.patch.object(hv, "run_kit_steps", return_value=[{"ok": True}]),                     unittest.mock.patch.object(hv, "Video", FakeVideo),                     unittest.mock.patch.object(hv, "make_flow_gif", side_effect=AssertionError("ran synchronously")):
                hv.flow_pass("before", {}, [{"name": "s"}], info, ctx)
                hv.flow_pass("after", {}, [{"name": "s"}], info, ctx)
            self.assertEqual([stage for stage, _, _ in pending], ["before", "after"])

            def fake_gif(mp4, dest):
                if dest.name == "before.gif":
                    return "over limit"
                dest.write_bytes(b"GIF89a")
                return None

            with hv.concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
                futures = [(stage, pool.submit(fake_gif, mp4, dest)) for stage, mp4, dest in pending]
                hv.finish_flow_gifs(futures, info)
            self.assertTrue(info["gif"])
            self.assertEqual(info["errors"], ["flow before gif: over limit"])

    @_fork_case("HotVerifySpeedOptimizationsTest")
    def test_swift_tool_concurrent_cold_compile_runs_once_without_race(self):
        compiles = []
        with tempfile.TemporaryDirectory() as tmp:
            cache = Path(tmp) / "cache"
            src = Path(tmp) / "make-gif.swift"
            src.write_text("print(1)\n")

            def fake_run(argv, **_kw):
                out = Path(argv[argv.index("-o") + 1])
                compiles.append(out.name)
                hv.time.sleep(0.05)
                out.write_bytes(b"binary")
                return subprocess.CompletedProcess(argv, 0, "", "")

            with unittest.mock.patch.object(hv, "cache_dir", return_value=cache),                     unittest.mock.patch.object(hv.subprocess, "run", side_effect=fake_run):
                with hv.concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
                    f1 = pool.submit(hv.swift_tool, src)
                    f2 = pool.submit(hv.swift_tool, src)
                    b1, b2 = f1.result(), f2.result()
            self.assertEqual(b1, b2)
            self.assertTrue(b1.is_file())
            self.assertEqual(len(compiles), 1)
            self.assertEqual(list(cache.iterdir()), [b1])


class BuildProofRecordTests(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if cls is BuildProofRecordTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    @staticmethod
    def _png(rgb: tuple[int, int, int]) -> bytes:
        import struct
        import zlib
        w, h = 4, 4
        raw = b"".join(b"\x00" + bytes(rgb) * w for _ in range(h))

        def chunk(kind: bytes, data: bytes) -> bytes:
            return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)

        return (b"\x89PNG\r\n\x1a\n"
                + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
                + chunk(b"IDAT", zlib.compress(raw))
                + chunk(b"IEND", b""))

    def _verdict_module(self):
        ci_dir = str(Path(__file__).resolve().parents[3] / "scripts" / "ci")
        if ci_dir not in sys.path:
            sys.path.insert(0, ci_dir)
        import ui_proof_verdict
        return ui_proof_verdict

    @_fork_case("BuildProofRecordTests")
    def test_build_proof_record_collects_flow_after_shots_diffed_against_before(self):
        u = self._verdict_module()
        head = "a" * 40
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            for side, light_rgb, dark_rgb in (("before", (240, 240, 240), (20, 20, 20)),
                                              ("after", (200, 210, 220), (60, 70, 80))):
                (out / side).mkdir()
                (out / side / "light.png").write_bytes(self._png(light_rgb))
                (out / side / "dark.png").write_bytes(self._png(dark_rgb))
            flow = out / "flow"
            flow.mkdir()
            for stem, after_rgb in (
                ("transcript-before-reply", (10, 20, 30)),
                ("transcript-streaming", (100, 110, 120)),
                ("transcript-streaming-later", (150, 160, 170)),
                ("transcript-reply-done", (200, 210, 220)),
            ):
                (flow / f"before-{stem}.png").write_bytes(self._png((10, 20, 30)))
                (flow / f"after-{stem}.png").write_bytes(self._png(after_rgb))
            (out / "video.mp4").write_bytes(b"mp4")
            (out / "receipt.json").write_text(json.dumps({
                "plan": {"layers": ["web"], "base": "b" * 40}, "app": {"commit": "c" * 40},
                "steps": [], "errors": [], "phases": {"total": 25.0}}))

            rec = hv.build_proof_record(u, out, repo="o/r", pr=7, head=head)
            self.assertEqual(rec["verdict"], "pass")
            self.assertEqual(rec["visual"], {"screens": 6, "baselined": 6, "changed": 5, "video": True, "diffed": True})
            names = [c["name"] for c in rec["captures"]]
            self.assertEqual(names, [
                "after/dark.png", "after/light.png",
                "flow/after-transcript-before-reply.png",
                "flow/after-transcript-reply-done.png",
                "flow/after-transcript-streaming-later.png",
                "flow/after-transcript-streaming.png",
            ])
            by_name = {c["name"]: c for c in rec["captures"]}
            self.assertEqual(by_name["flow/after-transcript-before-reply.png"]["verdict"], "same")
            self.assertEqual(by_name["flow/after-transcript-streaming.png"]["verdict"], "changed")
            state, desc = u.verdict("web", "Visible-UI: complete", {"web-flows": rec}, ["webviews/src/NewCard.tsx"], 7)
            self.assertEqual(state, "success", desc)

            # Zero double-counting when ui_proof_verdict.build_record already includes flow/after-*.png.
            with unittest.mock.patch.object(u, "build_record", return_value=rec):
                rec_again = hv.build_proof_record(u, out, repo="o/r", pr=7, head=head)
            self.assertEqual(len(rec_again["captures"]), 6)
            self.assertEqual(rec_again["visual"]["screens"], 6)

            # A flow/after shot without a flow/before pair is recorded as "new".
            (flow / "after-extra.png").write_bytes(self._png((1, 2, 3)))
            rec_new = hv.build_proof_record(u, out, repo="o/r", pr=7, head=head)
            self.assertEqual(rec_new["visual"]["screens"], 7)
            self.assertEqual({c["name"]: c["verdict"] for c in rec_new["captures"]}["flow/after-extra.png"], "new")

    @_fork_case("BuildProofRecordTests")
    def test_build_proof_record_classifies_startup_control_socket_timeouts_as_infra(self):
        u = self._verdict_module()
        head = "a" * 40
        for why in (
            "LookError: settings.set appearance.theme: timed out (after 1 tries, 30.0 s)",
            "LookError: settings.set appearance.theme: timed out (after 3 tries, 77.0 s); app launch: running True\nno output",
            "before (NIGHTLY's copy, not the change): LookError: settings.set appearance.theme: timed out (after 2 tries, 51.0 s)",
            "LookError: the copy's control socket: nothing within 120 s; app launch: running True\nno output from the copy",
        ):
            with self.subTest(why=why):
                self.assertTrue(hv.is_control_socket_timeout_infra(u, why))
        for why in (
            "LookError: the copy's control socket: nothing within 120 s; app launch: running False\ncrash: Fatal error: boom",
            "LookError: settings.set appearance.theme: timed out (after 2 tries, 51.0 s); app launch: running False",
            'flow: flow share step 1 (open): {"error": "settings.set appearance.theme: timed out"}',
            "step theme: text 'settings.set appearance.theme: timed out' not found",
        ):
            with self.subTest(why=why):
                self.assertFalse(hv.is_control_socket_timeout_infra(u, why))

        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            (out / "after").mkdir()
            (out / "receipt.json").write_text(json.dumps({
                "plan": {"layers": ["web"]},
                "errors": [
                    "LookError: settings.set appearance.theme: timed out (after 3 tries, 77.0 s)",
                    "flow: flow transcript-streaming: its steps never ran on the copy with the change in",
                ],
            }))
            rec = hv.build_proof_record(u, out, repo="o/r", pr=7, head=head)
            self.assertEqual(rec["runs"][0]["result"], "error")
            self.assertEqual(rec["runs"][0]["reason"], "infra: control socket timeout")
            self.assertEqual(u.verdict("web", "", {"web-flows": rec}, [], 7)[0], "pending")

        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            (out / "after").mkdir()
            (out / "receipt.json").write_text(json.dumps({
                "plan": {"layers": ["web"]},
                "errors": [
                    "LookError: the copy's control socket: nothing within 120 s; app launch: running False\ncrash: Fatal error: boom",
                ],
            }))
            rec = hv.build_proof_record(u, out, repo="o/r", pr=7, head=head)
            self.assertEqual(rec["runs"][0]["result"], "fail")


_FORK_CLASSES.update({"PlanTest": PlanTest, "PublishOntoTreeTest": PublishOntoTreeTest, "ApplyRustTest": ApplyRustTest, "PublishedPullRequestWebTest": PublishedPullRequestWebTest, "ZigProvisionTest": ZigProvisionTest, "WebTreeCratesTest": WebTreeCratesTest, "RecycledCheckoutTest": RecycledCheckoutTest, "KeptWebTest": KeptWebTest, "WebPrefetchTest": WebPrefetchTest, "KeptDevServerTest": KeptDevServerTest, "GoldenCopyTest": GoldenCopyTest, "MarkerTest": MarkerTest, "WhyFailedTest": WhyFailedTest, "GitRetryTest": GitRetryTest, "FetchRemotesTest": FetchRemotesTest, "WidenSparseTest": WidenSparseTest, "BrowserEngineTest": BrowserEngineTest, "SideRecordTest": SideRecordTest, "InspectSideTest": InspectSideTest, "ControlSocketTest": ControlSocketTest, "VideoTest": VideoTest, "LookKitErrorTest": LookKitErrorTest, "FlowCleanupTest": FlowCleanupTest, "LookBeforeCopyTest": LookBeforeCopyTest, "SetThemeTest": SetThemeTest, "ScreenshotFreshnessTest": ScreenshotFreshnessTest, "ShooterFallbackTest": ShooterFallbackTest, "IsolatedHarnessTest": IsolatedHarnessTest, "KitLookSkipsOnboarding": KitLookSkipsOnboarding, "LaunchBound": LaunchBound, "LaunchFailureTest": LaunchFailureTest, "FinishLogsErrors": FinishLogsErrors, "HotApplyWhyTest": HotApplyWhyTest, "GithubRefsSeedTest": GithubRefsSeedTest, "SlimWebSparseTest": SlimWebSparseTest, "WarmCaptureFastPathsTest": WarmCaptureFastPathsTest, "HotVerifySpeedOptimizationsTest": HotVerifySpeedOptimizationsTest, "BuildProofRecordTests": BuildProofRecordTests})


if __name__ == "__main__":
    unittest.main()
