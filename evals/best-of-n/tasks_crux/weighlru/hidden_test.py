import random

from weighlru import WeighLRU


def test_replace_drops_old_size():
    c = WeighLRU(100)
    c.put("a", 1, 40)
    c.put("a", 2, 50)
    assert c.used == 50 and len(c) == 1 and c.get("a") == 2
    c.put("b", 3, 50)
    assert c.keys() == ["a", "b"] and c.used == 100


def test_replace_makes_key_most_recent():
    c = WeighLRU(30)
    for k in "abc":
        c.put(k, k, 10)
    c.put("a", "A", 10)
    c.put("d", "d", 10)
    assert "b" not in c and c.keys() == ["c", "a", "d"]


def test_replacing_lru_key_does_not_evict_itself():
    ev = []
    c = WeighLRU(30, on_evict=lambda k, v: ev.append(k))
    for k in "abc":
        c.put(k, k, 10)
    assert c.put("a", "A", 20) is True
    assert ev == ["b"] and c.keys() == ["c", "a"] and c.peek("a") == "A" and c.used == 30


def test_pinned_entries_are_never_evicted():
    c = WeighLRU(30)
    for k in "abc":
        c.put(k, k, 10)
    c.pin("a")
    c.put("d", "d", 20)
    assert c.keys() == ["a", "d"]
    c.unpin("a")
    c.put("e", "e", 10)
    assert c.keys() == ["d", "e"]


def test_rejected_put_changes_nothing():
    ev = []
    c = WeighLRU(30, on_evict=lambda k, v: ev.append(k))
    c.put("a", "a", 10)
    c.put("b", "b", 10)
    c.put("p", "p", 10)
    c.pin("p")
    c.pin("a")
    assert c.put("b", "B", 25) is False  # only b itself is unpinned; even evicting nothing else, 20+25 > 30
    assert c.keys() == ["a", "b", "p"] and c.peek("b") == "b" and c.used == 30 and ev == []
    assert c.put("x", "x", 15) is False
    assert c.keys() == ["a", "b", "p"] and ev == []
    assert c.put("y", "y", 31) is False
    assert c.used == 30 and ev == []


def test_peek_contains_pin_do_not_refresh():
    c = WeighLRU(20)
    c.put("a", 1, 10)
    c.put("b", 2, 10)
    assert c.peek("a") == 1 and "a" in c
    c.pin("a")
    c.unpin("a")
    c.put("c", 3, 10)
    assert c.keys() == ["b", "c"]


def test_get_refreshes():
    c = WeighLRU(20)
    c.put("a", 1, 10)
    c.put("b", 2, 10)
    c.get("a")
    c.put("c", 3, 10)
    assert c.keys() == ["a", "c"]


def test_on_evict_oldest_first_after_store_and_not_for_delete_or_replace():
    seen = []
    c = None

    def hook(k, v):
        seen.append((k, v, "new" in c))

    c = WeighLRU(40, on_evict=hook)
    for k in "abcd":
        c.put(k, k.upper(), 10)
    c.put("b", "B2", 10)
    c.delete("c")
    assert seen == []
    c.put("new", "N", 35)
    assert seen == [("a", "A", True), ("d", "D", True), ("b", "B2", True)]


def test_random_ops_keep_invariants():
    rng = random.Random(3)
    for _ in range(100):
        c, sizes = WeighLRU(100), {}
        for _ in range(80):
            k = rng.randrange(12)
            r = rng.random()
            if r < 0.6:
                size = rng.randrange(1, 45)
                if c.put(k, k, size):
                    sizes[k] = size
            elif r < 0.75:
                c.get(k)
            elif r < 0.85 and k in c:
                c.pin(k)
            elif r < 0.95:
                c.unpin(k)
            else:
                c.delete(k)
            assert c.used <= 100
            assert c.used == sum(sizes[k] for k in c.keys())


