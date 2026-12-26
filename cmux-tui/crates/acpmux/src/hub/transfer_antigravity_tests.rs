use super::super::*;

const AGY_SID: &str = "019a5b7e-1c2d-7e3f-8a9b-0c1d2e3f4a5c";

fn private_tempdir() -> tempfile::TempDir {
    let dir = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    dir
}

fn agy_hub(dir: &Path, harness: &str, family: &str, agy_store: PathBuf) -> Arc<Hub> {
    let profile: crate::config::HarnessProfile = serde_json::from_value(json!({
        "argv": ["/usr/local/bin/agy", "acp"],
        "family": family,
    }))
    .unwrap();
    let mut cfg = crate::config::Config::default();
    cfg.harnesses.insert(harness.into(), profile);
    cfg.web_asking_modes.insert("antigravity".into(), vec!["default".into()]);
    cfg.store.mode = crate::config::StoreMode::Local;
    let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, dir).unwrap());
    let mut homes = crate::adopt::HarnessHomes::from_env();
    homes.claude = dir.join("claude");
    homes.codex = dir.join("codex");
    homes.antigravity = agy_store;
    homes.antigravity_desktop = dir.join("antigravity-desktop");
    hub.set_harness_homes(homes);
    hub
}

fn insert_agy_session(
    hub: &Hub,
    name: &str,
    harness: &str,
    family: &str,
    cwd: &Path,
    sid: &str,
    chat_store: Option<PathBuf>,
) -> String {
    let id = uuid::Uuid::now_v7().to_string();
    let mut meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA,
        "id": id,
        "name": name,
        "harness": harness,
        "family": family,
        "cwd": cwd,
        "agentSessionId": sid,
        "status": "idle",
        "createdAt": 1,
        "updatedAt": 1,
    }))
    .unwrap();
    meta.chat_store = chat_store;
    hub.insert_test_session(meta);
    let session = hub.resolve(&id).unwrap();
    hub.append(&session, "out", "text", json!({"text": "initial-turn"}));
    id
}

async fn xfer(hub: &Arc<Hub>, op: &str, params: &Value) -> Result<Value, RpcError> {
    hub.transfer_request(&format!("_acpmux/transfer_{op}"), params).await
}

fn seed_wal_db(store: &Path, sid: &str, rows: &[(i64, &str)]) -> rusqlite::Connection {
    let db = store.join("conversations").join(format!("{sid}.db"));
    std::fs::create_dir_all(db.parent().unwrap()).unwrap();
    let conn = rusqlite::Connection::open(&db).unwrap();
    conn.execute_batch(
        "PRAGMA journal_mode=WAL;
         PRAGMA wal_autocheckpoint=0;
         CREATE TABLE IF NOT EXISTS steps (idx INTEGER PRIMARY KEY, payload TEXT NOT NULL);",
    )
    .unwrap();
    if let Some((i, v)) = rows.first() {
        conn.execute("INSERT OR REPLACE INTO steps VALUES (?1, ?2)", (*i, *v)).unwrap();
        conn.execute_batch("PRAGMA wal_checkpoint(FULL);").unwrap();
    }
    for (i, v) in rows.iter().skip(1) {
        conn.execute("INSERT OR REPLACE INTO steps VALUES (?1, ?2)", (*i, *v)).unwrap();
    }
    conn
}

fn read_steps(store: &Path, sid: &str) -> Vec<(i64, String)> {
    let db = store.join("conversations").join(format!("{sid}.db"));
    let conn = rusqlite::Connection::open(&db).unwrap();
    let mut stmt = conn.prepare("SELECT idx, payload FROM steps ORDER BY idx").unwrap();
    stmt.query_map([], |row| Ok((row.get(0)?, row.get(1)?))).unwrap().map(|r| r.unwrap()).collect()
}

