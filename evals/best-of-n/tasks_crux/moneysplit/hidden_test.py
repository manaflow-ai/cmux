from moneysplit import split, split_even
from pytest_shim import raises


def test_positive_basic():
    assert split(100, [1, 1, 1]) == [34, 33, 33]
    assert split(1000, [1, 2, 3, 4]) == [100, 200, 300, 400]


def test_negative_mirrors_positive():
    assert split(-100, [1, 1, 1]) == [-34, -33, -33]
    assert split(-101, [2, 1, 1]) == [-51, -25, -25]
    for amt in (7, 99, 1001):
        for w in ([3, 1, 2], [1, 5, 5, 1]):
            assert split(-amt, w) == [-s for s in split(amt, w)]


def test_largest_remainder_not_index():
    # exact: 10*1/7=1.43, 10*2/7=2.86, 10*4/7=5.71 -> floors 1,2,5 (8); left 2 -> remainders .86 and .71
    assert split(10, [1, 2, 4]) == [1, 3, 6]


def test_tie_goes_to_larger_weight_then_earlier():
    # 5 among [1,2,1,2]: floors 0,1,0,1; left 3; remainders .833,.667,.833,.667 -> parts 0, 2, then 1 (earlier)
    assert split(5, [1, 2, 1, 2]) == [1, 2, 1, 1]
    # equal remainders .5 for both; larger weight wins: 3 among [1, 1, 2, 2]? exact .5,.5,1,1 -> left 1 -> ties .5,.5
    assert split(3, [1, 1, 2, 2]) == [1, 0, 1, 1]
    # remainders tie between weights 3 and 1: 2 among [1, 3] *? exact 0.5, 1.5 -> left 1, tie -> weight 3
    assert split(2, [1, 3]) == [0, 2]


def test_zero_weight_gets_zero():
    assert split(1, [0, 0, 1]) == [0, 0, 1]
    assert split(5, [0, 1, 0, 1]) == [0, 3, 0, 2]
    for amt in (1, 2, 3, 97):
        assert split(amt, [0, 1, 1, 1, 0])[0] == 0
        assert split(amt, [0, 1, 1, 1, 0])[4] == 0


def test_unit_multiples():
    assert split(100, [1, 1, 1], unit=5) == [35, 35, 30]
    assert split(-100, [1, 1, 1], unit=5) == [-35, -35, -30]
    shares = split(995, [3, 7, 11], unit=5)
    assert sum(shares) == 995 and all(s % 5 == 0 for s in shares)


def test_errors():
    raises(ValueError, split, 101, [1, 1], 5)
    raises(ValueError, split, 10, [1, 1], 0)
    raises(ValueError, split, 10, [])
    raises(ValueError, split, 10, [0, 0])
    raises(ValueError, split, 10, [1, -1, 1])
    raises(ValueError, split_even, 10, 0)


def test_sums_exact_many():
    import random
    rng = random.Random(7)
    for _ in range(400):
        n = rng.randint(1, 6)
        w = [rng.choice([0, 1, 2, 3, 7, 10]) for _ in range(n)]
        if not any(w):
            w[0] = 1
        unit = rng.choice([1, 1, 5, 10])
        amt = rng.randint(-5000, 5000) // unit * unit
        s = split(amt, w, unit)
        assert sum(s) == amt and all(x % unit == 0 for x in s)
        assert all(x == 0 for x, ww in zip(s, w) if ww == 0)


def test_tie_larger_weight_even_when_later():
    # exact .5 and 2.5: equal remainders, the larger weight (later) takes the leftover cent
    assert split(3, [1, 5]) == [0, 3]
    assert split(-3, [1, 5]) == [0, -3]


def test_dict_weights_keep_keys_and_order():
    got = split(100, {"ann": 1, "bob": 1, "cy": 1})
    assert got == {"ann": 34, "bob": 33, "cy": 33} and list(got) == ["ann", "bob", "cy"]
    got = split(-5, {"z": 1, "a": 2, "m": 1, "b": 2})
    assert got == {"z": -1, "a": -2, "m": -1, "b": -1} and list(got) == ["z", "a", "m", "b"]
    assert split(3, {"x": 0, "y": 1, "w": 5}, ) == {"x": 0, "y": 0, "w": 3}
    assert split(100, {"a": 1, "b": 1, "c": 1}, unit=5) == {"a": 35, "b": 35, "c": 30}
    raises(ValueError, split, 10, {})
    raises(ValueError, split, 10, {"a": 0})


def test_float_weights_are_decimal():
    # 2 over 0.1 : 0.3 -> exact 0.5 and 1.5: a tie on paper, so the larger weight takes the leftover
    assert split(2, [0.1, 0.3]) == [0, 2]
    assert split(4, [0.1, 0.7]) == [0, 4]
    assert split(-6, [0.2, 0.6]) == [-1, -5]
    assert split(2, {"a": 0.1, "b": 0.3}) == {"a": 0, "b": 2}
    assert split(10, [0.5, 1, 1.5]) == [2, 3, 5]


def test_cap_resplits_exactly_before_rounding():
    # exact 70, 20, 10 -> 70 held at 40; 60 re-split 2:1 -> 40, 20: exactly at the cap, no more holding
    assert split(100, [7, 2, 1], cap=40) == [40, 40, 20]
    # held, then a second round: 100 over [10, 5, 3, 2] cap 30: 50 -> 30; 70 over 5:3:2 -> 35 -> 30; 40 over 3:2
    assert split(100, [10, 5, 3, 2], cap=30) == [30, 30, 24, 16]
    # rounding after holding: 10 over [5, 1, 1] cap 4: 7.14 -> 4; 6 over 1:1 -> 3, 3
    assert split(10, [5, 1, 1], cap=4) == [4, 3, 3]
    # leftover never lands on a held part: 11 over [9, 1, 1] cap 5 -> 5, then 6 over 1:1 -> 3, 3
    assert split(11, [9, 1, 1], cap=5) == [5, 3, 3]
    # 10 over [1, 1, 1] cap 4: exact 3.33 each, none held; usual leftover
    assert split(10, [1, 1, 1], cap=4) == [4, 3, 3]


def test_cap_with_sign_unit_zero_and_dict():
    assert split(-100, [7, 2, 1], cap=40) == [-40, -40, -20]
    assert split(100, [7, 2, 1], unit=5, cap=45) == [45, 35, 20]
    assert split(30, [0, 5, 1], cap=20) == [0, 20, 10]
    assert split(30, {"a": 5, "b": 0, "c": 1}, cap=20) == {"a": 20, "b": 0, "c": 10}
    assert split_even(10, 3, cap=4) == [4, 3, 3]
    raises(ValueError, split, 100, [1, 1], 1, 49)
    raises(ValueError, split, 100, [1, 0, 1], 1, 40)  # the 0-weight part cannot hold any of it
    raises(ValueError, split, 100, [1, 1], 5, 52)
    raises(ValueError, split, 0, [1, 1], 1, -1)
    assert split(0, [1, 1], cap=0) == [0, 0]
