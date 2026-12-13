//! A chat new here whose move a stop cut before its receipt (`transfer_move_in.rs`
//! `recover_unreceipted_moves`): the next start removes the copy, so the chat lives only on the
//! source, which the target's "no such move" thaws; one whose receipt landed stays.

use super::*;

fn chat(hub: &Hub, id: &str, receipt: Option<&str>) {
    let meta = json!({
        "schema": crate::store::META_SCHEMA, "id": id, "name": format!("chat {id}"),
        "harness": "claude", "cwd": "/tmp", "status": "idle", "createdAt": 1,
        "updatedAt": 1, "lastSeq": 2, "eventCount": 2,
    });
    hub.store.save(&serde_json::from_value(meta).unwrap()).unwrap();
    let record = |seq, kind: &str, msg| EventRecord {
        seq,
        at: 1,
        dir: "mux".into(),
        kind: kind.into(),
        msg,
        ..Default::default()
    };
    hub.store.append(id, &record(1, "imported", json!({}))).unwrap();
    if let Some(transfer_id) = receipt {
        let msg = json!({"transferId": transfer_id});
        hub.store.append(id, &record(2, "transferred_in", msg)).unwrap();
    }
    hub.store.close_log(id);
}

#[test]
fn a_start_removes_a_moved_in_copy_whose_receipt_never_landed() {
    let dir = tempfile::tempdir().unwrap();
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Local;
    let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, dir.path()).unwrap());
    let (cut, landed, local) = (
        uuid::Uuid::now_v7().to_string(),
        uuid::Uuid::now_v7().to_string(),
        uuid::Uuid::now_v7().to_string(),
    );
    chat(&hub, &cut, None);
    chat(&hub, &landed, Some("t-landed"));
    chat(&hub, &local, None);
    // The finishes held their markers when the daemon died: no drop ran.
    std::mem::forget(hub.mark_move_in(&cut, &json!("t-cut")).unwrap());
    std::mem::forget(hub.mark_move_in(&landed, &json!("t-landed")).unwrap());
    let exists = |id: &str| hub.store.session_path(id).unwrap().exists();
    let marker = |id: &str| {
        let root = hub.store.session_path(id).unwrap().parent().unwrap().to_path_buf();
        root.join(format!(".{id}.move-in"))
    };
    assert!(marker(&cut).exists() && exists(&cut));

    hub.recover_transfers_in();
    assert!(!exists(&cut), "a move cut before its receipt left a second live copy here");
    assert!(exists(&landed), "a move whose receipt landed lost its chat");
    assert!(exists(&local), "a chat no move marked went");
    assert!(!marker(&cut).exists() && !marker(&landed).exists());
}

#[test]
fn a_finish_that_answers_drops_its_marker() {
    let dir = tempfile::tempdir().unwrap();
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Local;
    let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, dir.path()).unwrap());
    let id = uuid::Uuid::now_v7().to_string();
    chat(&hub, &id, None);
    drop(hub.mark_move_in(&id, &json!("t")).unwrap());
    hub.recover_transfers_in();
    assert!(hub.store.session_path(&id).unwrap().exists(), "an answered finish's chat went");
}
