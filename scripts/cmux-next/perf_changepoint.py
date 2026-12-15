#!/usr/bin/env python3
"""Change-point detection over a perf row's series, judged against the row's own noise band.

The perf cron used to judge a row with one rule for every row: 10 % over the median of its last good values, plus a
floor. On the 2026-12-15 state (run 49454303040, 2,026 rows with at least 5 values over 14 days) the median row's
robust sigma is 6.6 % of its value, p75 15 %, p90 31 %, p95 52 %; for 71 % of rows 10 % is inside 3 sigma. That is
why issue #24569 held 155 "regressed" rows across 34 culprit ranges and no named PR. Chromium's perf dashboard and
MongoDB's change-point service do this instead: measure each series' noise, then look for a shift in the series, not a
difference between two runs.

Pure functions, standard library only, no clock: every time is passed in. perf-cron.py calls them; the tests run them
on synthetic series (scripts/cmux-next/tests/test_perf_changepoint.py).

- noise_sigma(values): a row's noise, robust to the shifts the series holds: 1.4826 x the median absolute successive
  difference / sqrt(2) (a step adds one large difference, which a median ignores), never below the within-point MAD.
- noise_floor(values, floor, k): the change a value must clear to be a candidate: max(floor, k x sigma).
- detect(points): binary segmentation. Each split's score is the shift between the medians of the two sides over its
  standard error (sigma x 1.2533 x sqrt(1/nL + 1/nR), a median's efficiency); a split is a change point when the score
  clears Z, both sides hold MIN_SEG points, the shift clears the noise floor and MIN_REL of the before value, and the
  points after it sit past the midpoint more often than the points before it make likely (exceedance_p <= ALPHA: an
  outlier, or a run of the outliers a heavy-tailed row always has, cannot carry it). Each change is a regression or
  a win.
- confirms(values, ...): whether the last points of a series are a shift up from what came before, the gate a
  candidate passes before the cron opens a regression.
"""
import math
import statistics

# The score a split must clear: the shift of the medians over their standard error.
Z = 4.0
# The exceedance test: under no change, each point after a split lands past the midpoint between the two medians with
# the probability the points before it did (Jeffreys-smoothed share, so a quiet baseline is not certainty). A split is
# a change only when that many points past it would happen by chance with probability at most ALPHA (a binomial tail).
# This is what lets a heavy-tailed row (the CDP profiler's layout_ms read 22 and 302 ms on the same code) confirm only
# after more measurements than a quiet one: three outliers in a row are what its own history makes likely. Measured on
# the synthetic null series (test_perf_changepoint.test_null_series_false_alarm_rate).
ALPHA = 1e-4
# A change needs this many points on each side: the cron's CONFIRM_SAMPLES (three tip measurements confirm a shift).
MIN_SEG = 3
# k in noise_floor: a value inside k sigma of the reference is noise.
K_SIGMA = 3.0
# A change smaller than this share of the before value is not reported, however quiet the row (a 0.4 % shift of a
# very stable row is real and worthless).
MIN_REL = 0.05
# The share of the points after a change that must sit past the midpoint between the two medians.
PERSIST = 0.67
# A median's standard error over a mean's, for normal noise (sqrt(pi/2)).
MEDIAN_SE = 1.2533
# The fewest points a side needs before its own MAD stands for its noise (split_sigma).
POOL_MIN = 5
# How many points wider than the split a change's bisect window is: this many before it, one more after it.
WINDOW_SLACK = 1
MAD_SCALE = 1.4826
REGRESSION, WIN = "regression", "win"


def finite(x):
    if isinstance(x, bool) or not isinstance(x, (int, float)):
        return None
    return float(x) if math.isfinite(x) else None


def clean(values):
    return [v for v in (finite(x) for x in values or []) if v is not None]


def mad_sigma(values):
    xs = clean(values)
    if len(xs) < 2:
        return 0.0
    m = statistics.median(xs)
    return MAD_SCALE * statistics.median([abs(x - m) for x in xs])


def noise_sigma(values):
    """A series' noise (pure): the robust successive-difference sigma, at least the plain MAD sigma of the series with
    its shifts removed. 0.0 below 3 values (no band yet: the caller keeps its floor)."""
    xs = clean(values)
    if len(xs) < 3:
        return 0.0
    diffs = [abs(b - a) for a, b in zip(xs, xs[1:])]
    sd = MAD_SCALE * statistics.median(diffs) / math.sqrt(2)
    if sd == 0.0:
        # A count row (0, 0, 1, 0, ...) has median difference 0: its mean difference is its noise.
        sd = statistics.fmean(diffs) / math.sqrt(2)
    return sd


