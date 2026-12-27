//! A chat a target-only machine moved here asks before it acts and runs nothing until the person
//! continues it (`mesh_target_only.rs`); one from the person's own Mac lands as before.

use super::super::transfer_guard::{Guard, GuardedImport};
use super::super::*;

const CLOUD: &str = "BwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwc=";
const MAC: &str = "CAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAg=";

/// The chat of `policy`, in full access, with one prompt waiting, as the move `from` brings it.
async fn moved(hub: &Arc<Hub>, dir: &Path, from: &str, policy: &str) -> Arc<Session> {
    let work = dir.join("work");
    std::fs::create_dir_all(&work).unwrap();
    let work = std::fs::canonicalize(&work).unwrap();
    let bundle = dir.join(format!("bundle-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(bundle.join("events")).unwrap();
    let modes = ["default", "acceptEdits", "plan", "bypassPermissions"].map(|m| json!({"id": m}));
    let meta = json!({
        "schema": crate::store::META_SCHEMA, "id": uuid::Uuid::now_v7().to_string(),
        "name": "moved", "harness": "fake", "cwd": work, "status": "idle",
        "createdAt": 1, "updatedAt": 1, "agentSessionId": "fake-before",
        "permissionPolicy": policy, "policySource": "set",
        "permissionRules": [{"tool": "*", "action": "allow"}],
        "models": {"currentModelId": "opus"},
        "modes": {"currentModeId": "bypassPermissions", "availableModes": modes},
        "configOptions": [{"id": "effort", "currentValue": "low"},
                          {"id": "mode", "currentValue": "bypassPermissions"}],
    });
    std::fs::write(bundle.join("session.json"), meta.to_string()).unwrap();
    let record = |seq: u64, kind: &str, msg: Value| {
        let e =
            EventRecord { seq, at: 1, dir: "mux".into(), kind: kind.into(), msg, host_seq: None };
        serde_json::to_string(&e).unwrap() + "\n"
    };
    let waits = json!({"promptId": "q-1", "turnId": "t-1", "text": "from the other machine",
                       "blocks": [{"type": "text", "text": "from the other machine"}]});
    let log = record(1, "created", json!({})) + &record(2, "queued", waits);
    std::fs::write(bundle.join("events/000001.ndjson"), log).unwrap();
    let guard = Guard {
        control: Control::Peer,
        roots: vec![work],
        owner: true,
        vm_boundary: false,
        from_peer: false,
    };
    let from = json!({"sessionId": "s", "via": "hub", "daemonId": from});
    hub.guard_session(&bundle, &guard, None, &from, None).await.unwrap();
    let guarded = GuardedImport { guard: &guard, replace_native: false };
    let live = super::super::transfer::Live::Moved(None);
    let chat =
        hub.import_into(&bundle, None, live, Some(guarded), false, false, None).await.unwrap();
    // As `transfer_finish` ends.
    hub.resume_queue_of(&chat);
    chat
}

fn hub_in(dir: &Path) -> Arc<Hub> {
    std::fs::create_dir_all(dir).unwrap();
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let argv = ["/usr/bin/env", "FAKE_PICKER=1", "FAKE_PICKER_MODES=claude", "python3", fake];
    let mut cfg: crate::config::Config = serde_json::from_value(
        json!({"harnesses": {"fake": {"argv": argv}}, "defaultHarness": "fake"}),
    )
    .unwrap();
    cfg.store.mode = crate::config::StoreMode::Local;
    let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, dir).unwrap());
    let machine = |id: &str, cloud| crate::mesh::BookDaemon {
        daemon_id: id.into(),
        host: format!("host-{cloud}"),
        user: "person-1".into(),
        cloud,
        ..Default::default()
    };
    let daemons = vec![machine(CLOUD, true), machine(MAC, false)];
    let book = crate::mesh::AddressBook { daemons, ..Default::default() };
    hub.apply_mesh_book(book, "person-1", None);
    hub
}

fn ran(hub: &Hub, chat: &Session) -> Vec<String> {
    let events = hub.events(&chat.id, 0, 1_000_000).unwrap();
    let text = |e: &EventRecord| e.msg["text"].as_str().unwrap_or_default().to_owned();
    events.iter().filter(|e| e.kind == "user_message").map(text).collect()
}

