use serde_json::{Map, Value, json};

use super::*;

fn args(value: Value) -> Map<String, Value> {
    value.as_object().cloned().unwrap_or_default()
}

#[test]
fn the_persons_words_match_whole_words_whatever_the_case_punctuation_or_line_breaks() {
    let prompt = "Hey — could you OPEN Notes,\nand write “milk” there? Thanks";
    assert!(quoted_in("open notes, and write milk", prompt));
    assert!(quoted_in("\"could you open Notes\"", prompt));
    assert!(!quoted_in("open safari", prompt));
    // Part of a word is no match, and too little is no request.
    assert!(!quoted_in("ote", prompt));
    assert!(!quoted_in("a", "a b c"));
    assert!(!quoted_in("  ", prompt));
    assert!(quoted_in("yes", "Yes, go ahead."));
}

#[test]
fn only_status_and_list_machines_run_without_a_request() {
    for tool in cmux_computer_use::tools::TOOLS {
        let free = ["status", "list_machines"].contains(&tool.name);
        assert_eq!(!tools::needs_person_ask(tool.name), free, "{}", tool.name);
        let schema = tool.schema();
        assert_eq!(
            schema["properties"][tools::PERSON_ASKED_ARG].is_object(),
            !free,
            "{}",
            tool.name
        );
        let required = schema["required"].as_array().cloned().unwrap_or_default();
        assert!(!required.contains(&json!(tools::PERSON_ASKED_ARG)), "{}", tool.name);
    }
}

#[test]
fn a_grant_holds_for_its_prompt_only() {
    let gate = Gate::with_recheck(std::time::Duration::ZERO);
    let first = || PersonPrompt::Known(Some("please click Save in TextEdit".into()));
    let mut call = args(json!({"person_asked": "click Save", "x": 1}));
    assert!(gate.check("click", &mut call, first).is_ok());
    assert_eq!(call, args(json!({"x": 1})));
    assert!(gate.check("click", &mut args(json!({})), first).is_ok());
    let next = || PersonPrompt::Known(Some("ok, what next?".into()));
    assert!(gate.check("click", &mut args(json!({})), next).is_err());
    // The free tools never read the prompt.
    assert!(
        gate.check("status", &mut args(json!({})), || panic!("status reads no prompt")).is_ok()
    );
}

#[test]
fn hosts_answers_parse() {
    let list = json!({"agents": [
        {"terminal_id": "term_a", "last_prompt_text": "take a screenshot"},
        {"terminal_id": "term_b", "last_prompt_text": null},
        {"terminal_id": "term_c"},
    ]});
    assert_eq!(
        from_agent_list(&list, "term_a"),
        PersonPrompt::Known(Some("take a screenshot".into()))
    );
    assert_eq!(from_agent_list(&list, "term_b"), PersonPrompt::Known(None));
    assert_eq!(from_agent_list(&list, "term_c"), PersonPrompt::Unknown);
    assert_eq!(from_agent_list(&list, "term_z"), PersonPrompt::Unknown);
    assert_eq!(from_agent_list(&json!({}), "term_a"), PersonPrompt::Unknown);
    assert_eq!(
        from_info(&json!({"personPrompt": "hi there"})),
        PersonPrompt::Known(Some("hi there".into()))
    );
    assert_eq!(from_info(&json!({"personPrompt": null})), PersonPrompt::Known(None));
    assert_eq!(from_info(&json!({})), PersonPrompt::Unknown);
    assert_eq!(terminal_of("terminal:term_a:4242"), Some("term_a"));
    assert_eq!(terminal_of("chat-1"), None);
    assert_eq!(kept(&"x".repeat(KEPT_CHARS + 5)).len(), KEPT_CHARS);
}

/// Within [`RECHECK`] a grant holds without a read; a refusal is never remembered.
#[test]
fn a_fresh_grant_skips_the_read_and_a_refusal_is_never_kept() {
    let gate = Gate::default();
    let asked = || PersonPrompt::Known(Some("open Calculator please".into()));
    assert!(gate.check("list_windows", &mut args(json!({})), asked).is_err());
    assert!(gate.check("list_windows", &mut args(json!({})), asked).is_err(), "still refused");
    let mut call = args(json!({"person_asked": "open Calculator"}));
    assert!(gate.check("launch_app", &mut call, asked).is_ok());
    let unread = || -> PersonPrompt { panic!("a fresh grant reads nothing") };
    assert!(gate.check("screenshot", &mut args(json!({})), unread).is_ok());
}
