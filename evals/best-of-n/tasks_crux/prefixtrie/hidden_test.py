import random
import time

from prefixtrie import PrefixTrie


def build(keys):
    t = PrefixTrie()
    for k in keys:
        t.insert(k, 1)
    return t


def same_as_fresh(t, keys):
    fresh = build(keys)
    assert len(t) == len(keys)
    assert t.node_count() == fresh.node_count(), (t.node_count(), fresh.node_count())
    for k in keys:
        assert k in t


def test_delete_prefix_updates_ancestor_counts():
    t = build(["git", "gitk", "github", "go", "grep"])
    assert t.delete_prefix("git") == 3
    assert t.count_prefix("g") == 2 and len(t) == 2
    assert t.get("git") is None and t.complete("g") == ["go", "grep"]
    same_as_fresh(t, ["go", "grep"])


def test_delete_prefix_on_a_key_inside_the_path():
    t = build(["a", "ab", "abc", "abd", "b"])
    assert t.delete_prefix("ab") == 3
    assert "a" in t and t.count_prefix("a") == 1
    same_as_fresh(t, ["a", "b"])


def test_delete_prefix_prunes_dead_ancestors():
    t = build(["xyz123", "q"])
    assert t.delete_prefix("xyz") == 1
    same_as_fresh(t, ["q"])


def test_delete_prefix_empty_removes_all():
    t = build(["", "a", "bc"])
    assert t.delete_prefix("") == 3
    assert len(t) == 0 and t.count_prefix("") == 0
    same_as_fresh(t, [])
    t.insert("z", 2)
    assert t.complete("") == ["z"]


def test_delete_prefix_missing_returns_zero():
    t = build(["abc"])
    assert t.delete_prefix("abd") == 0 and t.delete_prefix("abcd") == 0
    same_as_fresh(t, ["abc"])


def test_delete_prunes_nodes():
    t = build(["car", "cart", "carton", "dog"])
    assert t.delete("carton") is True
    same_as_fresh(t, ["car", "cart", "dog"])
    assert t.delete("car") is True
    same_as_fresh(t, ["cart", "dog"])
    assert t.delete("ca") is False and t.delete("car") is False
    assert t.count_prefix("ca") == 1


def test_empty_key():
    t = PrefixTrie()
    t.insert("", 5)
    t.insert("a", 1)
    assert "" in t and len(t) == 2 and t.count_prefix("") == 2
    assert t.delete("") is True
    assert "" not in t and len(t) == 1
    same_as_fresh(t, ["a"])


def test_reinsert_replaces_weight():
    t = PrefixTrie()
    t.insert("ls", 3)
    t.insert("ls", 1)
    assert t.get("ls") == 1 and len(t) == 1 and t.count_prefix("l") == 1


def test_complete_order_and_limit():
    t = PrefixTrie()
    for k, w in [("cd", 2), ("cat", 5), ("cp", 2), ("chmod", 2), ("cargo", 9), ("dd", 9)]:
        t.insert(k, w)
    assert t.complete("c", 4) == ["cargo", "cat", "cd", "chmod"]
    assert t.complete("c", 10) == ["cargo", "cat", "cd", "chmod", "cp"]
    assert t.complete("x") == []


def test_random_against_model():
    rng = random.Random(5)
    for _ in range(150):
        t, model = PrefixTrie(), {}
        for _ in range(60):
            k = "".join(rng.choice("ab") for _ in range(rng.randrange(0, 4)))
            r = rng.random()
            if r < 0.55:
                w = rng.randrange(5)
                t.insert(k, w)
                model[k] = w
            elif r < 0.8:
                assert t.delete(k) == (k in model)
                model.pop(k, None)
            else:
                gone = [m for m in model if m.startswith(k)]
                assert t.delete_prefix(k) == len(gone)
                for m in gone:
                    del model[m]
            p = k[: rng.randrange(0, len(k) + 1)]
            assert t.count_prefix(p) == sum(m.startswith(p) for m in model)
        same_as_fresh(t, list(model))
        want = sorted(model, key=lambda m: (-model[m], m))[:5]
        assert t.complete("", 5) == want


def test_count_prefix_is_fast():
    t = PrefixTrie()
    for i in range(30000):
        t.insert("k" + str(i))
    start = time.perf_counter()
    for _ in range(20000):
        assert t.count_prefix("k") == 30000
    assert time.perf_counter() - start < 0.5


def test_move_prefix_basic():
    t = PrefixTrie()
    for k, w in [("git", 1), ("gitk", 2), ("go", 3)]:
        t.insert(k, w)
    assert t.move_prefix("git", "jj") == 2
    assert t.get("jj") == 1 and t.get("jjk") == 2 and "git" not in t
    assert t.count_prefix("g") == 1 and t.count_prefix("j") == 2
    same_as_fresh(t, ["jj", "jjk", "go"])


