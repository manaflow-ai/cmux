#!/usr/bin/env python3
"""scripts/ci/visual_baseline.py turns the gallery receipt into the `cmux/visual-baseline` status.

Pure JSON: the cmux-shotdiff numbers are given, so nothing renders. The seeded regression on real
Chrome renders runs in shotdiff.yml.
"""
from pathlib import Path
import subprocess
import sys
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import visual_baseline as vb  # noqa: E402
import runpy  # noqa: E402
own_sleep = runpy.run_path(str(Path(__file__).resolve().parent / "own_clock.py"))["own_sleep"]  # patches one module's time.sleep, never the process-wide one

SHA = "a" * 40


def image(state, why="own", status="changed", theme="Dark"):
    return {"state": state, "theme": theme, "status": status, "base_image": f"base/{state}.png",
            "head_image": f"head/{state}.png", "selected_by": {"why": why, "file": "x.tsx", "distance": 0}}


def row(state, passed=True, tile=1.0, theme="Dark", error=None):
    r = {"state": state, "theme": theme, "passed": passed, "reasons": [] if passed else ["changed_ratio 0.02 > 0.01"],
         "changed_ratio": 0.0, "ssim": 1.0, "tile_ssim": tile}
    if error:
        r = {"state": state, "theme": theme, "error": error}
    return r


def judge(images, rows, body=""):
    return vb.judge({"head_sha": SHA, "images": images}, {"head_sha": SHA, "images": rows}, body, SHA)


class VisualBaselineTest(unittest.TestCase):
    def test_own_change_past_defaults_fails_until_explained(self):
        imgs, rows = [image("kit.button/default")], [row("kit.button/default", passed=False)]
        self.assertEqual(judge(imgs, rows)["state"], "failure")
        self.assertEqual(judge(imgs, rows, "Visual-change: kit.button: new radius")["state"], "success")
        self.assertEqual(judge(imgs, rows, "Visual-change: *: restyle")["state"], "success")

    def test_thin_bar_on_another_components_state_fails(self):
        # A highlight bar: under 1% of pixels (shotdiff passes) but one tile moved.
        imgs = [image("sidebar.workspace-row/active", why="host-stylesheet")]
        rows = [row("sidebar.workspace-row/active", tile=0.45)]
        got = judge(imgs, rows)
        self.assertEqual(got["state"], "failure")
        self.assertIn("worst tile", got["failing"][0]["why"])

    def test_same_tile_move_on_own_state_passes(self):
        imgs, rows = [image("kit.button/default")], [row("kit.button/default", tile=0.45)]
        self.assertEqual(judge(imgs, rows)["state"], "success")

    def test_fails_open(self):
        imgs = [image("kit.a/x"), image("kit.b/new", status="new"), image("kit.c/gone", status="removed")]
        self.assertEqual(judge(imgs, [row("kit.a/x", error="missing render")])["state"], "success")
        self.assertEqual(vb.judge(None, None, "", SHA)["state"], "success")
        self.assertEqual(vb.judge({"head_sha": SHA, "images": imgs}, None, "", SHA)["state"], "success")
        other = {"head_sha": "b" * 40, "images": [image("kit.a/x")]}
        self.assertEqual(vb.judge(other, {"head_sha": "b" * 40, "images": [row("kit.a/x", passed=False)]},
                                  "", SHA)["state"], "success")

    def test_description_fits_a_status(self):
        imgs = [image(f"kit.e{i}/v") for i in range(9)]
        got = judge(imgs, [row(f"kit.e{i}/v", passed=False) for i in range(9)])
        self.assertLessEqual(len(got["description"]), 140)
        self.assertIn("9 unexplained", got["description"])

    def test_measure_runs_shotdiff_concurrently_and_preserves_order(self):
        import json
        import tempfile
        import threading

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            imgs = [image(f"kit.s{i}/v") for i in range(3)]
            for idx, item in enumerate(imgs):
                for key in ("base_image", "head_image"):
                    p = root / item[key]
                    p.parent.mkdir(parents=True, exist_ok=True)
                    p.write_bytes(f"png-{idx}".encode())
            barrier = threading.Barrier(3, timeout=5.0)

            def fake_run(cmd, **kw):
                barrier.wait()
                state_idx = int(Path(cmd[2]).parent.name.removeprefix("kit.s"))
                payload = {"pass": True, "reasons": [], "changed_ratio": 0.001 * state_idx,
                           "ssim": 0.999, "worst_tile": {"ssim": 0.95}}
                return subprocess.CompletedProcess(cmd, 0, json.dumps(payload), "")

            with mock.patch.object(vb, "run_bounded", side_effect=fake_run):
                result = vb.measure({"head_sha": SHA, "images": imgs}, root, "cmux-shotdiff")
        self.assertEqual([r["state"] for r in result["images"]], [f"kit.s{i}/v" for i in range(3)])
        self.assertEqual([r["changed_ratio"] for r in result["images"]], [0.0, 0.001, 0.002])


class PostThroughRateLimitTest(unittest.TestCase):
    """A rate-limited status post is asked again: a refused one left the status pending for good (cmux#65276)."""

    def run_post(self, replies, hold=False):
        calls = []

        def fake_run(args, **kw):
            calls.append(args)
            code, err = replies[min(len(calls), len(replies)) - 1]
            return subprocess.CompletedProcess(args, code, "", err)

        with mock.patch.object(vb.subprocess, "run", fake_run), own_sleep(vb) as sleep:
            code = vb.post("o/r", SHA, "success", "ok", hold=hold)
        return code, len(calls), sleep.call_count

    def test_rate_limit_is_waited_out(self):
        limited = (1, "gh: API rate limit exceeded for installation.\n")
        self.assertEqual(self.run_post([limited, limited, (0, "")]), (0, 3, 2))

    def test_other_refusal_fails_at_once(self):
        self.assertEqual(self.run_post([(1, "gh: Not Found (HTTP 404)\n")]), (1, 1, 0))

    def test_rounds_are_bounded(self):
        code, calls, sleeps = self.run_post([(1, "API rate limit exceeded")])
        self.assertEqual((code, calls, sleeps), (1, vb.POST_ROUNDS, vb.POST_ROUNDS - 1))

    def test_hold_rate_limit_warns_once(self):
        # mark-stale's pending hold: one try, a rate limit exits 0 so the advisory job is not red (run 46208372129).
        self.assertEqual(self.run_post([(1, "API rate limit exceeded")], hold=True), (0, 1, 0))

    def test_hold_other_refusal_still_fails(self):
        self.assertEqual(self.run_post([(1, "gh: Not Found (HTTP 404)\n")], hold=True), (1, 1, 0))


class VerdictPostTokenTest(unittest.TestCase):
    """The verdict post has a token of its own budget: github.token's spent hour lost two success verdicts (#68436)."""

    def test_comment_job_post_has_a_status_spare(self):
        import yaml

        job = yaml.safe_load((ROOT / ".github/workflows/gallery-advisory.yml").read_text())["jobs"]["comment"]
        steps = job["steps"]
        names = [s.get("name") for s in steps]
        mint = steps[names.index("Mint the status token")]
        post = steps[names.index("Post the baseline check")]
        self.assertLess(names.index("Mint the status token"), names.index("Post the baseline check"))
        self.assertEqual(mint["with"]["permission-statuses"], "write")
        self.assertTrue(mint.get("continue-on-error"))
        self.assertEqual(post["env"]["GH_TOKEN_SPARE"], "${{ steps.%s.outputs.token }}" % mint["id"])


if __name__ == "__main__":
    unittest.main()
