from bindresolve import Resolver


def run(r, keys, scope="global"):
    out = []
    for k in keys.split():
        out += r.feed(k, scope)
    return out


def test_prefix_of_chord_waits():
    r = Resolver([("global", "ctrl+k", "clear"), ("global", "ctrl+k ctrl+s", "save")])
    assert r.feed("ctrl+k") == []
    assert r.feed("ctrl+s") == ["save"]


def test_waiting_key_then_mismatch_runs_pending_then_rest():
    r = Resolver([("global", "ctrl+k", "clear"), ("global", "ctrl+k ctrl+s", "save"), ("global", "x", "X")])
    assert run(r, "ctrl+k x") == ["clear", "X"]


def test_longest_pending_exact_match_then_reresolve():
    r = Resolver([("global", "a b c", "ABC"), ("global", "a", "A"), ("global", "b x", "BX")])
    assert run(r, "a b x") == ["A", "BX"]
    r = Resolver([("global", "a b c d", "ABCD"), ("global", "a b", "AB"), ("global", "c", "C")])
    assert run(r, "a b c q") == ["AB", "C"]


def test_rest_after_match_can_wait_again():
    r = Resolver([("global", "a b c", "ABC"), ("global", "a", "A"), ("global", "b", "B"), ("global", "b y", "BY")])
    assert run(r, "a b q") == ["A", "B"]
    r2 = Resolver([("global", "a b c", "ABC"), ("global", "a", "A"), ("global", "b", "B"), ("global", "b q z", "BQZ")])
    assert run(r2, "a b q") == ["A"]
    assert r2.feed("z") == ["BQZ"]


def test_flush_runs_pending_match():
    r = Resolver([("global", "ctrl+k", "clear"), ("global", "ctrl+k ctrl+s", "save")])
    assert r.feed("ctrl+k") == []
    assert r.flush() == ["clear"]
    assert r.flush() == []


def test_flush_without_match_drops():
    r = Resolver([("global", "g g", "top"), ("global", "j", "down")])
    assert r.feed("g") == []
    assert r.flush() == []
    assert r.feed("j") == ["down"]


def test_flush_runs_match_and_resolves_rest():
    r = Resolver([("global", "a b c", "ABC"), ("global", "a", "A"), ("global", "b", "B")])
    assert run(r, "a b") == []
    assert r.flush() == ["A", "B"]


def test_pane_scope_wins_over_global():
    r = Resolver([("global", "ctrl+k ctrl+s", "save"), ("pane", "ctrl+k ctrl+s", "pane-save")])
    assert run(r, "ctrl+k ctrl+s", "pane") == ["pane-save"]
    assert run(r, "ctrl+k ctrl+s", "global") == ["save"]


def test_later_binding_wins_in_same_scope():
    r = Resolver([("global", "ctrl+t", "one"), ("global", "ctrl+t", "two")])
    assert r.feed("ctrl+t") == ["two"]


def test_key_normalization():
    r = Resolver([("global", "Shift+Ctrl+A", "sa"), ("global", "ctrl+K CTRL+s", "save")])
    assert r.feed("ctrl+shift+a") == ["sa"]
    assert run(r, "Ctrl+k ctrl+S") == ["save"]


def test_unmatched_keys_dropped():
    r = Resolver([("global", "j", "down")])
    assert r.feed("z") == []
    assert r.feed("j") == ["down"]


def test_none_unbinds_global_in_pane():
    r = Resolver([("global", "ctrl+w", "close"), ("pane", "ctrl+w", None)])
    assert r.feed("ctrl+w", "pane") == []
    assert r.feed("ctrl+w", "global") == ["close"]


def test_none_binding_does_not_make_prefix_wait():
    r = Resolver([("global", "ctrl+k", "clear"), ("global", "ctrl+k ctrl+s", "save"), ("pane", "ctrl+k ctrl+s", None)])
    assert r.feed("ctrl+k", "pane") == ["clear"]
    assert run(r, "ctrl+k ctrl+s", "global") == ["save"]


def test_scope_change_flushes_pending_in_old_scope():
    r = Resolver([("pane", "ctrl+k", "pclear"), ("pane", "ctrl+k ctrl+s", "psave"), ("global", "ctrl+s", "gs")])
    assert r.feed("ctrl+k", "pane") == []
    assert r.feed("ctrl+s", "global") == ["pclear", "gs"]


def test_scope_change_drops_unmatched_pending():
    r = Resolver([("global", "g g", "top"), ("pane", "g", "pg"), ("pane", "g x", "pgx")])
    assert r.feed("g", "global") == []
    assert r.feed("g", "pane") == []
    assert r.feed("q", "pane") == ["pg"]
