#!/usr/bin/env python3
"""perf_changepoint.py on synthetic series, and the whole mainline loop on a virtual clock: merges land, the tip is
measured now and then, a shift is confirmed by change-point detection, and perf_bisect.replay names the culprit commit.
Seeded random noise only; runs in well under a second."""
import datetime
import importlib.util
import os
import random
import statistics
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))
import perf_changepoint as cp  # noqa: E402

_spec = importlib.util.spec_from_file_location("perf_bisect", os.path.join(os.path.dirname(HERE), "perf_bisect.py"))
bisect = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(bisect)


def gauss(rng, mean, rel):
    return max(0.0, rng.gauss(mean, mean * rel))


def heavy(rng, mean, rel):
    """Mostly gaussian, 1 in 8 a slow-runner outlier 2-14x: the CDP profiler's layout_ms read 22 and 302 ms on the same
    code (hq perf-remeasure-ledger, #84263)."""
    x = gauss(rng, mean, rel)
    return x * rng.uniform(2, 14) if rng.random() < 0.125 else x


def median_of(noise, n=5):
    """A point as the cron records one: the median of n runs (the brief's "p50/p95 with n per commit"). A heavy-tailed
    suite (the CDP profiler) cannot be judged one run per commit: 1 run in 8 is a 2-14x outlier, so three in a row
    happen every few hundred points."""
    def draw(rng, mean, rel):
        return statistics.median(noise(rng, mean, rel) for _ in range(n))
    draw.__name__ = f"{noise.__name__}_median{n}"
    return draw


def series(values, start=0):
    return [{"sha": f"c{start + i:04d}", "p95": v} for i, v in enumerate(values)]


class NoiseBand(unittest.TestCase):
    def test_sigma_ignores_a_step(self):
        rng = random.Random(1)
        flat = [gauss(rng, 100, 0.05) for _ in range(40)]
        stepped = flat[:20] + [x + 60 for x in flat[20:]]
        self.assertAlmostEqual(cp.noise_sigma(stepped) / cp.noise_sigma(flat), 1.0, delta=0.35)

    def test_count_row_has_a_band(self):
        self.assertGreater(cp.noise_sigma([0, 0, 1, 0, 0, 1, 0]), 0)

    def test_floor_is_k_sigma_or_the_given_floor(self):
        rng = random.Random(2)
        xs = [gauss(rng, 100, 0.1) for _ in range(30)]
        self.assertGreater(cp.noise_floor(xs, floor=1.0), 1.0)
        self.assertEqual(cp.noise_floor([5, 5, 5, 5], floor=2.0), 2.0)

    def test_too_few_values_have_no_band(self):
        self.assertEqual(cp.noise_sigma([1, 2]), 0.0)

    def test_nonfinite_values_are_dropped(self):
        self.assertEqual(cp.clean([1, float("nan"), float("inf"), None, True, 2]), [1.0, 2.0])


