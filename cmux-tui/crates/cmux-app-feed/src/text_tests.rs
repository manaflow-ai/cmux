use super::*;

#[test]
fn scrub_replaces_whole_tokens_and_keeps_names() {
    assert_eq!(scrub("key ghp_abcdefghijklmnopqrstuvwxyz0123"), "key [redacted]");
    assert_eq!(scrub("curl -H Bearer abcdef123"), "curl -H Bearer [redacted]");
    assert_eq!(scrub("curl -H 'x' --token=hunter22 ok"), "curl -H 'x' --token=[redacted] ok");
    assert_eq!(scrub("git clone https://me:pw@host/x"), "git clone [redacted]host/x");
    assert_eq!(scrub("AKIAABCDEFGHIJKLMNOP"), "[redacted]");
    assert_eq!(
        scrub("-----BEGIN RSA PRIVATE KEY-----\nabc\n-----END RSA PRIVATE KEY----- tail"),
        "[redacted] tail"
    );
    assert_eq!(scrub("swift test --filter Login"), "swift test --filter Login");
    assert_eq!(scrub(""), "");
}

#[test]
fn visible_writes_hidden_controls() {
    assert_eq!(visible("a\u{202E}b\u{FEFF}"), "a<U+202E>b<U+FEFF>");
    assert_eq!(visible("plain é"), "plain é");
}

#[test]
fn cut_counts_graphemes() {
    assert_eq!(cut("abcdef", 4), "abc…");
    assert_eq!(cut("abcd", 4), "abcd");
    assert_eq!(cut("👨‍👩‍👧e\u{301}xy", 3), "👨‍👩‍👧e\u{301}…");
    assert_eq!(count("e\u{301}"), 1);
}

#[test]
fn shell_quoting() {
    assert_eq!(shell_quoted("swift"), "swift");
    assert_eq!(shell_quoted("a b"), "'a b'");
    assert_eq!(shell_quoted(""), "''");
    assert_eq!(shell_quoted("it's"), r"'it'\''s'");
    assert_eq!(trim_inline(" \tx \n"), "x \n");
}
