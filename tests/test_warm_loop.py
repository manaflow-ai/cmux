#!/usr/bin/env python3
"""scripts/cmux-next/loop.py: which rung a change takes, the slot choice, and the working-tree snapshot."""
import importlib.util
import os
import subprocess
import sys
import tempfile
import time
import functools
import multiprocessing
import threading
import unittest
from pathlib import Path
from unittest import mock

ROOT = os.path.realpath(os.path.join(os.path.dirname(__file__), ".."))
spec = importlib.util.spec_from_file_location("loop", os.path.join(ROOT, "scripts", "cmux-next", "loop.py"))
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)

APP = "Packages/macOS/CmuxNext/Sources/CmuxNextOnboarding/Views/OnboardingCardView.swift"


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


def _fork_case(fn):
    @functools.wraps(fn)
    def wrapper(self):
        if getattr(self, "_running_in_pool", False):
            return fn(self)
        key = (type(self).__name__, fn.__name__)
        if key not in _FORK_RESULTS:
            return fn(self)
        outcome = _FORK_RESULTS[key]
        if outcome is not None:
            kind, detail = outcome
            if kind == "skip":
                self.skipTest(detail)
            self.fail(detail)

    wrapper._is_fork_case = True
    return wrapper


_FORK_RESULTS = {}
_FORK_CLASSES = {}


def _run_fork_case(item):
    cls_name, method_name = item
    cls = _FORK_CLASSES[cls_name]
    inst = cls(methodName=method_name)
    inst._running_in_pool = True
    res = unittest.TestResult()
    inst.run(res)
    if res.skipped:
        return item, ("skip", res.skipped[0][1])
    problems = [f"{test}\n{tb}" for test, tb in (*res.failures, *res.errors)]
    if problems:
        return item, ("fail", "\n".join(problems))
    return item, None


def _run_cases_in_fork_pool(classes, max_workers: int = 8):
    items = []
    cls_map = {}
    for cls in classes:
        cls_map[cls.__name__] = cls
        for name, val in sorted(cls.__dict__.items()):
            if getattr(val, "_is_fork_case", False):
                items.append((cls.__name__, name))
    if not items:
        return {}
    prev_classes = dict(_FORK_CLASSES)
    _FORK_CLASSES.update(cls_map)
    try:
        workers = min(_usable_cpus(), len(items), max_workers)
        if (
            workers >= 2
            and threading.active_count() == 1
            and getattr(sys.modules.get(__name__), "_run_fork_case", None) is _run_fork_case
        ):
            try:
                ctx = multiprocessing.get_context("fork")
                pool = ctx.Pool(processes=workers)
                try:
                    out = pool.map(_run_fork_case, items)
                    pool.close()
                    pool.join()
                except BaseException:
                    pool.terminate()
                    pool.join()
                    raise
                return dict(out)
            except (OSError, ValueError):
                pass
        return dict(_run_fork_case(item) for item in items)
    finally:
        _FORK_CLASSES.clear()
        _FORK_CLASSES.update(prev_classes)


def setUpModule():
    names = ('SlotBusyAnswer', 'Snapshot', 'RunMarked', 'SyncSubmodules', 'WindowServerProbe', 'BundleWaitsForCargo', 'OntoBaseLanePushes', 'OntoBaseFromAnotherLane', 'DaemonsByTree')
    present = [globals()[n] for n in names if n in globals()]
    _FORK_RESULTS.update(_run_cases_in_fork_pool(present, max_workers=8))


class Classify(unittest.TestCase):
    def test_swift_edit_is_live(self):
        self.assertEqual(loop.classify([("M", APP)]), "swift-live")

    def test_new_swift_file_rebuilds(self):
        self.assertEqual(loop.classify([("A", APP.replace("OnboardingCardView", "New"))]), "rebuild")

    def test_non_cmuxnext_swift_rebuilds(self):
        self.assertEqual(loop.classify([("M", "Packages/Shared/CmuxHomeCore/Sources/CmuxHomeCore/A.swift")]), "rebuild")

    def test_rust_only_swaps(self):
        self.assertEqual(loop.classify([("M", "cmux-tui/crates/cmux-tui/src/bin/cmux-tui/identify.rs")]), "rust-swap")

    def test_rust_and_swift_rebuild(self):
        self.assertEqual(loop.classify([("M", APP), ("M", "cmux-tui/crates/a/src/lib.rs")]), "rebuild")

    def test_docs_only_is_none(self):
        self.assertEqual(loop.classify([("M", "docs/cmux-next/warm-loop.md"), ("A", "tests/test_x.py")]), "none")

    def test_docs_beside_swift_stays_live(self):
        self.assertEqual(loop.classify([("M", APP), ("M", "docs/x.md")]), "swift-live")

    def test_files_no_slot_build_reads_stay_live(self):
        for path in ("webviews/test/x.test.ts", "webviews/bench/x.bench.ts", "ci/run", ".gitignore",
                     "Packages/iOS/CmuxConversation/Sources/CmuxConversationUI/A.swift"):
            with self.subTest(path):
                self.assertEqual(loop.classify([("M", APP), ("M", path)]), "swift-live")
        self.assertEqual(loop.classify([("M", "ci/run")]), "none")

    def test_swift_and_web_take_both_live_rungs(self):
        self.assertEqual(loop.classify([("M", APP), ("M", "webviews/src/a.tsx")]), "swift-web-live")
        self.assertEqual(loop.classify([("M", APP), ("A", "webviews/src/b.tsx")]), "swift-web-live")

    def test_web_beside_rust_or_a_new_swift_file_rebuilds(self):
        self.assertEqual(loop.classify([("M", "webviews/src/a.tsx"), ("M", "cmux-tui/crates/a/src/lib.rs")]), "rebuild")
        self.assertEqual(loop.classify([("A", APP.replace("OnboardingCardView", "New")),
                                        ("M", "webviews/src/a.tsx")]), "rebuild")

    def test_native_and_shared_swift_still_rebuild(self):
        self.assertEqual(loop.classify([("M", "Native/OptChat/optchat-chief/src/acpmux.rs")]), "rebuild")
        self.assertEqual(loop.classify([("M", "cmux-next-ios/rust/crates/cmux-mobile-host/src/lib.rs")]), "rebuild")


