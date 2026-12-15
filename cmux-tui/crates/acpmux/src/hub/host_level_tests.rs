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

/// When the host is overloaded, unshown idle chats shed quickly (`LOAD_IDLE`), while a chat
/// currently shown on the person's screen keeps its normal idle period.
#[test]
fn load_idle_period_sheds_unshown_chats_and_keeps_shown_chats() {
    let normal = std::time::Duration::from_secs(120);
    assert_eq!(load_idle_period(normal, true, false), LOAD_IDLE);
    assert_eq!(load_idle_period(normal, true, true), normal);
    assert_eq!(load_idle_period(normal, false, false), normal);
    assert_eq!(load_idle_period(normal, false, true), normal);
    let shorter = std::time::Duration::from_secs(5);
    assert_eq!(load_idle_period(shorter, true, false), shorter);
}
