from paneresize import drag, fit
from pytest_shim import raises

M = [10, 10, 10]


def test_drag_right_cascades_nearest_first():
    assert drag([30, 10, 40], M, 0, 25) == [55, 10, 15]
    assert drag([30, 20, 40], M, 0, 5) == [35, 15, 40]
    assert drag([30, 20, 40], M, 0, 15) == [45, 10, 35]


def test_drag_left_mirrors():
    assert drag([30, 10, 40], M, 0, -25) == [10, 30, 40]
    assert drag([30, 20, 40], M, 1, -25) == [15, 10, 65]
    assert drag([30, 20, 40], M, 1, -5) == [30, 15, 45]


def test_drag_clamps_and_keeps_total():
    r = drag([30, 10, 40], M, 0, 100)
    assert r == [60, 10, 10] and sum(r) == 80
    r = drag([30, 10, 40], M, 1, -100)
    assert r == [10, 10, 60] and sum(r) == 80


def test_pane_under_minimum_gives_nothing():
    assert drag([30, 5, 40], M, 0, 20) == [50, 5, 20]
    assert drag([4, 10, 20], [5, 5, 5], 1, -10) == [4, 5, 25]


def test_divider_out_of_range():
    raises(IndexError, drag, [30, 10, 40], M, 2, 1)
    raises(IndexError, drag, [30, 10, 40], M, -1, 1)


def test_inputs_not_mutated():
    s, m = [30, 10, 40], [10, 10, 10]
    drag(s, m, 0, 25)
    fit(s, m, 50)
    assert s == [30, 10, 40] and m == [10, 10, 10]


def test_fit_grow_goes_to_last():
    assert fit([30, 10, 40], M, 100) == [30, 10, 60]


def test_fit_shrink_from_the_last_backwards():
    assert fit([30, 20, 40], M, 60) == [30, 20, 10]
    assert fit([30, 20, 40], M, 40) == [20, 10, 10]


def test_fit_shrink_skips_panes_under_minimum():
    assert fit([30, 5, 40], M, 50) == [30, 5, 15]
    assert fit([30, 5, 12], M, 30) == [15, 5, 10]


def test_fit_below_sum_of_minimums():
    assert fit([30, 20, 40], M, 25) == [10, 10, 5]
    assert fit([30, 20, 40], M, 8) == [8, 0, 0]
    assert fit([3, 30, 40], M, 21) == [10, 10, 1]


def test_drag_skips_locked_panes_when_giving():
    assert drag([30, 20, 40], M, 0, 25, locked={1}) == [55, 20, 15]


def test_drag_grows_nearest_unlocked():
    assert drag([30, 20, 40], M, 1, 10, locked={1}) == [40, 20, 30]
    assert drag([30, 20, 40, 10], M + [10], 1, -10, locked={2}) == [30, 10, 40, 20]
    assert drag([30, 20, 40], M, 0, 10, locked={0}) == [30, 20, 40]


def test_fit_grow_goes_to_last_unlocked():
    assert fit([30, 10, 40], M, 100, locked={2}) == [30, 30, 40]


def test_fit_shrink_skips_locked():
    assert fit([30, 20, 40], M, 70, locked={2}) == [20, 10, 40]


def test_fit_locked_give_last():
    assert fit([30, 20, 40], M, 30, locked={2}) == [0, 0, 30]
    assert fit([30, 20, 40], M, 50, locked={2}) == [10, 0, 40]
    assert fit([30, 20], [10, 10], 40, locked={0, 1}) == [30, 10]


def test_drag_growing_side_stops_at_max():
    assert drag([30, 20, 40], M, 0, 25, maxs=[40, None, None]) == [40, 10, 40]
    assert drag([30, 20, 40], M, 1, -10, maxs=[None, None, 15]) == [30, 20, 40]


def test_drag_growing_side_cascades():
    assert drag([20, 20, 20, 40], M + [10], 1, 30, maxs=[None, 25, None, None]) == [45, 25, 10, 20]
    assert drag([30, 20, 40], M, 1, 10, maxs=[None, 25, None]) == [35, 25, 30]
    assert drag([20, 20, 20, 40], M + [10], 0, -15, maxs=[None, 22, 30, None]) == [10, 22, 28, 40]


def test_drag_max_and_lock():
    assert drag([30, 20, 40], M, 1, 10, locked={1}, maxs=[35, None, None]) == [35, 20, 35]
    assert drag([30, 20, 40], M, 0, 10, locked={1}, maxs=[None, 5, 50]) == [40, 20, 30]


def test_fit_grow_respects_max_backwards():
    assert fit([30, 10, 40], M, 100, maxs=[None, 15, 45]) == [40, 15, 45]
    assert fit([30, 10, 40], M, 100, maxs=[30, 10, 40]) == [30, 10, 60]
    assert fit([30, 10, 40], M, 100, locked={2}, maxs=[None, 20, None]) == [40, 20, 40]


def test_fit_shrink_keeps_under_minimum_pane_when_enough():
    assert fit([3, 30, 40], M, 24) == [3, 11, 10]
