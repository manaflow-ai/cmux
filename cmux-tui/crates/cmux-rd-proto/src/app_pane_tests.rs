use super::*;

fn w(id: u32, app: &str, bundle: &str, title: &str) -> OfferedWindow {
    OfferedWindow {
        id,
        app: Some(app.into()),
        bundle: Some(bundle.into()),
        title: title.into(),
        width: 800,
        height: 600,
    }
}

fn windows() -> Vec<OfferedWindow> {
    vec![
        w(11, "Safari", "com.apple.Safari", "Doom notes"),
        w(12, "TextEdit", "com.apple.TextEdit", "Untitled"),
        w(13, "Doom (Freedoom)", "org.freedoom.doom-window", "Doom (Freedoom)"),
        w(14, "TextEdit", "com.apple.TextEdit", "Second"),
    ]
}

#[test]
fn only_titled_normal_on_screen_windows_of_other_apps_are_offered() {
    let own = [100, 99];
    let ok = |on: bool, layer: i64, title: Option<&str>, pid: i32, bundle: Option<&str>| {
        offered(on, layer, title, pid, bundle, &own)
    };
    assert!(ok(true, 0, Some("Notes"), 500, Some("com.apple.Notes")));
    assert!(!ok(false, 0, Some("Notes"), 500, Some("com.apple.Notes")));
    assert!(!ok(true, 25, Some("Notes"), 500, Some("com.apple.Notes")));
    assert!(!ok(true, 0, None, 500, Some("com.apple.Notes")));
    assert!(!ok(true, 0, Some("  "), 500, Some("com.apple.Notes")));
    assert!(!ok(true, 0, Some("Notes"), 99, Some("com.apple.Notes")));
    assert!(!ok(true, 0, Some("Notes"), 500, Some("com.cmuxterm.app.next")));
    assert!(ok(true, 0, Some("Notes"), 500, None));
}

#[test]
fn a_window_id_names_that_window_exactly() {
    let all = windows();
    assert_eq!(resolve(&all, Query::Window(13)).map(|w| w.id), Ok(13));
    assert_eq!(resolve(&all, Query::Window(99)), Err(ResolveError::NoSuchWindow(99)));
}

#[test]
fn an_app_name_takes_its_frontmost_window() {
    let all = windows();
    for text in ["TextEdit", "textedit", "  TEXTEDIT ", "com.apple.TextEdit"] {
        assert_eq!(resolve(&all, Query::App(text)).map(|w| w.id), Ok(12), "{text}");
    }
}

#[test]
fn the_bundle_tail_and_folded_names_match() {
    let all = windows();
    assert_eq!(resolve(&all, Query::App("doom window")).map(|w| w.id), Ok(13));
    assert_eq!(resolve(&all, Query::App("doom-(freedoom)")).map(|w| w.id), Ok(13));
}

#[test]
fn an_exact_app_beats_a_title_that_holds_the_text() {
    // "doom" is in Safari's title, which is in front, but no app or title is exactly "doom":
    // the contains tier takes the frontmost holder, Safari's "Doom notes".
    let all = windows();
    assert_eq!(resolve(&all, Query::App("doom")).map(|w| w.id), Ok(11));
    // An exact title wins over a contains match in front of it.
    assert_eq!(resolve(&all, Query::App("second")).map(|w| w.id), Ok(14));
}

#[test]
fn nothing_offered_or_nothing_matching_says_which() {
    assert_eq!(resolve(&[], Query::App("TextEdit")), Err(ResolveError::NoWindows));
    assert_eq!(resolve(&[], Query::Window(1)), Err(ResolveError::NoWindows));
    let all = windows();
    assert_eq!(resolve(&all, Query::App("Preview")), Err(ResolveError::NoMatch("Preview".into())));
    assert_eq!(resolve(&all, Query::App("  ")), Err(ResolveError::NoMatch("  ".into())));
    assert_eq!(ResolveError::NoMatch("x".into()).key(), "appPane.error.noMatch");
    assert_eq!(ResolveError::NoSuchWindow(7).value(), "7");
}

#[test]
fn fold_lowercases_and_joins_separators() {
    assert_eq!(fold("  Doom-Window__Two  "), "doom window two");
}