def test_pins_nest():
    c = WeighLRU(20)
    c.put("a", 1, 10)
    c.put("b", 2, 10)
    c.pin("a")
    c.pin("a")
    c.unpin("a")
    c.put("c", 3, 10)
    assert c.keys() == ["a", "c"]
    c.unpin("a")
    c.unpin("a")  # extra unpin is a no-op
    c.put("d", 4, 10)
    assert c.keys() == ["c", "d"]


def test_replace_keeps_pins_delete_drops_them():
    c = WeighLRU(20)
    c.put("a", 1, 10)
    c.pin("a")
    c.put("a", 2, 10)
    c.put("b", 3, 10)
    c.put("c", 4, 10)
    assert "a" in c and c.keys() == ["a", "c"]
    c.delete("a")
    c.put("a", 5, 10)
    c.put("d", 6, 10)
    c.put("e", 7, 10)
    assert "a" not in c


def test_resize_evicts_unpinned_lru_and_calls_hook():
    ev = []
    c = WeighLRU(40, on_evict=lambda k, v: ev.append(k))
    for k in "abcd":
        c.put(k, k, 10)
    c.pin("a")
    c.resize(25)
    assert c.capacity == 25 and c.keys() == ["a", "d"] and c.used == 20 and ev == ["b", "c"]


def test_resize_below_pinned_changes_nothing():
    ev = []
    c = WeighLRU(40, on_evict=lambda k, v: ev.append(k))
    for k in "abcd":
        c.put(k, k, 10)
    c.pin("b")
    c.pin("c")
    try:
        c.resize(15)
    except ValueError:
        pass
    else:
        raise AssertionError("resize below the pinned total did not raise ValueError")
    assert c.capacity == 40 and c.keys() == list("abcd") and ev == []


def test_hot_entries_evicted_after_cold():
    ev = []
    c = WeighLRU(40, on_evict=lambda k, v: ev.append(k))
    for k in "abcd":
        c.put(k, k, 10)
    c.get("a")
    c.get("a")  # a hot
    c.get("b")  # b cold (one hit), now most recent
    c.put("e", "e", 20)
    assert ev == ["c", "d"] and c.keys() == ["a", "b", "e"]
    ev.clear()
    c.put("f", "f", 30)
    assert ev == ["b", "e"] and c.keys() == ["a", "f"]


def test_hot_order_and_stop_early():
    ev = []
    c = WeighLRU(30, on_evict=lambda k, v: ev.append(k))
    for k in "abc":
        c.put(k, k, 10)
    for k in "ba":
        c.get(k)
        c.get(k)
    c.put("d", "d", 20)
    assert ev == ["c", "b"] and c.keys() == ["a", "d"]


def test_peek_does_not_heat_and_replace_cools():
    ev = []
    c = WeighLRU(30, on_evict=lambda k, v: ev.append(k))
    for k in "abc":
        c.put(k, k, 10)
    c.peek("a"); c.peek("a"); c.peek("a")
    c.get("b"); c.get("b")
    c.put("b", "B", 10)  # replace: b cold again, most recent
    c.get("c"); c.get("c")  # c hot
    c.put("d", "d", 10)
    assert ev == ["a"]
    c.put("e", "e", 10)
    assert ev == ["a", "b"] and c.keys() == ["c", "d", "e"]


def test_rejected_put_keeps_hits_and_resize_uses_hot_order():
    ev = []
    c = WeighLRU(30, on_evict=lambda k, v: ev.append(k))
    for k in "abc":
        c.put(k, k, 10)
    c.get("a"); c.get("a")
    c.pin("c")
    assert c.put("a", "A", 25) is False
    assert c.peek("a") == "a"
    c.resize(20)
    assert ev == ["b"] and c.keys() == ["a", "c"]
    c.unpin("c")
    c.resize(10)
    assert ev == ["b", "c"]


def test_delete_forgets_hits():
    ev = []
    c = WeighLRU(20, on_evict=lambda k, v: ev.append(k))
    c.put("a", 1, 10)
    c.get("a"); c.get("a")
    c.delete("a")
    c.put("a", 2, 10)
    c.put("b", 3, 10)
    c.get("b"); c.get("b")
    c.put("c", 4, 10)
    assert ev == ["a"]
