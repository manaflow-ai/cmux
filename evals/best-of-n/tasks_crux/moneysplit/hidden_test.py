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
