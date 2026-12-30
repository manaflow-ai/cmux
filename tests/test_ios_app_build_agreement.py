#!/usr/bin/env python3
"""Tests for scripts/ci/ios_app_build_agreement.py (RFD 0051 route 9 cutover count)."""
from __future__ import annotations

import datetime as dt
import io
import json
import subprocess
import sys
import tempfile
import threading
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ios_app_build_agreement as m  # noqa: E402


def line(sha="a" * 40, linux="pass", mac="pass", secs=300):
    agree = "none" if "none" in (linux, mac) else ("yes" if linux == mac else "no")
    body = {"sha": sha, "linux": linux, "linux_exit": "0", "linux_seconds": secs, "mac": mac, "agree": agree}
    # As Actions prints it: job, step, timestamp, then the line.
    return f"ios-fast\tBuild the changed iOS target\t2026-11-28T19:00:00.0Z IOS_APP_BUILD_AGREEMENT {json.dumps(body)}"


class AgreementTest(unittest.TestCase):
    def test_parses_actions_log_prefix(self):
        recs = m.records("noise\n" + line(sha="b" * 40) + "\nmore noise\n")
        self.assertEqual(len(recs), 1)
        self.assertEqual(recs[0]["sha"], "b" * 40)

    def test_five_agreeing_holds(self):
        v = m.judge(m.records("\n".join(line(secs=s) for s in (100, 200, 300, 400, 500))))
        self.assertEqual((v["verdict"], v["exit"], v["streak"], v["linux_seconds_median"]), ("holds", 0, 5, 300))

    def test_four_is_not_yet(self):
        v = m.judge(m.records("\n".join(line() for _ in range(4))))
        self.assertEqual((v["exit"], v["streak"]), (1, 4))

    def test_no_answer_is_not_counted_and_does_not_break_streak(self):
        text = "\n".join([line(), line(), line(linux="none"), line(), line(mac="none"), line(), line()])
        v = m.judge(m.records(text))
        self.assertEqual((v["counted"], v["no_answer"], v["streak"], v["exit"]), (5, 2, 5, 0))

    def test_fail_fail_agrees(self):
        v = m.judge(m.records("\n".join([line(linux="fail", mac="fail")] + [line()] * 4)))
        self.assertEqual(v["exit"], 0)

    def test_disagreement_is_exit_2_with_sha(self):
        text = "\n".join([line(sha="c" * 40, linux="fail", mac="pass")] + [line()] * 6)
        v = m.judge(m.records(text))
        self.assertEqual((v["exit"], v["streak"]), (2, 6))
        self.assertEqual(v["disagree"][0]["sha"], "c" * 40)

    def test_streak_resets_at_disagreement(self):
        text = "\n".join([line()] * 3 + [line(linux="pass", mac="fail")] + [line()] * 2)
        self.assertEqual(m.judge(m.records(text))["streak"], 2)

    def test_empty_is_not_yet(self):
        self.assertEqual(m.judge([])["exit"], 1)

    def test_bad_json_skipped(self):
        self.assertEqual(m.records("IOS_APP_BUILD_AGREEMENT {nope}\n"), [])

    def test_runs_read_through_gh(self):
        calls = []

        def fake(argv, **kw):
            calls.append(argv)
            return subprocess.CompletedProcess(argv, 0, stdout=line(sha=argv[3] * 40) + "\n", stderr="")

        out = io.StringIO()
        with redirect_stdout(out):
            code = m.main(["--run", "1", "--run", "2", "--need", "2"], run=fake)
        self.assertEqual(code, 0)
        self.assertEqual(calls[0], ["gh", "run", "view", "1", "--repo", "manaflow-ai/cmux", "--log"])
        self.assertIn("holds: 2/2", out.getvalue())

    def test_gh_failure_raises(self):
        def fake(argv, **kw):
            return subprocess.CompletedProcess(argv, 1, stdout="", stderr="not found")

        with self.assertRaises(RuntimeError):
            m.main(["--run", "9"], run=fake)

    def test_script_matches_verdict_line_format(self):
        script = (ROOT / "scripts/ci/ios_fast_verdict.sh").read_text()
        self.assertIn("printf 'IOS_APP_BUILD_AGREEMENT {\"sha\":", script)
        for key in ("linux", "linux_seconds", "mac", "agree"):
            self.assertIn(f'"{key}":', script)