class Detect(unittest.TestCase):
    def test_a_step_up_is_a_regression_at_its_commit(self):
        rng = random.Random(3)
        vals = [gauss(rng, 50, 0.05) for _ in range(15)] + [gauss(rng, 65, 0.05) for _ in range(6)]
        ch = cp.detect(series(vals))
        self.assertEqual([(c["index"], c["kind"], c["sha"], c["parent_sha"]) for c in ch],
                         [(15, cp.REGRESSION, "c0015", "c0014")])
        self.assertAlmostEqual(ch[0]["rel"], 0.3, delta=0.08)

    def test_a_step_down_is_a_win(self):
        rng = random.Random(4)
        vals = [gauss(rng, 200, 0.04) for _ in range(10)] + [gauss(rng, 120, 0.04) for _ in range(10)]
        self.assertEqual([c["kind"] for c in cp.detect(series(vals))], [cp.WIN])

    def test_higher_is_better_flips_the_kind(self):
        vals = [30] * 8 + [60] * 8
        self.assertEqual([c["kind"] for c in cp.detect(series(vals), higher_is_worse=False)], [cp.WIN])

    def test_two_steps_are_two_changes(self):
        rng = random.Random(5)
        vals = ([gauss(rng, 10, 0.03) for _ in range(12)] + [gauss(rng, 14, 0.03) for _ in range(12)]
                + [gauss(rng, 9, 0.03) for _ in range(12)])
        self.assertEqual([(c["index"], c["kind"]) for c in cp.detect(series(vals))],
                         [(12, cp.REGRESSION), (24, cp.WIN)])

    def test_heavy_tailed_single_runs_hide_a_doubling_in_their_band(self):
        """One run per point of the CDP profiler's kind of noise: its band is wider than a doubling, so no change is
        reported; such a suite must record the median of several runs (median_of)."""
        rng = random.Random(7)
        vals = [heavy(rng, 22, 0.1) for _ in range(20)] + [heavy(rng, 44, 0.1) for _ in range(12)]
        self.assertEqual(cp.detect(series(vals)), [])

    def test_one_outlier_is_not_a_change(self):
        vals = [20.0, 21, 19, 20, 22, 20, 300, 21, 20, 19, 21, 20]
        self.assertEqual(cp.detect(series(vals)), [])

    def test_a_small_shift_of_a_quiet_row_is_below_min_rel(self):
        vals = [100.0] * 10 + [101.0] * 10
        self.assertEqual(cp.detect(series(vals)), [])

    def test_a_shift_inside_the_noise_band_is_not_a_change(self):
        rng = random.Random(6)
        vals = [gauss(rng, 100, 0.3) for _ in range(10)] + [gauss(rng, 110, 0.3) for _ in range(10)]
        self.assertEqual(cp.detect(series(vals)), [])

    def test_heavy_tailed_noise_measured_as_medians_finds_a_real_doubling(self):
        rng = random.Random(7)
        f = median_of(heavy)
        vals = [f(rng, 22, 0.1) for _ in range(20)] + [f(rng, 44, 0.1) for _ in range(12)]
        ch = cp.detect(series(vals))
        self.assertEqual([c["kind"] for c in ch], [cp.REGRESSION])
        self.assertLessEqual(abs(ch[0]["index"] - 20), 1)

    def test_null_series_false_alarm_rate(self):
        """500 flat series of 30 points, half gaussian at 6.6 % (the median row), half heavy-tailed: fewer than 1 in
        500 shows a change (the old rule, 10 % over the median of 5, flags most of them)."""
        rng = random.Random(8)
        alarms = old = 0
        for i in range(500):
            f = gauss if i % 2 else heavy
            vals = [f(rng, 100, 0.066) for _ in range(30)]
            alarms += bool(cp.detect(series(vals)))
            old += any(v > 1.1 * sorted(vals[j - 5:j])[2] + 1 for j in range(5, 30) for v in [vals[j]])
        self.assertLessEqual(alarms, 1)
        self.assertGreater(old, 250)


class Confirms(unittest.TestCase):
    def test_three_values_past_the_band_confirm(self):
        rng = random.Random(9)
        base = [gauss(rng, 40, 0.05) for _ in range(10)]
        self.assertTrue(cp.confirms(base + [52, 53, 51], 3))

    def test_values_the_baseline_reaches_do_not(self):
        base = [19, 20, 20.5, 22, 23, 20, 21]
        self.assertFalse(cp.confirms(base + [22.7, 23.0, 22.8], 3))

    def test_an_improvement_does_not_confirm_a_regression(self):
        self.assertFalse(cp.confirms([40] * 8 + [20, 20, 21], 3))

    def test_short_baseline_cannot_confirm(self):
        self.assertFalse(cp.confirms([10, 10, 30, 30, 30], 3))


