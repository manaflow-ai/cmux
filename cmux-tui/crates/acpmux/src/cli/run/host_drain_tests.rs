use super::*;

#[test]
fn to_is_auto_or_another_machine() {
    assert_eq!(to_of("auto", "old").unwrap(), hd::To::Auto);
    assert_eq!(to_of("", "old").unwrap(), hd::To::Auto);
    assert_eq!(to_of("new", "old").unwrap(), hd::To::Peer("new".into()));
    assert!(to_of("old", "old").unwrap_err().to_string().contains("being emptied"));
}

#[test]
fn only_a_chat_with_something_running_is_asked_what_a_move_interrupts() {
    assert!(!asks(&json!({"bgTasksRunning": 0, "workingBelow": false})));
    assert!(asks(&json!({"bgTasksRunning": 1})));
    assert!(asks(&json!({"workingBelow": true})));
    assert!(asks(&json!({"subagentsRunning": 1})));
}

#[test]
fn an_answer_is_kept_only_when_it_names_the_interrupts_schema() {
    assert!(interrupts_of(json!({"schema": "acpmux.move-interrupts.v1", "lines": []})).is_some());
    assert!(interrupts_of(json!({"schema": "other"})).is_none());
    assert!(interrupts_of(json!({})).is_none());
}
