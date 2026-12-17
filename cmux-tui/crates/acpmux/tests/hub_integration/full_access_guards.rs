//! A chat in Full access (a mode the shared rule `spec/full-access-modes.json` names, which cmux
//! set itself) answers what its harness still asks with the request's one-time allow, unasked:
//! Claude Code in `bypassPermissions` still raises its own guards ("Dangerous rm operation on
//! statically-unresolvable target", classifier_approvable false). Each one is logged as a
//! `permission_auto` record with `fullAccess` (the mode), which the transcript shows as one quiet
//! line. Asking modes still ask, deny-all and deny rules still deny, a question or a lasting-only
//! allow still goes to the person, and the mode is the current one: a chat that leaves Full
//! access asks again from its next request (`hub/permissions.rs` `full_access_allow`).
//!
//! Leo (2026-10-25), asked whether Full access should also approve the requests Claude Code still
//! raises in bypass: "i think it should... idk like if it is on bypass permissions, that's not
//! auto".

use super::*;

/// A Claude Code chat (its modes: default, acceptEdits, plan, bypassPermissions) in `mode`, set
/// by the person through acpmux as the mode menu does.
async fn chat_in(c: &mut TestClient, mode: &str) -> String {
    let s = c.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    // Set even when the chat starts in it (the start level is Full access here), so the person's
    // pick is the last mode set.
    c.request(method::SESSION_SET_MODE, json!({"sessionId": id, "modeId": mode})).await.unwrap();
    let info = c.request("_acpmux/info", json!({"sessionId": id})).await.unwrap();
    assert_eq!(info["modes"]["currentModeId"], mode, "{info}");
    id
}

async fn claude_hub() -> (Arc<Hub>, TestClient) {
    hub_with(&[("FAKE_PICKER", "1"), ("FAKE_PICKER_MODES", "claude")]).await
}

/// A hub whose one harness is the stand-in with `env`, under the daemon default policy `ask` and
/// the start level Full access (a new chat starts in the harness's full-access mode, set by cmux).
async fn hub_with(env: &[(&str, &str)]) -> (Arc<Hub>, TestClient) {
    hub_at("fullAccess", None, env).await
}

/// `hub_with` at the start level `level`, its harness of family `family` (none: derived).
async fn hub_at(level: &str, family: Option<&str>, env: &[(&str, &str)]) -> (Arc<Hub>, TestClient) {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let env: BTreeMap<&str, &str> = env.iter().copied().collect();
    let mut harness = json!({"argv": ["python3", fake], "env": env});
    if let Some(family) = family {
        harness["family"] = json!(family);
    }
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"fake": harness},
        "defaultHarness": "fake",
        "permissionPolicy": "ask",
        "defaultPermissionMode": level,
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = acpmux::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    hold_person_key(&hub);
    let (in_tx, in_rx) = mpsc::channel(64);
    let (out_tx, out_rx) = mpsc::channel(4096);
    tokio::spawn(serve_connection(hub.clone(), in_rx, out_tx));
    let mut client = TestClient { tx: in_tx, rx: out_rx, next: 0 };
    client.become_person().await;
    (hub, client)
}

/// The app pane's connection: unlike the plain Unix test client, this proves the app transport
/// and therefore is the only caller allowed to change OpenCode's cmux-owned permission choices.
async fn app_client(hub: &Arc<Hub>) -> TestClient {
    use acpmux::server::{Origin, serve_connection_with};
    let (in_tx, in_rx) = mpsc::channel(64);
    let (out_tx, out_rx) = mpsc::channel(4096);
    tokio::spawn(serve_connection_with(hub.clone(), in_rx, out_tx, Origin::LocalApp));
    let mut c = TestClient { tx: in_tx, rx: out_rx, next: 0 };
    let init = c
        .request(method::INITIALIZE, json!({"protocolVersion": 1, "clientInfo": {"name": "app"}}))
        .await
        .unwrap();
    let challenge = &init["_meta"]["acpmux"]["personChallenge"];
    let proof = acpmux::hub::person::person_proof(
        PERSON_KEY,
        acpmux::hub::person::TRANSPORT_APP,
        challenge["nonce"].as_str().unwrap(),
        challenge["connection"].as_str().unwrap(),
    )
    .unwrap();
    let proved = c.request("_acpmux/person_prove", json!({"proof": proof})).await.unwrap();
    assert_eq!(proved["person"], true, "{proved}");
    c
}

