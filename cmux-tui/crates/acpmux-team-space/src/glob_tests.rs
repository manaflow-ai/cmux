use super::matches;

#[test]
fn segment_and_tree_stars() {
    assert!(matches("cmux-tui/crates/acpmux/**", "cmux-tui/crates/acpmux/src/hub/inbox.rs"));
    assert!(matches("cmux-tui/crates/acpmux/**", "cmux-tui/crates/acpmux"));
    assert!(!matches("cmux-tui/crates/acpmux/**", "cmux-tui/crates/acpmux-core/src/lib.rs"));
    assert!(matches("cmux-tui/crates/*/Cargo.toml", "cmux-tui/crates/acpmux/Cargo.toml"));
    assert!(!matches("cmux-tui/crates/*/Cargo.toml", "cmux-tui/crates/a/b/Cargo.toml"));
    assert!(matches("label:forum*", "label:Forum-hosted"));
    assert!(matches("?ebviews/**", "webviews/src/x.tsx"));
    assert!(!matches("label:forum", "label:forums"));
    assert!(matches("**", "anything/at/all"));
}

#[test]
fn ascii_fast_path_matches_char_reference_and_digest_helpers() {
    let patterns = [
        "*",
        "**",
        "a/*",
        "a/**",
        "src/**/lib.rs",
        "label:Forum",
        "dir/?/file.*",
        "a**b",
        "Packages/macOS/**",
        "foo*bar*baz",
        "",
        "/**",
        "a/b/**",
    ];
    let texts = [
        "",
        "a",
        "a/b",
        "a/b/c",
        "src/lib.rs",
        "src/x/y/lib.rs",
        "LABEL:FORUM",
        "dir/x/file.rs",
        "dir/xy/file.rs",
        "a/b/c/b",
        "Packages/macOS",
        "Packages/macOS/App.swift",
        "foo123bar456baz",
        "foo/bar/baz",
        "café/lib.rs",
        "LABEL:FORUM/sub",
    ];
    for &p in &patterns {
        for &t in &texts {
            let got = matches(p, t);
            let pc: Vec<char> = p.to_lowercase().chars().collect();
            let tc: Vec<char> = t.to_lowercase().chars().collect();
            let expected =
                pc.strip_suffix(&['/', '*', '*']).is_some_and(|pref| pref == tc.as_slice())
                    || super::matches_at(&pc, &tc);
            assert_eq!(got, expected, "pattern={p:?} text={t:?}");
        }
    }
    assert_eq!(crate::digest::normalize("Build is RED on main!"), "build is red on main");
    assert_eq!(crate::digest::normalize("  Café — #42! "), "café 42");
    assert_eq!(
        crate::digest::subject_key("See https://GitHub.com/Org/Cmux/Pull/1234#issuecomment-9"),
        Some("subject:cmux#1234".into())
    );
    assert_eq!(
        crate::digest::subject_key("Check Ask-0123456789abcdef? no, Ask-0123456789!"),
        Some("subject:ask-0123456789".into())
    );
    assert_eq!(crate::digest::subject_key("src/crates/foo/lib.rs https://example.com/a#b"), None);
    assert_eq!(crate::digest::subject_key("cmux#1 and cmux#2"), None);
}
