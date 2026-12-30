#!/usr/bin/env python3
"""scripts/ci/guard_base_verdicts.py: reuse feat-cmux-next's push-run verdicts, re-run only the rest on the base."""
from __future__ import annotations

import io
import json
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest import mock

import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import guard_base_verdicts as gbv  # noqa: E402

REPO = "o/r"
BASE = "b" * 40
ANCESTOR = "a" * 40
OTHER = "c" * 40


def fake_get(runs: list[dict], compares: dict[str, dict], artifacts: dict[int, list[dict]]):
    def get(path: str, _token: str) -> dict:
        if "/workflows/" in path:
            return {"workflow_runs": runs}
        if "/compare/" in path:
            sha = path.split("/compare/", 1)[1].split("...", 1)[0]
            return compares[sha]
        if "/artifacts?" in path:
            run_id = int(path.split("/runs/", 1)[1].split("/", 1)[0])
            return {"artifacts": artifacts.get(run_id, [])}
        raise AssertionError(path)
    return get


def zipped(results: dict, failures: dict | None = None) -> bytes:
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w") as archive:
        archive.writestr("guards-head.json", json.dumps(results))
        if failures is not None:
            archive.writestr("guards-head.json.failures.json", json.dumps(failures))
    return buffer.getvalue()


class FindSourceTests(unittest.TestCase):
    def test_exact_base_run_wins(self) -> None:
        runs = [{"id": 2, "head_sha": OTHER}, {"id": 1, "head_sha": BASE}]
        run, changed = gbv.find_source(REPO, BASE, "t", get=fake_get(runs, {}, {}))
        self.assertEqual(run["id"], 1)
        self.assertIsNone(changed)

    def test_nearest_ancestor_with_its_diff(self) -> None:
        runs = [{"id": 3, "head_sha": OTHER}, {"id": 2, "head_sha": ANCESTOR}]
        compares = {
            OTHER: {"status": "diverged", "ahead_by": 1, "behind_by": 2},
            ANCESTOR: {"status": "ahead", "ahead_by": 3, "behind_by": 0, "files": [{"filename": "docs/x.md"}]},
        }
        run, changed = gbv.find_source(REPO, BASE, "t", get=fake_get(runs, compares, {}))
        self.assertEqual(run["id"], 2)
        self.assertEqual(changed, ["docs/x.md"])

    def test_no_ancestor_within_reach(self) -> None:
        runs = [{"id": 2, "head_sha": ANCESTOR}]
        compares = {ANCESTOR: {"status": "ahead", "ahead_by": gbv.MAX_BEHIND + 1, "behind_by": 0, "files": []}}
        self.assertIsNone(gbv.find_source(REPO, BASE, "t", get=fake_get(runs, compares, {})))

    def test_cut_listing_reads_as_everything_changed(self) -> None:
        runs = [{"id": 2, "head_sha": ANCESTOR}]
        files = [{"filename": f"f{i}"} for i in range(300)]
        compares = {ANCESTOR: {"status": "ahead", "ahead_by": 2, "behind_by": 0, "files": files}}
        _run, changed = gbv.find_source(REPO, BASE, "t", get=fake_get(runs, compares, {}))
        self.assertGreater(len(changed), 400)


    def test_cancelled_runs_are_never_compared(self) -> None:
        # 98 of 100 completed push runs were cancelled (2026-11-26); each one compared was a shared-budget read.
        runs = [{"id": 9, "head_sha": OTHER, "conclusion": "cancelled"},
                {"id": 8, "head_sha": BASE, "conclusion": "skipped"},
                {"id": 2, "head_sha": ANCESTOR, "conclusion": "failure"}]
        compares = {ANCESTOR: {"status": "ahead", "ahead_by": 3, "behind_by": 0, "files": []}}
        run, changed = gbv.find_source(REPO, BASE, "t", get=fake_get(runs, compares, {}))  # OTHER: KeyError if read
        self.assertEqual(run["id"], 2)
        self.assertEqual(changed, [])

    def test_first_ancestor_stops_the_compares(self) -> None:
        runs = [{"id": 3, "head_sha": ANCESTOR}, {"id": 2, "head_sha": OTHER}]
        compares = {ANCESTOR: {"status": "ahead", "ahead_by": 2, "behind_by": 0, "files": []}}
        run, _changed = gbv.find_source(REPO, BASE, "t", get=fake_get(runs, compares, {}))  # OTHER: KeyError if read
        self.assertEqual(run["id"], 3)

    def test_an_ancestor_past_reach_ends_the_search(self) -> None:
        runs = [{"id": 3, "head_sha": ANCESTOR}, {"id": 2, "head_sha": OTHER}]
        compares = {ANCESTOR: {"status": "ahead", "ahead_by": gbv.MAX_BEHIND + 1, "behind_by": 0, "files": []}}
        self.assertEqual(list(gbv.sources(REPO, BASE, "t", get=fake_get(runs, compares, {}))), [])



