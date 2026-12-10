use super::*;
use std::cell::{Cell, RefCell};

fn params(action: &str) -> Value {
    json!({"action": action, "cli": true, "wait": true, "idempotency_key": "mutation-1",
           "args": {"target": "tab:t1"}})
}

fn in_progress() -> Value {
    json!({"code": "timeout", "message": "timed out",
           "data": {"not_run": false, "state": "in_progress", "idempotency_key": "mutation-1"}})
}

#[test]
fn only_a_keyed_move_that_is_not_a_join_waits() {
    assert!(waits("action.run", &params("cloud move")));
    assert!(waits("action.run", &params("cloud bring-back")));
    assert!(!waits("action.run", &params("cloud pause-machine")));
    assert!(!waits("action.run", &join_params(&params("cloud move"))));
    assert!(!waits("workspace.list", &params("cloud move")));
    let mut unkeyed = params("cloud move");
    unkeyed.as_object_mut().unwrap().remove("idempotency_key");
    assert!(!waits("action.run", &unkeyed));
}

#[test]
fn a_join_keeps_the_key_and_asks_only_to_join() {
    let again = join_params(&params("cloud move"));
    assert_eq!(again["idempotency_key"], "mutation-1");
    assert_eq!(again["join_only"], true);
}

/// The walk-through's move: the app's wait ends at 40 s while the move goes on; the CLI joins it
/// and ends with the move's own answer, having asked to join, never to run again.
#[test]
fn a_move_past_the_apps_40_s_ends_with_its_own_answer() {
    let asks = Cell::new(0);
    let waited = Cell::new(false);
    let answer = settle(
        Err(in_progress()),
        MOVE_LIMIT,
        Instant::now(),
        Instant::now,
        |_| {},
        || waited.set(true),
        || {
            asks.set(asks.get() + 1);
            Ok(if asks.get() < 2 { Err(in_progress()) } else { Ok(json!({"moved": true})) })
        },
    )
    .unwrap();
    assert_eq!(answer, Ok(json!({"moved": true})));
    assert_eq!(asks.get(), 2);
    assert!(waited.get());
}

#[test]
fn a_move_that_fails_while_joined_says_why() {
    let failed = json!({"code": "cloud.move.failed", "message": "the copy stopped: no space left"});
    let answer = settle(
        Err(in_progress()),
        MOVE_LIMIT,
        Instant::now(),
        Instant::now,
        |_| {},
        || {},
        || Ok(Err(failed.clone())),
    )
    .unwrap();
    assert_eq!(answer, Err(failed));
}

#[test]
fn an_answer_that_is_not_still_going_is_kept_as_is() {
    let refused = json!({"code": "unavailable", "data": {"state": "not_run", "not_run": true}});
    let asked = Cell::new(false);
    let answer = settle(
        Err(refused.clone()),
        MOVE_LIMIT,
        Instant::now(),
        Instant::now,
        |_| {},
        || panic!("no wait for a refusal"),
        || {
            asked.set(true);
            Ok(Ok(json!({})))
        },
    )
    .unwrap();
    assert_eq!(answer, Err(refused));
    assert!(!asked.get());
    let done = settle(
        Ok(json!({"moved": true})),
        MOVE_LIMIT,
        Instant::now(),
        Instant::now,
        |_| {},
        || {},
        || panic!("no join for a finished move"),
    )
    .unwrap();
    assert_eq!(done, Ok(json!({"moved": true})));
}

#[test]
fn an_app_that_cannot_join_answers_the_first_timeout() {
    let unknown = json!({"code": "idempotency_unknown", "message": "No active or finished run"});
    let answer = settle(
        Err(in_progress()),
        MOVE_LIMIT,
        Instant::now(),
        Instant::now,
        |_| {},
        || {},
        || Ok(Err(unknown.clone())),
    )
    .unwrap();
    assert_eq!(answer, Err(in_progress()));
}

#[test]
fn past_the_limit_the_move_is_unfinished_and_goes_on() {
    let start = Instant::now();
    let clock = RefCell::new(start);
    let answer = settle(
        Err(in_progress()),
        Duration::from_secs(60),
        start,
        || *clock.borrow(),
        |gap| *clock.borrow_mut() += gap,
        || {},
        || {
            *clock.borrow_mut() += Duration::from_secs(40);
            Ok(Err(in_progress()))
        },
    )
    .unwrap();
    let error = answer.unwrap_err();
    assert_eq!(error["code"], "cloud.move.unfinished");
    assert_eq!(error["data"]["state"], "in_progress");
    assert_eq!(error["data"]["idempotency_key"], "mutation-1");
}

#[test]
fn the_note_names_the_direction() {
    assert!(note(&params("cloud move")).starts_with("Moving the chat to Cloud"));
    assert!(note(&params("cloud bring-back")).starts_with("Bringing the chat back"));
}

#[test]
fn the_start_note_names_the_direction_before_any_answer() {
    assert!(start_note(&params("cloud move")).starts_with("Moving the chat to Cloud: started"));
    assert!(start_note(&params("cloud bring-back")).starts_with("Bringing the chat back"));
}

/// 2026-12-07: a Bring Back whose joins the app answered at once ended 40 s after it began
/// with "still going after 20 minutes". Joins that come back at once are paced, so the wait lasts
/// its limit, and the answer names the time it really took.
#[test]
fn joins_answered_at_once_are_paced_and_the_answer_names_the_real_time() {
    let start = Instant::now();
    let clock = RefCell::new(start + Duration::from_secs(40));
    let asks = Cell::new(0);
    let answer = settle(
        Err(in_progress()),
        Duration::from_secs(60),
        start,
        || *clock.borrow(),
        |gap| *clock.borrow_mut() += gap,
        || {},
        || {
            asks.set(asks.get() + 1);
            Ok(Err(in_progress()))
        },
    )
    .unwrap();
    let error = answer.unwrap_err();
    assert_eq!(error["code"], "cloud.move.unfinished");
    assert_eq!(asks.get(), 30, "one join per ASK_GAP for the whole limit");
    assert_eq!(error["data"]["elapsedMs"], 100_000);
    let message = error["message"].as_str().unwrap();
    assert!(message.starts_with("the move is still going after 100 s;"), "{message}");
}

#[test]
fn the_unfinished_answer_reads_minutes_past_two() {
    let error = unfinished(&in_progress(), Duration::from_secs(20 * 60 + 41));
    assert!(
        error["message"].as_str().unwrap().starts_with("the move is still going after 20 min;")
    );
}