class Choose(unittest.TestCase):
    def test_free_then_branch_then_load(self):
        slots = [
            {"host": "a", "slot": "a", "ready": True, "busy": True, "branch": "x", "load": [1]},
            {"host": "b", "slot": "a", "ready": True, "busy": False, "branch": "y", "load": [2]},
            {"host": "c", "slot": "a", "ready": True, "busy": False, "branch": "x", "load": [9]},
            {"host": "d", "slot": "a", "ready": False, "busy": False, "branch": "x", "load": [0]},
        ]
        self.assertEqual(loop.choose(slots, "x")["host"], "c")
        self.assertEqual(loop.choose(slots, "z")["host"], "b")
        self.assertIsNone(loop.choose([], "x"))

    def test_capacity_ratio_is_the_load_metric_when_present(self):
        slots = [
            {"host": "raw-low", "slot": "a", "ready": True, "busy": False, "branch": "x", "load": [0.2],
             "capacity": {"cpu": {"load_ratio": 0.4}}},
            {"host": "ratio-low", "slot": "a", "ready": True, "busy": False, "branch": "x", "load": [2.0],
             "capacity": {"cpu": {"load_ratio": 0.1}}},
        ]
        self.assertEqual(loop.choose(slots, "x")["host"], "ratio-low")


class Capacity(unittest.TestCase):
    def test_capacity_reports_cpu_ratio_and_ram(self):
        pages = {"SC_PAGE_SIZE": 4096, "SC_PHYS_PAGES": 4 * 1024 ** 2,
                 "SC_AVPHYS_PAGES": 1024 ** 2}
        with mock.patch.object(loop.os, "getloadavg", return_value=(4.0, 3.0, 2.0)), \
             mock.patch.object(loop.os, "cpu_count", return_value=8), \
             mock.patch.object(loop.os, "sysconf", side_effect=pages.__getitem__):
            capacity = loop.host_capacity()
        self.assertEqual(capacity["cpu"]["load"], [4.0, 3.0, 2.0])
        self.assertEqual(capacity["cpu"]["cores"], 8)
        self.assertEqual(capacity["cpu"]["load_ratio"], 0.5)
        self.assertFalse(capacity["cpu"]["startable"])
        self.assertEqual(capacity["ram"], {"total_gb": 16.0, "available_gb": 4.0})

    def test_capacity_tolerates_missing_ram_sysconf(self):
        with mock.patch.object(loop.os, "getloadavg", return_value=(1.0, 1.0, 1.0)), \
             mock.patch.object(loop.os, "cpu_count", return_value=4), \
             mock.patch.object(loop.os, "sysconf", side_effect=ValueError):
            capacity = loop.host_capacity()
        self.assertEqual(capacity["cpu"]["load_ratio"], 0.25)
        self.assertTrue(capacity["cpu"]["startable"])
        self.assertEqual(capacity["ram"], {"total_gb": None, "available_gb": None})


class SlotPhase(unittest.TestCase):
    """status, lease and pick share one "is it free" predicate (a slot in setup once printed `free`, then lease said
    "no free slot")."""
    NOW = 1000.0

    def slot(self, **kw):
        return {"host": "h", "slot": "a", "ready": True, "busy": False, "load": [1], **kw}

    def test_setup_is_not_free_anywhere(self):
        s = self.slot(ready=False, busy=True, owner="setup by x", busy_since=self.NOW - 30, state="setup")
        self.assertEqual(loop.slot_phase(s, self.NOW)[0], "setup")
        self.assertFalse(loop.slot_is_free(s, self.NOW))
        self.assertFalse(loop.lease_free(s, self.NOW))
        self.assertIsNone(loop.choose([s], None))

    def test_move_back_after_release_reads_setup_with_progress(self):
        s = self.slot(ready=False, busy=True, owner=loop.KEEP_WARM_OWNER, busy_since=self.NOW - 42)
        phase, detail = loop.slot_phase(s, self.NOW)
        self.assertEqual(phase, "setup")
        self.assertIn(loop.BASE_BRANCH, detail)
        self.assertIn("42 s", detail)

    def test_free_and_keep_warm_build_are_leasable(self):
        self.assertTrue(loop.lease_free(self.slot(), self.NOW))
        kw = self.slot(busy=True, owner=loop.KEEP_WARM_OWNER)
        self.assertTrue(loop.lease_free(kw, self.NOW))

    def test_push_busy_leased_and_unhealthy_are_not_leasable(self):
        live = {"id": "i", "holder": "me", "expires_at": self.NOW + 60}
        for s, phase in ((self.slot(busy=True, owner="push"), "busy"), (self.slot(lease=live), "leased"),
                         (self.slot(unhealthy=["no app"]), "unhealthy")):
            self.assertEqual(loop.slot_phase(s, self.NOW)[0], phase)
            self.assertFalse(loop.lease_free(s, self.NOW))
        self.assertTrue(loop.lease_free(self.slot(lease={**live, "expires_at": self.NOW - 1}), self.NOW))

    def test_leased_slot_is_never_picked(self):
        live = {"id": "i", "holder": "me", "expires_at": time.time() + 9999}
        self.assertIsNone(loop.choose([self.slot(lease=live)], None))

    def test_error_names_the_real_state(self):
        s = self.slot(ready=False, busy=True, owner=loop.KEEP_WARM_OWNER, busy_since=self.NOW - 5)
        msg = loop.no_free_error([s], "a", self.NOW)
        self.assertIn("setting up", msg)
        self.assertIn(loop.BASE_BRANCH, msg)
        self.assertNotEqual(msg, "no free slot")


