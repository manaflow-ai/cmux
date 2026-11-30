from globre import match


def yes(p, *paths):
    for s in paths:
        assert match(p, s), (p, s)


def no(p, *paths):
    for s in paths:
        assert not match(p, s), (p, s)


def test_reported_globstar_matches_zero_segments():
    yes("src/**/*.rs", "src/main.rs", "src/a/b/main.rs")
    no("src/**/*.rs", "srcx/main.rs", "src/main.py")


def test_star_and_question_stop_at_slash():
    yes("*.py", "a.py", "b.py")
    no("d/*.py", "d/e/a.py")
    yes("a?c", "abc")
    no("a?c", "a/c", "ac")


def test_globstar_forms():
    yes("**/c", "c", "x/c", "x/y/c")
    yes("a/**", "a/x", "a/x/y")
    no("a/**", "b/x")
    yes("a/**/b", "a/b", "a/x/y/b")
    no("a/**/b", "a/xb")
    yes("a**b", "axyb")
    no("a**b", "a/b")


def test_classes():
    yes("f[0-9a]", "f3", "fa")
    no("f[0-9a]", "fb")
    yes("f[!0-9]", "fx")
    no("f[!0-9]", "f1", "f/")
    yes("f[^x]", "fy")
    yes("[]]x", "]x")
    yes("[!]]x", "ax")
    no("[!]]x", "]x")
    no("a[/]b", "a/b")
    yes("a[b", "a[b")


def test_braces():
    yes("*.{rs,toml}", "x.rs", "Cargo.toml")
    no("*.{rs,toml}", "x.py")
    yes("{a,b{1,2}}.txt", "a.txt", "b1.txt", "b2.txt")
    no("{a,b{1,2}}.txt", "b.txt")
    yes("x{y", "x{y")
    yes("x{y}", "x{y}")
    no("x{y}", "xy")


def test_escapes_and_metacharacters():
    yes("a\\*b", "a*b")
    no("a\\*b", "axb")
    yes("\\{a,b}", "{a,b}")
    yes("a+b(c)$.^|", "a+b(c)$.^|")
    no("a.b", "axb")


def test_hidden_files():
    no("*", ".git")
    no("?git", ".git")
    no("[.]git", ".git")
    no("src/*", "src/.env")
    no("**/x", ".hidden/x", "a/.h/x")
    yes(".*", ".git")
    yes(".git/**", ".git/config")
    yes("a.*", "a.b")
    yes("*", "x.y")


def test_slash_free_pattern_matches_at_any_depth():
    yes("*.py", "d/a.py", "d/e/a.py")
    yes("Makefile", "Makefile", "x/Makefile")
    no("Makefile", "x/Makefile.bak")
    no("*.py", "d/.a.py")


def test_leading_slash_anchors():
    yes("/build", "build")
    no("/build", "x/build")
    yes("/*.log", "a.log")
    no("/*.log", "d/a.log")


def test_trailing_slash_means_directory_contents():
    yes("build/", "build/x", "build/x/y")
    no("build/", "build", "x/build/y")
    yes("/out/", "out/a")
    no("/out/", "z/out/a", "out")
    yes("**/node_modules/", "node_modules/a", "w/node_modules/a/b")


def test_escape_inside_class():
    yes("[\\]]", "]")
    yes("[a\\-z]", "a", "-", "z")
    no("[a\\-z]", "m")


def test_ignored_last_rule_wins_and_negation():
    rules = ["*.log", "!keep.log", "# comment", "", "/tmp"]
    from globre import ignored
    assert ignored(rules, "a.log") and ignored(rules, "d/b.log")
    assert not ignored(rules, "keep.log") and not ignored(rules, "d/keep.log")
    assert ignored(rules, "tmp", True) and not ignored(rules, "x/tmp", True)
    assert ignored(["!keep.log", "*.log"], "keep.log")


def test_ignored_directory_only_rules():
    from globre import ignored
    assert ignored(["build/"], "build", True)
    assert not ignored(["build/"], "build")
    assert ignored(["build/"], "build/x/y.o")
    assert ignored(["build/"], "src/build/y.o")
    assert not ignored(["build/"], "src/buildx/y.o")


def test_ignored_parent_excluded_cannot_be_reincluded():
    from globre import ignored
    assert ignored(["dist/", "!dist/keep.txt"], "dist/keep.txt")
    assert not ignored(["dist/*", "!dist/keep.txt"], "dist/keep.txt")
    assert ignored(["dist/*", "!dist/keep.txt"], "dist/other.txt")
    assert ignored(["/a", "!a/b/c"], "a/b/c")
    assert not ignored(["a/b/*", "!a/b/c"], "a/b/c")


def test_ignored_escapes_and_trailing_spaces():
    from globre import ignored
    assert ignored(["\\#notes"], "#notes")
    assert ignored(["\\!bang"], "!bang")
    assert ignored(["x.txt   "], "x.txt")
    assert ignored(["sp\\ "], "sp ")
    assert not ignored(["sp\\ "], "sp")