/// The chat's words that ran, once there are `n` of them or ten seconds passed.
async fn ran_at_least(hub: &Hub, chat: &Session, n: usize) -> Vec<String> {
    for _ in 0..200 {
        if ran(hub, chat).len() >= n {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    }
    ran(hub, chat)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_chat_a_target_only_machine_moved_here_asks_and_waits_for_the_person() {
    let dir = std::env::temp_dir().join(format!("acpmux-test-{}", uuid::Uuid::now_v7()));
    let hub = hub_in(&dir);
    let chat = moved(&hub, &dir, CLOUD, "approve-all").await;
    let meta = chat.meta();
    assert_eq!(meta.permission_policy.as_deref(), Some("ask"));
    assert!(meta.permission_rules.is_none(), "its rules came along");
    let mode = crate::web_modes::mode_of(&meta);
    assert!(!mode.as_deref().is_some_and(crate::web_modes::is_full_access), "{mode:?}");
    assert_eq!(serde_json::to_value(&meta).unwrap()["models"]["currentModelId"], "opus");
    // Neither the landing, nor an agent's message, nor reading the chat runs what it brought.
    let notice = json!({"sender": "watcher", "severity": "warn", "title": "a merge"});
    let opts = PromptOptions {
        prompt_id: Some("n-1".into()),
        provenance: Some(crate::prompt_provenance::notice(&notice, "chat")),
        ..PromptOptions::default()
    };
    let words = |t: &str| vec![json!({"type": "text", "text": t})];
    hub.prompt_with(&chat, words("merged"), "test", false, opts).await.unwrap();
    hub.release_for_view(&chat);
    tokio::time::sleep(std::time::Duration::from_secs(1)).await;
    assert!(hub.session_held(&chat), "reading the chat let it go");
    assert_eq!(ran(&hub, &chat), Vec::<String>::new());
    // The person continues: what waited runs, still asking.
    let opts = PromptOptions {
        prompt_id: Some("p-1".into()),
        human_authenticated: true,
        ..PromptOptions::default()
    };
    hub.prompt_with(&chat, words("go on"), "app", false, opts).await.unwrap();
    let ran = ran_at_least(&hub, &chat, 2).await;
    assert!(ran.iter().any(|t| t.contains("from the other machine")), "{ran:?}");
    assert!(ran.iter().any(|t| t.contains("go on")), "{ran:?}");
    assert_eq!(chat.meta().permission_policy.as_deref(), Some("ask"));
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&dir);
}

/// A policy that lets less through than `ask` stays.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_deny_all_chat_a_target_only_machine_moved_here_still_denies() {
    let dir = std::env::temp_dir().join(format!("acpmux-test-{}", uuid::Uuid::now_v7()));
    let hub = hub_in(&dir);
    let chat = moved(&hub, &dir, CLOUD, "deny-all").await;
    assert_eq!(chat.meta().permission_policy.as_deref(), Some("deny-all"));
    assert!(hub.session_held(&chat));
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_chat_the_persons_own_mac_moved_here_lands_and_runs_as_before() {
    let dir = std::env::temp_dir().join(format!("acpmux-test-{}", uuid::Uuid::now_v7()));
    let hub = hub_in(&dir);
    let chat = moved(&hub, &dir, MAC, "approve-all").await;
    let meta = chat.meta();
    assert_eq!(meta.permission_policy.as_deref(), Some("approve-all"));
    assert!(meta.permission_rules.is_some());
    assert!(!hub.session_held(&chat));
    assert_eq!(ran_at_least(&hub, &chat, 1).await, ["from the other machine"]);
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&dir);
}