def noise_floor(values, floor=0.0, k=K_SIGMA):
    """The least change past the reference that is not noise (pure): max(floor, k x noise_sigma)."""
    return max(float(floor or 0.0), k * noise_sigma(values))


def _point_value(p):
    if isinstance(p, dict):
        return finite(p.get("value", p.get("p95")))
    return finite(p)


def split_sigma(left, right, sigma):
    """The noise a split is judged with (pure): the pooled MAD sigma of its two sides, robust to the shift (each side is
    measured about its own median) and to outliers (a median absolute deviation ignores up to half of them), so a
    heavy-tailed row's rare 10x runs do not hide a real doubling. Not above sigma (the series' successive-difference
    noise); sigma when both sides are flat (a count row of zeros) or either side holds fewer than POOL_MIN points (the
    MAD of three points is often 0: a split of a short series would score near infinity)."""
    if min(len(left), len(right)) < POOL_MIN:
        return sigma
    pooled = math.sqrt((len(left) * mad_sigma(left) ** 2 + len(right) * mad_sigma(right) ** 2) / (len(left) + len(right)))
    return min(pooled, sigma) if pooled > 0 else sigma


def _split_score(xs, i, sigma):
    """(score, before, after, sigma) of the split of xs at i (pure)."""
    left, right = xs[:i], xs[i:]
    ml, mr = statistics.median(left), statistics.median(right)
    sig = split_sigma(left, right, sigma)
    se = sig * MEDIAN_SE * math.sqrt(1 / len(left) + 1 / len(right))
    return (abs(mr - ml) / se if se > 0 else (math.inf if mr != ml else 0.0)), ml, mr, sig


def _past(xs, mid, up):
    return sum(1 for x in xs if (x > mid if up else x < mid))


def binom_tail(n, k, q):
    """P(X >= k) for X ~ Binomial(n, q) (pure)."""
    return sum(math.comb(n, i) * q ** i * (1 - q) ** (n - i) for i in range(k, n + 1))


def exceedance_p(left, right, ml, mr):
    """How likely the shorter side of a split lands past the midpoint as often as it does, if nothing changed (pure):
    each of its points does so with the probability the longer side's points did (Jeffreys-smoothed share)."""
    mid, up = (ml + mr) / 2, mr > ml
    if len(left) >= len(right):
        base, short, short_up = left, right, up
    else:
        base, short, short_up = right, left, not up
    q = (_past(base, mid, short_up) + 0.5) / (len(base) + 1)
    return binom_tail(len(short), _past(short, mid, short_up), q)


def _persists(left, right, ml, mr, alpha=None):
    """Both sides sit on their own side of the midpoint (PERSIST of each), and the split passes exceedance_p."""
    mid, up = (ml + mr) / 2, mr > ml
    if _past(right, mid, up) < PERSIST * len(right) or _past(left, mid, not up) < PERSIST * len(left):
        return False
    return exceedance_p(left, right, ml, mr) <= (ALPHA if alpha is None else alpha)


def _best_split(xs, sigma, min_seg, floor, k, min_rel, z):
    """The split of xs that passes every gate (pure), or None: (score, i, before, after). Gates: score >= z (against the
    split's own sigma), the shift past the row's noise band (max(floor, k x sigma)) and min_rel, both sides persistent (_persists). Among
    those, the one that leaves fewest points on the wrong side of the midpoint wins, then the higher score: medians make
    neighbouring splits score alike, and a shorter side's higher score is no evidence of where the change is."""
    best = None
    for i in range(min_seg, len(xs) - min_seg + 1):
        score, ml, mr, sig = _split_score(xs, i, sigma)
        delta = mr - ml
        if (score < z or abs(delta) <= max(floor, k * sigma) or abs(delta) < min_rel * abs(ml)
                or not _persists(xs[:i], xs[i:], ml, mr)):
            continue
        mid, up = (ml + mr) / 2, mr > ml
        wrong = (len(xs) - i - _past(xs[i:], mid, up)) + (i - _past(xs[:i], mid, not up))
        if best is None or (-wrong, score) > best[0]:
            best = ((-wrong, score), i, ml, mr)
    return None if best is None else (best[0][1], best[1], best[2], best[3])