async fn page_all(
    src: &Arc<Hub>,
    dst: &Arc<Hub>,
    begin: &Value,
    as_harness: Option<&str>,
    guard: Option<Value>,
    sentinel: &str,
) -> String {
    let transfer_id = begin["transferId"].as_str().unwrap();
    let epoch = begin["epoch"].clone();
    let mut recv_params = json!({"manifest": begin});
    if let Some(h) = as_harness {
        recv_params["asHarness"] = json!(h);
    }
    if let Some(g) = guard {
        recv_params["guard"] = g;
    }
    let received = xfer(dst, "receive", &recv_params).await.unwrap();
    let receive_id = received["receiveId"].as_str().unwrap().to_owned();
    for file in begin["files"].as_array().unwrap() {
        let path = file["path"].as_str().unwrap();
        let lower = path.to_ascii_lowercase();
        assert!(
            !lower.contains("oauth") && !lower.contains(".env") && !lower.contains("credentials"),
            "transfer manifest leaked credential path: {path}"
        );
        let mut offset = 0u64;
        loop {
            let page = xfer(
                src,
                "read",
                &json!({"transferId": transfer_id, "path": path, "offset": offset, "limit": 65536, "epoch": epoch}),
            )
            .await
            .unwrap();
            let b64 = page["data"].as_str().unwrap();
            let raw =
                base64::Engine::decode(&base64::engine::general_purpose::STANDARD, b64).unwrap();
            assert!(
                !String::from_utf8_lossy(&raw).contains(sentinel),
                "credential sentinel leaked into {path}"
            );
            xfer(
                dst,
                "write",
                &json!({"receiveId": receive_id, "path": path, "offset": offset, "data": b64, "epoch": epoch}),
            )
            .await
            .unwrap();
            offset = page["next"].as_u64().unwrap();
            if page["eof"].as_bool() == Some(true) {
                break;
            }
        }
    }
    receive_id
}