class SlotBusyAnswer(unittest.TestCase):
    """A busy slot says who holds it and what it does; the lease's own holder waits for it; the client never reads a
    bare "exited 0" (2026-12-09: a holder's push right after its lease built read "slot busy (lease NAME)")."""

    def paths(self, root):
        cache = loop.Path(root)
        return {"cache": cache, "state": cache / "state.json", "lock": cache / "busy.lock"}

    @_fork_case
    def test_busy_text_names_the_lease_setup_pid_and_time(self):
        msg = loop.busy_text("a", {"owner": "lease ccns", "busy_pid": 123, "busy_since": 1000.0}, 1030.0)
        self.assertTrue(msg.startswith("slot-a busy: lease ccns's setup (pid 123, since "))
        self.assertIn("30 s", msg)
        self.assertIn("a push of lane/x", loop.busy_text("a", {"owner": "lane/x"}))
        self.assertIn("keep-warm", loop.busy_text("a", {"owner": loop.KEEP_WARM_OWNER}))

    def hold(self, p, owner, seconds):
        """Another process holds the slot's lock for `seconds`, as a lease's setup does."""
        code = ("import fcntl,json,os,sys,time; p=sys.argv[1]; fh=open(p+'/busy.lock','a'); "
                "fcntl.flock(fh,fcntl.LOCK_EX); json.dump({'busy':True,'owner':sys.argv[2],'busy_pid':os.getpid(),"
                "'busy_since':time.time()},open(p+'/state.json','w')); print('held',flush=True); time.sleep(float(sys.argv[3]))")
        proc = subprocess.Popen([sys.executable, "-c", code, str(p["cache"]), owner, str(seconds)],
                                stdout=subprocess.PIPE, text=True)
        self.assertEqual(proc.stdout.readline().strip(), "held")
        return proc

    @_fork_case
    def test_non_holder_is_refused_at_once_with_the_holder_named(self):
        with tempfile.TemporaryDirectory() as root:
            p = self.paths(root)
            proc = self.hold(p, "lease ccns", 5)
            try:
                with self.assertRaises(loop.SlotBusy) as got:
                    with loop.Busy(p, {}, "lane/other", slot="a"):
                        pass
                self.assertEqual(got.exception.code, loop.EXIT_BUSY)
                self.assertIn("lease ccns's setup", got.exception.text)
                self.assertIn(f"pid {proc.pid}", got.exception.text)
            finally:
                proc.kill()
                proc.wait()
                proc.stdout.close()

    @_fork_case
    def test_holder_waits_for_its_lease_setup_then_applies(self):
        with tempfile.TemporaryDirectory() as root:
            p = self.paths(root)
            proc = self.hold(p, "lease ccns", 1.5)
            try:
                t = time.monotonic()
                state = {}
                with loop.Busy(p, state, "lane/mine", wait_s=30, slot="a"):
                    self.assertGreater(time.monotonic() - t, 0.5)
                    self.assertEqual(state["owner"], "lane/mine")
            finally:
                proc.kill()
                proc.wait()
                proc.stdout.close()

    @_fork_case
    def test_holder_wait_is_bounded(self):
        with tempfile.TemporaryDirectory() as root:
            p = self.paths(root)
            proc = self.hold(p, "lease ccns", 30)
            try:
                with self.assertRaises(loop.SlotBusy) as got:
                    with loop.Busy(p, {}, "lane/mine", wait_s=0.1, slot="a"):
                        pass
                self.assertIn("waited", got.exception.text)
            finally:
                proc.kill()
                proc.wait()
                proc.stdout.close()

    @_fork_case
    def test_client_reads_the_answer_from_stdout_or_stderr(self):
        R = subprocess.CompletedProcess
        self.assertEqual(loop.apply_result(R([], 0, '{"ok": true}\n', ""))["ok"], True)
        busy = loop.apply_result(R([], 6, "", 'loop 1 x\n{"ok": false, "error": "slot-a busy: x"}\n'))
        self.assertEqual(busy["error"], "slot-a busy: x")
        self.assertEqual(busy["exit"], 6)
        none = loop.apply_result(R([], 0, "", "Traceback: boom\n"))
        self.assertNotEqual(none["error"], "remote apply exited 0")
        self.assertIn("boom", none["error"])

    @_fork_case
    def test_streamed_keeps_stderr_and_stdout(self):
        res = loop.streamed([sys.executable, "-c", "import sys; print('{\"ok\": true}'); print('log', file=sys.stderr)"],
                            None, 30, False)
        self.assertEqual(res.returncode, 0)
        self.assertIn('"ok"', res.stdout)
        self.assertIn("log", res.stderr)


class Snapshot(unittest.TestCase):
    def git(self, repo, *args):
        return subprocess.run(["git", "-C", repo, *args], check=True, capture_output=True, text=True).stdout.strip()

    @_fork_case
    def test_clean_is_head_and_dirty_carries_untracked(self):
        with tempfile.TemporaryDirectory() as repo:
            self.git(repo, "init", "-q")
            self.git(repo, "config", "user.email", "t@example.com")
            self.git(repo, "config", "user.name", "t")
            for name in ("a.txt", "b.txt"):
                with open(os.path.join(repo, name), "w") as f:
                    f.write(name)
            self.git(repo, "add", ".")
            self.git(repo, "commit", "-qm", "base")
            head = self.git(repo, "rev-parse", "HEAD")
            self.assertEqual(loop.snapshot_commit(loop.Path(repo)), head)
            with open(os.path.join(repo, "a.txt"), "w") as f:
                f.write("edited")
            with open(os.path.join(repo, "new.txt"), "w") as f:
                f.write("new")
            snap = loop.snapshot_commit(loop.Path(repo))
            self.assertNotEqual(snap, head)
            self.assertEqual(self.git(repo, "show", f"{snap}:a.txt"), "edited")
            self.assertEqual(self.git(repo, "show", f"{snap}:new.txt"), "new")
            self.assertEqual(self.git(repo, "show", f"{snap}:b.txt"), "b.txt")
            # The real index is untouched.
            self.assertIn("?? new.txt", self.git(repo, "status", "--porcelain"))

    @_fork_case
    def test_sparse_checkout_keeps_absent_files(self):
        with tempfile.TemporaryDirectory() as repo:
            self.git(repo, "init", "-q")
            self.git(repo, "config", "user.email", "t@example.com")
            self.git(repo, "config", "user.name", "t")
            os.makedirs(os.path.join(repo, "in"))
            os.makedirs(os.path.join(repo, "out"))
            for name in ("in/a.txt", "out/b.txt"):
                with open(os.path.join(repo, name), "w") as f:
                    f.write(name)
            self.git(repo, "add", ".")
            self.git(repo, "commit", "-qm", "base")
            self.git(repo, "sparse-checkout", "set", "in")
            with open(os.path.join(repo, "in/a.txt"), "w") as f:
                f.write("edited")
            snap = loop.snapshot_commit(loop.Path(repo))
            self.assertEqual(self.git(repo, "show", f"{snap}:out/b.txt"), "out/b.txt")
            self.assertEqual(self.git(repo, "show", f"{snap}:in/a.txt"), "edited")