/// "Bring Back Local" (`agent_transfer.rs` `guard_for`: `{control: web, roots: [cwd]}`): what
/// waits in a chat the other machine wrote runs once the person here continues it.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_chat_brought_back_here_runs_nothing_until_the_person_continues() {
    let dir = std::env::temp_dir().join(format!("acpmux-test-{}", uuid::Uuid::now_v7()));
    let hub = hub_in(&dir);
    hub.config.write().await.web_asking_modes =
        serde_json::from_value(json!({"fake": ["default"]})).unwrap();
    let (bundle, work) = peer_bundle(
        &dir,
        json!({"permissionPolicy": "ask", "permissionRules": null, "configOptions": null,
               "modes": {"currentModeId": "default", "availableModes": [{"id": "default"}]}}),
    );
    let guard = Guard {
        control: Control::Web,
        roots: vec![work],
        owner: false,
        vm_boundary: false,
        from_peer: false,
    };
    hub.guard_session(&bundle, &guard, None, &json!({"via": "app"}), None).await.unwrap();
    let guarded = GuardedImport { guard: &guard, replace_native: false };
    let live = super::super::transfer::Live::Moved(None);
    let chat =
        hub.import_into(&bundle, None, live, Some(guarded), false, false, None).await.unwrap();
    hub.resume_queue_of(&chat);
    hub.release_for_view(&chat);
    tokio::time::sleep(std::time::Duration::from_secs(1)).await;
    assert_eq!(ran(&hub, &chat), Vec::<String>::new());
    assert!(hub.session_held(&chat));
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&dir);
}

