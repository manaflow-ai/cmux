"""launch_tti_check's fixed-slot percentiles (startup-matrix): KIND:FRONT*N plans, nearest-rank p50/p95, rounds over
the load bound left out, and a cell with too few quiet rounds refused rather than posted.

Run: python3 -I scripts/ci/tests/test_launch_tti_percentiles.py"""

import plistlib
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
try:
    import launch_tti_check as T  # noqa: E402
except ImportError as error:  # relaunch_restore_check needs macOS-only pieces on some hosts
    raise unittest.SkipTest(f"launch_tti_check does not import here: {error}")


def rounds(times, load_per_core=0.2, kind="cold_install", front="terminal"):
    return [{"kind": kind, "front": front, "input_ms": t, "load_1m": load_per_core * 10, "load_per_core": load_per_core}
            for t in times]


class PlanTests(unittest.TestCase):
    def test_star_repeats_a_round(self):
        self.assertEqual(T.parse_plan("cold_install:terminal*20"), [("cold_install", "terminal")] * 20)

    def test_star_mixes_with_plain_items(self):
        self.assertEqual(T.parse_plan("warm:chat,cold_install:terminal*2"),
                         [("warm", "chat"), ("cold_install", "terminal"), ("cold_install", "terminal")])

    def test_package_plan_is_explicit_and_gets_its_own_percentile(self):
        self.assertEqual(T.parse_plan("cold_after_pkg:chat*5"), [("cold_after_pkg", "chat")] * 5)
        self.assertTrue(all(kind != "cold_after_pkg" for kind, _ in T.parse_plan(T.DEFAULT_PLAN)))
        rows = rounds([900] * 5, kind="cold_after_pkg", front="chat") + rounds([4000] * 5, front="chat")
        cells = T.percentiles(rows, 0.5, 5)
        self.assertEqual(cells["cold_after_pkg_chat"]["p50_ms"], 900)
        self.assertEqual(cells["cold_install_chat"]["p50_ms"], 4000)

    def test_star_takes_a_bounded_count(self):
        for bad in ("cold_install:terminal*0", "cold_install:terminal*x", "cold_install:terminal*101"):
            with self.assertRaises(ValueError):
                T.parse_plan(bad)


class PercentileTests(unittest.TestCase):
    def test_nearest_rank_of_twenty(self):
        values = [float(v) for v in range(1, 21)]
        self.assertEqual(T.nearest_rank(values, 50), 10.0)
        self.assertEqual(T.nearest_rank(values, 95), 19.0)
        self.assertIsNone(T.nearest_rank([], 50))

    def test_quiet_rounds_give_p50_and_p95_with_their_load(self):
        cell = T.percentiles(rounds(range(1000, 3000, 100)), 0.5, 5)["cold_install_terminal"]
        self.assertEqual((cell["n"], cell["p50_ms"], cell["p95_ms"], cell["over_load"]), (20, 1900, 2800, 0))
        self.assertEqual(cell["load_per_core_max"], 0.2)
        self.assertNotIn("refused", cell)

    def test_rounds_over_the_bound_are_left_out(self):
        rows = rounds([1000] * 6) + rounds([9000] * 4, load_per_core=1.2)
        cell = T.percentiles(rows, 0.5, 5)["cold_install_terminal"]
        self.assertEqual((cell["n"], cell["over_load"], cell["p95_ms"]), (6, 4, 1000))

    def test_too_few_quiet_rounds_is_refused(self):
        rows = rounds([1000] * 3) + rounds([9000] * 17, load_per_core=0.9)
        cell = T.percentiles(rows, 0.5, 5)["cold_install_terminal"]
        self.assertIsNone(cell["p50_ms"])
        self.assertIsNone(cell["p95_ms"])
        self.assertIn("under 5", cell["refused"])

    def test_a_busy_round_is_left_out_though_its_load_read_quiet(self):
        # --load busy starts its `yes` processes after the quiet wait, so the round's load_per_core reads quiet; the
        # round still ran loaded and must not post a p50/p95.
        busy = [dict(r, load="busy") for r in rounds([9000] * 5)]
        cell = T.percentiles(rounds([1000] * 5) + busy, 0.5, 5)["cold_install_terminal"]
        self.assertEqual((cell["n"], cell["over_load"], cell["p95_ms"]), (5, 5, 1000))

    def test_a_round_without_a_key_counts_as_unmeasured(self):
        rows = rounds([1000] * 5) + rounds([None])
        cell = T.percentiles(rows, 0.5, 5)["cold_install_terminal"]
        self.assertEqual((cell["n"], cell["unmeasured"]), (5, 1))