class ProfileBudget(unittest.TestCase):
    """The try profile under a byte budget, oldest entries first, its binaries kept (a try/ profile grew under
    the whole-target cap until its Mac ran out of disk)."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.target = loop.Path(self.tmp.name) / "cargo-target"
        self.prof = self.target / "try"
        self.p = {"cargo": self.target}
        os.environ.pop("LOOP_CARGO_PROFILE", None)

    def tearDown(self):
        self.tmp.cleanup()

    def put(self, rel, mib, age_h):
        f = self.prof / rel
        f.parent.mkdir(parents=True, exist_ok=True)
        with open(f, "wb") as fh:
            fh.write(os.urandom(mib << 20))
        t = loop.time.time() - age_h * 3600
        os.utime(f, (t, t))
        if f.parent != self.prof:
            os.utime(f.parent, (t, t))
        return f

    def test_over_budget_drops_oldest_keeps_binaries(self):
        old = self.put("deps/libold-aaa.rlib", 4, 3)
        mid = self.put("incremental/cmux_tui-bbb/s-1", 4, 2)
        new = self.put("deps/libnew-ccc.rlib", 4, 0.1)
        binary = self.put("cmux-tui", 4, 5)
        (self.prof / loop.LIVE_STAMP).write_text(f"{loop.time.time() - 3 * 60}\n")  # a build marked its units
        report = []
        freed = loop.budget_profile(self.p, report, cap_gb=12 / 1024)  # 12 MiB budget, 16 MiB present
        self.assertFalse(old.exists())
        self.assertFalse(mid.exists())
        self.assertTrue(new.exists())
        self.assertTrue(binary.exists())
        self.assertGreaterEqual(freed, 8 << 20)
        self.assertEqual(len(report), 1)
        self.assertEqual([e.name for e in self.target.iterdir()], ["try"])

    def test_unmarked_profile_is_kept(self):
        # No build has marked its live units (the profile predates the mark, or every push since skipped cargo):
        # oldest-first would drop the dependency units the next build reuses.
        dep = self.put("deps/libserde-aaaaaaaaaaaaaaaa.rlib", 4, 2)  # inside UNMARKED_KEEP_H
        own = self.put("deps/cmux_tui-bbbbbbbbbbbbbbbb", 4, 0.1)
        report = []
        self.assertEqual(loop.budget_profile(self.p, report, cap_gb=4 / 1024), 0)
        self.assertTrue(dep.exists())
        self.assertTrue(own.exists())
        self.assertEqual(report, [])
        self.assertEqual([e.name for e in self.target.iterdir()], ["try"])

    def test_under_budget_touches_nothing(self):
        f = self.put("deps/liba-aaa.rlib", 2, 30)
        self.assertEqual(loop.budget_profile(self.p, [], cap_gb=1), 0)
        self.assertTrue(f.exists())

    def test_cargo_build_budgets_first(self):
        calls = []
        orig = (loop.budget_profile, loop.run, loop.git, loop.build_env, loop.jobs)
        loop.budget_profile = lambda p, report: calls.append("budget")
        loop.run = lambda *a, **k: calls.append("cargo") or mock.Mock(returncode=0, stdout="", stderr="")
        loop.git = lambda *a, **k: "sha"
        loop.build_env = lambda p, s: {}
        loop.jobs = lambda s: 1
        try:
            loop.cargo_build({"checkout": loop.Path(self.tmp.name), "cargo": self.target}, {}, force=True)
        finally:
            loop.budget_profile, loop.run, loop.git, loop.build_env, loop.jobs = orig
        self.assertEqual(calls, ["budget", "cargo"])

    def test_last_builds_units_are_never_dropped(self):
        # One build's live set over the budget: oldest-first reached the live dependency units and the next
        # push recompiled the whole tree.
        stale = self.put("deps/libstale-aaaaaaaaaaaaaaaa.rlib", 4, 30)
        dep = self.put("deps/libserde-bbbbbbbbbbbbbbbb.rlib", 4, 20)
        own = self.put("deps/cmux_tui-cccccccccccccccc", 4, 0.1)
        stdout = '{"reason":"compiler-artifact","filenames":["%s","%s"]}' % (dep, own)
        self.assertEqual(loop.touch_live_units(self.prof, stdout), 2)
        report = []
        loop.budget_profile(self.p, report, cap_gb=4 / 1024)  # 4 MiB budget, 8 MiB live
        self.assertFalse(stale.exists())
        self.assertTrue(dep.exists())
        self.assertTrue(own.exists())

    def test_alternating_trees_keep_each_others_units(self):
        # keep-warm builds the tip, a push builds a PR on an older base, keep-warm builds the tip again: with one
        # mark the push's budget dropped the tip's units and the next tip build recompiled 202 crates.
        stale = self.put("deps/libstale-aaaaaaaaaaaaaaaa.rlib", 4, 30)
        tip = self.put("deps/libaws_lc_sys-bbbbbbbbbbbbbbbb.rlib", 4, 20)
        pr = self.put("deps/libaws_lc_sys-cccccccccccccccc.rlib", 4, 10)
        old = loop.time.time() - 600
        loop.touch_live_units(self.prof, '{"filenames":["%s"]}' % tip)
        os.utime(tip, (old, old))  # the tip build ten minutes ago
        (self.prof / loop.LIVE_STAMP).write_text(f"{old}\n")
        loop.touch_live_units(self.prof, '{"filenames":["%s"]}' % pr)  # then the push
        self.assertEqual(loop.live_marks(self.prof)[0], old)
        # 10 MiB budget, 12 MiB present: only the stale unit goes; the two builds' 8 MiB fit the 80% goal
        loop.budget_profile(self.p, [], cap_gb=10 / 1024)
        self.assertFalse(stale.exists())
        self.assertTrue(tip.exists())
        self.assertTrue(pr.exists())

    def test_marks_keep_the_last_builds_only(self):
        self.prof.mkdir(parents=True)
        f = self.put("deps/libx-dddddddddddddddd.rlib", 1, 0)
        for _ in range(loop.LIVE_BUILDS + 2):
            loop.touch_live_units(self.prof, '{"filenames":["%s"]}' % f)
        self.assertEqual(len(loop.live_marks(self.prof)), loop.LIVE_BUILDS)
        (self.prof / loop.LIVE_STAMP).write_text("1796940000.5\n")  # a stamp from before LIVE_BUILDS
        self.assertEqual(loop.live_since(self.prof), 1796940000.5)


class CasCounts(unittest.TestCase):
    def test_xcode_27_2_remarks_count(self):
        with tempfile.TemporaryDirectory() as d:
            log = loop.Path(d) / "warm-b.log"
            log.write_text("note: Replay cache hit (in target 'CmuxNextDevices' from project 'CmuxNext')\n"
                           "note: replay cache hit\nCache hit\nnote: local cache miss for key: llvmcas://x\n"
                           "CompileSwift normal arm64 A.swift\n")
            self.assertEqual(loop.cas_counts(log), {"hits": 3, "misses": 1})

    def test_reload_start_names_the_log(self):
        m = loop.RELOAD_LOG.match("==> reload starting (tag: warm-b, log: /var/folders/T/cmux-reload-logs-501/warm-b.log)")
        self.assertEqual(m.group(1), "/var/folders/T/cmux-reload-logs-501/warm-b.log")


class RunMarked(unittest.TestCase):
    """A build's output lands in build.out with the second each line arrived, and its step lines are kept."""

    @_fork_case
    def test_stamps_lines_and_keeps_streams_apart(self):
        with tempfile.TemporaryDirectory() as d:
            out = loop.Path(d) / "build.out"
            script = "echo '==> cmux-next: web bundles'; sleep 1.2; echo 'noise'; echo 'warning: low' >&2; echo /app"
            res, marks = loop.run_marked(["bash", "-c", script], out, timeout=30)
            self.assertEqual(res.returncode, 0)
            self.assertEqual(res.stdout.strip().splitlines()[-1], "/app")
            self.assertEqual(res.stderr.strip(), "warning: low")
            self.assertEqual([m[1] for m in marks], ["==> cmux-next: web bundles", "warning: low"])
            self.assertLess(marks[0][0], 1.0)
            self.assertGreaterEqual(marks[1][0], 1.0)
            lines = out.read_text().splitlines()
            self.assertEqual(len(lines), 4)
            self.assertTrue(all(l.startswith("+") for l in lines))

    @_fork_case
    def test_timeout_raises(self):
        with tempfile.TemporaryDirectory() as d:
            with self.assertRaises(subprocess.TimeoutExpired):
                loop.run_marked(["sleep", "5"], loop.Path(d) / "build.out", timeout=0.5)


