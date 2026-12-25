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

fn durable_meta(id: &str, agent: &str) -> SessionMeta {
    serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA,
        "id": id,
        "name": format!("durable {id}"),
        "harness": "cmux-harness",
        "cwd": "/tmp",
        "agentSessionId": agent,
        "status": "idle",
        "createdAt": 1,
        "updatedAt": 1,
        "lastSeq": 1,
        "eventCount": 1,
    }))
    .unwrap()
}

fn event(seq: u64, dir: &str, kind: &str, msg: Value) -> EventRecord {
    EventRecord { seq, at: 1, dir: dir.into(), kind: kind.into(), msg, ..Default::default() }
}

#[test]
fn an_agent_authored_transferred_in_does_not_keep_an_unreceipted_move_in() {
    let dir = tempfile::tempdir().unwrap();
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Local;
    let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, dir.path()).unwrap());
    let (spoofed, landed) = (uuid::Uuid::now_v7().to_string(), uuid::Uuid::now_v7().to_string());
    chat(&hub, &spoofed, None);
    hub.store
        .append(&spoofed, &event(2, "in", "transferred_in", json!({"transferId": "t-spoof"})))
        .unwrap();
    hub.store.close_log(&spoofed);
    chat(&hub, &landed, Some("t-landed"));

    std::mem::forget(hub.mark_move_in(&spoofed, &json!("t-spoof")).unwrap());
    std::mem::forget(hub.mark_move_in(&landed, &json!("t-landed")).unwrap());
    let exists = |id: &str| hub.store.session_path(id).unwrap().exists();

    hub.recover_transfers_in();
    assert!(
        !exists(&spoofed),
        "agent-authored transferred_in must not keep an unreceipted move-in copy"
    );
    assert!(exists(&landed), "daemon-authored transferred_in must keep the landed chat");
}

#[test]
fn an_agent_authored_transferred_in_does_not_commit_a_staged_replacement() {
    let dir = tempfile::tempdir().unwrap();
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Local;
    let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, dir.path()).unwrap());
    let sessions = hub.store.session_path("probe").unwrap().parent().unwrap().to_path_buf();

    let setup = |id: &str, agent: &str, transfer_id: &str, receipt_dir: &str| {
        let meta = durable_meta(id, agent);
        let backup = sessions.join(format!(".{id}.replacement-backup"));
        std::fs::create_dir_all(backup.join("events")).unwrap();
        std::fs::write(backup.join("session.json"), serde_json::to_vec(&meta).unwrap()).unwrap();
        std::fs::write(backup.join("events").join("000001.ndjson"), "old-backup\n").unwrap();
        hub.store.save(&meta).unwrap();
        hub.store
            .append(
                id,
                &event(1, receipt_dir, "transferred_in", json!({"transferId": transfer_id})),
            )
            .unwrap();
        hub.store.close_log(id);
        let state = backup.with_extension("replacement-state.json");
        let body = json!({
            "id": id,
            "outerId": id,
            "agentId": agent,
            "phase": "staged",
            "transferId": transfer_id,
        });
        std::fs::write(state, body.to_string()).unwrap();
        backup
    };

    let spoofed = uuid::Uuid::now_v7().to_string();
    let committed = uuid::Uuid::now_v7().to_string();
    let spoofed_backup = setup(&spoofed, "agent-0011", "t-stage-spoof", "in");
    let committed_backup = setup(&committed, "agent-0012", "t-stage-real", "mux");

    hub.recover_staged_replacements();

    assert!(!spoofed_backup.exists());
    assert_eq!(
        std::fs::read_to_string(sessions.join(&spoofed).join("events").join("000001.ndjson"))
            .unwrap(),
        "old-backup\n",
        "agent-authored transferred_in must not commit a staged replacement"
    );
    assert!(!committed_backup.exists());
    assert_ne!(
        std::fs::read_to_string(sessions.join(&committed).join("events").join("000001.ndjson"))
            .unwrap(),
        "old-backup\n",
        "daemon-authored transferred_in must keep the committed replacement"
    );
}

