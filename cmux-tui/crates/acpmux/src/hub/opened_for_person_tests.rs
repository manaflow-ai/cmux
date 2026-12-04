use super::*;
use crate::store::{CreatedBy, CreatorKind};

/// `openedForPerson` is a boolean, honored only from this machine: a Web or peer connection's
/// ask is dropped, never an error, so a forwarded start still starts.
#[test]
fn the_ask_is_a_boolean_honored_only_from_this_machine() {
    let asks = json!({FIELD: true});
    assert!(requested(Some(&asks), true).unwrap());
    assert!(!requested(Some(&asks), false).unwrap());
    assert!(!requested(Some(&json!({FIELD: false})), true).unwrap());
    assert!(!requested(Some(&json!({FIELD: null})), true).unwrap());
    assert!(!requested(Some(&json!({})), true).unwrap());
    assert!(!requested(None, true).unwrap());
    assert!(requested(Some(&json!({FIELD: "yes"})), true).is_err());
}

/// A chat an agent opened for the person starts as the person's; one it did not stays its own.
#[test]
fn an_agents_chat_starts_as_the_persons_only_when_opened_for_them() {
    let agent =
        CreatedBy { kind: CreatorKind::Agent, workspace: None, session: Some("chief".to_owned()) };
    assert!(!starts_as_persons(Some(&agent), false, false));
    assert!(starts_as_persons(Some(&agent), false, true));
    let person = CreatedBy { kind: CreatorKind::Person, workspace: None, session: None };
    assert!(starts_as_persons(Some(&person), false, false));
}
