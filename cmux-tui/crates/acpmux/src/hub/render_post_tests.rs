#![cfg(acpmux_tests_hub)]
//! `_acpmux/render_post` (`server/methods/render_post.rs`): the page lands in the named chat's
//! journal as a transcript record a chat client reads, and in no other chat.

use super::*;
use crate::server::methods::render_post::{KIND, record};

fn hub_with(chats: &[&str]) -> Arc<Hub> {
    let cfg: crate::config::Config =
        serde_json::from_value(json!({"store": {"mode": "memory"}})).unwrap();
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    for id in chats {
        let meta: SessionMeta = serde_json::from_value(json!({
            "schema": META_SCHEMA, "id": id, "name": id, "harness": "claude", "cwd": "/w",
            "status": "idle", "createdAt": 1, "updatedAt": 1,
        }))
        .unwrap();
        hub.store.save(&meta).unwrap();
        let session = hub.make_session(meta);
        hub.sessions.lock().unwrap().insert((*id).to_owned(), session);
    }
    hub
}

fn cards(hub: &Hub, id: &str) -> Vec<Value> {
    let filter = EventFilter::parse(Some(&json!(["transcript"]))).unwrap();
    let page = hub.events_page(id, 0, None, 100, None, false, &filter).unwrap();
    page.events.into_iter().filter(|r| r.dir == "mux" && r.kind == KIND).map(|r| r.msg).collect()
}

#[test]
fn a_posted_page_lands_in_the_named_chat_as_a_transcript_record() {
    let hub = hub_with(&["leo", "other"]);
    let msg = record("<!doctype html><p>card</p>", Some("Rollback list")).unwrap();
    let session = hub.resolve("leo").unwrap();
    hub.append(&session, "mux", KIND, msg.clone());
    assert_eq!(cards(&hub, "leo"), vec![msg]);
    assert!(cards(&hub, "other").is_empty(), "only the named chat gets the card");
    assert!(paging::TRANSCRIPT_MUX_KINDS.contains(&KIND));
}
