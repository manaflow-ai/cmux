import random
import time

from pqindex import PQIndex


def drain(q):
    out = []
    while len(q):
        out.append(q.pop())
    return out


def test_update_to_larger_priority_sinks():
    q = PQIndex()
    q.push("build", 1)
    q.push("lint", 10)
    q.push("test", 20)
    q.update("build", 50)
    assert drain(q) == [("lint", 10), ("test", 20), ("build", 50)]


def test_equal_priorities_pop_in_push_order():
    q = PQIndex()
    for k in "edcba":
        q.push(k, 5)
    assert [k for k, _ in drain(q)] == list("edcba")


def test_update_to_new_priority_takes_fresh_stamp():
    q = PQIndex()
    q.push("a", 1)
    q.push("b", 5)
    q.push("c", 9)
    q.update("a", 5)  # now ties with b, but stamped after it
    q.update("c", 5)  # ties too, stamped last
    assert [k for k, _ in drain(q)] == ["b", "a", "c"]


def test_update_to_same_priority_keeps_place():
    q = PQIndex()
    q.push("a", 3)
    q.push("b", 3)
    q.push("c", 3)
    q.update("a", 3)
    assert [k for k, _ in drain(q)] == ["a", "b", "c"]


def test_decrease_key_rises():
    q = PQIndex()
    for i in range(20):
        q.push(i, 100 + i)
    q.update(19, 0)
    assert q.peek() == (19, 0)


def test_remove_from_middle_restores_heap_order():
    # Removing a deep entry moves the last leaf into its slot; that leaf can be smaller than the new parent.
    q = PQIndex()
    for k, p in [("r", 1), ("a", 50), ("b", 2), ("c", 60), ("d", 70), ("e", 3), ("f", 4)]:
        q.push(k, p)
    assert q.remove("c") == 60
    assert drain(q) == [("r", 1), ("b", 2), ("e", 3), ("f", 4), ("a", 50), ("d", 70)]


def test_random_ops_match_model():
    rng = random.Random(7)
    for _ in range(200):
        q, model, stamp = PQIndex(), {}, 0
        for _ in range(60):
            op = rng.random()
            keys = list(model)
            if op < 0.4 or not keys:
                k = rng.randrange(1000)
                if k in model:
                    continue
                p = rng.randrange(8)
                q.push(k, p)
                model[k] = (p, stamp)
                stamp += 1
            elif op < 0.65:
                k = rng.choice(keys)
                p = rng.randrange(8)
                q.update(k, p)
                if model[k][0] != p:
                    model[k] = (p, stamp)
                    stamp += 1
            elif op < 0.85:
                k = rng.choice(keys)
                assert q.remove(k) == model.pop(k)[0]
            else:
                want = min(model, key=lambda key: model[key])
                assert q.pop() == (want, model.pop(want)[0])
        want = sorted(model, key=lambda key: model[key])
        assert [k for k, _ in drain(q)] == want


def test_errors():
    q = PQIndex()
    for fn in (q.pop, q.peek):
        try:
            fn()
        except IndexError:
            pass
        else:
            raise AssertionError(f"{fn.__name__} on empty queue did not raise IndexError")
    q.push("a", 1)
    try:
        q.push("a", 2)
    except ValueError:
        pass
    else:
        raise AssertionError("duplicate push did not raise ValueError")
    assert q.priority("a") == 1 and len(q) == 1
    for fn in (lambda: q.update("zz", 1), lambda: q.remove("zz"), lambda: q.priority("zz")):
        try:
            fn()
        except KeyError:
            pass
        else:
            raise AssertionError("missing key did not raise KeyError")


def test_operations_are_logarithmic():
    rng = random.Random(1)
    q = PQIndex()
    for i in range(20000):
        q.push(i, rng.randrange(1000))
    nxt = 20000
    start = time.perf_counter()
    for _ in range(50000):
        k = rng.randrange(nxt)
        if k in q:
            q.update(k, rng.randrange(1000))
            q.remove(k)
        q.push(nxt, rng.randrange(1000))
        nxt += 1
        q.pop()
    assert time.perf_counter() - start < 2.0


def test_pushpop_matches_push_then_pop():
    rng = random.Random(11)
    for _ in range(300):
        a, b = PQIndex(), PQIndex()
        for i in range(rng.randrange(0, 6)):
            p = rng.randrange(4)
            a.push(i, p)
            b.push(i, p)
        k, p = 100, rng.randrange(4)
        b.push(k, p)
        assert a.pushpop(k, p) == b.pop()
        assert drain(a) == drain(b)


def test_pushpop_tie_pops_queued_item():
    q = PQIndex()
    q.push("old", 2)
    assert q.pushpop("new", 2) == ("old", 2)
    assert drain(q) == [("new", 2)]


def test_pushpop_duplicate_raises():
    q = PQIndex()
    q.push("a", 5)
    try:
        q.pushpop("a", 1)
    except ValueError:
        pass
    else:
        raise AssertionError("pushpop of a queued key did not raise ValueError")
    assert drain(q) == [("a", 5)]


def test_merge_order_and_stamps():
    a, b = PQIndex(), PQIndex()
    a.push("a1", 1)
    b.push("b1", 1)
    b.push("b0", 0)
    b.push("b2", 1)
    b.update("b1", 1)
    a.push("a2", 1)
    a.merge(b)
    assert len(b) == 0 and "b1" not in b
    assert [k for k, _ in drain(a)] == ["b0", "a1", "a2", "b1", "b2"]
    b.push("b1", 3)  # b is usable and empty after the merge
    assert drain(b) == [("b1", 3)]


def test_merge_clash_changes_nothing():
    a, b = PQIndex(), PQIndex()
    a.push("x", 1)
    b.push("y", 2)
    b.push("x", 3)
    try:
        a.merge(b)
    except ValueError:
        pass
    else:
        raise AssertionError("merge with a clashing key did not raise ValueError")
    assert drain(a) == [("x", 1)]
    assert drain(b) == [("y", 2), ("x", 3)]
