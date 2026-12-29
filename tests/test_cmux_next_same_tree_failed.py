#!/usr/bin/env python3
"""A same-tree run reported red reads its tree's publish record at run time.

2026-11-11, cmux#40449 at ec4a30d2: cmux-next run 43009515785 was dispatched in same-tree mode with
same_tree_state=failed after a cmux-tui artifacts run failed on a fetch. A re-run of the artifacts
run published the tree, but `cmux app scheme compile (Debug) (same-tree)` stayed red, and re-running
43009515785 went red again forever: a re-run keeps the dispatch inputs, so it re-read the old
verdict. Now the failed report reads the tree's completion.json first (scripts/ci/
cmux_next_same_tree_failed.py): a tree published since dispatches the ready tree jobs.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
import unittest.mock
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import cmux_next_same_tree_failed as failed  # noqa: E402
import cmux_next_tree_notify as notify  # noqa: E402
sys.path.insert(0, str(Path(__file__).resolve().parent))
from cmux_next_step_text import step_run  # noqa: E402
import multiprocessing
import threading
import time

WORKFLOW = ROOT / ".github/workflows/cmux-next.yml"
KEY = "a" * 40
COMMIT = "ec4a30d2" + "0" * 32
REASON = (f"tree {KEY}: the cmux-tui artifacts run https://github.com/o/r/actions/runs/42 ended without "
          f"publishing tree {KEY} (build or publish failed); re-run it, and its publish starts the tree jobs")


def args(*extra: str, tiers: str = "daemon,scheme", origin: str = "dispatch", reason: str = REASON):
    return failed.parse(["--repo", "o/r", "--ref", "lane/x", "--reason", reason, "--commit", COMMIT,
                         "--status-sha", COMMIT, "--tiers", tiers, "--origin", origin, "--origin-run", "11",
                         *extra])


def completion(key: str = KEY) -> dict:
    return {"key": key, "binaries": {"cmux-tui-aarch64-apple-darwin": "f" * 64}}


class Api:
    def __init__(self, dispatch_status: int = 204):
        self.posts: list[tuple[str, dict]] = []
        self.dispatch_status = dispatch_status

    def post(self, path: str, body: dict) -> int:
        self.posts.append((path, body))
        return self.dispatch_status if path.endswith("/dispatches") else 201

    def dispatches(self) -> list[dict]:
        return [body for path, body in self.posts if path == "repos/o/r/actions/workflows/cmux-next.yml/dispatches"]

    def statuses(self) -> list[dict]:
        return [body for path, body in self.posts if path == f"repos/o/r/statuses/{COMMIT}"]


def check(api: Api, parsed, record: object | None):
    return failed.check(api, parsed, run_id="43009515785", target_url="https://x/runs/43009515785",
                        fetch_completion=lambda _key: record, log=lambda _line: None)


class PublishRecord(unittest.TestCase):
    def test_a_rerun_after_the_publish_dispatches_the_ready_tree_jobs(self):
        api = Api()
        self.assertEqual(check(api, args(), completion()), (True, KEY))
        [body] = api.dispatches()
        self.assertEqual(body["ref"], "lane/x")
        inputs = body["inputs"]
        self.assertEqual(inputs["same_tree_state"], "ready")
        self.assertEqual((inputs["same_tree_sha"], inputs["same_tree_status_sha"]), (COMMIT, COMMIT))
        self.assertEqual(inputs["same_tree_tiers"], "daemon,scheme")
        self.assertEqual((inputs["same_tree_origin"], inputs["same_tree_origin_run"]), ("dispatch", "11"))
        self.assertIn(f"tree {KEY} is published", inputs["same_tree_reason"])
        # The stale reds turn pending at once; the ready run posts the verdicts.
        self.assertEqual({(s["context"], s["state"]) for s in api.statuses()},
                         {("cmux-next daemon tests (same-tree)", "pending"),
                          ("cmux app scheme compile (Debug) (same-tree)", "pending")})

    def test_an_unpublished_tree_dispatches_nothing(self):
        for record in (None, completion("b" * 40), {"key": KEY}):
            with self.subTest(record=record):
                api = Api()
                self.assertEqual(check(api, args(), record), (False, KEY))
                self.assertEqual(api.posts, [])

    def test_a_reason_without_a_key_reads_nothing(self):
        api = Api()
        seen: list[str] = []
        healed = failed.check(api, args(reason="no reason given"), fetch_completion=lambda key: seen.append(key),
                              log=lambda _line: None)
        self.assertEqual(healed, (False, ""))
        self.assertEqual(seen, [])
        self.assertEqual(failed.key_of("no key", KEY), KEY)

    def test_a_refused_dispatch_leaves_the_red(self):
        api = Api(dispatch_status=422)
        self.assertEqual(check(api, args(), completion()), (False, KEY))
        self.assertEqual(api.statuses(), [])

    def test_the_ready_run_keeps_its_run_name(self):
        """base_red_excuse.py and the kick look the run up by name: a base tier stays a base tier."""
        for extra, tiers, key_input, contexts in (
                (["--tip-suite", "base"], "daemon,scheme", "base_tier",
                 {"cmux-next daemon tests (same-tree)", "cmux app scheme compile (Debug) (same-tree)"}),
                (["--tip-suite", "daemon"], "daemon", "tip_daemon_suite", {"cmux-next daemon tests (same-tree)"}),
                (["--dev-daily-sha", COMMIT], "scheme", "dev_daily", {"cmux NEXT DEV Release compile (same-tree)"})):
            with self.subTest(extra=extra):
                api = Api()
                self.assertTrue(check(api, args(*extra, tiers=tiers, origin="push" if "--dev-daily-sha" in extra
                                                 else "dispatch"), completion())[0])
                [body] = api.dispatches()
                self.assertEqual(body["inputs"][key_input], "true")
                self.assertEqual({s["context"] for s in api.statuses()}, contexts)
                self.assertEqual(notify.run_name(dict(failed.reported_marker(
                    args(*extra, tiers=tiers), KEY, "1"), sha=COMMIT)).split(" · ")[0],
                    {"base_tier": "cmux-next base tier", "tip_daemon_suite": "cmux-next tip daemon suite",
                     "dev_daily": "cmux NEXT DEV daily"}[key_input])

    def test_an_unpublished_tree_writes_a_reported_marker_notify_accepts(self):
        with tempfile.TemporaryDirectory() as tmp:
            marker = Path(tmp) / "m" / "marker.json"
            output = Path(tmp) / "out"
            original = notify.fetch_completion
            notify.fetch_completion = lambda _key: None
            try:
                with unittest.mock.patch.dict(os.environ, {"GH_TOKEN": "", "GITHUB_RUN_ID": "43009515785"}):
                    code = failed.main(["--repo", "o/r", "--ref", "lane/x", "--reason", REASON, "--commit", COMMIT,
                                        "--status-sha", COMMIT, "--tiers", "daemon,scheme", "--origin", "dispatch",
                                        "--origin-run", "11", "--marker", str(marker), "--output", str(output)])
            finally:
                notify.fetch_completion = original
            self.assertEqual(code, 1)
            self.assertEqual(output.read_text(), f"key={KEY}\n")
            written = json.loads(marker.read_text())
        self.assertTrue(written["reported"])
        self.assertEqual(written["reported_run"], 43009515785)
        self.assertEqual((written["tiers"], written["branch"], written["origin"]),
                         (["daemon", "scheme"], "lane/x", "dispatch"))

        class Zip:
            def download(self, _url):
                import io
                import zipfile
                buffer = io.BytesIO()
                with zipfile.ZipFile(buffer, "w") as archive:
                    archive.writestr("marker.json", json.dumps(written))
                return buffer.getvalue()

        self.assertEqual(notify.read_marker(Zip(), {"archive_download_url": "z"}, KEY), written)

    def test_tree_notify_github_pool_concurrent_rotation_and_parallel_fanout(self):
        import concurrent.futures
        import io
        import zipfile

        # 1) Concurrent 403s on token 0 rotate to spare token once and succeed on both calls.
        rot_barrier = threading.Barrier(2, timeout=5.0)
        tokens_seen: list[str] = []
        lock = threading.Lock()

        def fake_req(req, timeout):
            tok = (req.get_header("Authorization") or "").split()[-1]
            with lock:
                tokens_seen.append(tok)
            if tok == "t0":
                rot_barrier.wait()
                return 403, b'{"message":"API rate limit exceeded"}', {"x-ratelimit-remaining": "0"}
            return 200, b'{"ok":true}', {}

        with unittest.mock.patch.object(notify.deadline_http, "request", side_effect=fake_req):
            gh = notify.GitHub("t0", "https://api.github.com", spare="t1")
            with concurrent.futures.ThreadPoolExecutor(max_workers=2) as ex:
                res = list(ex.map(gh.get, ["a", "b"]))
        self.assertEqual(res, [{"ok": True}, {"ok": True}])
        self.assertEqual(tokens_seen.count("t0"), 2)
        self.assertEqual(tokens_seen.count("t1"), 2)

        # 2) notify() downloads multiple marker zips concurrently on a GitHub instance.
        def make_marker_zip(sha: str) -> bytes:
            buf = io.BytesIO()
            m = {"version": 1, "key": KEY, "sha": sha, "status_sha": sha, "origin": "push",
                 "branch": "feat-cmux-next", "tiers": ["scheme"], "dev_daily": True, "dev_daily_sha": sha}
            with zipfile.ZipFile(buf, "w") as zf:
                zf.writestr("marker.json", json.dumps(m))
            return buf.getvalue()

        sha1, sha2 = "1" * 40, "2" * 40
        zips = {"https://dl/1": make_marker_zip(sha1), "https://dl/2": make_marker_zip(sha2)}
        dl_barrier = threading.Barrier(2, timeout=5.0)
        gh2 = notify.GitHub("t", "https://api.github.com")

        def fake_get(path):
            if "actions/artifacts?" in path:
                return {"artifacts": [
                    {"id": 1, "created_at": "2026-12-29T18:00:00Z", "archive_download_url": "https://dl/1",
                     "workflow_run": {"id": 101, "repository_id": 9, "head_repository_id": 9}},
                    {"id": 2, "created_at": "2026-12-29T18:00:01Z", "archive_download_url": "https://dl/2",
                     "workflow_run": {"id": 102, "repository_id": 9, "head_repository_id": 9}},
                ]}
            if "actions/workflows/" in path:
                return {"workflow_runs": []}
            raise AssertionError(path)

        def fake_dl(url):
            dl_barrier.wait()
            return zips[url]

        with unittest.mock.patch.object(gh2, "get", side_effect=fake_get), \
                unittest.mock.patch.object(gh2, "download", side_effect=fake_dl), \
                unittest.mock.patch.object(gh2, "post", return_value=204), \
                unittest.mock.patch.object(gh2, "delete", return_value=204):
            started = notify.notify(gh2, repo="o/r", key=KEY, state="ready", reason="ok", log=lambda _m: None)
        self.assertEqual(started, 2)

        # 3) sweep_pending() lists both pending artifact names and checks completions concurrently.
        list_barrier = threading.Barrier(2, timeout=5.0)
        comp_barrier = threading.Barrier(2, timeout=5.0)
        k1, k2 = "3" * 40, "4" * 40

        def make_pending_zip(k: str) -> bytes:
            buf = io.BytesIO()
            with zipfile.ZipFile(buf, "w") as zf:
                zf.writestr("pending.json", json.dumps({"key": k, "keys": [k], "state": "ready"}))
            return buf.getvalue()

        p_zips = {"https://p/1": make_pending_zip(k1), "https://p/2": make_pending_zip(k2)}
        gh3 = notify.GitHub("t", "https://api.github.com")

        def fake_sweep_get(path):
            list_barrier.wait()
            if notify.PENDING_SWEEP_ARTIFACT in path:
                return {"artifacts": [{"id": 20, "archive_download_url": "https://p/2",
                                       "workflow_run": {"id": 2, "repository_id": 9, "head_repository_id": 9}}]}
            return {"artifacts": [{"id": 10, "archive_download_url": "https://p/1",
                                   "workflow_run": {"id": 1, "repository_id": 9, "head_repository_id": 9}}]}

        def fake_comp(k):
            comp_barrier.wait()
            return {"key": k, "binaries": {"a": "b"}}

        with unittest.mock.patch.object(gh3, "get", side_effect=fake_sweep_get), \
                unittest.mock.patch.object(gh3, "download", side_effect=lambda u: p_zips[u]), \
                unittest.mock.patch.object(gh3, "delete", return_value=204):
            left = notify.sweep_pending(gh3, "o/r", log=lambda _m: None, fetch_completion=fake_comp,
                                        make=lambda *a, **kw: 1)
        self.assertEqual(left, [])


class Workflow(unittest.TestCase):
    def job(self) -> dict:
        return yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]["same-tree-cmux-tui"]

    def test_the_failed_report_reads_the_publish_record_before_any_red(self):
        steps = {step.get("name"): step for step in self.job()["steps"]}
        report = steps["Report the unavailable same-tree cmux-tui"]
        run = step_run(report)
        self.assertIn("scripts/ci/cmux_next_same_tree_failed.py", run)
        self.assertLess(run.index("cmux_next_same_tree_failed.py"), run.index("cmux_tui_tree_takeover.py"))
        self.assertLess(run.index("cmux_next_same_tree_failed.py"), run.index("::error"))
        self.assertEqual(report["id"], "unavailable")
        self.assertEqual(self.job()["permissions"].get("actions"), "write")
        self.assertEqual(self.job()["permissions"].get("statuses"), "write")
        upload = steps["Upload the reported tree wait marker"]
        self.assertEqual(upload["with"]["name"], "cmux-next-tree-wait-${{ steps.unavailable.outputs.key }}")
        self.assertIn("!cancelled()", upload["if"])
        self.assertTrue(upload.get("continue-on-error"))

    def run_step(self, script_exit: int) -> tuple[subprocess.CompletedProcess, list[str]]:
        """The step's shell with stub scripts: which ran, and how the step ended."""
        report = next(step for step in self.job()["steps"] if step.get("id") == "unavailable")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "scripts/ci").mkdir(parents=True)
            calls = root / "calls"
            for name, code in (("cmux_next_same_tree_failed.py", script_exit), ("cmux_tui_tree_takeover.py", 1)):
                (root / "scripts/ci" / name).write_text(
                    f"import sys\nopen({str(calls)!r}, 'a').write({name!r} + '\\n')\nsys.exit({code})\n")
            bin_dir = root / "bin"
            bin_dir.mkdir()
            (bin_dir / "curl").write_text(f"#!/bin/sh\necho curl >> {calls}\n")
            (bin_dir / "curl").chmod(0o755)
            env = {**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}", "RUNNER_TEMP": tmp,
                   "GITHUB_OUTPUT": str(root / "output"), "GITHUB_REPOSITORY": "o/r", "GITHUB_API_URL": "http://x",
                   "REASON": REASON, "KEY": "", "COMMIT": COMMIT, "STATUS_SHA": COMMIT, "TIERS": "daemon,scheme",
                   "ORIGIN": "dispatch", "ORIGIN_RUN": "11", "REF_NAME": "lane/x", "REF_KIND": "heads",
                   "DEV_DAILY_SHA": "", "TIP_SUITE": "", "DEV_DAILY": "false", "GH_TOKEN": "t",
                   "TARGET_URL": "https://x"}
            result = subprocess.run(["bash", "-c", step_run(report)], cwd=root, env=env, capture_output=True,
                                    text=True, timeout=30)
            return result, calls.read_text().split() if calls.exists() else []

    def test_a_published_tree_ends_the_step_green_without_a_red_status(self):
        result, calls = self.run_step(0)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls, ["cmux_next_same_tree_failed.py"])
        self.assertNotIn("::error", result.stdout)

    def test_an_unpublished_tree_still_reports_red(self):
        result, calls = self.run_step(1)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(calls, ["cmux_next_same_tree_failed.py", "cmux_tui_tree_takeover.py", "curl", "curl"])
        self.assertIn("::error title=same-tree cmux-tui unavailable::", result.stdout)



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
        and os.environ.get('TEST_CMUX_NEXT_SAME_TREE_FAILED_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
