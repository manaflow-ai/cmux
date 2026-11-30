from csvsniff import Dialect, SniffError, rows, sniff, split
from pytest_shim import raises


def test_reported_quoted_semicolons():
    text = 'name,note\nann,"hi; there"\nbob,"a;b;c"'
    d = sniff(text)
    assert (d.delimiter, d.quote) == (",", '"')
    assert rows(text) == [["name", "note"], ["ann", "hi; there"], ["bob", "a;b;c"]]


def test_line_endings_and_blank_lines():
    text = "a|b\r\n\r\n1|2\r  \n3|4\r\n"
    d = sniff(text)
    assert d.delimiter == "|" and d.header
    assert rows(text) == [["1", "2"], ["3", "4"]]


def test_empty_raises():
    raises(SniffError, sniff, "\n  \n")
    raises(SniffError, sniff, "justoneword\nanother")


def test_doubled_quote_is_one_quote():
    assert split('a,"say ""hi"", ok",c', ",", '"') == ["a", 'say "hi", ok', "c"]
    assert rows('x,"q ""y"""\nz,w') == [["x", 'q "y"'], ["z", "w"]]


def test_single_quote_dialect():
    text = "id;label\n1;'a;b'\n2;'c'"
    d = sniff(text)
    assert (d.delimiter, d.quote, d.header) == (";", "'", True)
    assert rows(text) == [["1", "a;b"], ["2", "c"]]


def test_apostrophe_in_text_is_not_a_quote():
    d = sniff("who,what\nit's,bob's\nx,y")
    assert d.quote is None and d.delimiter == ","


def test_consistency_beats_raw_count():
    text = "a b c|d\nx,y,z|w\np,q,r|s\nm|n"
    # ',' gives 1 field on line 1, so it is skipped; '|' gives 2 on every line
    assert sniff(text).delimiter == "|"
    text2 = "a,b;c\nd,e;f\ng,h;i,j"
    # ',' : counts 2,2,3 -> 2 consistent; ';' : 2,2,2 -> 3 consistent
    assert sniff(text2).delimiter == ";"


def test_ties_prefer_more_fields_then_list_order():
    assert sniff("a,b;c;d\ne,f;g;h").delimiter == ";"
    assert sniff("a,b;c\nd,e;f").delimiter == ","
    assert sniff("a\tb|c\nd\te|f").delimiter == "\t"


def test_header_detection_numbers():
    assert sniff("t,v\n-1.5,2e3\n3,4").header
    assert not sniff("1,2\n3,4").header
    assert not sniff("a,b\nc,d").header
    assert not sniff("a,b").header
    assert sniff("name,score\nann,7\nbob,9").header
    assert not sniff("name,score\nann,7\nbob,n/a").header


def test_rows_strip_and_given_dialect():
    assert rows(" a , b \n c ,d") == [["a", "b"], ["c", "d"]]
    assert rows("a;b\n1;2", Dialect(";", None, False)) == [["a", "b"], ["1", "2"]]


def test_multiline_quoted_field():
    text = 'id,body\r\n1,"line one\r\n\r\nline three"\r\n2,"x"\r\n'
    d = sniff(text)
    assert (d.delimiter, d.quote, d.header) == (",", '"', True)
    assert rows(text) == [["1", "line one\n\nline three"], ["2", "x"]]


def test_sample_counts_records():
    body = "".join(f'{i};"a\nb\nc"\n' for i in range(15))
    text = "k;v\n" + body + "".join("x,y,z\n" for _ in range(30))
    assert sniff(text).delimiter == ";"


def test_space_around_delimiter_before_quote():
    text = 'a, "b,c"\nd, "e"'
    d = sniff(text)
    assert (d.delimiter, d.quote) == (",", '"')
    assert rows(text) == [["a", "b,c"], ["d", "e"]]


def test_quote_mid_field_is_text():
    assert split('5" pipe,"x,y"', ",", '"') == ['5" pipe', "x,y"]
    assert rows('size,"name"\n5" pipe,"a,b"') == [["size", "name"], ['5" pipe', "a,b"]]


def test_rows_pad_short_keep_long():
    assert rows("a,b,c\n1\n1,2,3,4", Dialect(",", None, False)) == [["a", "b", "c"], ["1", "", ""], ["1", "2", "3", "4"]]


def test_bom_and_sep_hint():
    text = "﻿sep=;\r\na,b;c\r\n1,5;2"
    d = sniff(text)
    assert d.delimiter == ";" and d.header
    assert rows(text) == [["1,5", "2"]]
    assert rows("﻿x|y\n1|2") == [["1", "2"]]
    assert rows("\n  \nsep=|\na|b\nc|d", Dialect(",", None, False)) == [["a|b"], ["c|d"]]
    raises(SniffError, sniff, "sep=,\n\n")


def test_sep_hint_is_only_a_hint_line_when_exact_and_first():
    assert rows("a,b\nsep=;\n1,2", Dialect(",", None, False)) == [["a", "b"], ["sep=;", ""], ["1", "2"]]
    assert sniff("sep=\t\nx\ty,z\n1\t2,3").delimiter == "\t"
    assert rows(" sep=;\na,b", Dialect(",", None, False)) == [["sep=;"], ["a", "b"]]


def test_trailing_delimiter_on_every_record_is_dropped():
    assert rows("a,b,\n1,2,\n3,4, ") == [["1", "2"], ["3", "4"]]
    assert rows('k;v;\n1;"x;\ny";\n2;"";') == [["1", "x;\ny"], ["2", ""]]
    # one record without it: nothing is dropped
    assert rows("a,b,\n1,2,\n3,4", Dialect(",", None, False)) == [["a", "b", ""], ["1", "2", ""], ["3", "4", ""]]
    # a quoted empty last field is a field, not a trailing delimiter
    assert rows('a,b,""\n1,2,') == [["1", "2", ""]]


def test_trailing_delimiter_and_header_and_padding():
    text = "n,name,\n1,ann,\n2,\n"
    assert sniff(text).header
    assert rows(text) == [["1", "ann"], ["2", ""]]