class LocalCompareTests(unittest.TestCase):
    def test_real_git_history_avoids_compare_api_and_includes_deleted_rename_path(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)

            def git(*args):
                return subprocess.check_output(
                    ["git", "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null",
                     "-c", "maintenance.auto=false", "-c", "gc.auto=0", "-C", str(root), *args],
                    stderr=subprocess.DEVNULL,
                ).decode().strip()

            git("init", "-q")
            git("config", "user.name", "fixture")
            git("config", "user.email", "fixture@example.invalid")
            (root / "old.txt").write_text("original\n")
            git("add", ".")
            git("commit", "-qm", "old")
            ancestor = git("rev-parse", "HEAD")
            git("mv", "old.txt", "new.txt")
            git("commit", "-qm", "rename")
            base = git("rev-parse", "HEAD")
            # No compare entry exists: an API comparison would fail the test.
            run, changed = next(gbv.sources(REPO, base, "t", root=root,
                                get=fake_get([{"id": 1, "head_sha": ancestor}], {}, {})))
            self.assertEqual(run["id"], 1)
            self.assertEqual(changed, ["new.txt", "old.txt"])
            self.assertEqual(gbv.local_compare(root, base, ancestor), {"status": "diverged"})
            self.assertIsNone(gbv.local_compare(root, "f" * 40, base))
            self.assertIsNone(gbv.local_compare(root, "HEAD", base))
            with tempfile.TemporaryDirectory() as other:
                subprocess.run(["git", "clone", "-q", "--depth=1", root.as_uri(), other], check=True)
                self.assertIsNone(gbv.local_compare(Path(other), ancestor, base))
                remote = {ancestor: {"status": "ahead", "ahead_by": 1, "behind_by": 0,
                                     "files": [{"filename": "new.txt", "previous_filename": "old.txt",
                                                "status": "renamed"}]}}
                _run, changed = next(gbv.sources(REPO, base, "t", root=Path(other),
                                      get=fake_get([{"id": 1, "head_sha": ancestor}], remote, {})))
                self.assertEqual(changed, ["new.txt", "old.txt"])

    def test_remote_rename_paths_are_complete_or_force_rerun(self):
        self.assertEqual(gbv.compared_paths({"files": [
            {"filename": "b", "previous_filename": "a", "status": "renamed"}]}), ["a", "b"])
        self.assertIsNone(gbv.compared_paths({"files": [{"filename": "b", "status": "renamed"}]}))
        self.assertIsNone(gbv.compared_paths({"files": [{"filename": "f"}] * 300}))
        self.assertIsNone(gbv.compared_paths({"files": [{"filename": ""}]}))
        self.assertEqual(gbv.compared_paths({"files": []}), [])

    def test_local_compare_rejects_blob_and_reduces_git_subprocesses(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)

            def git(*args):
                return subprocess.check_output(
                    ["git", "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null",
                     "-c", "maintenance.auto=false", "-c", "gc.auto=0", "-C", str(root), *args],
                    stderr=subprocess.DEVNULL,
                ).decode().strip()

            git("init", "-q")
            git("config", "user.name", "fixture")
            git("config", "user.email", "fixture@example.invalid")
            (root / "a.txt").write_text("one\n")
            git("add", ".")
            git("commit", "-qm", "c1")
            ancestor = git("rev-parse", "HEAD")
            blob = git("rev-parse", "HEAD:a.txt")
            (root / "a.txt").write_text("two\n")
            git("commit", "-am", "c2")
            base = git("rev-parse", "HEAD")

            self.assertIsNone(gbv.local_compare(root, blob, base))

            real_run = subprocess.run
            calls: list[list[str]] = []

            def counting_run(cmd, *args, **kwargs):
                calls.append(list(cmd))
                return real_run(cmd, *args, **kwargs)

            with mock.patch.object(gbv.subprocess, "run", side_effect=counting_run):
                ahead = gbv.local_compare(root, ancestor, base)
            self.assertEqual(ahead, {"status": "ahead", "ahead_by": 1, "behind_by": 0,
                                     "files": [{"filename": "a.txt"}]})
            self.assertLessEqual(len(calls), 4)

            calls.clear()
            with mock.patch.object(gbv.subprocess, "run", side_effect=counting_run):
                diverged = gbv.local_compare(root, base, ancestor)
            self.assertEqual(diverged, {"status": "diverged"})
            self.assertLessEqual(len(calls), 2)


