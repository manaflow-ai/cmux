use super::*;
use serde_json::json;
use std::sync::Arc;
use std::time::Duration;

fn link() -> CodexLink {
    let (inbound, _received) = mpsc::channel(1);
    CodexLink {
        tr: crate::codex_app_server::translator_for_person(false),
        inbound,
        order: Mutex::new(()),
        turns: super::codex_turn::Turns::default(),
    }
}

#[tokio::test]
async fn matching_completion_clears_active_turn_and_releases_waiter() {
    let link = Arc::new(link());
    link.turns.observe(&json!({
        "method": "turn/started",
        "params": {"threadId": "thread", "turn": {"id": "turn"}}
    }));
    let expected = link.turns.active_turn().expect("turn/started records the active turn");
    let waiting = {
        let link = link.clone();
        let expected = expected.clone();
        tokio::spawn(async move {
            link.turns
                .wait_for_completion_until(
                    &expected,
                    tokio::time::Instant::now() + Duration::from_secs(1),
                )
                .await
        })
    };
    tokio::task::yield_now().await;

    link.turns.observe(&json!({
        "method": "turn/completed",
        "params": {"threadId": "thread", "turn": {"id": "turn", "status": "interrupted"}}
    }));

    assert!(waiting.await.unwrap());
    assert_eq!(link.turns.active_turn(), None);
}

#[tokio::test]
async fn unrelated_completion_does_not_release_reconciliation() {
    let link = Arc::new(link());
    link.turns.observe(&json!({
        "method": "turn/started",
        "params": {"threadId": "thread", "turn": {"id": "turn"}}
    }));
    let expected = link.turns.active_turn().unwrap();
    let waiting = {
        let link = link.clone();
        let expected = expected.clone();
        tokio::spawn(async move {
            link.turns
                .wait_for_completion_until(
                    &expected,
                    tokio::time::Instant::now() + Duration::from_millis(40),
                )
                .await
        })
    };
    tokio::task::yield_now().await;

    link.turns.observe(&json!({
        "method": "turn/completed",
        "params": {"threadId": "thread", "turn": {"id": "other", "status": "completed"}}
    }));

    assert!(!waiting.await.unwrap());
    assert_eq!(link.turns.active_turn(), Some(expected));
}

#[test]
fn resume_restores_an_in_progress_turn() {
    let link = link();
    link.turns.register_line(&json!({"id": 1, "method": "thread/resume"}));
    link.turns.observe(&json!({
        "id": 1,
        "result": {
            "thread": {
                "id": "thread",
                "turns": [
                    {"id": "done", "status": "completed"},
                    {"id": "turn", "status": "in_progress"}
                ]
            }
        }
    }));

    assert_eq!(link.turns.active_turn(), Some(("thread".into(), "turn".into())));
}

#[test]
fn unrelated_thread_result_does_not_restore_an_active_turn() {
    let link = link();
    link.turns.observe(&json!({
        "method": "turn/started",
        "params": {"threadId": "thread", "turn": {"id": "turn"}}
    }));
    let expected = link.turns.active_turn();
    link.turns.register_line(&json!({"id": 1, "method": "thread/start"}));

    link.turns.observe(&json!({
        "id": 1,
        "result": {
            "thread": {
                "id": "thread",
                "turns": [{"id": "replacement", "status": "in_progress"}]
            }
        }
    }));

    assert_eq!(link.turns.active_turn(), expected);
}

#[tokio::test]
async fn completion_wait_times_out_with_the_active_turn_visible() {
    let link = link();
    link.turns.observe(&json!({
        "method": "turn/started",
        "params": {"threadId": "thread", "turn": {"id": "turn"}}
    }));
    let expected = link.turns.active_turn().unwrap();

    assert!(
        !link
            .turns
            .wait_for_completion_until(
                &expected,
                tokio::time::Instant::now() + Duration::from_millis(20),
            )
            .await
    );
    assert_eq!(link.turns.active_turn(), Some(expected));
}

/// The translator numbers the app-server's requests itself: a response is matched to the
/// request line written to the app-server, never to an ACP request that shares its id.
#[test]
fn resume_is_matched_by_the_app_server_request_id() {
    let link = link();
    link.turns.register_line(&json!({"id": 3, "method": "session/load"}));
    link.turns.register_line(&json!({"id": 7, "method": "thread/resume"}));
    let resumed = |id: i64| {
        json!({"id": id, "result": {"thread": {
            "id": "thread", "turns": [{"id": "turn", "status": "inProgress"}]
        }}})
    };
    link.turns.observe(&resumed(3));
    assert_eq!(link.turns.active_turn(), None);
    link.turns.observe(&resumed(7));
    assert_eq!(link.turns.active_turn(), Some(("thread".into(), "turn".into())));
}