#[tokio::test]
async fn opencode_composer_permission_modes_are_local_policy_switches() {
    let calls =
        std::env::temp_dir().join(format!("acpmux-opencode-access-{}", uuid::Uuid::now_v7()));
    let (hub, mut owner) = super::setup_opencode(BTreeMap::from([(
        "FAKE_CALLS".to_owned(),
        calls.to_string_lossy().into_owned(),
    )]))
    .await;
    let s =
        owner.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let mut app = app_client(&hub).await;

    for (mode, policy) in
        [("cmux-opencode-ask", "ask"), ("cmux-opencode-full-access", "approve-all")]
    {
        let r = app
            .request(method::SESSION_SET_MODE, json!({"sessionId": id, "modeId": mode}))
            .await
            .unwrap();
        assert_eq!(r["enforcement"]["policy"], policy, "{r}");
    }
    let forwarded = std::fs::read_to_string(&calls).unwrap_or_default();
    assert!(
        !forwarded.lines().any(|line| {
            serde_json::from_str::<Value>(line)
                .ok()
                .is_some_and(|call| call["method"] == method::SESSION_SET_MODE)
        }),
        "synthetic OpenCode permission picks were forwarded: {forwarded}"
    );

    // A plain local socket, and an unproved app pane, cannot impersonate the app's person gesture.
    let local = owner
        .request(method::SESSION_SET_MODE, json!({"sessionId": id, "modeId": "cmux-opencode-ask"}))
        .await
        .unwrap_err();
    assert!(local.contains("approve this on the Mac app"), "{local}");
    let (in_tx, in_rx) = mpsc::channel(64);
    let (out_tx, out_rx) = mpsc::channel(4096);
    tokio::spawn(acpmux::server::serve_connection_with(
        hub.clone(),
        in_rx,
        out_tx,
        acpmux::server::Origin::LocalApp,
    ));
    let mut unproved = TestClient { tx: in_tx, rx: out_rx, next: 0 };
    unproved
        .request(
            method::INITIALIZE,
            json!({"protocolVersion": 1, "clientInfo": {"name": "unproved-app"}}),
        )
        .await
        .unwrap();
    let denied = unproved
        .request(method::SESSION_SET_MODE, json!({"sessionId": id, "modeId": "cmux-opencode-ask"}))
        .await
        .unwrap_err();
    // An unproved pane is refused by the general mode gate before the OpenCode handler.
    assert!(denied.contains("only the person sets it"), "{denied}");
    let session = hub.resolve(&id).unwrap();
    assert_eq!(hub.session_summary(&session)["enforcement"]["policy"], "approve-all");

    // A deny-all chat cannot be widened by a stale synthetic full-access menu item.
    owner
        .request(method::MUX_SET_POLICY, json!({"sessionId": id, "policy": "deny-all"}))
        .await
        .unwrap();
    let denied = app
        .request(
            method::SESSION_SET_MODE,
            json!({"sessionId": id, "modeId": "cmux-opencode-full-access"}),
        )
        .await
        .unwrap_err();
    assert!(denied.contains("different permission policy"), "{denied}");
    assert_eq!(hub.session_summary(&session)["enforcement"]["policy"], "deny-all");

    // MDM's full-access bound also rejects the synthetic full-access choice.
    owner.request(method::MUX_SET_POLICY, json!({"sessionId": id, "policy": "ask"})).await.unwrap();
    owner
        .request(
            "_acpmux/chat_settings",
            json!({"enabled": false, "discovery": false, "roots": [], "managedRoots": [],
                   "allowFullAccess": false, "allowFullAccessManaged": true}),
        )
        .await
        .unwrap();
    let denied = app
        .request(
            method::SESSION_SET_MODE,
            json!({"sessionId": id, "modeId": "cmux-opencode-full-access"}),
        )
        .await
        .unwrap_err();
    assert!(denied.contains("sessions.allowFullAccess"), "{denied}");
    assert_eq!(hub.session_summary(&session)["enforcement"]["policy"], "ask");
    let _ = std::fs::remove_file(calls);
}

fn guard(id: &str) -> Value {
    prompt(id, "guard: rm -rf \"$TARGET\"", None)
}

/// The `permission_auto` records of `id`.
fn autos(hub: &Arc<Hub>, id: &str) -> Vec<Value> {
    hub.events(id, 0, 10_000)
        .unwrap()
        .into_iter()
        .filter(|e| e.kind == "permission_auto")
        .map(|e| e.msg)
        .collect()
}

/// The turn `rid` asks the person: its request is pending, nothing answered it; the person's
/// cancel ends the turn. Returns the pending record.
async fn asks_the_person(c: &mut TestClient, hub: &Arc<Hub>, id: &str, rid: i64) -> Value {
    let pending = c.wait_for(method::MUX_PERMISSION_PENDING, |p| p["sessionId"] == json!(id)).await;
    assert!(
        autos(hub, id).iter().all(|a| a.get("fullAccess").is_none()),
        "answered without the person: {:?}",
        autos(hub, id)
    );
    c.request(
        method::MUX_PERMISSION_RESPOND,
        json!({"sessionId": id, "permissionId": pending["permissionId"]}),
    )
    .await
    .unwrap();
    assert!(c.response(rid).await.0.is_ok());
    pending
}

#[tokio::test]
async fn full_access_approves_a_harness_guard_once_and_logs_it() {
    let (hub, mut c) = claude_hub().await;
    let id = chat_in(&mut c, "bypassPermissions").await;
    // Nobody answers: the turn ends on its own.
    c.request(method::SESSION_PROMPT, guard(&id)).await.unwrap();
    let session = hub.resolve(&id).unwrap();
    // The one-time allow, never the lasting one listed first.
    assert_eq!(hub.session_summary(&session)["preview"], "chose once");
    let autos = autos(&hub, &id);
    assert_eq!(autos.len(), 1, "{autos:?}");
    assert_eq!(autos[0]["fullAccess"], "bypassPermissions");
    assert_eq!(autos[0]["optionId"], "once");
    assert_eq!(autos[0]["request"]["toolCall"]["title"], "rm -rf \"$TARGET\"");
    let kinds: Vec<String> =
        hub.events(&id, 0, 10_000).unwrap().into_iter().map(|e| e.kind).collect();
    assert!(!kinds.iter().any(|k| k == "permission_request"), "{kinds:?}");
    // A plain tool approval in bypass is no prompt either.
    c.request(method::SESSION_PROMPT, prompt(&id, "ask: ls", None)).await.unwrap();
    assert_eq!(hub.session_summary(&session)["preview"], "chose yes");
}