class PackagePrewarmTests(unittest.TestCase):
    finished = (
        "cmux pkg pre-warm: cmux-next --cmux-prewarm-launch exit 0 2 s\n"
        "cmux pkg pre-warm: cmux-next --cmux-prewarm-chromium exit 0 2 s\n"
        "cmux pkg pre-warm: clone link gone after 500 ms\n"
        "cmux pkg pre-warm: cmux-next --cmux-prewarm-launch exit 0 0 s\n"
        "cmux pkg pre-warm: Frameworks read exit 0 1 s\n"
        "cmux pkg pre-warm: done in 5 s\n"
    )

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.app = root / "cmux NEXT.app"
        self.home = root / "isolated home"
        self.out = root
        (self.app / "Contents" / "Frameworks").mkdir(parents=True)
        info = dict(CFBundleIdentifier="com.cmuxterm.next.test", CFBundleExecutable="cmux-next", CFBundleVersion="42")
        with (self.app / "Contents" / "Info.plist").open("wb") as handle:
            plistlib.dump(info, handle)
        self.marker = self.home / "Library" / "Application Support" / info["CFBundleIdentifier"] / "launch-prewarm"
        self.marker.parent.mkdir(parents=True)

    def prewarm(self, output, version):
        def fake_run(command, **kwargs):
            self.assertEqual(command[-3:], [str(self.app), "tti-1", str(self.home)])
            kwargs["stdout"].write(output)
            if version is not None:
                self.marker.write_text(version)

        with patch.object(T.subprocess, "run", side_effect=fake_run):
            return T.pkg_prewarm(self.app, self.home, self.out, 1)

    def test_accepts_real_postinstall_log_shape_with_matching_marker(self):
        self.assertEqual(self.prewarm(self.finished, "42\n")["log"], "pkg-prewarm-1.log")

    def test_rejects_startup_or_read_that_did_not_finish_even_if_marker_was_written(self):
        for before, after in (
            ("--cmux-prewarm-chromium exit 0", "--cmux-prewarm-chromium exit 1"),
            ("clone link gone", "clone link kept"),
            ("Frameworks read exit 0", "Frameworks read stopped at"),
        ):
            with self.subTest(before=before):
                with self.assertRaisesRegex(RuntimeError, "full package prewarm did not finish"):
                    self.prewarm(self.finished.replace(before, after), "42\n")
                self.marker.unlink()

    def test_rejects_missing_or_wrong_build_marker(self):
        for version in (None, "41\n"):
            with self.subTest(version=version):
                with self.assertRaisesRegex(RuntimeError, "full package prewarm did not finish"):
                    self.prewarm(self.finished, version)

    def test_preexisting_marker_is_preserved(self):
        self.marker.write_text("41\n")
        with patch.object(T.subprocess, "run") as run, self.assertRaisesRegex(RuntimeError, "already has"):
            T.pkg_prewarm(self.app, self.home, self.out, 1)
        run.assert_not_called()
        self.assertEqual(self.marker.read_text(), "41\n")

    def test_copy_to_input_includes_launch_request_to_process_start(self):
        self.assertEqual(T.cold_input_intervals({"spawn_to_start_ms": 20, "input_ms": 350}, 2140),
                         {"launch_to_input_ms": 370, "copy_to_input_ms": 2510})
        self.assertEqual(T.cold_input_intervals({"spawn_to_start_ms": None, "input_ms": 350}, 2140), {})


if __name__ == "__main__":
    unittest.main()
