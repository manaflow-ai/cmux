from tokenpace import Bucket, Limiter
from pytest_shim import raises


def close(a, b):
    return abs(a - b) < 1e-9


def test_starts_full_and_refills_capped():
    b = Bucket(1, 2)
    assert b.allow(0) and b.allow(0) and not b.allow(0)
    assert b.allow(1.0) and not b.allow(1.0)
    assert b.allow(100) and b.allow(100) and not b.allow(100)


def test_clock_step_back_adds_nothing():
    b = Bucket(1, 2)
    assert b.allow(10) and b.allow(10) and not b.allow(10)
    assert not b.allow(5)
    assert not b.allow(10)
    assert b.allow(11) and not b.allow(11)


def test_clock_step_back_does_not_recount_span():
    b = Bucket(1, 4)
    for _ in range(4):
        assert b.allow(10)
    assert not b.allow(7)
    # back to 11: only 1 second has passed since the latest seen time (10)
    assert b.allow(11)
    assert not b.allow(11)


def test_denied_takes_nothing():
    b = Bucket(1, 3)
    assert b.allow(0, 2)
    assert not b.allow(0, 2)
    assert not b.allow(0, 2)
    assert b.allow(1, 2)  # 1 left + 1 refilled; the denials took nothing
    b2 = Bucket(2, 4)
    assert b2.allow(0, 4)
    assert not b2.allow(0.5, 3)
    assert b2.allow(0.5, 1)


def test_cost_above_burst_and_bad_args_raise():
    b = Bucket(1, 2)
    raises(ValueError, b.allow, 0, 3)
    raises(ValueError, b.retry_after, 0, 3)
    raises(ValueError, b.allow, 0, 0)
    raises(ValueError, Bucket, 0, 1)
    raises(ValueError, Bucket, 1, 0)
    raises(ValueError, Limiter, 1, -1)
    assert b.allow(0, 2)  # the raising calls took nothing


def test_retry_after():
    b = Bucket(2, 4)
    assert b.retry_after(0) == 0.0
    assert b.allow(0, 4)
    assert close(b.retry_after(0), 0.5)
    assert close(b.retry_after(0, 3), 1.5)
    assert close(b.retry_after(1, 3), 0.5)
    assert close(b.retry_after(0, 3), 1.5)  # retry_after changed nothing
    assert b.allow(1.5, 3)


def test_retry_after_matches_allow():
    b = Bucket(0.5, 3)
    assert b.allow(0, 3)
    s = b.retry_after(1, 2)
    assert close(s, 3.0)
    assert not b.allow(1 + s - 0.01, 2)
    assert b.allow(1 + s, 2)


def test_retry_after_from_before_latest_seen():
    b = Bucket(1, 2)
    assert b.allow(10, 2)
    # at 7 the clock is 3 s behind; refill only starts once it is past 10 again
    assert close(b.retry_after(7), 4.0)
    assert not b.allow(7 + 3.99)
    assert b.allow(7 + 4.0)


def test_limiter_keys_and_forget_idle():
    lim = Limiter(1, 2)
    assert lim.allow("a", 0) and lim.allow("a", 0) and not lim.allow("a", 0)
    assert lim.allow("b", 0)
    assert lim.forget_idle(0) == 0
    assert lim.forget_idle(1) == 1  # b refilled to full by 1; a has 1 token
    assert lim.forget_idle(2) == 1  # a full at 2
    assert lim.allow("a", 2) and lim.allow("a", 2) and not lim.allow("a", 2)


def test_failed_or_query_calls_leave_no_bucket():
    lim = Limiter(1, 2)
    raises(ValueError, lim.allow, "big", 0, 3)
    raises(ValueError, lim.allow, "zero", 0, 0)
    assert close(lim.retry_after("q", 0), 0.0)
    assert close(lim.retry_after("q", 0, 2), 0.0)
    raises(ValueError, lim.retry_after, "q", 0, 3)
    assert lim.forget_idle(0) == 0  # none of those calls made a bucket
    assert lim.allow("a", 0, 2)
    assert close(lim.retry_after("a", 0, 2), 2.0)
    raises(ValueError, lim.allow, "a", 0, 3)  # an existing key still raises, and keeps its bucket
    assert lim.forget_idle(1) == 0 and lim.forget_idle(2) == 1
