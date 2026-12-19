use serde_json::json;

use super::super::dev::{Outcome, Phase};
use super::super::exit;
use super::super::shot::{self, Picture};

#[test]
fn a_shown_pane_gets_a_window_picture() {
    let dir = tempfile::tempdir().unwrap();
    let mut outcome = Outcome::new(Phase::Done);
    outcome.installed = Some(true);
    outcome.placed = vec![json!({
        "interface": "cmux.pane/1",
        "where": "a tab (Open in the Command Palette)",
        "shown": true,
    })];
    assert!(shot::shown(&outcome), "{:?}", outcome.placed);

    let picture = Ok(Picture { path: "/tmp/pane.png".into(), width: Some(20), height: Some(10) });
    let (text, code) = shot::report(&outcome, dir.path(), Some(&picture), None, false);
    assert_eq!(code, exit::OK);
    assert!(text.contains("picture of the window (20x10): /tmp/pane.png"), "{text}");
}
