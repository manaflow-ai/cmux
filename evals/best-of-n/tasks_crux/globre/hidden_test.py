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
    no("*.py", "d/a.py")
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
