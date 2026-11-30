from sgrstate import Attrs, apply_sgr

BASE = Attrs()


def test_palette_color_consumes_its_parameters():
    s = apply_sgr(BASE, "38;5;1")
    assert s == Attrs(fg=("idx", 1)), s
    assert apply_sgr(BASE, "48;5;4;3") == Attrs(bg=("idx", 4), italic=True)


def test_truecolor_consumes_its_parameters():
    s = apply_sgr(BASE, "38;2;10;20;30")
    assert s == Attrs(fg=("rgb", 10, 20, 30)), s
    assert apply_sgr(BASE, "48;2;1;4;9;1") == Attrs(bg=("rgb", 1, 4, 9), bold=True)


def test_colon_forms():
    assert apply_sgr(BASE, "38:5:208").fg == ("idx", 208)
    assert apply_sgr(BASE, "38:2:1:2:3").fg == ("rgb", 1, 2, 3)
    assert apply_sgr(BASE, "48:2::4:5:6;1") == Attrs(bg=("rgb", 4, 5, 6), bold=True)


def test_invalid_extended_color_is_skipped_and_the_rest_applies():
    start = Attrs(fg=("idx", 3))
    assert apply_sgr(start, "38;5;300;1") == Attrs(fg=("idx", 3), bold=True)
    assert apply_sgr(start, "38;2;1;2;999;3") == Attrs(fg=("idx", 3), italic=True)
    assert apply_sgr(start, "38:5:999;9") == Attrs(fg=("idx", 3), strike=True)
    assert apply_sgr(start, "38;2;1;2") == start
    assert apply_sgr(start, "48;5") == start


def test_bright_colors():
    assert apply_sgr(BASE, "91").fg == ("idx", 9)
    assert apply_sgr(BASE, "97").fg == ("idx", 15)
    assert apply_sgr(BASE, "103").bg == ("idx", 11)
    assert apply_sgr(apply_sgr(BASE, "91;103"), "39;49") == BASE


def test_underline_styles():
    assert apply_sgr(BASE, "4:3").underline == "curly"
    assert apply_sgr(BASE, "4:5").underline == "dashed"
    assert apply_sgr(BASE, "4:2").underline == "double"
    assert apply_sgr(Attrs(underline="single"), "4:0").underline is None
    assert apply_sgr(Attrs(underline="dotted"), "4:9").underline == "dotted"
    assert apply_sgr(BASE, "21").underline == "double"
    assert apply_sgr(Attrs(underline="curly"), "24").underline is None


def test_22_clears_bold_and_dim():
    assert apply_sgr(Attrs(bold=True, dim=True, italic=True), "22") == Attrs(italic=True)


def test_reset_and_empty_parameters():
    full = Attrs(fg=("idx", 1), bold=True, underline="single")
    assert apply_sgr(full, "") == BASE
    assert apply_sgr(full, "0") == BASE
    assert apply_sgr(BASE, "1;;3") == Attrs(italic=True)


def test_unknown_parameters_ignored():
    assert apply_sgr(BASE, "1;66;3") == Attrs(bold=True, italic=True)
    assert apply_sgr(BASE, "1;77:2;3") == Attrs(bold=True, italic=True)


def test_does_not_mutate_input():
    s = Attrs(bold=True)
    apply_sgr(s, "0;31")
    assert s == Attrs(bold=True)