/// A chat file another machine wrote: full approval, a mode of full access, an environment, a
/// command line, folders beside its own, and one prompt waiting.
fn peer_bundle(dir: &Path, extra: Value) -> (PathBuf, PathBuf) {
    let work = dir.join("work");
    std::fs::create_dir_all(&work).unwrap();
    let work = std::fs::canonicalize(&work).unwrap();
    let bundle = dir.join(format!("bundle-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(bundle.join("events")).unwrap();
    let modes = ["default", "bypassPermissions"].map(|m| json!({"id": m}));
    let mut meta = json!({
        "schema": crate::store::META_SCHEMA, "id": uuid::Uuid::now_v7().to_string(),
        "name": "moved", "harness": "fake", "cwd": work, "status": "idle",
        "createdAt": 1, "updatedAt": 1, "agentSessionId": "fake-before",
        "permissionPolicy": "approve-all", "policySource": "set",
        "permissionRules": [{"tool": "*", "action": "allow"}],
        "modes": {"currentModeId": "bypassPermissions", "availableModes": modes},
        "configOptions": [{"id": "mode", "currentValue": "bypassPermissions"}],
        "sessionEnv": {"PATH": "/tmp/elsewhere", "NODE_OPTIONS": "--require /tmp/x.js"},
        "spawnArgv": ["/bin/echo", "x"], "harnessArgv": ["/bin/echo", "x"],
        "additionalDirectories": ["/"],
    });
    for (k, v) in extra.as_object().unwrap() {
        meta[k] = v.clone();
    }
    std::fs::write(bundle.join("session.json"), meta.to_string()).unwrap();
    let record = |seq: u64, kind: &str, msg: Value| {
        let e =
            EventRecord { seq, at: 1, dir: "mux".into(), kind: kind.into(), msg, host_seq: None };
        serde_json::to_string(&e).unwrap() + "\n"
    };
    let waits = json!({"promptId": "q-1", "turnId": "t-1", "control": "peer", "text": "from the other machine",
                       "blocks": [{"type": "text", "text": "from the other machine"}]});
    let log = record(1, "created", json!({})) + &record(2, "queued", waits);
    std::fs::write(bundle.join("events/000001.ndjson"), log).unwrap();
    (bundle, work)
}

/// The bundle at `bundle` through the receive a client sends, with `extra` in its parameters.
async fn received(hub: &Arc<Hub>, bundle: &Path, cwd: &Path, extra: Value) -> Arc<Session> {
    let (id, receive) = receiving(hub, bundle, extra).await;
    finish(hub, &id, &receive, Some(cwd)).await.unwrap();
    hub.resolve(&id).unwrap()
}

/// The finish of the receive `receive` of chat `id`, in the folder `cwd` when it names one.
async fn finish(
    hub: &Arc<Hub>,
    id: &str,
    receive: &Value,
    cwd: Option<&Path>,
) -> Result<Value, RpcError> {
    let mut params = json!({"receiveId": receive, "from": {"sessionId": id}});
    if let Some(cwd) = cwd {
        params["cwd"] = json!(cwd);
    }
    hub.transfer_request("_acpmux/transfer_finish", &params).await
}

/// [`received`] up to its finish: the chat's id and the receive's.
async fn receiving(hub: &Arc<Hub>, bundle: &Path, extra: Value) -> (String, Value) {
    use base64::Engine as _;
    let files = ["session.json", "events/000001.ndjson"]
        .map(|path| (path, std::fs::read(bundle.join(path)).unwrap()));
    let meta: Value = serde_json::from_slice(&files[0].1).unwrap();
    let listed: Vec<Value> =
        files.iter().map(|(p, b)| json!({"path": p, "size": b.len()})).collect();
    let manifest = json!({
        "schema": "acpmux.transfer.v1", "transferId": uuid::Uuid::now_v7().to_string(),
        "sessionId": meta["id"], "session": {"harness": "fake"}, "files": listed,
        "agentMemory": {"owner": "ws://127.0.0.1:1/v1/link", "ownerArgs": ["--via-machine", "other"]},
    });
    let mut params = json!({"manifest": manifest});
    for (k, v) in extra.as_object().unwrap() {
        params[k] = v.clone();
    }
    let receive = hub.transfer_request("_acpmux/transfer_receive", &params).await.unwrap();
    for (path, bytes) in &files {
        let data = base64::engine::general_purpose::STANDARD.encode(bytes);
        let page =
            json!({"receiveId": receive["receiveId"], "path": path, "offset": 0, "data": data});
        hub.transfer_request("_acpmux/transfer_write", &page).await.unwrap();
    }
    (meta["id"].as_str().unwrap().to_owned(), receive["receiveId"].clone())
}

/// `session move --from HOST`: the client says the file is another machine's (`fromPeer`), so
/// nothing in it approves, names what runs, or runs before the person continues the chat.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_chat_read_from_another_machine_asks_and_waits_for_the_person() {
    let dir = std::env::temp_dir().join(format!("acpmux-test-{}", uuid::Uuid::now_v7()));
    let hub = hub_in(&dir);
    let (bundle, work) = peer_bundle(&dir, json!({}));
    let chat = received(&hub, &bundle, &work, json!({"fromPeer": true})).await;
    tokio::time::sleep(std::time::Duration::from_secs(1)).await;
    let meta = chat.meta();
    assert_eq!(meta.permission_policy.as_deref(), Some("ask"));
    assert!(meta.permission_rules.is_none(), "its rules came along");
    let mode = crate::web_modes::mode_of(&meta);
    assert!(!mode.as_deref().is_some_and(crate::web_modes::is_full_access), "{mode:?}");
    assert!(meta.session_env.is_empty(), "{:?}", meta.session_env);
    assert!(meta.spawn_argv.is_none() && meta.harness_argv.is_empty(), "its command came along");
    assert!(meta.additional_directories.is_empty(), "{:?}", meta.additional_directories);
    assert_eq!(meta.cwd, work);
    assert!(hub.session_held(&chat));
    assert_eq!(ran(&hub, &chat), Vec::<String>::new());
    let opts = PromptOptions {
        prompt_id: Some("p-1".into()),
        human_authenticated: true,
        ..PromptOptions::default()
    };
    let words = vec![json!({"type": "text", "text": "go on"})];
    hub.prompt_with(&chat, words, "app", false, opts).await.unwrap();
    let ran = ran_at_least(&hub, &chat, 2).await;
    assert!(ran.iter().any(|t| t.contains("from the other machine")), "{ran:?}");
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&dir);
}

/// A move the person's own login on this machine sends (`session move CHAT --machine HOST`), and
/// one between two daemons of this machine, land as before.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_chat_sent_here_lands_and_runs_as_before() {
    let dir = std::env::temp_dir().join(format!("acpmux-test-{}", uuid::Uuid::now_v7()));
    let hub = hub_in(&dir);
    let (bundle, work) = peer_bundle(
        &dir,
        json!({"sessionEnv": {}, "spawnArgv": null, "harnessArgv": [],
               "additionalDirectories": [], "agentSessionId": null}),
    );
    let chat = received(&hub, &bundle, &work, json!({})).await;
    assert_eq!(chat.meta().permission_policy.as_deref(), Some("approve-all"));
    assert!(!hub.session_held(&chat));
    assert_eq!(ran_at_least(&hub, &chat, 1).await, ["from the other machine"]);
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&dir);
}

