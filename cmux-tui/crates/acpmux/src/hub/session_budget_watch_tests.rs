use super::{HELD_MAX, hold, take_held};
use crate::hub::Hub;
use crate::store::{MemoryStore, SessionMeta};
use serde_json::json;

/// A held notice rides the next prompt once, and a chat holds at most `HELD_MAX`, newest kept.
#[test]
fn a_held_notice_rides_the_next_prompt_once() {
    let id = "s-budget-held-test";
    assert_eq!(take_held(id), None);
    for n in 0..HELD_MAX + 2 {
        hold(id, format!("notice {n}"));
    }
    let text = take_held(id).expect("held");
    assert!(!text.contains("notice 0") && !text.contains("notice 1"), "{text}");
    assert!(text.starts_with("notice 2") && text.ends_with(&format!("notice {}", HELD_MAX + 1)));
    assert_eq!(take_held(id), None, "taken once");
}

/// Store-budget warnings are daemon housekeeping: `session_store_warn` logs only and never injects
/// a warning card into the chat transcript or queues held next-prompt context.
#[test]
fn store_budget_warning_stays_out_of_transcript_and_held_context() {
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let hub = Hub::new(cfg, Box::new(MemoryStore::default()));
    let id = "s-store-budget-no-transcript";
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA,
        "id": id,
        "name": "test",
        "harness": "codex",
        "cwd": "/tmp",
        "status": "idle",
        "createdAt": 1,
        "updatedAt": 2,
    }))
    .unwrap();
    hub.store.save(&meta).unwrap();
    let before = hub.store.events(id, 0, usize::MAX).unwrap().len();

    hub.session_store_warn(id, 512 << 20);

    assert_eq!(take_held(id), None, "store budget warning must not queue held prompt context");
    let after = hub.store.events(id, 0, usize::MAX).unwrap().len();
    assert_eq!(after, before, "store budget warning must not append to the chat transcript");
}
