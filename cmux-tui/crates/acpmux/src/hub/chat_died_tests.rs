use super::*;
use crate::generic_goal::{GoalRequest, new_goal};
use crate::goal::GoalStatus;

fn meta() -> SessionMeta {
    let mut m: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "c1", "name": "lane-a", "harness": "claude",
        "cwd": "/tmp", "status": "idle", "createdAt": 1,
        // 2026-11-29T10:42:00Z
        "updatedAt": 1_795_948_920_000u64,
    }))
    .unwrap();
    m.family = Some("claude".to_owned());
    m.goal = Some(new_goal(
        &GoalRequest {
            objective: "ship the notice".to_owned(),
            done_when: "merged".to_owned(),
            token_budget: None,
            time_budget_minutes: None,
        },
        1,
    ));
    m
}

/// A chat closed with acpmux's goal still running owes one `closed_undone` notice; a done goal,
/// another harness's goal, or none owes nothing.
#[test]
fn only_a_running_generic_goal_owes_the_notice() {
    let mut m = meta();
    assert!(owes_notice(&m));
    m.goal.as_mut().unwrap().status = GoalStatus::Done;
    assert!(!owes_notice(&m));
    m.goal.as_mut().unwrap().status = GoalStatus::Running;
    m.goal.as_mut().unwrap().provider = crate::goal::GoalProvider::Codex;
    assert!(!owes_notice(&m));
    m.goal = None;
    assert!(!owes_notice(&m));
}

/// It goes to the owner (the lane link's parent, else the meta's parent link) and the goal's
/// readback address, each once, never to the chat itself.
#[test]
fn the_notice_goes_to_the_owner_and_the_readback_once() {
    let mut m = meta();
    assert!(targets(&m, None).is_empty());
    m.created_by =
        Some(serde_json::from_value(json!({"kind": "agent", "session": "boss"})).unwrap());
    assert_eq!(targets(&m, None), vec!["boss".to_owned()]);
    assert_eq!(targets(&m, Some("lead".to_owned())), vec!["lead".to_owned()]);
    m.goal.as_mut().unwrap().extra.insert(READBACK.to_owned(), json!("reader"));
    assert_eq!(targets(&m, None), vec!["boss".to_owned(), "reader".to_owned()]);
    m.goal.as_mut().unwrap().extra.insert(READBACK.to_owned(), json!("boss"));
    assert_eq!(targets(&m, None), vec!["boss".to_owned()]);
    assert_eq!(targets(&m, Some("c1".to_owned())), vec!["boss".to_owned()]);
}

/// The body is the design doc's: name (address) died: cause, the topic and last turn, then the
/// revive command; the prompt id is the same for every try of one close.
#[test]
fn the_body_names_the_chat_its_last_turn_and_how_to_revive_it() {
    let mut m = meta();
    m.tags.insert(
        "topic".to_owned(),
        crate::store::Tag { value: "autocloud".to_owned(), expires_at: None },
    );
    m.preview = Some("pushed   the\nfix".to_owned());
    let b = body(&m, CLOSED_UNDONE);
    assert_eq!(
        b,
        "cmux.chat.died/v1  lane-a (cmux://agent/claude/c1) died: closed_undone\n\
         topic autocloud · last turn 10:42Z \"pushed the fix\" · goal \"ship the notice\"\n\
         next: cmux chat revive cmux://agent/claude/c1"
    );
    assert_eq!(prompt_id(&m), prompt_id(&m.clone()));
}
