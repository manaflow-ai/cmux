"""perf_budget_band.py: a PR perf budget's band from reruns of one commit, and which metrics it gates."""

import json
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import perf_budget_band as band_mod  # noqa: E402


def log(**medians):
    return "\n".join("noise\nscroll-budget " + json.dumps({"metric": m, "n": 5, "values": [v] * 5, "median": v, "p95": v})
                     for m, v in medians.items())


BANDS = ("# metric\tunit\tbudget\tk\tsigma\tn\thost\tgated\tmode\n"
         "reflows\tcount\t0\t3\t0\t0\tunmeasured\tno\tratchet\n"
         "frame\tms\t8.33\t3\t0\t0\tunmeasured\tno\tbound\n"
         "heap\tKB\t256\t3\t0\t0\tunmeasured\tno\tbound\n")


class BandTests(unittest.TestCase):
    def test_a_count_that_never_moves_is_gated_at_its_budget(self):
        got = band_mod.band([{"median": 0}] * 5, budget=0, k=3)
        self.assertEqual((got["sigma"], got["limit"], got["gated"]), (0.0, 0.0, True))

    def test_a_wide_band_is_not_gated(self):
        # The CDP profiler's layout ms on identical code: 22 to 302.
        rows = [{"median": v} for v in (22, 302, 40, 180, 25, 260)]
        self.assertFalse(band_mod.band(rows, budget=8.33, k=3)["gated"])

    def test_a_tight_band_is_gated_with_its_k_sigma_limit(self):
        rows = [{"median": v} for v in (5.0, 5.1, 4.9, 5.0, 5.1, 5.0)]
        got = band_mod.band(rows, budget=8.33, k=3)
        self.assertTrue(got["gated"])
        self.assertAlmostEqual(got["limit"], 8.33 + 3 * got["sigma"], places=3)

    def test_a_metric_over_its_budget_on_unchanged_code_is_not_gated(self):
        # Frame work at 13.9 ms on a shared runner, budget 8.33: gating it would be red on every PR.
        rows = [{"median": v} for v in (13.9, 13.9, 13.8, 13.9, 14.0)]
        self.assertFalse(band_mod.band(rows, budget=8.33, k=3)["gated"])

    def test_ratchet_sets_the_budget_to_what_the_code_measures(self):
        got = band_mod.band([{"median": 69}] * 6, budget=0, k=3, ratchet=True)
        self.assertEqual((got["budget"], got["limit"], got["gated"]), (69, 69, True))

    def test_fewer_than_five_runs_never_gate(self):
        self.assertFalse(band_mod.band([{"median": 0}] * 4, budget=0, k=3)["gated"])

    def test_read_runs_takes_only_the_marked_lines(self):
        runs = band_mod.read_runs([log(reflows=0, frame=12.5), "scroll-budget {not json\n" + log(reflows=0)])
        self.assertEqual(len(runs["reflows"]), 2)
        self.assertEqual(len(runs["frame"]), 1)

    def test_write_keeps_budgets_and_records_the_band(self):
        with tempfile.TemporaryDirectory() as tmp:
            bands = os.path.join(tmp, "bands.tsv")
            with open(bands, "w") as fh:
                fh.write(BANDS)
            logs = []
            for i, frame in enumerate((12, 30, 9, 41, 15)):
                path = os.path.join(tmp, "run%d.log" % i)
                with open(path, "w") as fh:
                    fh.write(log(reflows=69, frame=frame, heap=10 + i % 2))
                logs.append(path)
            with open(os.devnull, "w") as null:
                stdout, sys.stdout = sys.stdout, null
                try:
                    band_mod.main(["--host", "cmux-need-quiet-m", "--bands", bands, "--write", "--ratchet"] + logs)
                finally:
                    sys.stdout = stdout
            rows = band_mod.parse_bands(open(bands).read())
        self.assertTrue(rows["reflows"]["gated"])
        self.assertEqual((rows["reflows"]["budget"], rows["reflows"]["mode"]), (69, "ratchet"))
        self.assertEqual(rows["reflows"]["host"], "cmux-need-quiet-m")
        self.assertFalse(rows["frame"]["gated"])
        self.assertEqual(rows["frame"]["budget"], 8.33)
        self.assertTrue(rows["heap"]["gated"])
        self.assertEqual(rows["heap"]["n"], 5)


if __name__ == "__main__":
    unittest.main()
