use super::*;

#[test]
fn sanitize_drops_controls_and_bidi_and_caps_the_length() {
    assert_eq!(sanitize("  build\u{7}\u{1b}[31m ok\t "), "build[31m ok");
    assert_eq!(sanitize("evil\u{202e}gpj.exe"), "evilgpj.exe");
    assert_eq!(sanitize("a\u{2066}b\u{2069}c\u{200f}d\u{061c}e\u{feff}"), "abcde");
    assert_eq!(sanitize("line one\nline two"), "line one line two");
    assert_eq!(sanitize("\u{85}c1"), "c1");
    // A zero width joiner holds an emoji sequence together: it stays.
    assert_eq!(sanitize("👩\u{200d}💻 dev"), "👩\u{200d}💻 dev");
    let long = "é".repeat(MAX_TITLE_CHARS + 40);
    assert_eq!(sanitize(&long).chars().count(), MAX_TITLE_CHARS);
}

#[test]
fn leading_status_glyphs_become_the_activity() {
    use TitleActivity::*;
    let cases: [(&str, &str, Option<TitleActivity>); 11] = [
        ("⠐ Fix the login bug", "Fix the login bug", Some(Working)),
        ("⠂ Fix the login bug", "Fix the login bug", Some(Working)),
        ("✳ Claude Code", "Claude Code", Some(Idle)),
        ("● build", "build", Some(Idle)),
        ("✔\u{fe0e} tests passed", "tests passed", Some(Done)),
        ("✘ deploy", "deploy", Some(Failed)),
        ("✳ ⠂ Task", "Task", Some(Working)),
        ("vim notes.md", "vim notes.md", None),
        ("~/src · main", "~/src · main", None),
        ("⠂", "⠂", Some(Working)),
        ("", "", None),
    ];
    for (raw, text, activity) in cases {
        assert_eq!(split(raw), (text, activity), "{raw:?}");
    }
    for activity in [Working, Idle, Done, Failed] {
        assert_eq!(TitleActivity::from_wire(activity.as_str()), Some(activity));
    }
}