def detect(points, floor=0.0, z=Z, min_seg=MIN_SEG, min_rel=MIN_REL, k=K_SIGMA, higher_is_worse=True, sigma=None):
    """The change points of a series (pure), oldest first. points: values or dicts with value (or p95) and sha, in
    commit order; a nonfinite value is dropped. sigma: the row's noise when the caller knows it (else noise_sigma of the
    series). Each change: {index, sha, parent_sha, before, after, delta, rel, score, sigma, kind}; index is the first
    point after the change, sha its commit and parent_sha the last commit before it; the culprit is most likely in
    (parent_sha, sha], and `window` [good, bad] is that range widened by WINDOW_SLACK points each way, what a bisect
    walks."""
    pts = [(p, _point_value(p)) for p in points or []]
    pts = [(p, v) for p, v in pts if v is not None]
    xs = [v for _, v in pts]
    if len(xs) < 2 * min_seg:
        return []
    sig = noise_sigma(xs) if sigma is None else float(sigma)
    floor = float(floor or 0.0)
    found = []

    def walk(lo, hi):
        seg = xs[lo:hi]
        if len(seg) < 2 * min_seg:
            return
        best = _best_split(seg, sig, min_seg, floor, k, min_rel, z)
        if best is None:
            return
        score, i, ml, mr = best
        found.append((lo + i, ml, mr, score))
        walk(lo, lo + i)
        walk(lo + i, hi)

    walk(0, len(xs))
    # Binary segmentation places a change against everything on each side of it, other changes included: place each
    # again between its neighbours (twice: a moved change moves its neighbours' bounds), and drop one that no longer
    # passes there.
    found.sort()
    for _ in range(2):
        cuts = [c[0] for c in found]
        refined = []
        for j, c in enumerate(found):
            lo = cuts[j - 1] if j else 0
            hi = cuts[j + 1] if j + 1 < len(cuts) else len(xs)
            best = _best_split(xs[lo:hi], sig, min_seg, floor, k, min_rel, z)
            if best is not None:
                score, i, ml, mr = best
                refined.append((lo + i, ml, mr, score))
        found = sorted(set(refined))
    out = []
    for idx, ml, mr, score in found:
        delta = mr - ml
        worse = delta > 0 if higher_is_worse else delta < 0
        p, prev = pts[idx][0], pts[idx - 1][0]
        # The bisect window: wider than the split, one point before it and two after, because a split between noisy
        # points is uncertain by a point or two, most often early (high values just before the change take the split
        # early, and then the window's bad end is a good commit: the bisect would read "within noise"). Each point
        # more costs one bisect step.
        lo_p, hi_p = pts[max(0, idx - 1 - WINDOW_SLACK)][0], pts[min(len(pts) - 1, idx + WINDOW_SLACK + 1)][0]
        out.append({"index": idx, "sha": p.get("sha") if isinstance(p, dict) else None,
                    "parent_sha": prev.get("sha") if isinstance(prev, dict) else None,
                    "window": [lo_p.get("sha") if isinstance(lo_p, dict) else None,
                               hi_p.get("sha") if isinstance(hi_p, dict) else None],
                    "at": p.get("at") if isinstance(p, dict) else None,
                    "before": ml, "after": mr, "delta": delta, "rel": (delta / abs(ml)) if ml else None,
                    "score": score, "sigma": sig, "kind": REGRESSION if worse else WIN})
    return out


def confirms(values, tail, floor=0.0, z=Z, min_rel=MIN_REL, k=K_SIGMA, higher_is_worse=True, sigma=None):
    """Whether the last `tail` values of a series are a shift worse than the values before them (pure): the split at
    len - tail scores at least z, clears the noise floor and min_rel, and persists. The noise is the sigma of the values
    before the tail (the baseline the candidate is judged against) unless the caller passes it."""
    xs = clean(values)
    if tail < 1 or len(xs) - tail < MIN_SEG:
        return False
    base = xs[:-tail]
    sig = noise_sigma(base) if sigma is None else float(sigma)
    score, ml, mr, ssig = _split_score(xs, len(xs) - tail, sig)
    delta = mr - ml
    worse = delta > 0 if higher_is_worse else delta < 0
    return (worse and score >= z and abs(delta) > max(float(floor or 0.0), k * sig)
            and abs(delta) >= min_rel * abs(ml) and _persists(base, xs[-tail:], ml, mr))


def trend(points, floor=0.0, higher_is_worse=True, **kw):
    """One row's trend record (pure), for the trend page: the points, the noise band and every change point, wins
    included. {n, sigma, floor, latest, first, changes, points}."""
    pts = [p for p in points or [] if _point_value(p) is not None]
    xs = [_point_value(p) for p in pts]
    sig = noise_sigma(xs)
    return {"n": len(xs), "sigma": sig, "floor": noise_floor(xs, floor), "first": xs[0] if xs else None,
            "latest": xs[-1] if xs else None,
            "changes": detect(pts, floor=floor, higher_is_worse=higher_is_worse, sigma=sig, **kw),
            "points": [{k: p[k] for k in ("sha", "at", "p95", "value") if isinstance(p, dict) and k in p}
                       if isinstance(p, dict) else {"value": p} for p in pts]}
