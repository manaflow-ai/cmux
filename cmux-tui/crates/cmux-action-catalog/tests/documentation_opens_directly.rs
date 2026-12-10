//! cmux Documentation opens cmux.com/docs at once (Lawrence, 2026-12-07: "cmd shift p docs should
//! just take us to cmux.com/docs without weird search stuff"). Its `topic` stays for the CLI but is
//! optional, so the palette and the Help menu never ask for one.
use cmux_action_catalog::find;

#[test]
fn documentation_asks_for_no_topic() {
    let docs = find("help.documentation").expect("cmux Documentation");
    let topic = docs.arguments.iter().find(|a| a.name == "topic").expect("topic");
    assert!(!topic.required, "a required topic makes the palette push a Topic text page");
    assert!(!topic.asked_in_palette, "the palette never asks for a docs topic");
    assert!(docs.arguments.iter().all(|a| !a.required && !a.asked_in_palette));
    assert_eq!(docs.title.en, "cmux Documentation", "no ellipsis: the row asks for nothing more");
}
