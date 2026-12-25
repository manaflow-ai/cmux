use super::*;

fn sgr(text: &str) -> Vec<Vec<u16>> {
    text.split(';').map(|g| g.split(':').map(|v| v.parse().unwrap_or(0)).collect()).collect()
}

#[test]
fn sgr_round_trips() {
    for text in ["1;31", "38;5;200;48;2;1;2;3", "4:3;58:2::9:8:7", "7;9;53;97;104", "2;3;5;8"] {
        let mut style = Style::default();
        style.apply_sgr(&sgr(text));
        let mut out = Vec::new();
        style.write_sgr(&mut out);
        let written = String::from_utf8(out).unwrap();
        let inner = &written[2..written.len() - 1];
        let mut again = Style::default();
        again.apply_sgr(&sgr(inner));
        assert_eq!(style, again, "{text} -> {written}");
    }
}

#[test]
fn reset_keeps_the_link() {
    let mut style = Style { link: 3, flags: BOLD, ..Style::default() };
    style.apply_sgr(&sgr("0"));
    assert_eq!(style.link, 3);
    assert_eq!(style.flags, 0);
}

#[test]
fn apply_sgr_params_matches_apply_sgr() {
    let cases = [
        "",
        "0",
        "1;31",
        "38;5;200;48;2;1;2;3",
        "38;5",
        "38;2;10;20",
        "38;9;1;2",
        "4:3;58:2::9:8:7;58:5:42",
        "7;9;53;97;104;21;22;23;24;25;27;28;29;39;49;55;59",
        "1;2;3;4;5;7;8;9;30;40;53;90;100;38;5;12;48;2;1;2;3",
    ];
    for raw in cases {
        let mut a = Style { link: 7, ..Style::default() };
        let mut b = Style { link: 7, ..Style::default() };
        let parsed_vec = if raw.is_empty() { Vec::new() } else { sgr(raw) };
        a.apply_sgr(&parsed_vec);
        b.apply_sgr_params(&CsiParams::parse(raw.as_bytes()));
        assert_eq!(a, b, "raw={raw:?}");
    }
}

#[test]
fn style_table_cache_and_interner_joined_match_direct() {
    let mut table = StyleTable::default();
    let styles: Vec<Style> = (0u8..12)
        .map(|i| Style { fg: Color::Indexed(i), flags: u16::from(i & 3), ..Style::default() })
        .collect();
    let first_ids: Vec<u16> = styles.iter().map(|&s| table.id(s)).collect();
    for _ in 0..3 {
        let repeat_ids: Vec<u16> = styles.iter().map(|&s| table.id(s)).collect();
        assert_eq!(first_ids, repeat_ids);
        assert_eq!(table.id(Style::default()), 0);
    }

    let mut interner = Interner::default();
    let a = interner.id_joined_char('e', '\u{301}');
    assert_eq!(interner.get(a), "e\u{301}");
    assert_eq!(interner.id_joined_char('e', '\u{301}'), a);
    let b = interner.id_joined_existing(a, '\u{308}');
    assert_eq!(interner.get(b), "e\u{301}\u{308}");
    assert_eq!(interner.id_joined_existing(a, '\u{308}'), b);
}
