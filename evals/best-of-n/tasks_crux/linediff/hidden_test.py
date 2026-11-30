from linediff import ops, unified

BASE = [f"l{i}" for i in range(1, 21)]


def txt(lines, nl=True):
    return "\n".join(lines) + ("\n" if nl and lines else "")


def test_reported_gap_of_two_context_merges():
    a = BASE[:]
    b = BASE[:]
    b[2] = "X3"
    b[9] = "X10"
    out = unified(txt(a), txt(b))
    assert out.count("@@ ") == 1, out
    assert out.startswith("--- a\n+++ b\n@@ -1,13 +1,13 @@\n l1\n l2\n-l3\n+X3\n")
    b[10] = "X11"
    b[9] = "l10"
    assert unified(txt(a), txt(b)).count("@@ ") == 2


def test_ops_tie_break_and_tail_order():
    assert ops(["a", "b"], ["b", "a"]) == [("-", "a"), (" ", "b"), ("+", "a")]
    assert ops(["x"], ["y"]) == [("-", "x"), ("+", "y")]
    assert ops(["a", "b", "c"], ["a"]) == [(" ", "a"), ("-", "b"), ("-", "c")]
    assert ops(["p", "q"], ["r", "s", "t"]) == [("-", "p"), ("-", "q"), ("+", "r"), ("+", "s"), ("+", "t")]
    assert ops(["a", "x", "b"], ["a", "y", "b"]) == [(" ", "a"), ("-", "x"), ("+", "y"), (" ", "b")]


def test_identical_is_empty():
    assert unified("a\nb\n", "a\nb\n") == ""
    assert unified("", "") == ""
    assert unified("a", "a") == ""


def test_counts_of_one_and_zero():
    assert unified("a\nb\nc\n", "a\nB\nc\n", context=0) == "--- a\n+++ b\n@@ -2 +2 @@\n-b\n+B\n"
    assert unified("a\nc\n", "a\nb\nc\n", context=0) == "--- a\n+++ b\n@@ -1,0 +2 @@\n+b\n"
    assert unified("a\n", "z\na\n", context=0) == "--- a\n+++ b\n@@ -0,0 +1 @@\n+z\n"
    assert unified("", "x\n") == "--- a\n+++ b\n@@ -0,0 +1 @@\n+x\n"
    assert unified("x\ny\n", "", "old", "new") == "--- old\n+++ new\n@@ -1,2 +0,0 @@\n-x\n-y\n"


def test_context_clipped_at_edges():
    a = txt(BASE[:5])
    b = txt(["l1", "L2"] + BASE[2:5])
    assert unified(a, b) == "--- a\n+++ b\n@@ -1,5 +1,5 @@\n l1\n-l2\n+L2\n l3\n l4\n l5\n"


def test_cr_is_part_of_line():
    assert unified("a\r\nb\n", "a\nb\n", context=0) == "--- a\n+++ b\n@@ -1 +1 @@\n-a\r\n+a\n"


def test_no_newline_old_side():
    assert unified("a\nb", "a\nb\n") == "--- a\n+++ b\n@@ -1,2 +1,2 @@\n a\n-b\n\\ No newline at end of file\n+b\n"


def test_no_newline_new_side_with_change_before():
    assert unified("a\nb\n", "A\nb") == ("--- a\n+++ b\n@@ -1,2 +1,2 @@\n-a\n+A\n-b\n+b\n"
                                        "\\ No newline at end of file\n")


def test_no_newline_both_kept_context():
    assert unified("a\nb\nc", "A\nb\nc") == ("--- a\n+++ b\n@@ -1,3 +1,3 @@\n-a\n+A\n b\n c\n"
                                            "\\ No newline at end of file\n")


def test_no_newline_both_last_changed():
    assert unified("a\nb", "a\nc") == ("--- a\n+++ b\n@@ -1,2 +1,2 @@\n a\n-b\n\\ No newline at end of file\n"
                                      "+c\n\\ No newline at end of file\n")


def test_ignore_space_kept_prints_new_version():
    a = "x  \ny\nz\t\n"
    b = "x\nY\nz\n"
    assert unified(a, b, ignore_space=True, context=1) == "--- a\n+++ b\n@@ -1,3 +1,3 @@\n x\n-y\n+Y\n z\n"
    assert unified("p \nq\n", "p\nq\t \n", ignore_space=True) == ""
    assert unified("p \n", "p\n").count("@@ ") == 1


def test_ignore_space_does_not_strip_cr_or_leading():
    assert unified("a \r\n", "a\r\n", ignore_space=True, context=0) == "--- a\n+++ b\n@@ -1 +1 @@\n-a \r\n+a\r\n"
    assert unified(" a\n", "a\n", ignore_space=True, context=0) == "--- a\n+++ b\n@@ -1 +1 @@\n- a\n+a\n"


def test_ignore_space_last_line_newline():
    assert unified("a\nb  ", "a\nb\n", ignore_space=True) == ("--- a\n+++ b\n@@ -1,2 +1,2 @@\n a\n-b  \n"
                                                             "\\ No newline at end of file\n+b\n")
    assert unified("a  \nb\n", "a\nb", ignore_space=True) == ("--- a\n+++ b\n@@ -1,2 +1,2 @@\n a\n-b\n+b\n"
                                                             "\\ No newline at end of file\n")


def test_ignore_space_changes_the_script():
    a = "k\nm \nk\n"
    b = "m\nk\n"
    assert unified(a, b, context=0) == "--- a\n+++ b\n@@ -1,2 +1 @@\n-k\n-m \n+m\n"
    assert unified(a, b, ignore_space=True, context=0) == "--- a\n+++ b\n@@ -1 +0,0 @@\n-k\n"