class SyncSubmodules(unittest.TestCase):
    """A fleet mirror that lacks the pinned commit is refreshed from upstream; a submodule left off its pin fails
    loudly (2026-12-10: a stale ghostty-next mirror made every push fail with error[E0425])."""

    def setUp(self):
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = os.path.realpath(self.tmp.name)
        env = {"GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
               "GIT_COMMITTER_EMAIL": "t@t", "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
        patcher = mock.patch.dict(os.environ, env)
        patcher.start()
        self.addCleanup(patcher.stop)
        g = lambda *a: subprocess.run(["git", *a], check=True, capture_output=True, text=True).stdout.strip()
        self.g = g
        self.upstream = os.path.join(root, "upstream")
        g("init", "-q", "-b", "main", self.upstream)
        g("-C", self.upstream, "config", "uploadpack.allowAnySHA1InWant", "true")
        g("-C", self.upstream, "commit", "-q", "--allow-empty", "-m", "old")
        self.fleet = os.path.join(root, "fleet")
        os.makedirs(self.fleet)
        self.mirror = os.path.join(self.fleet, "ghostty-next.git")
        g("clone", "-q", "--mirror", self.upstream, self.mirror)  # the mirror stops at "old"
        g("-C", self.upstream, "commit", "-q", "--allow-empty", "-m", "new")
        self.pin = g("-C", self.upstream, "rev-parse", "HEAD")
        self.co = os.path.join(root, "slot")
        g("init", "-q", "-b", "main", self.co)
        g("-C", self.co, "-c", "protocol.file.allow=always", "submodule", "add", "-q", self.upstream, "ghostty-next")
        g("-C", self.co, "commit", "-q", "-m", "pin new")
        g("-C", self.co, "submodule", "deinit", "-q", "-f", "ghostty-next")
        loop.shutil.rmtree(os.path.join(self.co, ".git", "modules", "ghostty-next"))  # the slot clones it anew
        self.p = {"checkout": loop.Path(self.co)}
        patch = mock.patch.object(loop, "FLEET_SUBMODULES", self.fleet)
        patch.start()
        self.addCleanup(patch.stop)

    @_fork_case
    def test_stale_mirror_is_refreshed_and_the_pin_checked_out(self):
        self.assertEqual(loop.stale_submodules(self.p), ["ghostty-next"])
        loop.sync_submodules(self.p)
        self.assertEqual(self.g("-C", os.path.join(self.co, "ghostty-next"), "rev-parse", "HEAD"), self.pin)
        self.assertTrue(loop.has_commit(loop.Path(self.mirror), self.pin))
        self.assertEqual(loop.stale_submodules(self.p), [])

    @_fork_case
    def test_unreachable_pin_fails_naming_the_submodule(self):
        self.g("-C", self.co, "config", "-f", ".gitmodules", "submodule.ghostty-next.url", os.path.join(self.fleet, "gone"))
        loop.shutil.rmtree(self.mirror)
        with self.assertRaisesRegex(RuntimeError, "ghostty-next"):
            loop.sync_submodules(self.p)


if __name__ == "__main__":
    unittest.main()


class WindowServerProbe(unittest.TestCase):
    @_fork_case
    def test_hang_is_unhealthy_and_alarms(self):
        with tempfile.TemporaryDirectory() as d:
            state, alarm = Path(d) / "ws.json", Path(d) / "alarm.jsonl"
            hung = lambda: loop.windowserver_probe(timeout=0.5, argv=["/bin/sleep", "30"])
            with mock.patch.object(loop, "log"):
                res = loop.windowserver_check(state_path=state, alarm_log=alarm, probe=hung)
            self.assertFalse(res["ok"])
            self.assertLess(res["seconds"], 10)
            self.assertEqual(len(alarm.read_text().splitlines()), 1)
            with mock.patch.object(loop, "log"), mock.patch.object(loop, "WS_ALARM_LOG", alarm):
                self.assertIn("WindowServer", loop.windowserver_unmet(state_path=state, probe=hung))

    @_fork_case
    def test_any_exit_is_an_answer(self):
        res = loop.windowserver_probe(timeout=5, argv=["/bin/sh", "-c", "echo no display; exit 1"])
        self.assertTrue(res["ok"])

    @_fork_case
    def test_gate_clears_once_it_answers(self):
        with tempfile.TemporaryDirectory() as d:
            state = Path(d) / "ws.json"
            self.assertIsNone(loop.windowserver_unmet(state_path=state))  # never probed: no gate
            state.write_text('{"ok": false, "detail": "hung"}')
            answers = lambda: loop.windowserver_probe(timeout=5, argv=["/usr/bin/true"])
            self.assertIsNone(loop.windowserver_unmet(state_path=state, probe=answers))
            self.assertIn('"ok": true', state.read_text())


if __name__ == "__main__":
    unittest.main()


class PushPreemptsKeepWarm(unittest.TestCase):
    def _apply(self, owner, background=False):
        seen = {}

        class Stop(Exception):
            pass

        def busy(p, state, o, wait_s, slot):
            seen["wait_s"] = wait_s
            raise Stop

        args = mock.Mock(slot="a", background=background, owner=owner, branch=owner, lease=None, holder=None,
                         bundle_stdin=False)
        with tempfile.TemporaryDirectory() as d, \
                mock.patch.object(loop, "slot_paths", return_value={"cache": Path(d)}), \
                mock.patch.object(loop, "load_state", return_value={"ready": True}), \
                mock.patch.object(loop, "live_lease", return_value=None), \
                mock.patch.object(loop, "host_idle", return_value=True), \
                mock.patch.object(loop, "preempt_keep_warm", return_value="stopped keep-warm build 1") as pre, \
                mock.patch.object(loop, "Busy", side_effect=busy):
            with self.assertRaises(Stop):
                loop.remote_apply(args)
        return pre.called, seen["wait_s"]

    def test_a_push_stops_the_rewarm_and_waits_for_the_lock(self):
        self.assertEqual(self._apply("lane/x"), (True, 30))

    def test_keep_warm_and_background_never_preempt(self):
        self.assertEqual(self._apply(loop.KEEP_WARM_OWNER), (False, 0))
        self.assertEqual(self._apply("lane/x", background=True), (False, 0))


class CargoOverlap(unittest.TestCase):
    """The daemons' cargo build runs beside the app build; the bundle phase waits on its marker."""

    def _paths(self, d, supports=True):
        checkout = Path(d) / "checkout"
        (checkout / "scripts/cmux-next").mkdir(parents=True)
        body = 'wait for "$CMUX_NEXT_TUI_BIN_READY"' if supports else "cp \"$CMUX_NEXT_TUI_BIN\" dest"
        (checkout / "scripts/cmux-next/bundle-cmux-tui.sh").write_text(body)
        return {"cache": Path(d), "checkout": checkout}

    def _resolve(self, supports, overlap=True, cargo=None):
        with tempfile.TemporaryDirectory() as d:
            p = self._paths(d, supports)
            state = {}
            with mock.patch.object(loop, "git", return_value="f" * 40), \
                    mock.patch.object(loop, "build_env", return_value={}), \
                    mock.patch.object(loop, "run", return_value=mock.Mock(returncode=1, stdout="")), \
                    mock.patch.object(loop, "cargo_build", side_effect=cargo or (lambda p, s: 12.0)) as cb:
                loop.resolve_daemons(p, state, overlap=overlap)
                job = state.get("_cargo_job")
                if job:
                    job.thread.join(10)
                    marker = job.ready.read_text()
                else:
                    marker = None
            return state["daemons"], job, marker, cb.call_count

    def test_unpublished_tree_builds_cargo_beside_the_app(self):
        daemons, job, marker, calls = self._resolve(supports=True)
        self.assertEqual((daemons, marker, calls), ("local", "ok\n", 1))
        self.assertIsNotNone(job)
        self.assertGreaterEqual(job.join(), 0.0)

    def test_an_older_tree_builds_cargo_first(self):
        daemons, job, marker, calls = self._resolve(supports=False)
        self.assertEqual((daemons, job, calls), ("local", None, 1))

    def test_overlap_off_builds_cargo_first(self):
        daemons, job, marker, calls = self._resolve(supports=True, overlap=False)
        self.assertEqual((daemons, job, calls), ("local", None, 1))

    def test_a_cargo_failure_reaches_the_marker_and_the_join(self):
        def boom(p, s):
            raise RuntimeError("cargo build exited 101: error[E0425]")
        daemons, job, marker, calls = self._resolve(supports=True, cargo=boom)
        self.assertTrue(marker.startswith("error: cargo build exited 101"))
        with self.assertRaisesRegex(RuntimeError, "E0425"):
            job.join()

    def test_join_cargo_records_its_seconds(self):
        job = mock.Mock()
        job.join.return_value = 512.5
        state, phases = {"_cargo_job": job}, {}
        loop.join_cargo(state, phases)
        self.assertEqual(phases, {"cargo": 512.5})
        self.assertNotIn("_cargo_job", state)


class BundleWaitsForCargo(unittest.TestCase):
    """bundle-cmux-tui.sh's CMUX_NEXT_TUI_BIN_READY wait, run as its own snippet."""

    def _snippet(self):
        text = Path(ROOT, "scripts/cmux-next/bundle-cmux-tui.sh").read_text()
        start = text.index('if [[ -n "${CMUX_NEXT_TUI_BIN:-}" && -n "${CMUX_NEXT_TUI_BIN_READY:-}" ]]; then')
        end = text.index("\nfi\n", start) + 4
        return "set -euo pipefail\nclear_outputs() { :; }\n" + text[start:end] + "echo copied\n"

    def _run(self, marker_text, delay, wait="20"):
        with tempfile.TemporaryDirectory() as d:
            marker = Path(d, "ready")
            env = dict(os.environ, CMUX_NEXT_TUI_BIN=str(Path(d, "bin")), CMUX_NEXT_TUI_BIN_READY=str(marker),
                       CMUX_NEXT_TUI_BIN_READY_WAIT_SECONDS=wait)
            proc = subprocess.Popen(["bash", "-c", self._snippet()], env=env, stdout=subprocess.PIPE,
                                    stderr=subprocess.STDOUT, text=True)
            if marker_text is not None:
                time.sleep(delay)
                marker.write_text(marker_text)
            out, _ = proc.communicate(timeout=30)
            return proc.returncode, out

    @_fork_case
    def test_waits_for_ok(self):
        rc, out = self._run("ok\n", 1.5)
        self.assertEqual(rc, 0, out)
        self.assertIn("copied", out)

    @_fork_case
    def test_a_failed_cargo_fails_the_phase(self):
        rc, out = self._run("error: cargo build exited 101\n", 0.5)
        self.assertEqual(rc, 1)
        self.assertIn("failed: error: cargo build exited 101", out)
        self.assertNotIn("copied", out)

    @_fork_case
    def test_bounded(self):
        rc, out = self._run(None, 0, wait="2")
        self.assertEqual(rc, 1)
        self.assertIn("did not finish in 2s", out)


class OntoBaseRef(unittest.TestCase):
    def test_lane_branches_and_prs_merge_onto_the_slot_base(self):
        for ref in ("lane/light-tint-theme-sweep", "pr/80258", "pull/80258/head", "feature-x"):
            self.assertTrue(loop.onto_base_ref(ref), ref)

    def test_the_base_branch_and_raw_refs_build_at_their_head(self):
        for ref in ("feat-cmux-next", "origin/feat-cmux-next", "refs/heads/feat-cmux-next", "refs/tags/v1", "", None):
            self.assertFalse(loop.onto_base_ref(ref), ref)

    def test_env_opts_branches_out(self):
        with mock.patch.dict(os.environ, {"LOOP_BRANCH_ONTO_BASE": "0"}):
            self.assertFalse(loop.onto_base_ref("lane/x"))
            self.assertTrue(loop.onto_base_ref("pr/1"))


class OntoBaseLanePushes(unittest.TestCase):
    """A lane's second push merges onto the same feat-cmux-next commit as its first, so it compiles only its edit."""

    def git(self, *argv):
        return subprocess.run(["git", "-C", self.co, *argv], check=True, capture_output=True, text=True).stdout.strip()

    def commit(self, name, text):
        Path(self.co, name).write_text(text)
        self.git("add", name)
        self.git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", name)
        return self.git("rev-parse", "HEAD")

    def setUp(self):
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            self._skip_teardown = True
            return
        self._skip_teardown = False
        self.tmp = tempfile.TemporaryDirectory()
        self.co = self.tmp.name
        self.git("init", "-q", "-b", "feat-cmux-next")
        root = self.commit("a.txt", "a")
        self.git("checkout", "-qb", "lane")
        self.lane1 = self.commit("lane.txt", "1")
        self.git("checkout", "-q", "feat-cmux-next")
        self.tip = self.commit("b.txt", "b")
        self.git("update-ref", "refs/remotes/origin/feat-cmux-next", self.tip)
        self.git("checkout", "-q", "lane")
        self.lane2 = self.commit("lane.txt", "2")
        self.p = {"checkout": Path(self.co)}
        del root

    def tearDown(self):
        if getattr(self, "_skip_teardown", False):
            return
        self.tmp.cleanup()

    @_fork_case
    def test_second_push_reuses_the_first_merge_base(self):
        first = loop.onto_base(self.p, {"built_sha": self.tip, "slot": "a"}, self.lane1, {})
        self.assertEqual(self.git("rev-parse", f"{first}^1"), self.tip)
        out = {}
        second = loop.onto_base(self.p, {"built_sha": first, "slot": "a"}, self.lane2, out)
        self.assertEqual(self.git("rev-parse", f"{second}^1"), self.tip)
        self.assertEqual(out.get("onto_base"), self.tip)
        self.assertEqual(self.git("diff", "--name-only", first, second), "lane.txt")


class OntoBaseFromAnotherLane(OntoBaseLanePushes):
    @_fork_case
    def test_slot_on_another_lane_merges_onto_its_fork_point(self):
        self.git("checkout", "-q", "feat-cmux-next")
        self.git("checkout", "-qb", "other")
        other = self.commit("other.txt", "o")
        out = {}
        merged = loop.onto_base(self.p, {"built_sha": other, "slot": "a"}, self.lane2, out)
        fork = self.git("merge-base", other, "refs/remotes/origin/feat-cmux-next")
        self.assertEqual(self.git("rev-parse", f"{merged}^1"), fork)
        self.assertEqual(sorted(self.git("diff", "--name-only", other, merged).split()), ["lane.txt", "other.txt"])


class PatchName(unittest.TestCase):
    def test_a_path_with_a_space_names_the_patch(self):
        line = ("patch.py: /Users/cmux/Library/Application Support/cmux-side/warm-b/live-code/"
                "patch-1796977689460217000-74565.dylib lookup_s=0.1 compile_s=20 link_s=1 place_s=0 total_s=31.03")
        self.assertEqual(loop.patch_name(line), "patch-1796977689460217000-74565")

    def test_a_plain_path(self):
        self.assertEqual(loop.patch_name("patch.py: /tmp/live/patch-1-2.dylib lookup_s=0 total_s=1"), "patch-1-2")


class SwiftPatchLogRead(unittest.TestCase):
    def setUp(self):
        self._td = tempfile.TemporaryDirectory(prefix="swift-patch-log.")
        self.addCleanup(self._td.cleanup)
        self.tmp = Path(self._td.name)
        self.live = self.tmp / "live"
        self.live.mkdir()
        self.log = self.live / "live-code.log"
        self.p = {"checkout": self.tmp / "co", "build": self.tmp / "build"}
        self.state = {"slot": "a", "cores": 4}

    def _run_swift_patch(self, patch_line: str, on_compile=None, on_sleep=None):
        fake_res = mock.Mock(returncode=0, stdout=patch_line + "\n", stderr="")

        def fake_run(*args, **kwargs):
            if on_compile:
                on_compile()
            return fake_res

        with mock.patch.object(loop, "side_live_dir", return_value=self.live), \
                mock.patch.object(loop, "run", side_effect=fake_run), \
                mock.patch.object(loop.time, "sleep", side_effect=on_sleep or (lambda _s: None)):
            return loop.swift_patch(self.p, self.state, ["App.swift"])

    def test_utf8_prefix_reads_appended_applied_receipt_by_byte_offset(self):
        # 100 multi-byte UTF-8 characters (400 bytes) before the receipt:
        # character slicing by st_size would skip past the appended receipt.
        self.log.write_bytes(("🔥" * 100 + "\n").encode("utf-8"))
        line = "patch.py: /tmp/live/patch-utf8-1.dylib lookup_s=0.1 total_s=1.2"

        def append_receipt():
            with self.log.open("ab") as fh:
                fh.write(b"2026-12-13 applied patch-utf8-1.dylib\n")

        res = self._run_swift_patch(line, on_compile=append_receipt)
        self.assertTrue(res["ok"], res)
        self.assertEqual(res["patch"], "patch-utf8-1")

    def test_partial_utf8_and_line_writes_converge_without_false_timeout(self):
        self.log.write_bytes(("✓" * 60 + "\n").encode("utf-8"))
        line = "patch.py: /tmp/live/patch-partial-2.dylib lookup_s=0.1 total_s=1.0"
        emoji_bytes = "🎉".encode("utf-8")
        chunks = [
            emoji_bytes[:2],  # split multi-byte UTF-8 sequence on first read
            emoji_bytes[2:] + b" applied ",  # incomplete receipt line on second read
            b"patch-partial-2.dylib\n",  # completed receipt line on third read
        ]
        step = {"i": 0}

        def write_next(_delay=None):
            if step["i"] < len(chunks):
                with self.log.open("ab") as fh:
                    fh.write(chunks[step["i"]])
                step["i"] += 1

        res = self._run_swift_patch(line, on_compile=write_next, on_sleep=write_next)
        self.assertTrue(res["ok"], res)
        self.assertEqual(res["patch"], "patch-partial-2")
        self.assertEqual(step["i"], 3)

    def test_log_truncation_reads_from_start(self):
        self.log.write_bytes(("x" * 500 + "\n").encode("utf-8"))
        line = "patch.py: /tmp/live/patch-trunc-3.dylib lookup_s=0.1 total_s=1.0"

        def truncate_and_write():
            with self.log.open("wb") as fh:
                fh.write(b"applied patch-trunc-3.dylib\n")

        res = self._run_swift_patch(line, on_compile=truncate_and_write)
        self.assertTrue(res["ok"], res)
        self.assertEqual(res["patch"], "patch-trunc-3")

    def test_log_rotation_to_larger_new_inode_reads_from_start(self):
        self.log.write_bytes(b"old-log-entry\n")
        line = "patch.py: /tmp/live/patch-rot-4.dylib lookup_s=0.1 total_s=1.0"

        def rotate_and_write():
            self.log.rename(self.live / "live-code.log.1")
            # Even when the new rotated file is already larger than the old file,
            # the inode changed so reading starts at byte 0.
            new_log = self.live / "live-code.log.new"
            new_log.write_bytes(b"applied patch-rot-4.dylib\n" + b"padding\n" * 20)
            new_log.replace(self.log)

        res = self._run_swift_patch(line, on_compile=rotate_and_write)
        self.assertTrue(res["ok"], res)
        self.assertEqual(res["patch"], "patch-rot-4")

    def test_refused_receipt_after_utf8_prefix_returns_failure_reason(self):
        self.log.write_bytes(("日本語" * 40 + "\n").encode("utf-8"))
        line = "patch.py: /tmp/live/patch-ref-5.dylib lookup_s=0.1 total_s=1.0"

        def append_refused():
            with self.log.open("ab") as fh:
                fh.write(b"refused patch-ref-5.dylib: abi mismatch\n")

        res = self._run_swift_patch(line, on_compile=append_refused)
        self.assertFalse(res["ok"])
        self.assertIn("refused patch-ref-5.dylib: abi mismatch", res["why"])

    def test_log_created_after_patch_start_or_transiently_absent_during_rotation(self):
        line = "patch.py: /tmp/live/patch-new-6.dylib lookup_s=0.1 total_s=1.0"
        step = {"i": 0}

        def write_on_second_poll(_delay=None):
            step["i"] += 1
            if step["i"] == 2:
                self.log.write_bytes(b"applied patch-new-6.dylib\n")

        res = self._run_swift_patch(line, on_sleep=write_on_second_poll)
        self.assertTrue(res["ok"], res)
        self.assertEqual(res["patch"], "patch-new-6")
        self.assertEqual(step["i"], 2)


class TreeStore(unittest.TestCase):
    def test_build_env_names_the_host_tree_store(self):
        p = {"checkout": Path(tempfile.mkdtemp()), "bin": Path(tempfile.mkdtemp()), "cargo": Path("/tmp/c"), "dd": Path("/tmp/dd"), "cache": Path("/tmp/x")}
        with mock.patch.object(loop, "ensure_shim"), mock.patch.object(loop, "slot_rustup_home", return_value=None), \
                mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("CMUX_TUI_TREE_STORE", None)
            env = loop.build_env(p, {"slot": "a", "cores": 4})
        self.assertEqual(env["CMUX_TUI_TREE_STORE"], str(loop.TREE_STORE))


class DaemonsByTree(OntoBaseLanePushes):
    @_fork_case
    def test_same_cmux_tui_tree_keeps_the_daemons_without_asking(self):
        Path(self.co, "cmux-tui").mkdir()
        self.commit("cmux-tui/lib.rs", "fn a() {}")
        a = self.git("rev-parse", "HEAD")
        self.commit("swift.txt", "x")
        b = self.git("rev-parse", "HEAD")
        self.assertEqual(loop.tui_tree(self.p, a), loop.tui_tree(self.p, b))
        state = {"daemons": "artifact", "daemons_tree": loop.tui_tree(self.p, a)}
        with mock.patch.object(loop, "_resolve_daemons", side_effect=AssertionError("asked")):
            self.assertEqual(loop.resolve_daemons(self.p, state), "artifact")
        self.commit("cmux-tui/lib.rs", "fn b() {}")
        with mock.patch.object(loop, "_resolve_daemons", return_value="local") as asked:
            self.assertEqual(loop.resolve_daemons(self.p, state), "local")
        asked.assert_called_once()
        self.assertEqual(state["daemons_tree"], loop.tui_tree(self.p, self.git("rev-parse", "HEAD")))


class KeepWarmFollowsTip(unittest.TestCase):
    def test_defaults(self):
        self.assertLessEqual(loop.KEEP_WARM_GAP_S, 600)
        self.assertEqual(loop.KEEP_WARM_TRACK, "tip")


class DevBuildReceipt(unittest.TestCase):
    def test_annotation_preserves_total_and_marks_healthy_target(self):
        out = loop.annotate_dev_build_receipt({"ok": True, "total_s": 42.5})
        self.assertEqual(out["total_s"], 42.5)
        self.assertEqual(out["edit_to_running_s"], 42.5)
        self.assertEqual(out["edit_to_running_target_s"], 300.0)
        self.assertTrue(out["edit_to_running_target_met"])
        self.assertEqual(out["owner"], "Prism")

    def test_annotation_marks_failed_or_over_target_results(self):
        self.assertFalse(loop.annotate_dev_build_receipt({"ok": False, "total_s": 42.5})[
            "edit_to_running_target_met"])
        self.assertFalse(loop.annotate_dev_build_receipt({"ok": True, "total_s": 300.01})[
            "edit_to_running_target_met"])


class ResolveAcpmuxTimeout(unittest.TestCase):
    def test_a_timed_out_resolve_builds_the_daemons_locally(self):
        # A published-acpmux fetch past the 300 s bound raised TimeoutExpired out of the lease: a slot Mac refused to
        # lease at all. A timeout is a miss, so the slot builds the daemons itself.
        p = {"checkout": Path(tempfile.mkdtemp())}
        state = {}
        boom = subprocess.TimeoutExpired(["resolve-acpmux.sh"], 300)
        with mock.patch.object(loop, "build_env", return_value={}), \
                mock.patch.object(loop, "tree_key_substitute", return_value=("miss", None)), \
                mock.patch.object(loop, "run", side_effect=boom), \
                mock.patch.object(loop, "cargo_build") as built:
            self.assertEqual(loop._resolve_daemons(p, state, "sha", False), "local")
        built.assert_called_once()
        self.assertEqual(state["daemons"], "local")


class InstallHeadCli(unittest.TestCase):
    """`side-instance.sh cli` runs the side instance's copy of the app, not the build product: both get the head's CLI."""

    def test_the_side_copy_and_the_build_product_both_get_the_built_cli(self):
        with tempfile.TemporaryDirectory() as td:
            td = Path(td)
            built_dir = td / "out"
            built_dir.mkdir()
            (built_dir / "cmux-tui").write_bytes(b"head cli " * 50)
            apps = {}
            for name in ("product", "copy"):
                b = td / f"{name}.app/Contents/Resources/bin"
                b.mkdir(parents=True)
                (b / "cmux").write_bytes(b"stale")
                apps[name] = td / f"{name}.app"
            res = mock.Mock(stdout=str(apps["copy"]) + "\n")
            with mock.patch.object(loop, "cargo_out", return_value=built_dir), \
                    mock.patch.object(loop, "side", return_value=res), \
                    mock.patch.object(loop, "side_name", return_value="warm-a"):
                out = loop.install_head_cli({}, {"app": str(apps["product"]), "slot": "a"})
            self.assertTrue(out["installed"])
            for app in apps.values():
                self.assertEqual((app / "Contents/Resources/bin/cmux").read_bytes(), b"head cli " * 50)
            with mock.patch.object(loop, "cargo_out", return_value=built_dir), \
                    mock.patch.object(loop, "side", return_value=res), \
                    mock.patch.object(loop, "side_name", return_value="warm-a"):
                again = loop.install_head_cli({}, {"app": str(apps["product"]), "slot": "a"})
            self.assertFalse(again["installed"])