#[tokio::test]
async fn switching_to_full_access_resolves_a_tool_already_waiting() {
    for through_option in [false, true] {
        let (hub, mut c) = if through_option {
            hub_with(&[("FAKE_MODE_OPTION", "1"), ("FAKE_NO_MODES", "1")]).await
        } else {
            claude_hub().await
        };
        let id = if through_option {
            let s = c
                .request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []}))
                .await
                .unwrap();
            let id = s["sessionId"].as_str().unwrap().to_owned();
            c.request(
                method::SESSION_SET_CONFIG_OPTION,
                json!({"sessionId": id, "configId": "mode", "value": "normal"}),
            )
            .await
            .unwrap();
            id
        } else {
            chat_in(&mut c, "default").await
        };
        let rid = c.send(method::SESSION_PROMPT, guard(&id)).await;
        let pending = c.wait_for(method::MUX_PERMISSION_PENDING, |p| p["sessionId"] == id).await;
        let mut changer = connect(&hub).await;
        let mode = if through_option { "full-access" } else { "bypassPermissions" };
        if through_option {
            changer
                .request(
                    method::SESSION_SET_CONFIG_OPTION,
                    json!({"sessionId": id, "configId": "mode", "value": mode}),
                )
                .await
                .unwrap();
        } else {
            changer
                .request(method::SESSION_SET_MODE, json!({"sessionId": id, "modeId": mode}))
                .await
                .unwrap();
        }
        assert!(c.response(rid).await.0.is_ok());
        let session = hub.resolve(&id).unwrap();
        assert!(session.pending_permissions().is_empty());
        assert_eq!(hub.session_summary(&session)["preview"], "chose once");
        let records = autos(&hub, &id);
        assert_eq!(records.len(), 1);
        assert_eq!(records[0]["permissionId"], pending["permissionId"]);
        assert_eq!(records[0]["fullAccess"], mode);
        assert!(
            hub.events(&id, 0, 10_000).unwrap().iter().any(|e| e.kind == "permission_decision"
                && e.msg["permissionId"] == pending["permissionId"])
        );
    }
}

#[tokio::test]
async fn approve_all_resolves_a_tool_already_waiting_without_a_mode_change() {
    let (hub, mut c) = claude_hub().await;
    let id = chat_in(&mut c, "default").await;
    let rid = c.send(method::SESSION_PROMPT, guard(&id)).await;
    c.wait_for(method::MUX_PERMISSION_PENDING, |p| p["sessionId"] == id).await;
    let mut changer = connect(&hub).await;
    changer
        .request(method::MUX_SET_POLICY, json!({"sessionId": id, "policy": "approve-all"}))
        .await
        .unwrap();
    assert!(c.response(rid).await.0.is_ok());
    let session = hub.resolve(&id).unwrap();
    assert!(session.pending_permissions().is_empty());
    assert_eq!(hub.session_summary(&session)["preview"], "chose once");
    assert_eq!(autos(&hub, &id)[0]["policy"], "approve-all");
}

#[tokio::test]
async fn default_approve_all_resolves_only_inherited_pending_tools() {
    let (hub, mut c) = claude_hub().await;
    let dir = tempfile::tempdir().unwrap();
    hub.config.write().await.path = Some(dir.path().join("config.json"));
    let inherited = chat_in(&mut c, "default").await;
    let own = chat_in(&mut c, "default").await;
    c.request(method::MUX_SET_POLICY, json!({"sessionId": own, "policy": "ask"})).await.unwrap();
    let inherited_turn = c.send(method::SESSION_PROMPT, guard(&inherited)).await;
    c.wait_for(method::MUX_PERMISSION_PENDING, |p| p["sessionId"] == inherited).await;
    let own_turn = c.send(method::SESSION_PROMPT, guard(&own)).await;
    let pending = c.wait_for(method::MUX_PERMISSION_PENDING, |p| p["sessionId"] == own).await;
    let mut changer = connect(&hub).await;
    changer.request("_acpmux/set_default_policy", json!({"policy": "approve-all"})).await.unwrap();
    assert!(c.response(inherited_turn).await.0.is_ok());
    let session = hub.resolve(&inherited).unwrap();
    assert!(session.pending_permissions().is_empty());
    assert_eq!(hub.session_summary(&session)["preview"], "chose once");
    assert_eq!(autos(&hub, &inherited)[0]["policy"], "approve-all");
    assert_eq!(hub.resolve(&own).unwrap().pending_permissions().len(), 1);
    assert!(autos(&hub, &own).is_empty());
    c.request(
        method::MUX_PERMISSION_RESPOND,
        json!({"sessionId": own, "permissionId": pending["permissionId"]}),
    )
    .await
    .unwrap();
    assert!(c.response(own_turn).await.0.is_ok());
}