class DownloadTests(unittest.TestCase):
    def test_reads_results_and_failures(self) -> None:
        run = {"id": 7, "head_sha": BASE}
        artifacts = {7: [{"id": 70, "name": f"guard-verdicts-{BASE}", "expired": False}]}
        blob = zipped({"A": False, "_cmux_complete": True}, {"A": ["boom"]})
        results, failures = gbv.download_results(REPO, run, "t", get=fake_get([], {}, artifacts), fetch=lambda *_: blob)
        self.assertEqual(results["A"], False)
        self.assertEqual(failures, {"A": ["boom"]})

    def test_no_artifact(self) -> None:
        run = {"id": 7, "head_sha": BASE}
        self.assertIsNone(gbv.download_results(REPO, run, "t", get=fake_get([], {}, {}), fetch=lambda *_: b""))

    def test_request_uses_keepalive_pool_and_strips_auth_on_redirect(self) -> None:
        import http.server
        import threading

        blob_auths: list[str | None] = []

        class BlobHandler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):  # noqa: N802
                blob_auths.append(self.headers.get("Authorization"))
                body = b"PK-zip-payload"
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *_args):
                pass

        blob_srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), BlobHandler)
        blob_thread = threading.Thread(target=blob_srv.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        blob_thread.start()
        self.addCleanup(lambda: (blob_srv.shutdown(), blob_srv.server_close()))
        blob_url = f"http://127.0.0.1:{blob_srv.server_address[1]}/signed"

        api_auths: list[str | None] = []

        class ApiHandler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):  # noqa: N802
                api_auths.append(self.headers.get("Authorization"))
                self.send_response(302)
                self.send_header("Location", blob_url)
                self.send_header("Content-Length", "0")
                self.end_headers()

            def log_message(self, *_args):
                pass

        api_srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), ApiHandler)
        api_thread = threading.Thread(target=api_srv.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        api_thread.start()
        self.addCleanup(lambda: (api_srv.shutdown(), api_srv.server_close()))
        api_url = f"http://127.0.0.1:{api_srv.server_address[1]}/repos/o/r/actions/artifacts/1/zip"

        got = gbv._request(api_url, "secret-token")
        self.assertEqual(got, b"PK-zip-payload")
        self.assertEqual(api_auths, ["Bearer secret-token"])
        self.assertEqual(blob_auths, [None])


class ReuseTests(unittest.TestCase):
    RESULTS = {"A": False, "A :: one": False, "B": True, "_cmux_complete": True}

    def test_reuses_every_recorded_step_at_the_base(self) -> None:
        kept, failures, left = gbv.reuse(self.RESULTS, {"A": ["x"]}, ["A", "B", "C"], None)
        self.assertEqual(kept, {"A": False, "A :: one": False, "B": True})
        self.assertEqual(failures, {"A": ["x"]})
        self.assertEqual(left, ["C"])

    def test_ancestor_reuses_only_unreached_steps(self) -> None:
        kept, _failures, left = gbv.reuse(self.RESULTS, {}, ["A", "B"], {"B"})
        self.assertEqual(kept, {"B": True})
        self.assertEqual(left, ["A"])


class MainTests(unittest.TestCase):
    def run_main(self, steps: list[str], **patches) -> tuple[list[str], dict]:
        with tempfile.TemporaryDirectory() as tmp:
            red = Path(tmp, "red.txt")
            red.write_text("\n".join(steps) + "\n")
            out = Path(tmp, "out.json")
            argv = ["--repo", REPO, "--base", BASE, "--root", tmp, "--steps", str(red), "--out", str(out)]
            printed = io.StringIO()
            with mock.patch.dict("os.environ", {"GH_TOKEN": "t"}), mock.patch("sys.stdout", printed), \
                    mock.patch("sys.stderr", io.StringIO()):
                with mock.patch.multiple(gbv, **patches):
                    self.assertEqual(gbv.main(argv), 0)
            body = json.loads(out.read_text()) if out.exists() else {}
            return printed.getvalue().split(), body

    def test_api_error_reruns_every_step(self) -> None:
        def broken(*_args, **_kwargs):
            raise OSError("network down")
        left, body = self.run_main(["A", "B"], sources=broken)
        self.assertEqual(left, ["A", "B"])
        self.assertEqual(body, {})

    def test_reused_results_are_incomplete(self) -> None:
        left, body = self.run_main(
            ["A", "C"],
            sources=lambda *_, **_kwargs: iter([({"id": 1, "head_sha": BASE}, None)]),
            download_results=lambda *_: ({"A": False, "_cmux_complete": True}, {}),
        )
        self.assertEqual(left, ["C"])
        self.assertEqual(body, {"A": False, "_cmux_complete": False})


    def test_a_run_with_no_artifact_falls_to_the_next(self) -> None:
        older = {"id": 2, "head_sha": ANCESTOR}
        left, body = self.run_main(
            ["A"],
            sources=lambda *_, **_kwargs: iter([({"id": 3, "head_sha": OTHER}, ["docs/x.md"]), (older, None)]),
            download_results=lambda _repo, run, _token: None if run["id"] == 3 else ({"A": False}, {}),
        )
        self.assertEqual(left, [])
        self.assertEqual(body, {"A": False, "_cmux_complete": False})


class MergeTests(unittest.TestCase):
    def test_merge_complete_only_when_the_rerun_finished(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            recorded, rerun, out = Path(tmp, "rec.json"), Path(tmp, "run.json"), Path(tmp, "base.json")
            recorded.write_text(json.dumps({"A": False, "_cmux_complete": False}))
            Path(str(recorded) + ".failures.json").write_text(json.dumps({"A": ["a"]}))
            rerun.write_text(json.dumps({"C": True, "_cmux_complete": False}))
            body = gbv.merge(recorded, rerun, out)
            self.assertEqual(body, {"A": False, "C": True, "_cmux_complete": False})
            rerun.write_text(json.dumps({"C": True, "_cmux_complete": True}))
            self.assertTrue(gbv.merge(recorded, rerun, out)["_cmux_complete"])
            self.assertEqual(json.loads(Path(str(out) + ".failures.json").read_text()), {"A": ["a"]})
            self.assertTrue(gbv.merge(recorded, None, out)["_cmux_complete"])
            self.assertFalse(gbv.merge(recorded, Path(tmp, "missing.json"), out)["_cmux_complete"])

    def test_decision_rule_unchanged(self) -> None:
        """A head red the reused base verdict also has is the base's; one the base passed is the change's."""
        with tempfile.TemporaryDirectory() as tmp:
            head, recorded, out = Path(tmp, "head.json"), Path(tmp, "rec.json"), Path(tmp, "base.json")
            recorded.write_text(json.dumps({"A": False, "_cmux_complete": False}))
            gbv.merge(recorded, None, out)
            reds = ROOT / "scripts" / "ci" / "guards_new_reds.py"
            head.write_text(json.dumps({"A": False, "_cmux_complete": True}))
            self.assertEqual(subprocess.run([sys.executable, str(reds), str(head), str(out)],
                                            capture_output=True, stdin=subprocess.DEVNULL).returncode, 0)
            recorded.write_text(json.dumps({"A": True, "_cmux_complete": False}))
            gbv.merge(recorded, None, out)
            self.assertEqual(subprocess.run([sys.executable, str(reds), str(head), str(out)],
                                            capture_output=True, stdin=subprocess.DEVNULL).returncode, 1)


class UnreachableTests(unittest.TestCase):
    def test_everything_reason_reuses_nothing(self) -> None:
        self.assertEqual(gbv.unreachable_steps(ROOT, ["Validate Python test harness syntax"],
                                               [f"f{i}" for i in range(1000)]), set())

    def test_docs_only_diff_reaches_few_steps(self) -> None:
        import guard_step_inputs
        names = [s[0] for s in guard_step_inputs.guard_steps(ROOT)][:40]
        unreached = gbv.unreachable_steps(ROOT, names + ["not a ci-guards step"], ["docs/nothing-reads-this.txt"])
        self.assertNotIn("not a ci-guards step", unreached)
        self.assertTrue(unreached <= set(names))


if __name__ == "__main__":
    unittest.main()
