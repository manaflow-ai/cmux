//! `cmux app-pane open (--app NAME | --window ID) [--device D]` is the app action `appPane.open`: an
//! offered CLI verb whose arguments are all optional (the app says which one it needs), found in the
//! palette as "Open App in Pane…" (Leo, 2026-12-14: "im just saying we could try embedding apps").
use cmux_action_catalog::find;

#[test]
fn app_pane_open_is_the_cli_verb_and_takes_app_window_device() {
    let open = find("appPane.open").expect("appPane.open");
    assert_eq!(open.cli_name, "app-pane open");
    let names: Vec<&str> = open.arguments.iter().map(|a| a.name).collect();
    assert_eq!(names, ["app", "window", "device"]);
    assert!(open.arguments.iter().all(|a| !a.required), "every argument is optional");
    for word in ["app", "window", "embed", "this mac"] {
        assert!(open.keywords.contains(&word), "appPane.open lacks {word:?}");
    }
}
