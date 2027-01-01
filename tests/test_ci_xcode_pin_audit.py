"""Behavioral checks for the Xcode pin audit used by fleet operators."""

from __future__ import annotations

import datetime as dt
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import xcode_pin_audit as audit


class XcodePinAudit(unittest.TestCase):
    def test_reports_missing_pool_pin_and_wrong_version_at_variable_path(self):
        with tempfile.TemporaryDirectory() as temporary:
            apps_dir = Path(temporary)
            old = apps_dir / "Xcode_26.3.app"
            new = apps_dir / "Xcode_26.6.app"
            for app in (old, new):
                (app / "Contents" / "Developer").mkdir(parents=True)
            with patch.object(audit, "version", side_effect=lambda app: "26.3" if app == old else "26.5"):
                errors = audit.audit({"26.3", "26.6"}, {"CMUX_CI_XCODE_APP_PR": str(new)}, apps_dir)
            self.assertIn("pool pin Xcode 26.6 is missing", errors)
            self.assertIn(f"CMUX_CI_XCODE_APP_PR={new} requires Xcode 26.6; found 26.5", errors)

    def test_accepts_symlinked_app_when_versions_match(self):
        with tempfile.TemporaryDirectory() as temporary:
            apps_dir = Path(temporary)
            actual = apps_dir / "Xcode.app"
            newer = apps_dir / "Xcode_26.6.app"
            for app in (actual, newer):
                (app / "Contents" / "Developer").mkdir(parents=True)
            link = apps_dir / "Xcode_26.3.app"
            link.symlink_to(actual, target_is_directory=True)
            with patch.object(audit, "version", side_effect=lambda app: "26.6" if app == newer else "26.3"):
                errors = audit.audit({"26.3", "26.6"}, {"CMUX_CI_XCODE_APP_PR": str(newer)}, apps_dir)
            self.assertEqual(errors, [])

    def test_reads_pool_pins_and_rejects_invalid_rows(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "pins"
            path.write_text("# comment\n15 26.3\n26 26.6 # pool\n")
            self.assertEqual(audit.pool_pins(path), {"26.3", "26.6"})
            path.write_text("26 wrong\n")
            with self.assertRaises(ValueError):
                audit.pool_pins(path)

    def test_exact_reports_every_xcode_off_the_pin(self):
        with tempfile.TemporaryDirectory() as temporary:
            apps_dir = Path(temporary)
            pinned, old = apps_dir / "Xcode_27.2.app", apps_dir / "Xcode_26.6.app"
            for app in (pinned, old):
                (app / "Contents" / "Developer").mkdir(parents=True)
            (apps_dir / "Xcode.app").symlink_to(pinned, target_is_directory=True)
            with patch.object(audit, "version", side_effect=lambda app: "27.2" if app.resolve() == pinned else "26.6"):
                self.assertEqual(audit.off_pin({"27.2"}, apps_dir), [
                    f"{old} is Xcode 26.6, off the fleet pin 27.2; remove it after this host's first green job on the pin"])
                shutil.rmtree(old)
                self.assertEqual(audit.off_pin({"27.2"}, apps_dir), [])

    def test_exact_holds_host_to_its_own_major_pin(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            pins, apps_dir = root / "pins", root / "apps"
            pins.write_text("15 26.3\n26 27.2\n27 27.2\n")
            old = apps_dir / "Xcode_26.3.app"
            (old / "Contents" / "Developer").mkdir(parents=True)
            with patch.object(audit, "version", return_value="26.3"), \
                    patch("builtins.print") as printed:
                code = audit.main(["--exact", "--pins-file", str(pins), "--macos-major", "27",
                                   "--applications-dir", str(apps_dir)])
            self.assertEqual(code, 1)
            lines = [call.args[0] for call in printed.call_args_list]
            self.assertTrue(any("pool pin Xcode 27.2 is missing" in line for line in lines), lines)
            self.assertTrue(any("is Xcode 26.3, off the fleet pin 27.2" in line for line in lines), lines)

    def test_real_pins_put_every_fleet_major_on_one_xcode(self):
        pins = ROOT / "scripts/ci/xcode-pins.txt"
        self.assertEqual({audit.host_pin(pins, major) for major in ("26", "27")}, {"27.2"})


class Wave157PerfTests(unittest.TestCase):
    def test_xcode_pin_audit_probes_concurrently_dedups_symlinks_and_reuses_in_exact(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            apps_dir = root / "apps"
            a = apps_dir / "Xcode_26.6.app"
            b = apps_dir / "Xcode_27.2.app"
            for app in (a, b):
                (app / "Contents" / "Developer").mkdir(parents=True)
            (apps_dir / "Xcode.app").symlink_to(b, target_is_directory=True)
            pins = root / "pins"
            pins.write_text("27 27.2\n")

            barrier = threading.Barrier(2, timeout=5)
            calls: list[Path] = []
            lock = threading.Lock()

            def fake_version(app: Path) -> str:
                with lock:
                    calls.append(app.resolve())
                barrier.wait()
                return "26.6" if app.resolve() == a.resolve() else "27.2"

            with patch.object(audit, "version", side_effect=fake_version), patch("builtins.print"):
                code = audit.main(["--exact", "--pins-file", str(pins), "--macos-major", "27",
                                   "--applications-dir", str(apps_dir)])
            self.assertEqual(code, 1)
            # Each distinct Xcode bundle probed exactly once across symlink + audit() + off_pin().
            self.assertEqual(sorted(calls), sorted([a.resolve(), b.resolve()]))

    def test_nightly_next_supersede_runs_and_reread_overlap_concurrently(self):
        import nightly_next_supersede as sup

        # 1) Api.runs() fetches all 3 status listings concurrently.
        status_barrier = threading.Barrier(len(sup.STATUSES), timeout=5)

        def fake_gh_runs(args, write):
            path = args[1]
            status = path.split("status=", 1)[1].split("&", 1)[0]
            status_barrier.wait()
            return json.dumps({"total_count": 1, "workflow_runs": [{"id": hash(status) & 0xFFFF, "status": status}]})

        api_runs = sup.Api("o/r", gh=fake_gh_runs, tip=lambda r, b: "b" * 40)
        got = api_runs.runs()
        self.assertEqual({r["status"] for r in got}, set(sup.STATUSES))

        # 2) sweep() overlaps initial tip()+runs() AND pre-cancel open_prs_at+tip+runs+run, keeping jobs() last.
        init_barrier = threading.Barrier(2, timeout=5)
        reread_barrier = threading.Barrier(4, timeout=5)
        events: list[str] = []
        ev_lock = threading.Lock()
        tip_calls = {"n": 0}
        runs_calls = {"n": 0}
        now = dt.datetime(2026, 11, 11, 3, 0, tzinfo=dt.timezone.utc)
        holder = {
            "id": 101, "path": ".github/workflows/nightly.yml", "name": "Nightly", "display_title": "x",
            "status": "in_progress", "conclusion": None, "head_sha": "a" * 40, "head_branch": "nightly-next",
            "event": "push", "run_attempt": 1, "created_at": "2026-11-11T02:00:00Z",
            "head_repository": {"full_name": "manaflow-ai/cmux"},
        }
        waiter = {
            "id": 102, "path": ".github/workflows/nightly.yml", "name": "Nightly", "display_title": "x",
            "status": "pending", "conclusion": None, "head_sha": "b" * 40, "head_branch": "nightly-next",
            "event": "push", "run_attempt": 1, "created_at": "2026-11-11T02:58:00Z",
            "head_repository": {"full_name": "manaflow-ai/cmux"},
        }

        class FakeRules:
            LIGHT_JOBS = frozenset({"decide"})
            WAITING_JOB_STATUSES = frozenset({"queued"})

            @staticmethod
            def superseded_unstarted(*_a, **_k):
                return True, "stale: (1)"

            @staticmethod
            def attempt_jobs(_run, jobs):
                return list(jobs)

            @staticmethod
            def build_started(_jobs):
                return None

            @staticmethod
            def waited_since(_run, _jobs):
                return now - dt.timedelta(minutes=30)

        class FakeApi:
            def tip(self):
                with ev_lock:
                    tip_calls["n"] += 1
                    n = tip_calls["n"]
                (init_barrier if n == 1 else reread_barrier).wait()
                with ev_lock:
                    events.append(f"tip-{n}")
                return "b" * 40

            def runs(self):
                with ev_lock:
                    runs_calls["n"] += 1
                    n = runs_calls["n"]
                (init_barrier if n == 1 else reread_barrier).wait()
                with ev_lock:
                    events.append(f"runs-{n}")
                return [holder, waiter]

            def open_prs_at(self, _sha):
                reread_barrier.wait()
                with ev_lock:
                    events.append("open_prs")
                return []

            def run(self, _run_id):
                reread_barrier.wait()
                with ev_lock:
                    events.append("run")
                return holder

            def jobs(self, _run_id):
                with ev_lock:
                    events.append("jobs")
                return []

            def cancel(self, run_id):
                with ev_lock:
                    events.append(f"cancel-{run_id}")

        done: list[int] = []
        sup.sweep(FakeRules, FakeApi(), dry_run=False, log=lambda _m: None, clock=lambda: now, done=done)
        self.assertEqual(done, [101])
        # The last read before cancel must remain jobs().
        cancel_idx = events.index("cancel-101")
        self.assertEqual(events[cancel_idx - 1], "jobs", events)

    def test_merge_freeze_open_freezes_and_check_overlap_concurrently(self):
        import merge_freeze as mf

        issues = [
            {
                "number": 10, "title": "Freeze A", "body": "paths: cmux-tui/\nexpires: 2099-01-01T00:00Z\n",
                "created_at": "2098-12-31T00:00:00Z", "user": {"login": "leo"},
            },
            {
                "number": 20, "title": "Freeze B", "body": "paths: web/\nexpires: 2099-01-01T00:00Z\n",
                "created_at": "2098-12-31T00:00:00Z", "user": {"login": "leo"},
            },
        ]
        # 2 issues x (events + last_edited) = 4 concurrent calls.
        hydrate_barrier = threading.Barrier(4, timeout=5)

        def fake_gh_items(endpoint, max_pages=mf.MAX_PAGES):
            if endpoint.endswith("labels=merge-freeze"):
                return issues
            if "/issues/10/events" in endpoint or "/issues/20/events" in endpoint:
                hydrate_barrier.wait()
                return [{"event": "labeled", "label": {"name": mf.LABEL},
                         "actor": {"login": "leo"}, "created_at": "2098-12-31T01:00:00Z"}]
            raise AssertionError(endpoint)

        def fake_last_edited(_repo, _num):
            hydrate_barrier.wait()
            return "2098-12-31T00:30:00Z"

        with patch.object(mf, "gh_items", side_effect=fake_gh_items), \
                patch.object(mf, "repo_role", return_value="admin"), \
                patch.object(mf, "last_edited", side_effect=fake_last_edited):
            freezes = mf.open_freezes("o/r")
        self.assertEqual([f.number for f in freezes], [10, 20])
        self.assertEqual(freezes[0].problems, [])
        self.assertEqual(freezes[1].problems, [])

        # check mode overlaps pulls/{pr} and issues/{pr}/events after pulls/{pr}/files completes.
        check_barrier = threading.Barrier(2, timeout=5)
        active = mf.Freeze(
            number=10, title="Freeze A", owner="leo",
            created=dt.datetime.now(dt.timezone.utc) - dt.timedelta(hours=1),
            paths=["cmux-tui/"], expires=dt.datetime.now(dt.timezone.utc) + dt.timedelta(hours=10),
        )

        def fake_check_items(endpoint, max_pages=mf.MAX_PAGES):
            if endpoint.endswith("/pulls/99/files"):
                return [{"filename": "cmux-tui/foo.rs"}]
            if endpoint.endswith("/issues/99/events"):
                check_barrier.wait()
                return []
            raise AssertionError(endpoint)

        def fake_check_gh(*args):
            if args == ("api", "repos/o/r/pulls/99"):
                check_barrier.wait()
                return json.dumps({"changed_files": 1})
            raise AssertionError(args)

        with patch.object(mf, "open_freezes", return_value=[active]), \
                patch.object(mf, "gh_items", side_effect=fake_check_items), \
                patch.object(mf, "gh", side_effect=fake_check_gh), \
                patch("builtins.print"):
            rc = mf.main(["check", "--repo", "o/r", "--pr", "99"])
        self.assertEqual(rc, 1)

        # Over-cap files listing fails before making extra PR metadata or events calls.
        cap_calls: list[tuple[str, ...]] = []

        def fake_cap_gh(*args):
            cap_calls.append(args)
            return json.dumps([{"filename": "x"}] * mf.PER_PAGE)

        with patch.object(mf, "open_freezes", return_value=[active]), \
                patch.object(mf, "gh", side_effect=fake_cap_gh), \
                patch("sys.stderr"):
            rc = mf.main(["check", "--repo", "o/r", "--pr", "99"])
        self.assertEqual(rc, 2)
        self.assertEqual(len(cap_calls), mf.MAX_PAGES)

        # expire mode closes multiple lapsed freezes concurrently.
        close_barrier = threading.Barrier(2, timeout=5)
        lapsed = [
            mf.Freeze(number=n, title=f"Old {n}", owner="leo",
                      created=dt.datetime(2020, 1, 1, tzinfo=dt.timezone.utc),
                      paths=["cmux-tui/"], expires=dt.datetime(2020, 1, 2, tzinfo=dt.timezone.utc))
            for n in (30, 40)
        ]
        closed_nums: list[str] = []
        close_lock = threading.Lock()

        def fake_close(*args):
            close_barrier.wait()
            with close_lock:
                closed_nums.append(args[2])
            return ""

        with patch.object(mf, "open_freezes", return_value=lapsed), \
                patch.object(mf, "gh", side_effect=fake_close), \
                patch("builtins.print"):
            rc = mf.main(["expire", "--repo", "o/r"])
        self.assertEqual(rc, 0)
        self.assertEqual(sorted(closed_nums), ["30", "40"])

    def test_ios_internal_yolo_read_prs_prune_and_tell_dropped_overlap_concurrently(self):
        import ios_internal_yolo as yolo

        # 1) read_prs([10, 20, 30]) fetches concurrently and preserves order.
        pr_barrier = threading.Barrier(3, timeout=5)

        def fake_gh_prs(*args, **_k):
            n = int([a for a in args if a.startswith("n=")][0].split("=", 1)[1])
            pr_barrier.wait()
            return json.dumps({"data": {"repository": {"pullRequest": {
                "number": n, "title": f"PR {n}", "headRefOid": f"{n:040x}",
                "isCrossRepository": False, "state": "OPEN",
            }}}})

        with patch.object(yolo, "gh", side_effect=fake_gh_prs):
            prs = yolo.read_prs([30, 10, 20])
        self.assertEqual([p.number for p in prs], [30, 10, 20])

        # 2) prune() deletes expired refs concurrently preserving order.
        prune_barrier = threading.Barrier(2, timeout=5)
        now = dt.datetime(2026, 12, 20, tzinfo=dt.timezone.utc)
        refs = [
            {"ref": "refs/heads/ios-yolo/20261101T000000Z"},
            {"ref": "refs/heads/ios-yolo/20261219T000000Z"},  # fresh, not expired
            {"ref": "refs/heads/ios-yolo/20261102T000000Z"},
        ]

        def fake_gh_prune(*args, **_k):
            if "matching-refs" in args[1]:
                return json.dumps(refs)
            prune_barrier.wait()
            return ""

        with patch.object(yolo, "gh", side_effect=fake_gh_prune):
            gone = yolo.prune(now)
        self.assertEqual(gone, ["refs/heads/ios-yolo/20261101T000000Z", "refs/heads/ios-yolo/20261102T000000Z"])

        # 3) tell_dropped() posts PR comments concurrently.
        comment_barrier = threading.Barrier(2, timeout=5)
        commented: list[str] = []
        c_lock = threading.Lock()

        def fake_gh_comment(*args, **_k):
            comment_barrier.wait()
            with c_lock:
                commented.append(args[2])
            return ""

        dropped = [
            (yolo.PullRequest(number=11, title="A", sha="a" * 40), "conflicts"),
            (yolo.PullRequest(number=22, title="B", sha="b" * 40), "conflicts"),
        ]
        with patch.object(yolo, "gh", side_effect=fake_gh_comment):
            yolo.tell_dropped(dropped, "https://example.invalid/run/1")
        self.assertEqual(sorted(commented), ["11", "22"])

    def test_human_gate_detector_live_rules_pulls_and_statuses_overlap_concurrently(self):
        import human_gate_detector as hgd

        init_barrier = threading.Barrier(3, timeout=5)
        status_barrier = threading.Barrier(2, timeout=5)

        def fake_gh(path: str, max_wait: int = 1500):
            if path.endswith("/rules/branches/main") or path.endswith("/rules/branches/feat-cmux-next"):
                init_barrier.wait()
                return []
            if "/pulls?" in path:
                init_barrier.wait()
                return [
                    {"number": 1, "user": {"login": "alice", "type": "User"}, "head": {"ref": "feat-a", "sha": "a" * 40}},
                    {"number": 2, "user": {"login": "bob", "type": "User"}, "head": {"ref": "feat-b", "sha": "b" * 40}},
                ]
            if "/commits/" in path and path.endswith("/status"):
                status_barrier.wait()
                ctx = "cmux/ui-proof" if ("a" * 40) in path else "cmux/land-tier"
                return {"statuses": [{"context": ctx, "state": "pending"}]}
            raise AssertionError(path)

        printed: list[str] = []
        with patch.object(hgd, "_gh", side_effect=fake_gh), \
                patch.dict(os.environ, {"REPO": "o/r", "HUMAN_PR_SAMPLE": "5"}), \
                patch("builtins.print", side_effect=lambda *a, **_k: printed.append(" ".join(map(str, a)))):
            rc = hgd.main(["human_gate_detector.py", "live"])
        self.assertEqual(rc, 1)
        self.assertIn("#1 (alice): agent gate `cmux/ui-proof` is pending", printed[0])
        self.assertIn("#2 (bob): agent gate `cmux/land-tier` is pending", printed[1])


if __name__ == "__main__":
    unittest.main()
