use super::*;

fn row(value: &str, header: bool) -> PickRow {
    PickRow {
        value: value.into(),
        label: value.into(),
        header,
        group: String::new(),
        note: String::new(),
    }
}

#[test]
fn stale_visible_indices_are_skipped_without_panicking() {
    let mut picker = Picker::new(
        "test",
        vec![row("group", true), row("chosen", false)],
        None,
        PickTarget::Action,
        "",
    );
    picker.visible = vec![usize::MAX, 0, 1];
    picker.cursor = 0;
    assert!(picker.selected().is_none());
    picker.snap_cursor(1);
    assert_eq!(picker.selected().map(|r| r.value.as_str()), Some("chosen"));
    picker.cursor = 0;
    picker.move_by(1);
    assert_eq!(picker.selected().map(|r| r.value.as_str()), Some("chosen"));
    picker.rows.clear();
    picker.snap_cursor(-1);
    picker.move_by(1);
    assert!(picker.selected().is_none());
}

#[test]
fn filtering_retains_only_headers_with_matching_children() {
    let mut picker = Picker::new(
        "test",
        vec![row("first", true), row("alpha", false), row("second", true), row("beta", false)],
        None,
        PickTarget::Action,
        "",
    );
    picker.filter.set_text("beta");
    picker.refilter();
    assert_eq!(picker.visible, vec![2, 3]);
    assert_eq!(picker.selected().map(|r| r.value.as_str()), Some("beta"));
}

#[test]
fn refilter_handles_consecutive_headers_empty_and_unicode() {
    let rows = vec![
        PickRow {
            value: String::new(),
            label: "Empty Group".into(),
            header: true,
            group: String::new(),
            note: String::new(),
        },
        PickRow {
            value: String::new(),
            label: "Active Group".into(),
            header: true,
            group: String::new(),
            note: String::new(),
        },
        PickRow {
            value: "claude-opus".into(),
            label: "Claude Opus".into(),
            header: false,
            group: "anthropic".into(),
            note: String::new(),
        },
        PickRow {
            value: "greek".into(),
            label: "ΛΟΓΟΣ".into(),
            header: false,
            group: "intl".into(),
            note: String::new(),
        },
    ];
    let mut picker = Picker::new("Test", rows, None, PickTarget::Model(None), "");
    assert_eq!(picker.visible, vec![0, 1, 2, 3]);

    picker.filter.set_text("OPUS");
    picker.refilter();
    assert_eq!(picker.visible, vec![1, 2]);

    // Non-ASCII Greek word-final sigma: "ΛΟΓΟΣ".to_lowercase() == "λογος".
    picker.filter.set_text("λογος");
    picker.refilter();
    assert_eq!(picker.visible, vec![1, 3]);

    picker.filter.clear();
    picker.refilter();
    assert_eq!(picker.visible, vec![0, 1, 2, 3]);
}

#[test]
fn chat_find_ascii_control_non_overlapping_and_unicode_parity() {
    use unicode_width::UnicodeWidthChar;

    // Invariant relied on by the printable-ASCII fast path in chat_find::search.
    for b in 0x20u8..=0x7eu8 {
        assert_eq!(char::from(b).width(), Some(1), "printable ASCII 0x{b:02x}");
    }

    let rows = vec![
        "ab\tERROR\x07cd ERROR".to_owned(),
        "İstanbul 日本語 Error".to_owned(),
        "aaaAAAaaa".to_owned(),
        "plain line without hit".to_owned(),
    ];
    let err = crate::chat_find::search(&rows, "error");
    assert_eq!(
        err,
        vec![
            crate::chat_find::Match { row: 0, start: 2, end: 7 },
            crate::chat_find::Match { row: 0, start: 10, end: 15 },
            crate::chat_find::Match { row: 1, start: 16, end: 21 },
        ]
    );
    let ist = crate::chat_find::search(&rows, "istanbul");
    assert_eq!(ist, vec![crate::chat_find::Match { row: 1, start: 0, end: 8 }]);
    let non_overlap = crate::chat_find::search(&rows, "aa");
    assert_eq!(
        non_overlap,
        vec![
            crate::chat_find::Match { row: 2, start: 0, end: 2 },
            crate::chat_find::Match { row: 2, start: 2, end: 4 },
            crate::chat_find::Match { row: 2, start: 4, end: 6 },
            crate::chat_find::Match { row: 2, start: 6, end: 8 },
        ]
    );
}

#[test]
fn links_render_markdown_and_keymap_edge_cases() {
    use ratatui::style::{Modifier, Style};

    // links::find: plain quick-reject, CJK column offset, paths vs words
    assert!(crate::links::find("plain words without slash or dot").is_empty());
    let found = crate::links::find("日本語 (src/picker.rs:65) and/or 3/4 a/b/c");
    assert_eq!(
        found,
        vec![
            crate::links::Link { start: 8, end: 24, target: "src/picker.rs:65".into() },
            crate::links::Link { start: 37, end: 42, target: "a/b/c".into() },
        ]
    );

    // render::truncate & shorten_tool_title & project_label
    assert_eq!(crate::render::truncate("abcdef", 6), "abcdef");
    assert_eq!(crate::render::truncate("abcdef", 5), "abcd…");
    assert_eq!(crate::render::truncate("日本語テスト", 5), "日本…");
    assert_eq!(crate::render::shorten_tool_title("Read file `/a/b/c/main.rs`"), "Read main.rs");
    assert_eq!(crate::render::project_label("/Users/alice"), "~");
    assert_eq!(crate::render::project_label("/Users/alice/cmux"), "cmux");

    // markdown::wrap_frags coalesces adjacent identical styles and preserves exact text
    let st = Style::default();
    let bold = st.add_modifier(Modifier::BOLD);
    let mut rows = Vec::new();
    crate::markdown::wrap_frags(
        &[("hello world ".into(), st), ("superlongword".into(), bold)],
        10,
        "  ",
        "  ",
        st,
        0,
        &mut rows,
    );
    assert_eq!(
        rows.iter().map(|r| r.text.as_str()).collect::<Vec<_>>(),
        vec!["  hello", "  world", "  superlongw", "  ord"]
    );

    // keymap case-insensitive parsing and hints
    let mut cfg = acpmux::config::TuiConfig::default();
    cfg.keybinds.insert("help".into(), serde_json::json!("CTRL+SHIFT+F12,Alt+Tab"));
    let km = crate::keymap::Keymap::new(&cfg).expect("valid keybinds");
    assert!(km.hints("help").contains("CTRL+SHIFT+F12"));
    assert!(km.hints("help").contains("Alt+Tab"));
}