/// Moving an Antigravity chat from an isolated account home (`antigravity-6`) to a target
/// default store (`antigravity`) and back preserves the WAL-mode SQLite conversation DB,
/// allowlisted brain artifacts, and `agent_session_id` without ever copying OAuth tokens.
#[tokio::test]
async fn antigravity_move_and_round_trip_preserves_native_db_and_brain_without_oauth()
-> serde_json::Result<()> {
    let dir_mac = private_tempdir();
    let dir_vm = private_tempdir();
    let work_mac = dir_mac.path().join("work");
    let work_vm = dir_vm.path().join("work");
    std::fs::create_dir_all(&work_mac).unwrap();
    std::fs::create_dir_all(&work_vm).unwrap();

    let mac_account_home = dir_mac.path().join("accounts/antigravity-6");
    let mac_store = mac_account_home.join("antigravity-cli");
    let vm_store = dir_vm.path().join(".gemini/antigravity-cli");
    std::fs::create_dir_all(&mac_store).unwrap();
    std::fs::create_dir_all(&vm_store).unwrap();

    let sentinel = "ya29.ANTIGRAVITY_OAUTH_SENTINEL_NEVER_COPY";
    std::fs::write(mac_store.join("antigravity-oauth-token"), sentinel).unwrap();
    std::fs::write(vm_store.join("antigravity-oauth-token"), "ya29.VM_OWN_LOGIN").unwrap();

    let mac_conn = seed_wal_db(&mac_store, AGY_SID, &[(1, "mac-turn-1"), (2, "mac-wal-turn-2")]);
    let mac_brain = mac_store.join("brain").join(AGY_SID);
    std::fs::create_dir_all(mac_brain.join(".system_generated/logs")).unwrap();
    std::fs::write(mac_brain.join("plan.md"), "plan from mac").unwrap();
    std::fs::write(mac_brain.join(".env"), sentinel).unwrap();
    std::fs::write(
        mac_brain.join(".system_generated/logs/transcript.jsonl"),
        "{\"type\":\"USER_INPUT\",\"content\":\"hi\"}\n",
    )
    .unwrap();

    let mac = agy_hub(dir_mac.path(), "antigravity-6", "antigravity-6", mac_store.clone());
    let vm = agy_hub(dir_vm.path(), "antigravity", "antigravity", vm_store.clone());

    let id = insert_agy_session(
        &mac,
        "agy-seamless",
        "antigravity-6",
        "antigravity-6",
        &work_mac,
        AGY_SID,
        Some(mac_account_home),
    );

    // Hop 1: Mac (antigravity-6) -> VM (antigravity)
    let begin_1 = xfer(&mac, "begin", &json!({"sessionId": id, "interrupt": true})).await.unwrap();
    let epoch_1 = begin_1["epoch"].as_u64().unwrap();
    let recv_1 = page_all(&mac, &vm, &begin_1, Some("antigravity"), None, sentinel).await;
    xfer(&vm, "finish", &json!({"receiveId": recv_1, "cwd": work_vm, "epoch": epoch_1}))
        .await
        .unwrap();
    xfer(
        &mac,
        "commit",
        &json!({
            "sessionId": id,
            "transferId": begin_1["transferId"],
            "epoch": epoch_1,
            "to": {"host": "vm", "sessionId": id, "cwd": work_vm}
        }),
    )
    .await
    .unwrap();

    let session_vm = vm.resolve(&id).unwrap();
    assert_eq!(
        session_vm.read_meta(|m| m.agent_session_id.clone()).as_deref(),
        Some(AGY_SID),
        "agent_session_id must be preserved for exact session/load resume"
    );
    assert_eq!(
        read_steps(&vm_store, AGY_SID),
        vec![(1, "mac-turn-1".into()), (2, "mac-wal-turn-2".into())]
    );
    assert_eq!(
        std::fs::read_to_string(vm_store.join("brain").join(AGY_SID).join("plan.md")).unwrap(),
        "plan from mac"
    );
    assert!(!vm_store.join("brain").join(AGY_SID).join(".env").exists());
    assert_eq!(
        std::fs::read_to_string(vm_store.join("antigravity-oauth-token")).unwrap(),
        "ya29.VM_OWN_LOGIN"
    );

    // VM appends a new step in WAL mode and updates the artifact.
    let _vm_conn = seed_wal_db(
        &vm_store,
        AGY_SID,
        &[(1, "mac-turn-1"), (2, "mac-wal-turn-2"), (3, "vm-turn-3")],
    );
    std::fs::write(vm_store.join("brain").join(AGY_SID).join("plan.md"), "plan updated on vm")
        .unwrap();

    // Hop 2: VM (antigravity) -> Mac (antigravity-6) round-trip
    drop(mac_conn);
    let begin_2 = xfer(&vm, "begin", &json!({"sessionId": id, "interrupt": true})).await.unwrap();
    let epoch_2 = begin_2["epoch"].as_u64().unwrap();
    assert!(epoch_2 > epoch_1);
    // The return uses the separately signed-in profile on the original computer.
    mac.health.set_rows_for_test(vec![serde_json::from_value(json!({
        "id": "antigravity-6", "auth": "signedIn", "program": "agy", "channel": "native",
        "outdated": false, "checkedAt": 1,
    }))?]);
    let recv_2 = page_all(&vm, &mac, &begin_2, Some("antigravity-6"), None, sentinel).await;
    xfer(&mac, "finish", &json!({"receiveId": recv_2, "cwd": work_mac, "epoch": epoch_2}))
        .await
        .unwrap();
    xfer(
        &vm,
        "commit",
        &json!({
            "sessionId": id,
            "transferId": begin_2["transferId"],
            "epoch": epoch_2,
            "to": {"host": "mac", "sessionId": id, "cwd": work_mac}
        }),
    )
    .await
    .unwrap();

    let returned = mac.resolve(&id).unwrap();
    assert_eq!(returned.read_meta(|m| m.agent_session_id.clone()).as_deref(), Some(AGY_SID));
    assert_eq!(
        read_steps(&mac_store, AGY_SID),
        vec![(1, "mac-turn-1".into()), (2, "mac-wal-turn-2".into()), (3, "vm-turn-3".into())]
    );
    assert!(!mac_store.join("conversations").join(format!("{AGY_SID}.db-wal")).exists());
    assert_eq!(
        std::fs::read_to_string(mac_store.join("brain").join(AGY_SID).join("plan.md")).unwrap(),
        "plan updated on vm"
    );
    Ok(())
}

