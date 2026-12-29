use serde_json::json;

use super::*;

#[test]
fn maps_known_keys_follows_includes_and_last_line_wins() {
    let dir = tempfile::tempdir().unwrap();
    let ghostty = dir.path().join(".config/ghostty");
    std::fs::create_dir_all(&ghostty).unwrap();
    std::fs::write(
        ghostty.join("config"),
        "# mine\nfont-family = \"JetBrains Mono\"\nfont-size = 13\nconfig-file = ?extra\nconfig-file = ?missing\ntheme = light:A,dark:B\nkeybind = cmd+t=new_tab\n",
    )
    .unwrap();
    std::fs::write(ghostty.join("extra"), "font-size = 15\ncursor-style = bar\ncursor-style-blink = false\nbackground-opacity = 0.9\ntheme = Dracula\n").unwrap();
    let files = sources(dir.path(), None);
    assert_eq!(files, [ghostty.join("config")]);
    let mapped = map(&read_lines(&files));
    let wanted = wanted(&mapped);
    assert_eq!(wanted["terminal.fontFamily"], json!("JetBrains Mono"));
    assert_eq!(wanted["terminal.fontSize"], json!(15));
    assert_eq!(wanted["terminal.cursorStyle"], json!("bar"));
    assert_eq!(wanted["terminal.cursorBlink"], json!("off"));
    assert_eq!(wanted["appearance.surfaces.terminal.opacity"], json!(0.9));
    // `theme = light:A,dark:B` came after `Dracula`'s include line was read: the pair has no
    // single value, so the include's plain name stays.
    assert_eq!(wanted["appearance.theme"], json!("Dracula"));
    assert_eq!(wanted.len(), 6);
}

#[test]
fn map_preserves_last_written_order_and_ignores_invalid_overrides() {
    let lines: Vec<(String, String)> = vec![
        ("font-size".into(), "12".into()),
        ("theme".into(), "Nord".into()),
        ("font-size".into(), "999".into()), // out of range: must not clobber 12 or move order
        ("cursor-style".into(), "bar".into()),
        ("font-size".into(), "16".into()), // valid override: moves font-size after cursor-style
        ("background-opacity".into(), "0.85".into()),
    ];
    let mapped = map(&lines);
    let order: Vec<&str> = mapped.iter().map(|m| m.setting.as_str()).collect();
    assert_eq!(
        order,
        vec![
            "appearance.theme",
            "terminal.cursorStyle",
            "terminal.fontSize",
            "appearance.surfaces.terminal.opacity",
        ]
    );
    assert_eq!(mapped[2].from, "font-size = 16");
    assert_eq!(mapped[2].value, json!(16));
}