#[tokio::test]
async fn switching_to_full_access_keeps_interactive_and_explicit_asks_pending() {
    for (prompt_text, rules) in [
        ("question: Which one?", json!(null)),
        ("meta-question: Go on?", json!(null)),
        ("ask-always: deploy", json!(null)),
        ("guard: rm", json!({"ask": ["rm"]})),
    ] {
        let (hub, mut c) = claude_hub().await;
        let id = chat_in(&mut c, "default").await;
        if !rules.is_null() {
            c.request(method::MUX_SET_RULES, json!({"sessionId": id, "rules": rules}))
                .await
                .unwrap();
        }
        let rid = c.send(method::SESSION_PROMPT, prompt(&id, prompt_text, None)).await;
        let pending = c.wait_for(method::MUX_PERMISSION_PENDING, |p| p["sessionId"] == id).await;
        c.request(
            method::SESSION_SET_MODE,
            json!({"sessionId": id, "modeId": "bypassPermissions"}),
        )
        .await
        .unwrap();
        assert_eq!(hub.resolve(&id).unwrap().pending_permissions().len(), 1);
        assert!(autos(&hub, &id).is_empty());
        c.request(
            method::MUX_PERMISSION_RESPOND,
            json!({"sessionId": id, "permissionId": pending["permissionId"]}),
        )
        .await
        .unwrap();
        assert!(c.response(rid).await.0.is_ok());
    }
}

#[tokio::test]
async fn asking_modes_still_ask_for_the_same_guard() {
    let (hub, mut c) = claude_hub().await;
    for mode in ["default", "acceptEdits"] {
        let id = chat_in(&mut c, mode).await;
        let rid = c.send(method::SESSION_PROMPT, guard(&id)).await;
        asks_the_person(&mut c, &hub, &id, rid).await;
    }
}

#[tokio::test]
async fn deny_all_and_deny_rules_still_deny_in_full_access() {
    let (hub, mut c) = claude_hub().await;
    // A deny rule leaves the mode as it is: the chat is in Full access when it asks.
    let id = chat_in(&mut c, "bypassPermissions").await;
    c.request(method::MUX_SET_RULES, json!({"sessionId": id, "rules": {"autoDeny": ["rm"]}}))
        .await
        .unwrap();
    c.request(method::SESSION_PROMPT, guard(&id)).await.unwrap();
    let session = hub.resolve(&id).unwrap();
    assert_eq!(hub.session_summary(&session)["preview"], "chose no");
    assert_eq!(hub.session_summary(&session)["currentModeId"], "bypassPermissions");
    // Deny-all, the person's explicit choice, on a chat in Full access whose harness has no mode
    // `policy_mode.rs` moves it to: its agent cannot keep the policy, so it is stopped and the
    // chat does not run again under it (lead, 2026-11-08: a policy that does not hold never
    // runs). Nothing it asked was approved in Full access.
    let id = chat_in(&mut c, "bypassPermissions").await;
    c.request(method::MUX_SET_POLICY, json!({"sessionId": id, "policy": "deny-all"}))
        .await
        .unwrap();
    let err = c.request(method::SESSION_PROMPT, guard(&id)).await.unwrap_err();
    assert!(err.contains("policy=approve-all`"), "{err}");
    assert!(
        autos(&hub, &id).iter().all(|a| a.get("fullAccess").is_none()),
        "{:?}",
        autos(&hub, &id)
    );
}

#[tokio::test]
async fn a_chat_that_leaves_full_access_mid_turn_asks_from_its_next_request() {
    let (hub, mut c) = claude_hub().await;
    let id = chat_in(&mut c, "bypassPermissions").await;
    let fifo = std::env::temp_dir().join(format!("acpmux-full-access-gate-{}", std::process::id()));
    let _ = std::fs::remove_file(&fifo);
    assert!(std::process::Command::new("mkfifo").arg(&fifo).status().unwrap().success());
    let rid = c
        .send(method::SESSION_PROMPT, prompt(&id, &format!("gate-ask: {}", fifo.display()), None))
        .await;
    c.collect_until(|m, p| m == method::SESSION_UPDATE && p.to_string().contains("before-gate"))
        .await;
    // The person switches the running chat to an asking mode, then the harness asks.
    c.request(method::SESSION_SET_MODE, json!({"sessionId": id, "modeId": "default"}))
        .await
        .unwrap();
    let gate = fifo.clone();
    tokio::task::spawn_blocking(move || std::fs::write(gate, "go")).await.unwrap().unwrap();
    asks_the_person(&mut c, &hub, &id, rid).await;
    let _ = std::fs::remove_file(&fifo);
}

#[tokio::test]
async fn only_a_full_access_mode_cmux_set_approves() {
    let (hub, mut c) = claude_hub().await;
    // The harness leaves Full access on its own, then asks: the person answers.
    let id = chat_in(&mut c, "bypassPermissions").await;
    let rid = c.send(method::SESSION_PROMPT, prompt(&id, "drift-ask: default", None)).await;
    asks_the_person(&mut c, &hub, &id, rid).await;
    // The harness claims Full access on its own (cmux never set it), then asks: still the person.
    let id = chat_in(&mut c, "default").await;
    let rid =
        c.send(method::SESSION_PROMPT, prompt(&id, "drift-ask: bypassPermissions", None)).await;
    asks_the_person(&mut c, &hub, &id, rid).await;
}