#[test]
fn an_agent_authored_transferred_in_does_not_commit_a_staged_durable_marker() {
    let dir = tempfile::tempdir().unwrap();
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Local;
    let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, dir.path()).unwrap());
    let sessions = hub.store.session_path("probe").unwrap().parent().unwrap().to_path_buf();

    let setup = |outer_id: &str, agent_id: &str, transfer_id: &str, receipt_dir: &str| {
        let meta = durable_meta(outer_id, agent_id);
        hub.store.save(&meta).unwrap();
        let outer_dir = sessions.join(outer_id);
        std::fs::create_dir_all(&outer_dir).unwrap();
        std::fs::write(outer_dir.join("session.json"), serde_json::to_vec(&meta).unwrap()).unwrap();
        hub.store
            .append(
                outer_id,
                &event(1, receipt_dir, "transferred_in", json!({"transferId": transfer_id})),
            )
            .unwrap();
        hub.store.close_log(outer_id);
        let agent_dir = sessions.join(agent_id);
        std::fs::create_dir_all(&agent_dir).unwrap();
        let journal = agent_dir.join("journal.ndjson");
        let backup = agent_dir.join("journal.ndjson.transfer-backup");
        std::fs::write(&journal, "new-staged").unwrap();
        std::fs::write(&backup, "old-journal").unwrap();
        let marker = sessions.join(format!(".{agent_id}.durable-transfer-state"));
        let body = json!({
            "phase": "staged",
            "agentId": agent_id,
            "outerId": outer_id,
            "transferId": transfer_id,
            "piFilename": "",
            "replaceDurable": true,
            "hadJournal": true,
            "hadPi": false,
            "journalDirWasPresent": true,
        });
        std::fs::write(&marker, body.to_string()).unwrap();
        (marker, journal, backup)
    };

    let spoofed_id = uuid::Uuid::now_v7().to_string();
    let committed_id = uuid::Uuid::now_v7().to_string();
    let (spoofed_marker, spoofed_journal, spoofed_backup) =
        setup(&spoofed_id, "agent-0013", "t-dur-spoof", "in");
    let (committed_marker, committed_journal, committed_backup) =
        setup(&committed_id, "agent-0014", "t-dur-real", "mux");

    hub.recover_durable_marker(&sessions, &spoofed_marker, "agent-0013");
    hub.recover_durable_marker(&sessions, &committed_marker, "agent-0014");

    assert!(!spoofed_backup.exists());
    assert_eq!(
        std::fs::read_to_string(&spoofed_journal).unwrap(),
        "old-journal",
        "agent-authored transferred_in must not commit a staged durable transfer"
    );
    assert!(!committed_backup.exists());
    assert_eq!(
        std::fs::read_to_string(&committed_journal).unwrap(),
        "new-staged",
        "daemon-authored transferred_in must keep the committed durable transfer"
    );
}

#[tokio::test]
async fn transfer_forget_ignores_agent_authored_transferred_in() {
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, Path::new("/unused")).unwrap());
    let id = uuid::Uuid::now_v7().to_string();
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA,
        "id": id,
        "name": "forget-dir-check",
        "harness": "fake",
        "cwd": "/tmp",
        "status": "idle",
        "createdAt": 1,
        "updatedAt": 1,
    }))
    .unwrap();
    hub.store.save(&meta).unwrap();
    let session = hub.make_session(meta);
    hub.sessions.lock().unwrap().insert(session.id.clone(), session.clone());

    let transfer_id = format!("t-forget-{}", uuid::Uuid::now_v7());
    let mark = forgotten(&transfer_id).unwrap();

    hub.append(&session, "in", "transferred_in", json!({"transferId": transfer_id}));
    let spoofed = hub
        .transfer_forget(&json!({"transferId": transfer_id, "sessionId": session.id}))
        .await
        .unwrap();
    let _ = crate::home_fs::remove_dir_all(&mark);
    assert_eq!(
        spoofed["landed"],
        json!(false),
        "agent-authored transferred_in must not report landed=true in transfer_forget"
    );

    hub.append(&session, "mux", "transferred_in", json!({"transferId": transfer_id}));
    let landed = hub
        .transfer_forget(&json!({"transferId": transfer_id, "sessionId": session.id}))
        .await
        .unwrap();
    let _ = crate::home_fs::remove_dir_all(&mark);
    assert_eq!(
        landed["landed"],
        json!(true),
        "daemon-authored transferred_in must report landed=true in transfer_forget"
    );
}