def test_move_prefix_collision_replaces_and_counts_once():
    t = PrefixTrie()
    for k, w in [("ab", 1), ("abc", 2), ("x", 7), ("xc", 9)]:
        t.insert(k, w)
    assert t.move_prefix("ab", "x") == 2
    assert t.get("x") == 1 and t.get("xc") == 2 and len(t) == 2
    same_as_fresh(t, ["x", "xc"])


def test_move_prefix_overlapping():
    t = PrefixTrie()
    for k, w in [("a", 1), ("ab", 2), ("b", 3)]:
        t.insert(k, w)
    assert t.move_prefix("a", "aa") == 2
    assert t.get("aa") == 1 and t.get("aab") == 2 and "a" not in t and "ab" not in t
    same_as_fresh(t, ["aa", "aab", "b"])
    assert t.move_prefix("aa", "a") == 2
    same_as_fresh(t, ["a", "ab", "b"])
    assert t.move_prefix("", "z") == 3
    same_as_fresh(t, ["za", "zab", "zb"])


def test_move_prefix_random_against_model():
    rng = random.Random(9)
    for _ in range(200):
        t, model = PrefixTrie(), {}
        for _ in range(12):
            k = "".join(rng.choice("ab") for _ in range(rng.randrange(0, 4)))
            w = rng.randrange(5)
            t.insert(k, w)
            model[k] = w
        src = "".join(rng.choice("ab") for _ in range(rng.randrange(0, 3)))
        dst = "".join(rng.choice("abc") for _ in range(rng.randrange(0, 3)))
        moving = {m: w for m, w in model.items() if m.startswith(src)}
        for m in moving:
            del model[m]
        for m, w in moving.items():
            model[dst + m[len(src):]] = w
        assert t.move_prefix(src, dst) == len(moving)
        for m, w in model.items():
            assert t.get(m) == w
        same_as_fresh(t, list(model))
        assert t.complete("", 4) == sorted(model, key=lambda m: (-model[m], m))[:4]


def test_best_tracks_deletes_and_reweights():
    t = PrefixTrie()
    for k, w in [("git", 9), ("gitk", 4), ("go", 4), ("grep", 7)]:
        t.insert(k, w)
    assert t.best("g") == "git" and t.best("gi") == "git"
    t.insert("git", 1)  # lowered: grep is top now
    assert t.best("g") == "grep" and t.best("gi") == "gitk"
    assert t.delete("grep") and t.best("g") == "gitk"  # gitk and go tie at 4: alphabetical
    assert t.delete_prefix("gi") == 2 and t.best("g") == "go" and t.best("gi") is None
    assert t.best("") == "go" and t.best("x") is None


def test_best_after_move_and_clear():
    t = PrefixTrie()
    for k, w in [("ab", 5), ("abc", 8), ("b", 6)]:
        t.insert(k, w)
    assert t.move_prefix("ab", "z") == 2
    assert t.best("a") is None and t.best("") == "zc" and t.best("z") == "zc"
    assert t.delete_prefix("") == 3 and t.best("") is None
    t.insert("q", 0)
    assert t.best("") == "q"


def test_best_random_against_model():
    rng = random.Random(31)
    for _ in range(250):
        t, model = PrefixTrie(), {}
        for _ in range(40):
            k = "".join(rng.choice("abc") for _ in range(rng.randrange(0, 4)))
            r = rng.random()
            if r < 0.5:
                w = rng.randrange(6)
                t.insert(k, w)
                model[k] = w
            elif r < 0.7:
                t.delete(k)
                model.pop(k, None)
            elif r < 0.85:
                for m in [m for m in model if m.startswith(k)]:
                    del model[m]
                t.delete_prefix(k)
            else:
                dst = "".join(rng.choice("abc") for _ in range(rng.randrange(0, 3)))
                moving = {m: w for m, w in model.items() if m.startswith(k)}
                for m in moving:
                    del model[m]
                for m, w in moving.items():
                    model[dst + m[len(k):]] = w
                t.move_prefix(k, dst)
            for p in ("", "a", "b", "ab", "ca", k[:1], k):
                got = [m for m in model if m.startswith(p)]
                want = min(got, key=lambda m: (-model[m], m)) if got else None
                assert t.best(p) == want, (p, t.best(p), want)


def test_best_is_fast():
    t = PrefixTrie()
    for i in range(40000):
        t.insert("k" + str(i), i % 97)
    start = time.perf_counter()
    for _ in range(3000):
        assert t.best("k") == "k10087"
    assert time.perf_counter() - start < 0.2