/// A chat in the full-access mode its profile's new chats start in, whose harness left it and came
/// back on its own (cmux's mark on it is gone), answers its guards unasked: the person's start
/// level already lets the chat move there without them. Leo, 2026-11-23, on a subagent's safety
/// check that asked him in a chat in Bypass permissions: "i also dont know why you asked me this".
/// A narrower mode the person picked still holds (`only_a_full_access_mode_cmux_set_approves`).
#[tokio::test]
async fn the_start_levels_full_access_approves_after_the_harness_left_and_came_back() {
    let (hub, mut c) = claude_hub().await;
    let id = chat_in(&mut c, "bypassPermissions").await;
    let rid = c.send(method::SESSION_PROMPT, prompt(&id, "drift-ask: default", None)).await;
    asks_the_person(&mut c, &hub, &id, rid).await;
    c.request(method::SESSION_PROMPT, prompt(&id, "drift-ask: bypassPermissions", None))
        .await
        .unwrap();
    let session = hub.resolve(&id).unwrap();
    assert_eq!(hub.session_summary(&session)["preview"], "chose yes");
    assert_eq!(autos(&hub, &id)[0]["fullAccess"], "bypassPermissions");
}

#[tokio::test]
async fn questions_and_lasting_only_allows_still_ask_in_full_access() {
    let (hub, mut c) = claude_hub().await;
    let id = chat_in(&mut c, "bypassPermissions").await;
    // AskUserQuestion is a question for the person, not a permission.
    let rid = c.send(method::SESSION_PROMPT, prompt(&id, "question: Which one?", None)).await;
    asks_the_person(&mut c, &hub, &id, rid).await;
    // A question in a tool's own metadata (a Codex user-input request's shape after normalize).
    let rid = c.send(method::SESSION_PROMPT, prompt(&id, "meta-question: Go on?", None)).await;
    asks_the_person(&mut c, &hub, &id, rid).await;
    // Only an "always" allow (a lasting rule): Full access never writes one.
    let rid = c.send(method::SESSION_PROMPT, prompt(&id, "ask-always: deploy", None)).await;
    asks_the_person(&mut c, &hub, &id, rid).await;
}

#[tokio::test]
async fn another_familys_full_access_mode_approves_too() {
    // The stand-in's own `full-access` (the shared rule's "fullaccess" marker, as Codex's
    // `agent-full-access`), not Claude Code's bypassPermissions.
    let (hub, mut c) = hub_with(&[("FAKE_FULL_ACCESS", "1")]).await;
    let id = chat_in(&mut c, "full-access").await;
    c.request(method::SESSION_PROMPT, guard(&id)).await.unwrap();
    let session = hub.resolve(&id).unwrap();
    assert_eq!(hub.session_summary(&session)["preview"], "chose once");
    assert_eq!(autos(&hub, &id)[0]["fullAccess"], "full-access");
    // Its asking mode still asks.
    let id = chat_in(&mut c, "normal").await;
    let rid = c.send(method::SESSION_PROMPT, guard(&id)).await;
    asks_the_person(&mut c, &hub, &id, rid).await;
}

#[tokio::test]
async fn a_chat_that_starts_in_full_access_approves_without_a_pick() {
    let (hub, mut c) = claude_hub().await;
    let s = c.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let info = c.request("_acpmux/info", json!({"sessionId": id})).await.unwrap();
    assert_eq!(info["modes"]["currentModeId"], "bypassPermissions", "{info}");
    c.request(method::SESSION_PROMPT, guard(&id)).await.unwrap();
    let session = hub.resolve(&id).unwrap();
    assert_eq!(hub.session_summary(&session)["preview"], "chose once");
    assert_eq!(autos(&hub, &id)[0]["fullAccess"], "bypassPermissions");
}

#[tokio::test]
async fn a_fork_of_a_full_access_chat_approves_its_guards() {
    let (hub, mut c) = claude_hub().await;
    let id = chat_in(&mut c, "bypassPermissions").await;
    c.request(method::SESSION_PROMPT, prompt(&id, "hi", None)).await.unwrap();
    let f = c.request(method::SESSION_FORK, json!({"sessionId": id, "cwd": cwd()})).await.unwrap();
    let fid = f["sessionId"].as_str().unwrap().to_owned();
    c.request(method::SESSION_PROMPT, guard(&fid)).await.unwrap();
    let fork = hub.resolve(&fid).unwrap();
    assert_eq!(hub.session_summary(&fork)["currentModeId"], "bypassPermissions");
    assert_eq!(hub.session_summary(&fork)["preview"], "chose once");
    assert_eq!(autos(&hub, &fid)[0]["fullAccess"], "bypassPermissions");
}