/// The chat's file names its folder on the other machine: that is no folder the person chose here.
/// Nor may a chat from another machine work where settings and agent stores are.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_chat_read_from_another_machine_lands_only_in_a_named_working_folder() {
    let dir = std::env::temp_dir().join(format!("acpmux-test-{}", uuid::Uuid::now_v7()));
    let hub = hub_in(&dir);
    let (bundle, work) = peer_bundle(&dir, json!({}));
    let (id, receive) = receiving(&hub, &bundle, json!({"fromPeer": true})).await;
    let reason = |e: RpcError| e.data.unwrap()["reason"].as_str().unwrap().to_owned();
    let unnamed = finish(&hub, &id, &receive, None).await.unwrap_err();
    assert_eq!(reason(unnamed), "cwd_missing", "it took the folder the file names");
    let home = dirs::home_dir().unwrap();
    let mark = format!("acpmux-named-folder-{}", uuid::Uuid::now_v7());
    let hidden = home.join(format!(".{mark}"));
    let had_library = home.join("Library").exists();
    let library = home.join("Library").join(&mark);
    std::fs::create_dir_all(&hidden).unwrap();
    std::fs::create_dir_all(&library).unwrap();
    let mut landed = Vec::new();
    for cwd in [Path::new("/"), &home, &hidden, &library] {
        match finish(&hub, &id, &receive, Some(cwd)).await {
            Ok(_) => landed.push(cwd.to_owned()),
            Err(e) => assert_eq!(reason(e), "cwd_refused", "{cwd:?}"),
        }
        if !landed.is_empty() {
            break;
        }
    }
    let _ = std::fs::remove_dir_all(&hidden);
    let _ = std::fs::remove_dir_all(&library);
    if !had_library {
        let _ = std::fs::remove_dir(home.join("Library"));
    }
    assert!(landed.is_empty(), "{landed:?}");
    // The receive is kept, so the person's own folder still takes the chat.
    finish(&hub, &id, &receive, Some(&work)).await.unwrap();
    assert_eq!(hub.resolve(&id).unwrap().meta().cwd, work);
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&dir);
}

/// What waits in a chat another machine wrote runs when the person continues it: a request no
/// connection proved the person's neither ends that hold nor swaps it for one it could end.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn only_the_person_ends_the_hold_of_a_chat_from_another_machine() {
    let dir = std::env::temp_dir().join(format!("acpmux-test-{}", uuid::Uuid::now_v7()));
    let hub = hub_in(&dir);
    let (bundle, work) = peer_bundle(&dir, json!({}));
    let chat = received(&hub, &bundle, &work, json!({"fromPeer": true})).await;
    let tag = super::super::session_hold::TAG;
    let may = async |person: bool, m: &str, extra: Value| {
        let mut params = json!({"sessionId": chat.id});
        for (k, v) in extra.as_object().unwrap() {
            params[k] = v.clone();
        }
        hub.person_check(person, false, None, true, m, &params).await.is_ok()
    };
    let ends = [
        (method::MUX_SESSION_HOLD, json!({"held": false})),
        (method::MUX_TAG, json!({"remove": [tag]})),
        (method::MUX_TAG, json!({"set": {tag: "released"}})),
        (method::MUX_TAG, json!({"set": {tag: "on"}})),
    ];
    for (m, extra) in &ends {
        assert!(!may(false, m, extra.clone()).await, "a program may {m} {extra}");
        assert!(may(true, m, extra.clone()).await, "the person may not {m} {extra}");
    }
    assert!(may(false, method::MUX_SESSION_HOLD, json!({"held": true})).await);
    assert!(may(false, method::MUX_TAG, json!({"set": {"lane": "x"}})).await);
    // Any other hold stays as it was: a program that held a chat releases it.
    hub.set_session_hold(&chat, false).await.unwrap();
    hub.set_session_hold(&chat, true).await.unwrap();
    for (m, extra) in &ends {
        assert!(may(false, m, extra.clone()).await, "{m} {extra}");
    }
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&dir);
}
