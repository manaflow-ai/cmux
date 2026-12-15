use super::*;

fn words(text: &str) -> Vec<String> {
    text.split_whitespace().map(String::from).collect()
}

#[test]
fn list_and_help_are_ours_and_open_is_the_apps() {
    assert_eq!(parse(&words("list")), Some(Ok(Request::List)));
    assert_eq!(parse(&words("list --help")), Some(Ok(Request::Help)));
    assert_eq!(parse(&words("--help")), Some(Ok(Request::Help)));
    // `open` is the app action appPane.open: the catalog's verb runs it.
    assert_eq!(parse(&words("open --app TextEdit")), None);
    assert_eq!(parse(&words("open --window 42 --device studio")), None);
    assert!(matches!(parse(&words("list --bogus")), Some(Err(_))));
    assert_eq!(parse(&[]), None);
}

#[test]
fn the_list_prints_each_window_and_its_json() {
    let windows = vec![OfferedWindow {
        id: 42,
        app: Some("TextEdit".into()),
        bundle: Some("com.apple.TextEdit".into()),
        title: "Untitled".into(),
        width: 640,
        height: 400,
    }];
    let text = table(&windows);
    assert!(text.starts_with("42 "), "{text}");
    assert!(
        text.contains("TextEdit")
            && text.contains("640x400")
            && text.trim_end().ends_with("Untitled")
    );
    assert_eq!(
        json_of(&windows),
        json!([{"id": 42, "app": "TextEdit", "bundle": "com.apple.TextEdit", "title": "Untitled", "width": 640, "height": 400}])
    );
    assert!(table(&[]).contains("no app window"));
}
