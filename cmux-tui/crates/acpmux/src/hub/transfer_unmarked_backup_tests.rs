use super::*;

fn meta(id: &str, agent: &str) -> Value {
    json!({
        "schema": crate::store::META_SCHEMA, "id": id, "name": "durable",
        "harness": "cmux-harness", "cwd": std::env::temp_dir(), "agentSessionId": agent,
        "status": "idle", "createdAt": 1, "updatedAt": 1,
    })
}

/// A chat's old store set aside by a finish that stopped before its marker landed, and the half
/// import it left in its place.
fn unmarked(hub: &Hub, id: &str) -> (PathBuf, PathBuf) {
    let sessions = hub.store.session_path("probe").unwrap().parent().unwrap().to_path_buf();
    let backup = sessions.join(format!(".{id}.replacement-backup"));
    std::fs::create_dir_all(backup.join("events")).unwrap();
    std::fs::write(backup.join("session.json"), meta(id, "agent-0007").to_string()).unwrap();
    std::fs::write(backup.join("events").join("000001.ndjson"), "old\n").unwrap();
    let target = sessions.join(id);
    std::fs::create_dir_all(&target).unwrap();
    std::fs::write(target.join("session.json"), meta(id, "agent-0007").to_string()).unwrap();
    (backup, target)
}

#[tokio::test]
async fn a_start_puts_back_an_old_store_its_finish_never_marked() {
    let dir = tempfile::tempdir().unwrap();
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Local;
    let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, dir.path()).unwrap());
    let id = uuid::Uuid::now_v7().to_string();
    let (backup, target) = unmarked(&hub, &id);
    // Another test's finish may hold the receive lock a moment: the sweep leaves it until then.
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
    while backup.exists() {
        assert!(std::time::Instant::now() < deadline, "the unmarked old store stayed aside");
        hub.recover_staged_replacements();
        tokio::time::sleep(std::time::Duration::from_millis(5)).await;
    }
    let events = std::fs::read_to_string(target.join("events").join("000001.ndjson")).unwrap();
    assert_eq!(events, "old\n", "the old store is back in the chat's place");
}

#[tokio::test]
async fn a_sweep_under_a_finish_leaves_its_unmarked_old_store() {
    let dir = tempfile::tempdir().unwrap();
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Local;
    let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, dir.path()).unwrap());
    let id = uuid::Uuid::now_v7().to_string();
    let (backup, target) = unmarked(&hub, &id);
    let finishing = RECEIVES.lock().await;
    hub.recover_staged_replacements();
    drop(finishing);
    assert!(backup.join("events").exists(), "a sweep took a live finish's old store");
    assert!(target.join("session.json").exists());
}

#[test]
fn a_failed_finish_puts_back_only_a_store_still_set_aside() {
    let dir = tempfile::tempdir().unwrap();
    let source = dir.path().join("chat");
    let backup = dir.path().join(".chat.replacement-backup");
    std::fs::create_dir_all(&source).unwrap();
    std::fs::write(source.join("session.json"), "swept back").unwrap();
    put_back(&source, &backup);
    assert_eq!(std::fs::read_to_string(source.join("session.json")).unwrap(), "swept back");
    std::fs::create_dir_all(&backup).unwrap();
    std::fs::write(backup.join("session.json"), "old").unwrap();
    put_back(&source, &backup);
    assert_eq!(std::fs::read_to_string(source.join("session.json")).unwrap(), "old");
    assert!(!backup.exists());
}