class Wave160PerfTests(unittest.TestCase):
    def test_ios_app_build_agreement_fetches_runs_concurrently_preserving_order(self):
        barrier = threading.Barrier(3, timeout=5)

        def fake(argv, **_kw):
            barrier.wait()
            rid = argv[3]
            linux = "fail" if rid == "2" else "pass"
            return subprocess.CompletedProcess(argv, 0, stdout=line(sha=rid * 40, linux=linux, mac="pass") + "\n", stderr="")

        out = io.StringIO()
        with redirect_stdout(out):
            code = m.main(["--run", "1", "--run", "2", "--run", "3", "--need", "2", "--json"], run=fake)
        self.assertEqual(code, 2)
        doc = json.loads(out.getvalue())
        # Oldest-first order preserved: run 2 disagreed, only run 3 after it -> streak == 1.
        self.assertEqual(doc["streak"], 1)
        self.assertEqual(doc["disagree"][0]["source"], "run 2")

    def test_pr_media_ocr_overlaps_ffmpeg_streams_frame_hashes_and_parallelizes_still_modes(self):
        import pr_media_ocr_tesseract as ocr

        with tempfile.TemporaryDirectory() as temporary:
            tmp = Path(temporary)
            media = tmp / "clip.mp4"
            media.write_bytes(b"fake")
            into = tmp / "frames"
            into.mkdir()

            ffmpeg_barrier = threading.Barrier(2, timeout=5)

            def fake_ffmpeg(argv, **_kw):
                ffmpeg_barrier.wait()
                if "fps=1" in argv:
                    (into / "00001.png").write_bytes(b"frame-a")
                    (into / "00002.png").write_bytes(b"frame-a")
                else:
                    (into / "last.png").write_bytes(b"frame-b")
                return subprocess.CompletedProcess(argv, 0, stdout=b"", stderr=b"")

            with mock.patch.object(ocr, "run_bounded", side_effect=fake_ffmpeg), \
                    mock.patch.object(Path, "read_bytes", side_effect=AssertionError("frames() must stream hashes")):
                distinct = ocr.frames(media, into)
            self.assertEqual([p.name for p in distinct], ["00001.png", "last.png"])

            # Still image mode overlaps --psm 3 and --psm 11 concurrently preserving mode order.
            still = tmp / "shot.png"
            still.write_bytes(b"png-bytes")
            mode_barrier = threading.Barrier(2, timeout=5)

            def fake_tess(argv, **_kw):
                mode = argv[argv.index("--psm") + 1]
                mode_barrier.wait()
                body = b"shared\nfrom-3\n" if mode == "3" else b"shared\nfrom-11\n"
                return subprocess.CompletedProcess(argv, 0, stdout=body, stderr=b"")

            with mock.patch.object(ocr, "run_bounded", side_effect=fake_tess):
                lines = ocr.read_picture(still, parallel_modes=True)
            self.assertEqual(lines, ["shared", "from-3", "from-11"])

    def test_check_pq_libraries_uses_pool_and_overlaps_online_registries_with_openssl(self):
        import check_pq_libraries as pq

        payload = json.dumps({"versions": [{"num": "1.19.0", "yanked": False, "created_at": "2026-12-20T00:00:00Z"}]}).encode()
        with mock.patch.object(pq._HTTP_POOL, "request", return_value=(200, payload, {})) as pooled:
            self.assertEqual(pq.latest("crates", "aws-lc-rs", "1.18.0"), ("1.19.0", dt.date(2026, 12, 20)))
        pooled.assert_called_once()

        with mock.patch.object(pq.deadline_http, "request", return_value=(200, payload, {})) as patched, \
                mock.patch.object(pq._HTTP_POOL, "request", side_effect=AssertionError("should honor monkeypatch")):
            self.assertEqual(pq.latest("crates", "aws-lc-rs", "1.18.0"), ("1.19.0", dt.date(2026, 12, 20)))
        patched.assert_called_once()

        # 3 unique registries (aws-lc-rs, rustls, swift-crypto) + openssl_row = 4 concurrent tasks.
        barrier = threading.Barrier(4, timeout=5)
        fake_rows = [
            ("aws-lc-rs (a)", "aws-lc-rs", "crates", lambda: ["1.18.0"], "1.18.0", "why", True),
            ("aws-lc-rs (b)", "aws-lc-rs", "crates", lambda: ["1.18.0"], "1.18.0", "why", True),
            ("rustls", "rustls", "crates", lambda: ["0.23.27"], "0.23.27", "why", True),
            ("swift-crypto", "swift-crypto", "github:apple/swift-crypto", lambda: ["4.0.0"], "4.0.0", "why", False),
        ]
        today = dt.date.today()

        def fake_latest(_eco, _name, pin):
            barrier.wait()
            return (pin, today)

        def fake_openssl(_bin):
            barrier.wait()
            return True, "/usr/bin/openssl: OpenSSL 3.5.0"

        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "cmux-tui").mkdir()
            (root / "cmux-tui" / "Cargo.toml").write_text('rustls = "0.23.27"\n')
            with mock.patch.object(pq, "ROWS", fake_rows), \
                    mock.patch.object(pq, "ROOT", root), \
                    mock.patch.object(pq, "latest", side_effect=fake_latest), \
                    mock.patch.object(pq, "openssl_row", side_effect=fake_openssl), \
                    mock.patch("builtins.print"):
                rc = pq.main(["--online", "--openssl"])
        self.assertEqual(rc, 0)

    def test_revert_pr_overlaps_pr_view_and_existing_pr_list_concurrently(self):
        import revert_pr as rp

        barrier = threading.Barrier(2, timeout=5)

        def fake_gh_json(argv):
            barrier.wait()
            if argv[:2] == ["pr", "view"]:
                return {"number": 42, "state": "MERGED", "title": "Thing", "baseRefName": "main",
                        "mergeCommit": {"oid": "a" * 40}, "body": "## Changelog\nnone\n"}
            if argv[:2] == ["pr", "list"]:
                return [{"number": 99}]
            raise AssertionError(argv)

        with mock.patch.object(rp, "gh_json", side_effect=fake_gh_json), \
                mock.patch("sys.stderr"):
            rc = rp.main(["manaflow-ai/cmux#42", "--no-merge"])
        self.assertEqual(rc, 0)

    def test_nightly_path_table_fetches_runs_and_attempts_concurrently_preserving_order(self):
        import nightly_path_table as npt

        run_barrier = threading.Barrier(2, timeout=5)
        att_barrier = threading.Barrier(3, timeout=5)

        def fake_gh(args):
            path = args[1]
            if path.endswith("/runs/10"):
                run_barrier.wait()
                return {"id": 10, "run_attempt": 2, "event": "push", "head_sha": "a" * 40,
                        "created_at": "2026-12-30T00:00:00Z", "status": "completed", "conclusion": "success"}
            if path.endswith("/runs/20"):
                run_barrier.wait()
                return {"id": 20, "run_attempt": 1, "event": "push", "head_sha": "b" * 40,
                        "created_at": "2026-12-30T01:00:00Z", "status": "completed", "conclusion": "success"}
            if "/attempts/" in path:
                att_barrier.wait()
                if "/runs/10/attempts/1/" in path:
                    return {"jobs": [{"id": 1, "name": "decide", "status": "completed", "conclusion": "success",
                                      "created_at": "2026-12-30T00:00:00Z", "started_at": "2026-12-30T00:01:00Z",
                                      "completed_at": "2026-12-30T00:02:00Z"}]}
                if "/runs/10/attempts/2/" in path:
                    return {"jobs": [
                        {"id": 1, "name": "decide", "status": "completed", "conclusion": "success",
                         "created_at": "2026-12-30T00:00:00Z", "started_at": "2026-12-30T00:01:00Z",
                         "completed_at": "2026-12-30T00:02:00Z"},
                        {"id": 2, "name": "nightly-next-one", "status": "completed", "conclusion": "success",
                         "created_at": "2026-12-30T00:02:00Z", "started_at": "2026-12-30T00:03:00Z",
                         "completed_at": "2026-12-30T00:10:00Z", "runner_name": "mini-1"},
                    ]}
                return {"jobs": [{"id": 3, "name": "nightly-next-one", "status": "completed", "conclusion": "success",
                                  "created_at": "2026-12-30T01:00:00Z", "started_at": "2026-12-30T01:01:00Z",
                                  "completed_at": "2026-12-30T01:05:00Z", "runner_name": "mini-2"}]}
            raise AssertionError(args)

        out = io.StringIO()
        with mock.patch.object(npt, "gh", side_effect=fake_gh), \
                mock.patch.object(sys, "argv", ["nightly_path_table.py", "--run", "10", "--run", "20", "--json"]), \
                redirect_stdout(out):
            npt.main()
        rows = json.loads(out.getvalue())
        self.assertEqual([r["run"] for r in rows], [10, 20])
        # Job id 1 carried over into attempt 2 must be deduped; attempt 2 job keeps its suffix.
        self.assertEqual([j["job"] for j in rows[0]["jobs"]], ["decide", "nightly-next-one (attempt 2)"])
        self.assertEqual(rows[0]["signer_runner"], "mini-1")
        self.assertEqual(rows[1]["signer_runner"], "mini-2")


if __name__ == "__main__":
    unittest.main()
