from datetime import datetime as D

from cronnext import next_run, next_runs
from pytest_shim import raises


def test_day_rule_either_when_both_restricted():
    # 2026-12-01 is a Tuesday; Mondays in Dec 2026: 7, 14, ...
    got = next_runs("0 12 1 * 1", D(2026, 11, 30, 13, 0), 3)
    assert got == [D(2026, 12, 1, 12, 0), D(2026, 12, 7, 12, 0), D(2026, 12, 14, 12, 0)]


def test_day_rule_both_when_one_is_star():
    assert next_run("0 9 * * 1", D(2026, 12, 1)) == D(2026, 12, 7, 9, 0)
    assert next_run("0 9 15 * *", D(2026, 12, 1)) == D(2026, 12, 15, 9, 0)
    # a stepped star counts as restricted: */2 days of month OR Sunday
    assert next_runs("0 0 */10 * 0", D(2026, 11, 30, 1, 0), 3) == [
        D(2026, 12, 1), D(2026, 12, 6), D(2026, 12, 11)]


def test_strictly_after_and_seconds_dropped():
    assert next_run("30 10 * * *", D(2026, 1, 1, 10, 30)) == D(2026, 1, 2, 10, 30)
    assert next_run("30 10 * * *", D(2026, 1, 1, 10, 29, 59, 999)) == D(2026, 1, 1, 10, 30)
    assert next_run("* * * * *", D(2026, 1, 1, 10, 30, 45)) == D(2026, 1, 1, 10, 31)
    assert next_runs("0 0 * * *", D(2026, 1, 1), 2) == [D(2026, 1, 2), D(2026, 1, 3)]


def test_steps_start_at_range_start():
    assert next_runs("1-10/3 0 * * *", D(2026, 1, 1, 0, 0), 4) == [
        D(2026, 1, 1, 0, 1), D(2026, 1, 1, 0, 4), D(2026, 1, 1, 0, 7), D(2026, 1, 1, 0, 10)]
    assert next_runs("50/4 0 * * *", D(2026, 1, 1, 0, 0), 4) == [
        D(2026, 1, 1, 0, 50), D(2026, 1, 1, 0, 54), D(2026, 1, 1, 0, 58), D(2026, 1, 2, 0, 50)]
    assert next_runs("0 0 1 */5 *", D(2026, 1, 1, 0, 0), 2) == [D(2026, 6, 1), D(2026, 11, 1)]


def test_sunday_is_0_and_7():
    # 2026-12-06 is a Sunday
    assert next_run("0 8 * * 7", D(2026, 12, 1)) == D(2026, 12, 6, 8, 0)
    assert next_run("0 8 * * 0", D(2026, 12, 1)) == D(2026, 12, 6, 8, 0)
    assert next_run("0 8 * * 5-7", D(2026, 12, 1)) == D(2026, 12, 4, 8, 0)


def test_lists():
    assert next_runs("0,30 9,17 * * *", D(2026, 1, 1, 9, 10), 3) == [
        D(2026, 1, 1, 9, 30), D(2026, 1, 1, 17, 0), D(2026, 1, 1, 17, 30)]


def test_leap_day():
    assert next_run("0 0 29 2 *", D(2026, 3, 1)) == D(2028, 2, 29)


def test_invalid_raise():
    for expr in ("60 * * * *", "* 24 * * *", "* * 0 * *", "* * * 13 *", "* * * * 8",
                 "5-1 * * * *", "*/0 * * * *", "* * * *", "* * * * * *", "a * * * *"):
        raises(ValueError, next_run, expr, D(2026, 1, 1))


def test_never_matches_raises():
    raises(ValueError, next_run, "0 0 31 2 *", D(2026, 1, 1))
    raises(ValueError, next_run, "0 0 30 2 *", D(2026, 1, 1))


def test_month_and_day_names():
    # 2026-12-04 is a Friday
    assert next_runs("0 9 * * mon-fri", D(2026, 12, 4, 10, 0), 2) == [D(2026, 12, 7, 9, 0), D(2026, 12, 8, 9, 0)]
    assert next_run("0 9 * * SAT,Sun", D(2026, 12, 4, 10, 0)) == D(2026, 12, 5, 9, 0)
    assert next_run("0 0 1 jun-aug/2 *", D(2026, 6, 2)) == D(2026, 8, 1)
    assert next_run("0 0 1 Dec *", D(2026, 1, 1)) == D(2026, 12, 1)
    # names and the day rule together: the 13th, or any Friday
    assert next_runs("0 0 13 * fri", D(2026, 12, 4, 1, 0), 3) == [D(2026, 12, 11), D(2026, 12, 13), D(2026, 12, 18)]
    raises(ValueError, next_run, "0 0 * * mon-xyz", D(2026, 1, 1))
    raises(ValueError, next_run, "0 0 * jan/feb *", D(2026, 1, 1))
    raises(ValueError, next_run, "0 0 * * fri-mon", D(2026, 1, 1))
