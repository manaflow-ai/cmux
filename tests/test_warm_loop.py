#!/usr/bin/env python3
"""scripts/cmux-next/loop.py: which rung a change takes, the slot choice, and the working-tree snapshot."""
import importlib.util
import os
import subprocess
import tempfile
import time
import unittest

ROOT = os.path.realpath(os.path.join(os.path.dirname(__file__), ".."))
spec = importlib.util.spec_from_file_location("loop", os.path.join(ROOT, "scripts", "cmux-next", "loop.py"))
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)

APP = "Packages/macOS/CmuxNext/Sources/CmuxNextOnboarding/Views/OnboardingCardView.swift"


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


class Snapshot(unittest.TestCase):
    def git(self, repo, *args):
        return subprocess.run(["git", "-C", repo, *args], check=True, capture_output=True, text=True).stdout.strip()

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
        report = []
        freed = loop.budget_profile(self.p, report, cap_gb=12 / 1024)  # 12 MiB budget, 16 MiB present
        self.assertFalse(old.exists())
        self.assertFalse(mid.exists())
        self.assertTrue(new.exists())
        self.assertTrue(binary.exists())
        self.assertGreaterEqual(freed, 8 << 20)
        self.assertEqual(len(report), 1)
        self.assertEqual([e.name for e in self.target.iterdir()], ["try"])

    def test_under_budget_touches_nothing(self):
        f = self.put("deps/liba-aaa.rlib", 2, 30)
        self.assertEqual(loop.budget_profile(self.p, [], cap_gb=1), 0)
        self.assertTrue(f.exists())

    def test_cargo_build_budgets_first(self):
        calls = []
        orig = (loop.budget_profile, loop.run, loop.git, loop.build_env, loop.jobs)
        loop.budget_profile = lambda p, report: calls.append("budget")
        loop.run = lambda *a, **k: calls.append("cargo")
        loop.git = lambda *a, **k: "sha"
        loop.build_env = lambda p, s: {}
        loop.jobs = lambda s: 1
        try:
            loop.cargo_build({"checkout": loop.Path(self.tmp.name), "cargo": self.target}, {}, force=True)
        finally:
            loop.budget_profile, loop.run, loop.git, loop.build_env, loop.jobs = orig
        self.assertEqual(calls, ["budget", "cargo"])


if __name__ == "__main__":
    unittest.main()
