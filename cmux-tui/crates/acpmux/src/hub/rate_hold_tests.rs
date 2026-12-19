use super::*;
use crate::config::{Config, StoreMode};
use std::path::Path;

async fn chat() -> (Arc<Hub>, Arc<Session>) {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let cfg = json!({"harnesses": {"fake": {"argv": ["python3", fake]}}, "defaultHarness": "fake"});
    let mut cfg: Config = serde_json::from_value(cfg).unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let session = hub.new_session(req).await.unwrap();
    (hub, session)
}

/// A prompt queued in `session` while it waits, as a restart reads it back.
fn queue_one(hub: &Hub, session: &Arc<Session>) {
    let record = json!({"text": "queued", "client": "test", "promptId": "p-queued",
        "turnId": "t-queued", "prompt": [{"type": "text", "text": "queued"}], "control": "local",
        "trustGate": false});
    hub.append(session, "mux", "queued", record);
    hub.restore_queue(session);
    assert_eq!(session.queue().len(), 1, "queued");
}

#[test]
fn the_backoff_doubles_from_its_base_up_to_half_an_hour() {
    let waits: Vec<u64> = (1..=8).map(|n| backoff_ms(n, MIN_HOLD_MS) / 1000).collect();
    assert_eq!(waits, [60, 120, 240, 480, 960, 1800, 1800, 1800]);
    assert_eq!(backoff_ms(0, MIN_HOLD_MS), MIN_HOLD_MS);
    assert_eq!(backoff_ms(u32::MAX, MIN_HOLD_MS), MAX_HOLD_MS);
    assert_eq!(backoff_ms(3, 20), 80);
}

#[test]
fn the_base_is_the_continuations_minute() {
    assert_eq!(backoff_base(&[10_000, 60_000, 300_000, 1_200_000]), 60_000);
    assert_eq!(backoff_base(&[25]), 25);
    assert_eq!(backoff_base(&[]), MIN_HOLD_MS);
}

#[test]
fn the_park_line_says_how_to_go_on() {
    let line = park_line("claude-sr2-coord", 6, Some(334_751), false);
    assert_eq!(
        line,
        "acpmux: claude-sr2-coord is waiting out the rate limit: its last 6 turns failed on \
             it (HTTP 429), context 334K tokens. It is parked with its queue kept and tries \
             again by itself every half hour (compacted first); `acpmux retry claude-sr2-coord` \
             or the person's own prompt sends it on now."
    );
}

/// Review of #77642 at bd3939bf, 2, as the review at 911b9216 corrected it: the strikes that park
/// the chat on a new cut turn drop the old turn's refusal ([`RateHold::alone`]), and the queue that
/// goes on at the retry carries the new turn's words. The old turn's continuation that waits on
/// the hold stays, and goes on at the retry.
#[tokio::test]
async fn a_park_for_a_new_cut_turn_keeps_the_waiting_continuation_and_drops_the_refusal() {
    for refused in [false, true] {
        let (hub, session) = chat().await;
        hub.hold_for_rate_limit(&session, "old", now_ms() + 600_000, true);
        if refused {
            assert!(!session.rate_hold.alone("old"), "before its reset");
        }
        session.rate_hold.lock().strikes = PARK_AFTER - 1;
        assert!(hub.hold_at_failure(&session, "new", "HTTP 429", None), "{refused}: not parked");
        if refused {
            queue_one(&hub, &session);
        }
        let unparked = hub.unpark_rate_hold(&session, "retry");
        let goes_on = matches!(unparked, Some(Unparked::Continues(_)));
        assert_eq!(goes_on, !refused, "{refused}: whether the waiting continuation goes on");
        if refused {
            assert!(!Hub::rate_held(&session), "the hold outlived the retry");
        }
        let words = session.rate_note.lock().unwrap().is_some();
        assert_eq!(words, refused, "{refused}: what queued carries the new turn's words");
        hub.shutdown_all().await;
    }
}

/// Review of #77642 at 911b9216, 2: a background turn's sixth strike parks the chat while the
/// continuation of its cut turn waits on the hold. The park's backoff lift takes it back, and
/// that continuation goes on; cleared at the park, it waited for good (a dead chat).
#[tokio::test]
async fn a_background_turns_strike_park_leaves_the_waiting_continuation_to_go_on() {
    let (hub, session) = chat().await;
    let wake = Arc::new(tokio::sync::Notify::new());
    let waits = {
        let (hub, session, wake) = (hub.clone(), session.clone(), wake.clone());
        let until = now_ms() + 600_000;
        tokio::spawn(async move { hub.wait_rate_hold(&session, "old", until, &wake).await })
    };
    for _ in 0..1000 {
        if session.rate_hold.lock().continuation {
            break;
        }
        tokio::task::yield_now().await;
    }
    assert!(session.rate_hold.lock().continuation, "the continuation never waited");
    session.rate_hold.lock().strikes = PARK_AFTER - 1;
    assert!(hub.hold_at_failure(&session, "bg", "HTTP 429", None), "the strike parks it");
    hub.unpark_rate_hold(&session, "backoff");
    let came = tokio::time::timeout(Duration::from_secs(5), waits).await;
    let came = came.expect("the old turn's continuation never went on").unwrap();
    assert!(came, "its wait ended without its deadline");
    hub.shutdown_all().await;
}

/// Review of #77642 at bd3939bf, 3: a retry that takes back a parked chat whose continuation was
/// refused unsent answers "the queue": no turn carries that continuation's words.
#[tokio::test]
async fn a_retry_after_a_refused_continuation_answers_the_queue_alone() {
    for refused in [false, true] {
        let (hub, session) = chat().await;
        hub.hold_for_rate_limit(&session, "cut", now_ms() + 600_000, true);
        hub.park_at_stop(&session, refused);
        if refused {
            assert!(!session.rate_hold.alone("cut"), "parked: no reset");
        }
        queue_one(&hub, &session);
        let answered = hub.retry_rate_gate(&session, true).unwrap().expect("taken back");
        let want = if refused { "the queue" } else { "the queue (rate-limit continuation)" };
        assert_eq!(answered["promptId"], want, "refused: {refused}");
        hub.shutdown_all().await;
    }
}
