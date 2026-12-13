use super::*;
use crate::store::{CreatedBy, CreatorKind};

/// A chat an agent opened for the person starts as the person's (cmux#74099); one it did not
/// stays its own, and the person's own chat is theirs either way.
#[test]
fn an_agents_chat_starts_as_the_persons_only_when_opened_for_them() {
    let agent = CreatedBy {
        kind: CreatorKind::Agent,
        workspace: None,
        session: Some("chief".to_owned()),
        by: None,
        via: None,
    };
    assert!(!starts_as_persons(Some(&agent), false, false));
    assert!(starts_as_persons(Some(&agent), false, true));
    let person = CreatedBy {
        kind: CreatorKind::Person,
        workspace: None,
        session: None,
        by: None,
        via: None,
    };
    assert!(starts_as_persons(Some(&person), false, false));
}