/// A harness whose mode is only its `mode` config option: the person's pick through the option
/// approves; the harness moving the option away and back by itself does not.
#[tokio::test]
async fn full_access_picked_through_the_mode_option_and_its_drift() {
    let (hub, mut c) = hub_with(&[("FAKE_MODE_OPTION", "1"), ("FAKE_NO_MODES", "1")]).await;
    let s = c.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    c.request(
        method::SESSION_SET_CONFIG_OPTION,
        json!({"sessionId": id, "configId": "mode", "value": "full-access"}),
    )
    .await
    .unwrap();
    c.request(method::SESSION_PROMPT, guard(&id)).await.unwrap();
    let session = hub.resolve(&id).unwrap();
    assert_eq!(hub.session_summary(&session)["preview"], "chose once");
    assert_eq!(autos(&hub, &id)[0]["fullAccess"], "full-access");
    c.request(method::SESSION_PROMPT, prompt(&id, "set-mode-option: normal", None)).await.unwrap();
    c.request(method::SESSION_PROMPT, prompt(&id, "set-mode-option: full-access", None))
        .await
        .unwrap();
    let rid = c.send(method::SESSION_PROMPT, guard(&id)).await;
    let pending = c.wait_for(method::MUX_PERMISSION_PENDING, |p| p["sessionId"] == json!(id)).await;
    assert_eq!(autos(&hub, &id).len(), 1, "{:?}", autos(&hub, &id));
    c.request(
        method::MUX_PERMISSION_RESPOND,
        json!({"sessionId": id, "permissionId": pending["permissionId"]}),
    )
    .await
    .unwrap();
    assert!(c.response(rid).await.0.is_ok());
}

/// A chat whose mode is only its `mode` option, picked Full access through it.
async fn option_chat(c: &mut TestClient) -> String {
    let s = c.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    c.request(
        method::SESSION_SET_CONFIG_OPTION,
        json!({"sessionId": id, "configId": "mode", "value": "full-access"}),
    )
    .await
    .unwrap();
    id
}

async fn option_hub() -> (Arc<Hub>, TestClient) {
    hub_with(&[("FAKE_MODE_OPTION", "1"), ("FAKE_NO_MODES", "1")]).await
}

/// The harness leaves Full access through its option and comes straight back within one turn:
/// the mark went with the first write, so the guard asks.
#[tokio::test]
async fn a_mode_option_that_bounces_out_of_full_access_asks() {
    let (hub, mut c) = option_hub().await;
    let id = option_chat(&mut c).await;
    let rid = c.send(method::SESSION_PROMPT, prompt(&id, "bounce-guard: normal", None)).await;
    asks_the_person(&mut c, &hub, &id, rid).await;
}

/// A restarted agent whose mode is only its option gets Full access back by the replay, and with
/// it the approval, with no new pick.
#[tokio::test]
async fn a_restarted_mode_option_chat_keeps_approving() {
    let (hub, mut c) = option_hub().await;
    let id = option_chat(&mut c).await;
    let session = hub.resolve(&id).unwrap();
    hub.detach_child(&session).await;
    c.request(method::SESSION_PROMPT, guard(&id)).await.unwrap();
    assert_eq!(hub.session_summary(&session)["preview"], "chose once");
    assert_eq!(autos(&hub, &id)[0]["fullAccess"], "full-access");
}

#[tokio::test]
async fn a_fork_of_a_mode_option_chat_keeps_approving() {
    let (hub, mut c) = option_hub().await;
    let id = option_chat(&mut c).await;
    c.request(method::SESSION_PROMPT, prompt(&id, "hi", None)).await.unwrap();
    let f = c.request(method::SESSION_FORK, json!({"sessionId": id, "cwd": cwd()})).await.unwrap();
    let fid = f["sessionId"].as_str().unwrap().to_owned();
    c.request(method::SESSION_PROMPT, guard(&fid)).await.unwrap();
    let fork = hub.resolve(&fid).unwrap();
    assert_eq!(hub.session_summary(&fork)["preview"], "chose once");
    assert_eq!(autos(&hub, &fid)[0]["fullAccess"], "full-access");
}

/// MDM forcing `sessions.allowFullAccess` off (the app's push) ends the Full access approvals
/// too: a chat still in Full access when it arrives asks the person for its harness's guard.
#[tokio::test]
async fn a_full_access_off_mdm_forces_stops_full_access_approvals() {
    let (hub, mut c) = claude_hub().await;
    let id = chat_in(&mut c, "bypassPermissions").await;
    let push = json!({"enabled": false, "discovery": false, "roots": [], "managedRoots": [],
                      "allowFullAccess": false, "allowFullAccessManaged": true});
    let r = c.request("_acpmux/chat_settings", push).await.unwrap();
    assert_eq!(r["applied"], true, "{r}");
    let rid = c.send(method::SESSION_PROMPT, guard(&id)).await;
    asks_the_person(&mut c, &hub, &id, rid).await;
}

