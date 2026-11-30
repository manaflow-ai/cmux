from inilite import InterpolationError, ParseError, get, parse
from pytest_shim import raises


def test_reported_quoted_value_with_semicolon_and_comment():
    conf = parse('[terminal]\nfont = "Iosevka ; Term"   ; the wide one\n')
    assert get(conf, "terminal", "font") == "Iosevka ; Term"


def test_inline_comment_needs_preceding_space():
    conf = parse("[c]\ncolor = #fff\nurl = http://x/#a;b\nsize = 13 # pt\nw = 2\t; tab\n")
    assert conf["c"] == {"color": "#fff", "url": "http://x/#a;b", "size": "13", "w": "2"}


def test_quote_escapes():
    conf = parse('[q]\na = "say \\"hi\\""\nb = "c:\\\\tmp\\\\x"\nc = "l1\\nl2"\nd = "a\\tb"\ne = plain "x"\n')
    assert conf["q"]["a"] == 'say "hi"'
    assert conf["q"]["b"] == "c:\\tmp\\x"
    assert conf["q"]["c"] == "l1\nl2"
    assert conf["q"]["d"] == "a\\tb"
    assert conf["q"]["e"] == 'plain "x"'


def test_separator_is_whichever_comes_first():
    conf = parse("[s]\nurl: http://h:80/?a=b\nk = v: w\n")
    assert conf["s"] == {"url": "http://h:80/?a=b", "k": "v: w"}


def test_keys_case_insensitive_sections_not():
    conf = parse("[Pane]\nFontSize = 12\nfontsize = 14\n[pane]\nx = 1\n")
    assert conf["Pane"] == {"fontsize": "14"}
    assert get(conf, "Pane", "FONTSIZE") == "14"
    assert get(conf, "pane", "fontsize") is None
    assert get(conf, "pane", "X") == "1"


def test_repeated_header_merges_and_default_section():
    conf = parse("top = 1\n[a]\nx = 1\n[b]\ny = 2\n[a]\nz = 3\n")
    assert conf[""] == {"top": "1"}
    assert conf["a"] == {"x": "1", "z": "3"}


def test_continuation_lines():
    conf = parse("[k]\ncmd = one\n  two  ; note\n\ttwo-b\n\n  stray = 4\n")
    assert conf["k"]["cmd"] == "one\ntwo\ntwo-b"
    assert conf["k"]["stray"] == "4"


def test_interpolation_same_and_cross_section():
    conf = parse("home = /h\n[paths]\nbase = ${:home}/cmux\nlogs = ${base}/logs\n[app]\nlog = ${paths:logs}/a.log\n")
    assert conf["app"]["log"] == "/h/cmux/logs/a.log"
    assert conf["paths"]["logs"] == "/h/cmux/logs"


def test_interpolation_case_insensitive_key_and_dollar_escape():
    conf = parse("[p]\nName = x\nprice = $$5 for ${NAME}\n")
    assert conf["p"]["price"] == "$5 for x"


def test_interpolation_errors():
    raises(InterpolationError, parse, "[a]\nx = ${y}\ny = ${x}\n")
    raises(InterpolationError, parse, "[a]\nx = ${x}\n")
    raises(InterpolationError, parse, "[a]\nx = ${b:nope}\n")


def test_parse_errors_carry_line_number():
    for text, line in (("[a]\nx = 1\njunk\n", 3), ("# c\n[]\n", 2), ("\n[a\n", 2)):
        try:
            parse(text)
        except ParseError as e:
            assert e.lineno == line, (text, e.lineno)
        else:
            raise AssertionError(f"no ParseError for {text!r}")


def test_default_section_fallback():
    conf = parse("shell = zsh\nroot = /r\n[pane]\ncwd = ${root}/w\n[tab]\nshell = fish\nx = ${pane:shell}\n")
    assert get(conf, "pane", "shell") == "zsh"
    assert get(conf, "tab", "shell") == "fish"
    assert get(conf, "nosuch", "SHELL") == "zsh"
    assert conf["pane"] == {"cwd": "/r/w"}
    assert conf["tab"]["x"] == "zsh"


def test_header_inline_comment():
    conf = parse("[pane]  # sizes\nw = 3\n[tab] ; x\n")
    assert conf["pane"] == {"w": "3"} and conf["tab"] == {}


def test_backslash_join():
    conf = parse("[c]\ncmd = ls \\\n-la \\\n   /tmp  ; dir\nnext = 1\npath = c:\\\\\nother = 2\n")
    assert conf["c"]["cmd"] == "ls -la /tmp"
    assert conf["c"]["next"] == "1"
    assert conf["c"]["path"] == "c:\\\\"
    assert conf["c"]["other"] == "2"
