use super::*;

/// The person's own move (`Guard::owner`) of a chat with no agent file in its bundle: the import
/// retires its agent's id and the chat is not `remote_origin`, so its first start here is a fresh
/// one. The chat had model opus, effort low and `mode`. Imported on a hub, not started yet.
async fn own_move(hub: &Arc<Hub>, dir: &std::path::Path, mode: &str) -> Arc<Session> {
    let bundle = bundle_in(dir, mode);
    let guard = Guard {
        control: Control::Peer,
        roots: vec![work_in(dir)],
        owner: true,
        vm_boundary: false,
        from_peer: false,
    };
    hub.guard_session(&bundle, &guard, None, &json!({}), None).await.unwrap();
    let guarded = GuardedImport { guard: &guard, replace_native: false };
    let live = super::super::transfer::Live::Moved(None);
    let chat =
        hub.import_into(&bundle, None, live, Some(guarded), false, false, None).await.unwrap();
    let meta = chat.meta();
    assert_eq!(meta.agent_session_id, None);
    assert_eq!(meta.retired_agent_session_ids, ["fake-before"]);
    assert!(!meta.remote_origin);
    chat
}

fn work_in(dir: &std::path::Path) -> PathBuf {
    let work = dir.join("work");
    std::fs::create_dir_all(&work).unwrap();
    std::fs::canonicalize(&work).unwrap()
}

fn bundle_in(dir: &std::path::Path, mode: &str) -> PathBuf {
    let bundle = dir.join(format!("bundle-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(&bundle).unwrap();
    let modes = ["default", "acceptEdits", "plan", "bypassPermissions"].map(|m| json!({"id": m}));
    let meta = json!({
        "schema": crate::store::META_SCHEMA, "id": uuid::Uuid::now_v7().to_string(),
        "name": "moved", "harness": "fake", "cwd": work_in(dir), "status": "idle",
        "createdAt": 1, "updatedAt": 1, "agentSessionId": "fake-before",
        "models": {"currentModelId": "opus"},
        "modes": {"currentModeId": mode, "availableModes": modes},
        "configOptions": [{"id": "effort", "currentValue": "low"}],
    });
    std::fs::write(bundle.join("session.json"), meta.to_string()).unwrap();
    bundle
}

fn hub_in(dir: &std::path::Path) -> Arc<Hub> {
    std::fs::create_dir_all(dir).unwrap();
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let argv = ["/usr/bin/env", "FAKE_PICKER=1", "FAKE_PICKER_MODES=claude", "python3", fake];
    let mut cfg: crate::config::Config = serde_json::from_value(
        json!({"harnesses": {"fake": {"argv": argv}}, "defaultHarness": "fake"}),
    )
    .unwrap();
    cfg.store.mode = crate::config::StoreMode::Local;
    Hub::new(cfg.clone(), crate::store::open(&cfg.store, dir).unwrap())
}

fn dir() -> PathBuf {
    std::env::temp_dir().join(format!("acpmux-test-{}", uuid::Uuid::now_v7()))
}

/// The chat's (model, effort, mode) as its record says now.
fn runs(chat: &Session) -> (String, String, String) {
    let meta = serde_json::to_value(chat.meta()).unwrap();
    let options = meta["configOptions"].as_array().unwrap();
    let effort = options.iter().find(|o| o["id"] == "effort").unwrap();
    let text = |v: &Value| v.as_str().unwrap_or("none").to_owned();
    (
        text(&meta["models"]["currentModelId"]),
        text(&effort["currentValue"]),
        text(&meta["modes"]["currentModeId"]),
    )
}

fn picks(model: &str, effort: &str, mode: &str) -> (String, String, String) {
    (model.to_owned(), effort.to_owned(), mode.to_owned())
}

#[tokio::test]
async fn a_chat_its_person_moved_without_its_agent_file_starts_with_their_picks() {
    let dir = dir();
    let hub = hub_in(&dir);
    let chat = own_move(&hub, &dir, "plan").await;
    hub.child_for(&chat).await.unwrap();
    assert_eq!(runs(&chat), picks("opus", "low", "plan"));
    let _ = std::fs::remove_dir_all(&dir);
}

/// The limit: full access goes with the person's own chat only to a machine that allows it.
#[tokio::test]
async fn a_moved_chat_in_full_access_starts_without_it_where_full_access_is_off() {
    let dir = dir();
    let hub = hub_in(&dir);
    let allowed = own_move(&hub, &dir, "bypassPermissions").await;
    hub.child_for(&allowed).await.unwrap();
    assert_eq!(runs(&allowed), picks("opus", "low", "bypassPermissions"));

    hub.apply_full_access_push(Some(false)).await;
    let off = own_move(&hub, &dir, "bypassPermissions").await;
    hub.child_for(&off).await.unwrap();
    assert_eq!(runs(&off), picks("opus", "low", "default"));
    assert!(off.meta().mode_held.is_none(), "full access is held for a later start");
    let _ = std::fs::remove_dir_all(&dir);
}

/// A move under the Web's control, which must ask, refuses the mode before anything starts.
#[tokio::test]
async fn a_move_that_must_ask_refuses_a_chat_in_full_access() {
    let dir = dir();
    let hub = hub_in(&dir);
    let bundle = bundle_in(&dir, "bypassPermissions");
    let guard = Guard {
        control: Control::Web,
        roots: vec![work_in(&dir)],
        owner: false,
        vm_boundary: false,
        from_peer: false,
    };
    let refused = hub.guard_session(&bundle, &guard, None, &json!({}), None).await.err().unwrap();
    assert!(refused.message.contains("bypassPermissions"), "{}", refused.message);
    let _ = std::fs::remove_dir_all(&dir);
}

/// The retired id stays on the chat, so every later cold start sees it: what the person picked
/// since the move is what comes back, never what the chat had before it.
#[tokio::test]
async fn a_pick_made_after_the_move_is_not_undone_by_a_later_start() {
    let dir = dir();
    let hub = hub_in(&dir);
    let chat = own_move(&hub, &dir, "plan").await;
    let first = hub.child_for(&chat).await.unwrap();
    {
        let mut meta = chat.meta.lock().unwrap();
        let mut now = serde_json::to_value(&*meta).unwrap();
        now["models"]["currentModelId"] = json!("sonnet");
        now["modes"]["currentModeId"] = json!("acceptEdits");
        for option in now["configOptions"].as_array_mut().unwrap() {
            if option["id"] == "effort" {
                option["currentValue"] = json!("medium");
            }
        }
        *meta = serde_json::from_value(now).unwrap();
    }
    hub.stop_started_agent(&chat, false, "test_end", json!({})).await;
    let second = hub.child_for(&chat).await.unwrap();
    assert!(!Arc::ptr_eq(&first, &second), "the same agent still runs");
    assert!(!chat.meta().retired_agent_session_ids.is_empty());
    assert_eq!(runs(&chat), picks("sonnet", "medium", "acceptEdits"));
    let _ = std::fs::remove_dir_all(&dir);
}
