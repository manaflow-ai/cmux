use cmux_message_preview::{MessagePreview, Words};

#[test]
fn plain_messages_fold_without_intermediate_parser_state() {
    let words = Words::english();
    for (markdown, expected) in [
        ("", ""),
        (" \t\r\n\u{00a0}\u{2003}", ""),
        ("Plain text", "Plain text"),
        ("  one\t two\r\nthree  ", "one two three"),
        ("é\u{00a0}😀\u{2003}中文", "é 😀 中文"),
        ("text\rmore\nagain", "text more again"),
    ] {
        let preview = MessagePreview::new(markdown);
        assert_eq!(preview.text(&words), expected);
        assert!(preview.images.is_empty());
        assert_eq!(preview.tables().count(), 0);
    }
}