class MainlineOnAVirtualClock(unittest.TestCase):
    """Merges land every 48 s of virtual time (cmux merges ~75 an hour); the cron measures the tip each hour (the
    commits in between are skipped); commit 1337 makes the row 35 % slower. The loop must confirm a regression from
    change-point detection on tip measurements only, then bisect the window between the last good tip and the first
    bad one by repeated runs, and name commit 1337. No false regression before it."""

    def run_loop(self, seed, noise, culprit=1337, factor=1.35, merges=1800):
        rng = random.Random(seed)
        t0 = datetime.datetime(2026, 12, 8, tzinfo=datetime.timezone.utc)
        commits = [f"{i:040x}" for i in range(merges)]
        landed = [t0 + datetime.timedelta(seconds=48 * i) for i in range(merges)]

        def measure(sha):
            i = int(sha, 16)
            return noise(rng, 30.0 * (factor if i >= culprit else 1.0), 0.066)

        # Each hour the cron measures the tip (the merges in between are not measured) and runs change-point
        # detection over every tip value so far; a regression whose change is the newest one is an alarm, its culprit
        # window the commits between the last tip before the change and the first after it.
        tips, alarms, clock, last = [], [], t0, None
        while clock < landed[-1]:
            clock += datetime.timedelta(hours=1)
            tip = max(i for i, at in enumerate(landed) if at <= clock)
            if tip == last:
                continue
            last = tip
            tips.append({"sha": commits[tip], "p95": measure(commits[tip]), "index": tip})
            regs = [c for c in cp.detect(tips, floor=1.0) if c["kind"] == cp.REGRESSION]
            if regs:
                c = regs[-1]
                by_sha = {x["sha"]: x["index"] for x in tips}
                good, bad = c["window"]
                if c["index"] + cp.WINDOW_SLACK + 1 >= len(tips):
                    continue  # the window's bad end is not measured yet: wait for the next tip
                alarms.append((by_sha[good], by_sha[bad], clock))
                break
        return commits, measure, alarms

    def check(self, seed, noise):
        commits, measure, alarms = self.run_loop(seed, noise)
        self.assertEqual(len(alarms), 1, alarms)
        good, bad, at = alarms[0]
        self.assertLess(good, 1337)
        self.assertGreaterEqual(bad, 1337)
        result = bisect.replay(commits[good:bad + 1], measure, floor=1.0, regression=0.10, runs=3, max_runs=7)
        self.assertEqual(result["verdict"], "culprit", result)
        self.assertEqual(result["culprit"], commits[1337])
        self.assertEqual(result["parent"], commits[1336])
        return at

    def test_gaussian_noise(self):
        for seed in range(5):
            self.check(seed, gauss)

    def test_heavy_tailed_noise_measured_as_medians_of_five(self):
        for seed in range(5):
            self.check(seed, median_of(heavy))

    def test_confirmed_within_three_tip_measurements(self):
        at = self.check(11, gauss)
        landed = datetime.datetime(2026, 12, 8, tzinfo=datetime.timezone.utc) + datetime.timedelta(seconds=48 * 1337)
        self.assertLessEqual(at - landed, datetime.timedelta(hours=4))

    def test_no_change_no_alarm(self):
        """200 flat mainlines (~24 tip measurements each, detection after every one): no alarm."""
        for seed in range(100):
            for noise in (gauss, median_of(heavy)):
                _, _, alarms = self.run_loop(1000 + seed, noise, factor=1.0)
                self.assertEqual(alarms, [], (seed, noise.__name__))

    def test_culprit_rate_over_many_mainlines(self):
        """60 mainlines with a 35 % step (gaussian 6.6 % noise, and the CDP kind of noise as medians of 5): at least
        58 alarm once and bisect to the exact culprit commit. Measured 445 of 450 over 150 seeds (2026-12-15): the
        misses are 2 steps not confirmed before the series ended, 2 windows placed early, 1 wrong commit."""
        ok = 0
        for seed in range(30):
            for noise in (gauss, median_of(heavy)):
                commits, measure, alarms = self.run_loop(seed, noise)
                if len(alarms) != 1 or not alarms[0][0] < 1337 <= alarms[0][1]:
                    continue
                good, bad, _ = alarms[0]
                r = bisect.replay(commits[good:bad + 1], measure, floor=1.0, regression=0.10, runs=3, max_runs=7)
                ok += r.get("culprit") == commits[1337]
        self.assertGreaterEqual(ok, 58)


if __name__ == "__main__":
    unittest.main()
