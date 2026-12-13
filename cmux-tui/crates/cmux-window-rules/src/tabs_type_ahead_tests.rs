use super::*;

#[test]
fn an_edit_erases_back_to_the_common_prefix_then_types_the_rest() {
    assert_eq!(delta("", "ls"), "ls");
    assert_eq!(delta("ls", "ls -la"), " -la");
    assert_eq!(delta("ls -la", "ls"), "\u{7f}\u{7f}\u{7f}\u{7f}");
    assert_eq!(delta("git stat", "git sw"), "\u{7f}\u{7f}\u{7f}w");
    assert_eq!(delta("same", "same"), "");
}

#[test]
fn a_character_is_a_grapheme_cluster() {
    assert_eq!(delta("e\u{301}", "e"), "\u{7f}e", "one character erased, not one scalar");
    assert_eq!(delta("👍🏽x", "👍🏽y"), "\u{7f}y");
    assert_eq!(delta("caf\u{e9}s", "cafe\u{301}"), "\u{7f}", "é and e + U+0301 are one character");
}