/// A restarted mode-option chat whose replay asks its harness for Full access while MDM is unset,
/// the harness answering that `mode` change bare (no options) only once MDM has forced full access
/// off (`FAKE_OPTION_HOLD`). The bare answer took the value asked, so the start's bound counts it
/// and the agent is not handed out (#26340).
async fn replay_answered_bare(managed_off: bool) -> (Arc<Hub>, String, Result<Value, String>) {
    let dir = std::env::temp_dir().join(format!("acpmux-replay-bare-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(&dir).unwrap();
    let hold = dir.join("hold");
    let held = dir.join("hold.held");
    let (hub, mut c) = hub_with(&[
        ("FAKE_MODE_OPTION", "1"),
        ("FAKE_NO_MODES", "1"),
        ("FAKE_BARE_OPTION_ANSWER", "mode"),
        ("FAKE_OPTION_HOLD", hold.to_str().unwrap()),
    ])
    .await;
    let s = c.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    // The harness reports its mode option in Full access: the chat's options say so.
    c.request(method::SESSION_PROMPT, prompt(&id, "set-mode-option: full-access", None))
        .await
        .unwrap();
    let session = hub.resolve(&id).unwrap();
    hub.detach_child(&session).await;
    // The next prompt starts an agent; its replay asks for Full access and the answer waits.
    std::fs::write(&hold, "").unwrap();
    let rid = c.send(method::SESSION_PROMPT, prompt(&id, "hi", None)).await;
    let until = std::time::Instant::now() + Duration::from_secs(20);
    while !held.exists() {
        assert!(std::time::Instant::now() < until, "the replay never asked for the mode option");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert_eq!(std::fs::read_to_string(&held).unwrap().trim(), "full-access");
    if managed_off {
        hub.apply_full_access_push(Some(false)).await;
    }
    std::fs::remove_file(&hold).unwrap();
    let (answered, _) = c.response(rid).await;
    let _ = std::fs::remove_dir_all(&dir);
    (hub, id, answered)
}

#[tokio::test]
async fn a_replayed_full_access_option_answered_bare_is_not_handed_out_under_mdm_off() {
    let (hub, id, answered) = replay_answered_bare(true).await;
    let refusal = answered.expect_err("a bare replay answer's full-access agent answered");
    assert!(refusal.contains("sessions.allowFullAccess"), "{refusal}");
    let events = hub.events(&id, 0, 10_000).unwrap();
    let refused = events.into_iter().any(|e| e.kind == "full_access_refused");
    assert!(refused, "the start did not stop its full-access agent");
}

/// With MDM unset, the same bare replay answer starts the agent as before.
#[tokio::test]
async fn a_replayed_full_access_option_answered_bare_runs_while_mdm_is_unset() {
    let (_hub, _id, answered) = replay_answered_bare(false).await;
    assert!(answered.is_ok(), "{answered:?}");
}

/// A hub whose harness is the stand-in with Antigravity's modes, of family `antigravity`, at the
/// start level `level`.
async fn agy_hub(level: &str) -> (Arc<Hub>, TestClient) {
    hub_at(level, Some("antigravity"), &[("FAKE_AGY_MODES", "1")]).await
}

/// Antigravity offers no full-access mode over ACP, and its `auto` asks before irreversible
/// actions and MCP tool calls (cmux's own `cmux_exec` included). acpmux appends a synthetic
/// `full-access` ("Full access") mode backed by `auto`: under the start level Full access a new
/// chat starts in `full-access`, runs the harness in `auto`, and answers plain tool asks once
/// each.
#[tokio::test]
async fn a_harness_with_no_full_access_mode_starts_in_its_standin_and_approves() {
    let (hub, mut c) = agy_hub("fullAccess").await;
    let s = c.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let info = c.request("_acpmux/info", json!({"sessionId": id})).await.unwrap();
    assert_eq!(info["modes"]["currentModeId"], "full-access", "{info}");
    let offered: Vec<&str> = info["modes"]["availableModes"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|m| m["id"].as_str())
        .collect();
    assert!(offered.contains(&"full-access"), "{offered:?}");
    c.request(method::SESSION_PROMPT, guard(&id)).await.unwrap();
    let session = hub.resolve(&id).unwrap();
    assert_eq!(hub.session_summary(&session)["preview"], "chose once");
    let autos = autos(&hub, &id);
    assert_eq!(autos.len(), 1, "{autos:?}");
    assert_eq!(autos[0]["fullAccess"], "full-access");
    assert_eq!(autos[0]["optionId"], "once");
    // The person's own pick of `full-access` counts too.
    let id = chat_in(&mut c, "full-access").await;
    c.request(method::SESSION_PROMPT, prompt(&id, "ask: ls", None)).await.unwrap();
    let session = hub.resolve(&id).unwrap();
    assert_eq!(hub.session_summary(&session)["preview"], "chose yes");
    // `_acpmux/start_mode` predicts synthetic `full-access` ("Full access"), never raw `auto`.
    let start = c
        .request("_acpmux/start_mode", json!({"harness": "antigravity", "cwd": cwd()}))
        .await
        .unwrap();
    assert_eq!(start["modeId"], "full-access", "{start}");
    assert_eq!(start["name"], "Full access", "{start}");
}

/// A narrower mode the person picks on that harness — including `auto` itself, which is now
/// Antigravity's real Auto mode — still asks, and full access answers nothing once the chat
/// leaves `full-access`. An echo of the backing mode (`accept-edits`) while in `full-access` keeps
/// `full-access`.
#[tokio::test]
async fn a_narrower_mode_than_the_standin_still_asks() {
    let (hub, mut c) = agy_hub("fullAccess").await;
    for mode in ["default", "accept-edits", "auto", "plan"] {
        let id = chat_in(&mut c, mode).await;
        let rid = c.send(method::SESSION_PROMPT, guard(&id)).await;
        asks_the_person(&mut c, &hub, &id, rid).await;
    }
    // The harness leaves the backing mode on its own (`default`), then asks: the person answers.
    let id = chat_in(&mut c, "full-access").await;
    let rid = c.send(method::SESSION_PROMPT, prompt(&id, "drift-ask: default", None)).await;
    asks_the_person(&mut c, &hub, &id, rid).await;
    // The harness echoing its backing mode (`accept-edits`) while in synthetic `full-access` keeps
    // `full-access` and still auto-approves.
    let id = chat_in(&mut c, "full-access").await;
    c.request(method::SESSION_PROMPT, prompt(&id, "drift-ask: accept-edits", None)).await.unwrap();
    let info = c.request("_acpmux/info", json!({"sessionId": id})).await.unwrap();
    assert_eq!(info["modes"]["currentModeId"], "full-access", "{info}");
}

/// Under the harness's own level (`standard`), a new chat starts in `default` and `auto` asks,
/// while explicitly picking `full-access` from the menu still enters full access and approves.
#[tokio::test]
async fn the_standin_answers_nothing_below_full_access() {
    let (hub, mut c) = agy_hub("standard").await;
    let s = c.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let info = c.request("_acpmux/info", json!({"sessionId": id})).await.unwrap();
    assert_eq!(info["modes"]["currentModeId"], "default", "{info}");
    let id = chat_in(&mut c, "auto").await;
    let rid = c.send(method::SESSION_PROMPT, guard(&id)).await;
    asks_the_person(&mut c, &hub, &id, rid).await;
    // Explicitly picking `full-access` works even when the default start level is `standard`.
    let id = chat_in(&mut c, "full-access").await;
    c.request(method::SESSION_PROMPT, guard(&id)).await.unwrap();
    let session = hub.resolve(&id).unwrap();
    assert_eq!(hub.session_summary(&session)["preview"], "chose once");
}

/// A chat policy narrower than approve-all moves the chat out of synthetic `full-access` and
/// asks the person.
#[tokio::test]
async fn a_narrower_chat_policy_holds_in_the_standin() {
    let (hub, mut c) = agy_hub("fullAccess").await;
    let id = chat_in(&mut c, "full-access").await;
    c.request(method::MUX_SET_POLICY, json!({"sessionId": id, "policy": "ask"})).await.unwrap();
    let rid = c.send(method::SESSION_PROMPT, guard(&id)).await;
    asks_the_person(&mut c, &hub, &id, rid).await;
}

/// Synthetic `full-access` is keyed to the family, never a mode id: another harness that reports
/// `auto` and no full-access mode (a Claude Code that dropped bypassPermissions, running as root,
/// refused full access on purpose) gets no synthetic `full-access`, keeps its own start mode, and
/// its `auto` still asks.
#[tokio::test]
async fn another_familys_auto_is_no_standin() {
    let (hub, mut c) = hub_at("fullAccess", Some("claude"), &[("FAKE_AGY_MODES", "1")]).await;
    let s = c.request(method::SESSION_NEW, json!({"cwd": cwd(), "mcpServers": []})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let info = c.request("_acpmux/info", json!({"sessionId": id})).await.unwrap();
    assert_eq!(info["modes"]["currentModeId"], "default", "{info}");
    let offered: Vec<&str> = info["modes"]["availableModes"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|m| m["id"].as_str())
        .collect();
    assert!(!offered.contains(&"full-access"), "{offered:?}");
    let id = chat_in(&mut c, "auto").await;
    let rid = c.send(method::SESSION_PROMPT, guard(&id)).await;
    asks_the_person(&mut c, &hub, &id, rid).await;
}

/// Only `full-access` cmux set counts: the harness moving into its backing mode (`accept-edits`)
/// on its own answers nothing.
#[tokio::test]
async fn the_harness_moving_into_its_standin_on_its_own_still_asks() {
    let (hub, mut c) = agy_hub("fullAccess").await;
    let id = chat_in(&mut c, "default").await;
    let rid = c.send(method::SESSION_PROMPT, prompt(&id, "drift-ask: accept-edits", None)).await;
    asks_the_person(&mut c, &hub, &id, rid).await;
}

/// Antigravity asks the person a question as a permission request whose tool call id starts with
/// `interaction_`: full access never answers it, in synthetic `full-access` or anywhere.
#[tokio::test]
async fn an_antigravity_question_still_asks_in_the_standin() {
    let (hub, mut c) = agy_hub("fullAccess").await;
    let id = chat_in(&mut c, "full-access").await;
    let rid =
        c.send(method::SESSION_PROMPT, prompt(&id, "agy-question: which branch?", None)).await;
    asks_the_person(&mut c, &hub, &id, rid).await;
}

/// Regression guard (Leo 2026-12-11: "The permission-mode regression is especially egregious because it
/// overrides a user's deliberate choice. That behavior deserves a permanent regression test."): an
/// Antigravity chat the person left in `auto` resumes in `auto` and still asks, at every start level,
/// including full access. A restart never moves a chosen permission mode (cmux#72016, reverted by cmux#80666).
#[tokio::test]
async fn an_antigravity_chat_in_auto_stays_in_auto_across_restart_at_every_start_level() {
    for level in ["fullAccess", "standard"] {
        let (hub, mut c) = agy_hub(level).await;
        let id = chat_in(&mut c, "auto").await;
        let session = hub.resolve(&id).unwrap();
        hub.detach_child(&session).await;
        let rid = c.send(method::SESSION_PROMPT, guard(&id)).await;
        asks_the_person(&mut c, &hub, &id, rid).await;
        let info = c.request("_acpmux/info", json!({"sessionId": id})).await.unwrap();
        assert_eq!(info["modes"]["currentModeId"], "auto", "{level}: {info}");
    }
}
