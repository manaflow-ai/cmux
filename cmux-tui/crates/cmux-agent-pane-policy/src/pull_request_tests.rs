use super::*;
use crate::page_request::graphemes;

#[test]
fn https_needs_a_cluster_boundary_and_no_whitespace() {
    assert!(is_https_link("https://github.com/a/b/pull/1"));
    assert!(!is_https_link("https:/\u{301}/github.com"));
    assert!(!is_https_link("https://a b"));
    assert!(!is_https_link("http://a"));
    // U+0600 is Prepend: it and the space are one cluster whose first scalar is not white.
    assert!(is_https_link("https://a\u{600} b"));
    assert_eq!(graphemes("e\u{301}"), 1);
}