/// On a guarded move, bundled Antigravity native files keep `agent_session_id` alive instead of
/// retiring it, and refuse to clobber another chat with the same conversation id.
#[tokio::test]
async fn guarded_antigravity_move_keeps_agent_session_id_and_refuses_collision() {
    let dir_src = private_tempdir();
    let dir_dst = private_tempdir();
    let home = dirs::home_dir().unwrap();
    let root_dst = tempfile::Builder::new().prefix("acpmux-agy-test-").tempdir_in(&home).unwrap();
    let work_src = dir_src.path().join("work");
    let work_dst = root_dst.path().join("work");
    std::fs::create_dir_all(&work_src).unwrap();
    std::fs::create_dir_all(&work_dst).unwrap();

    let src_store = dir_src.path().join("src-agy-cli");
    let dst_store = dir_dst.path().join("dst-agy-cli");
    let _conn = seed_wal_db(&src_store, AGY_SID, &[(1, "guarded-turn")]);
    std::fs::create_dir_all(src_store.join("brain").join(AGY_SID)).unwrap();
    std::fs::write(src_store.join("brain").join(AGY_SID).join("notes.md"), "guarded note").unwrap();

    let src = agy_hub(dir_src.path(), "antigravity-6", "antigravity-6", src_store);
    let dst = agy_hub(dir_dst.path(), "antigravity", "antigravity", dst_store.clone());

    let id = insert_agy_session(
        &src,
        "agy-guarded",
        "antigravity-6",
        "antigravity-6",
        &work_src,
        AGY_SID,
        None,
    );

    let guard = json!({"control": "peer", "roots": [root_dst.path()]});
    let begin = xfer(&src, "begin", &json!({"sessionId": id, "interrupt": true})).await.unwrap();
    let epoch = begin["epoch"].as_u64().unwrap();

    let recv =
        page_all(&src, &dst, &begin, Some("antigravity"), Some(guard.clone()), "NEVER").await;
    xfer(&dst, "finish", &json!({"receiveId": recv, "cwd": work_dst, "epoch": epoch}))
        .await
        .unwrap();
    let landed = dst.resolve(&id).unwrap();
    assert_eq!(
        landed.read_meta(|m| m.agent_session_id.clone()).as_deref(),
        Some(AGY_SID),
        "guarded move with bundled antigravity DB must not retire agent_session_id"
    );
    assert_eq!(read_steps(&dst_store, AGY_SID), vec![(1, "guarded-turn".into())]);
    assert_eq!(
        std::fs::read_to_string(dst_store.join("brain").join(AGY_SID).join("notes.md")).unwrap(),
        "guarded note"
    );

    // A second unrelated chat trying to land the same conversation id onto the occupied store
    // must fail closed with transfer.session.
    let other_id = insert_agy_session(
        &src,
        "agy-collision",
        "antigravity-6",
        "antigravity-6",
        dir_src.path(),
        AGY_SID,
        None,
    );
    let begin_other =
        xfer(&src, "begin", &json!({"sessionId": other_id, "interrupt": true})).await.unwrap();
    let epoch_other = begin_other["epoch"].as_u64().unwrap();
    let recv_other =
        page_all(&src, &dst, &begin_other, Some("antigravity"), Some(guard), "NEVER").await;
    let err = xfer(
        &dst,
        "finish",
        &json!({"receiveId": recv_other, "cwd": work_dst, "epoch": epoch_other}),
    )
    .await
    .unwrap_err();
    assert!(
        err.message.contains("already and is not this chat"),
        "expected collision refusal, got: {}",
        err.message
    );
}
