//! `ext shot` of a pane (`cmux.pane/1`): it opens the pane, takes the
//! window's picture, and says when the capture still leaves the pane grey.

use serde_json::{Value, json};

use super::super::dev::{Outcome, Phase};
use super::super::exit;
use super::super::shot::{self, Picture};

fn pane_outcome(shown: bool) -> Outcome {
    let mut outcome = Outcome::new(Phase::Done);
    outcome.app = Some("local/pane".into());
    outcome.installed = Some(true);
    outcome.placed = vec![json!({
        "interface": "cmux.pane/1",
        "where": "a tab (Open in the Command Palette)",
        "shown": shown,
    })];
    outcome
}

fn words(text: &str) -> Vec<String> {
    text.split_whitespace().map(str::to_string).collect()
}

#[test]
fn a_shown_pane_gets_a_window_picture() {
    let dir = tempfile::tempdir().unwrap();
    let outcome = pane_outcome(true);
    assert!(shot::shown(&outcome), "{:?}", outcome.placed);
    // The pane is opened first, so the window shows it.
    assert_eq!(shot::pane_to_open(&outcome), Some("local/pane"));

    let picture = Ok(Picture {
        path: "/tmp/pane.png".into(),
        width: Some(20),
        height: Some(10),
        ..Default::default()
    });
    let (text, code) = shot::report(&outcome, dir.path(), Some(&picture), None, false);
    assert_eq!(code, exit::OK);
    assert!(
        text.ends_with(
            "picture of the window (20x10): /tmp/pane.png; the extension is in a tab (Open in the Command Palette)"
        ),
        "{text}"
    );
    assert!(!text.contains("grey"), "{text}");
}

#[test]
fn a_hidden_or_preview_pane_takes_no_picture() {
    let dir = tempfile::tempdir().unwrap();
    let hidden = pane_outcome(false);
    assert!(!shot::shown(&hidden));
    assert_eq!(shot::pane_to_open(&hidden), None);
    let (text, code) = shot::report(&hidden, dir.path(), None, None, false);
    assert_eq!(code, exit::SHOT_FAILED);
    assert!(text.contains("no picture: no window shows it now (it is hidden)"), "{text}");

    let mut preview = pane_outcome(true);
    preview.installed = Some(false);
    assert!(!shot::shown(&preview));
    assert_eq!(shot::pane_to_open(&preview), None);
}

#[test]
fn the_sidebar_is_pictured_before_a_pane_and_opens_nothing() {
    let mut outcome = pane_outcome(true);
    outcome
        .placed
        .push(json!({ "interface": "cmux.section/1", "where": "sidebar", "shown": true }));
    assert!(shot::shown(&outcome));
    assert_eq!(shot::pane_to_open(&outcome), None);
}

#[test]
fn a_pane_the_capture_leaves_grey_says_why() {
    let dir = tempfile::tempdir().unwrap();
    let outcome = pane_outcome(true);
    let reply = r#"{"ok":true,"run":{"result":{"path":"/tmp/p.png","width":4,"height":2,"masked":2,"masked_areas":["page:app:local/pane"],"masked_app_panes":[{"app":"acme/mail","why":"not-dev-app"},{"app":"local/pane","why":"not-opened-by-caller"}]}}}"#;
    let picture = shot::picture_from(0, reply, "").unwrap();
    assert_eq!(
        picture.masked_panes,
        vec![
            ("acme/mail".to_string(), "not-dev-app".to_string()),
            ("local/pane".to_string(), "not-opened-by-caller".to_string())
        ]
    );
    let (text, code) = shot::report(&outcome, dir.path(), Some(&Ok(picture.clone())), None, false);
    assert_eq!(code, exit::OK);
    assert!(
        text.ends_with("its pane is grey: this session did not open it; cmux app open local/pane from this session shows it in your captures"),
        "{text}"
    );
    let (json_text, _) = shot::report(&outcome, dir.path(), Some(&Ok(picture)), None, true);
    let json: Value = serde_json::from_str(&json_text).unwrap();
    assert!(json["shot"]["masked"].as_str().unwrap().starts_with("its pane is grey"), "{json}");

    // Another app's grey pane is not the extension's: no note.
    let other = r#"{"result":{"path":"/tmp/p.png","masked_app_panes":[{"app":"acme/mail","why":"not-dev-app"}]}}"#;
    let (text, _) =
        shot::report(&outcome, dir.path(), Some(&shot::picture_from(0, other, "")), None, false);
    assert!(!text.contains("grey"), "{text}");
    let nobody = r#"{"result":{"path":"/tmp/p.png","masked_app_panes":[{"app":"local/pane","why":"no-caller"}]}}"#;
    let (text, _) =
        shot::report(&outcome, dir.path(), Some(&shot::picture_from(0, nobody, "")), None, false);
    assert!(text.contains("the capture names no session"), "{text}");
}

#[test]
fn the_pane_is_opened_by_the_same_cmux_and_a_refusal_is_the_reason() {
    assert_eq!(
        shot::open_argv(&words("--json --socket /s"), "local/pane"),
        words("--socket /s app open local/pane --json")
    );
    assert!(shot::open_problem("local/pane", 0, "{}", "").is_none());
    let refused =
        r#"{"ok":false,"error":{"code":"app.disabled","message":"The app is turned off."}}"#;
    assert_eq!(
        shot::open_problem("local/pane", 1, refused, "").unwrap().message,
        "no picture: cmux app open local/pane did not open its pane: The app is turned off."
    );
    assert_eq!(
        shot::open_problem("local/pane", 2, "", "").unwrap().message,
        "no picture: cmux app open local/pane did not open its pane: it ended with 2"
    );
}

#[test]
fn the_picture_is_read_from_the_screenshot_reply_or_its_refusal() {
    let reply = r#"{"ok":true,"run":{"result":{"path":"/tmp/s.png","width":2880,"height":1800,"scale":2.0,"method":"window"}}}"#;
    assert_eq!(
        shot::picture_from(0, reply, ""),
        Ok(Picture {
            path: "/tmp/s.png".into(),
            width: Some(2880),
            height: Some(1800),
            ..Default::default()
        })
    );
    let refused = r#"{"ok":false,"error":{"code":"screenshot.unavailable","reason":"the window is not on screen"}}"#;
    let problem = shot::picture_from(1, refused, "").unwrap_err();
    assert_eq!(problem.message, "no picture: the window is not on screen");
    let problem = shot::picture_from(1, "", "cmux: no app is running\n").unwrap_err();
    assert_eq!(problem.message, "no picture: cmux: no app is running");
    assert_eq!(
        shot::screenshot_argv(&words("--socket /s"), Some(std::path::Path::new("/o.png"))),
        words("--socket /s window screenshot --out /o.png --json")
    );
    assert_eq!(shot::screenshot_argv(&[], None), words("window screenshot --json"));
    // `cmux --json ext shot`: the child takes one output mode, its own.
    assert_eq!(
        shot::screenshot_argv(&words("--json --socket /s"), None),
        words("--socket /s window screenshot --json")
    );
}
