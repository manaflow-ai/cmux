use super::{
    asked, config_takes_vm_boundary, forwards, owner, remote_profile_requires_asking_mode,
    vm_boundary_allows_agent_tools, vm_boundary_peer_approves,
};
use crate::hub::Control;
use crate::server::ConnAuth;
use serde_json::json;

#[test]
fn only_a_peer_token_connection_asking_for_itself_asks_for_the_vm_boundary() {
    let vm = json!({"_meta": {"acpmux": {"vmBoundary": true}}});
    assert!(asked(ConnAuth::PeerToken, Control::Peer, &vm));
    // A peer forwarding for its own Web client (`via: web`).
    assert!(!asked(ConnAuth::PeerToken, Control::Web, &vm));
    for auth in [
        ConnAuth::ListenerToken,
        ConnAuth::LocalApp,
        ConnAuth::LocalSocket,
        ConnAuth::Device,
        ConnAuth::ReadOnlyDevice,
        ConnAuth::None,
    ] {
        for control in [Control::Peer, Control::Local, Control::Web] {
            assert!(!asked(auth, control, &vm), "{auth:?} {control:?}");
        }
    }
    for other in [
        json!({}),
        json!({"_meta": {"acpmux": {"vmBoundary": "true"}}}),
        json!({"vmBoundary": true}),
    ] {
        assert!(!asked(ConnAuth::PeerToken, Control::Peer, &other), "{other}");
    }
}

#[test]
fn only_the_persons_own_clients_get_the_boundary_forwarded() {
    assert!(forwards(ConnAuth::LocalSocket, Control::Local));
    assert!(forwards(ConnAuth::LocalApp, Control::Local));
    assert!(forwards(ConnAuth::PeerToken, Control::Peer));
    assert!(!forwards(ConnAuth::PeerToken, Control::Web), "a peer's own Web client");
    for auth in
        [ConnAuth::ListenerToken, ConnAuth::Device, ConnAuth::ReadOnlyDevice, ConnAuth::None]
    {
        for control in [Control::Peer, Control::Local, Control::Web] {
            assert!(!forwards(auth, control), "{auth:?} {control:?}");
        }
    }
}

#[test]
fn a_request_forwarded_for_a_paired_machine_is_never_the_owners() {
    let device = json!({"_meta": {"acpmux": {"via": "device", "vmBoundary": true}}});
    assert!(!owner(ConnAuth::PeerToken, Control::Peer, &device));
    assert!(!asked(ConnAuth::PeerToken, Control::Peer, &device));
    assert!(owner(ConnAuth::PeerToken, Control::Peer, &json!({})));
    assert!(!owner(ConnAuth::Device, Control::Peer, &json!({})), "a paired client");
    assert!(owner(ConnAuth::LocalApp, Control::Local, &json!({})));
}

#[test]
fn only_the_owner_peer_with_the_vm_boundary_gets_approve_all() {
    assert!(vm_boundary_peer_approves(true, false, true, true));
    assert!(!vm_boundary_peer_approves(true, false, false, true), "a Web client still asks");
    assert!(!vm_boundary_peer_approves(true, true, true, true), "never on a Mac");
    assert!(!vm_boundary_peer_approves(false, false, true, true), "only with the boundary");
    assert!(
        !vm_boundary_peer_approves(true, false, true, false),
        "never while MDM forces full access off"
    );
}

#[test]
fn an_owner_peer_full_access_policy_takes_the_boundary() {
    for params in [
        json!({"policy": "approve-all"}),
        json!({"_meta": {"acpmux": {"policy": "approve-all"}}}),
        json!({"policy": "yolo"}),
    ] {
        assert!(asked(ConnAuth::PeerToken, Control::Peer, &params), "{params}");
    }
    for params in [
        json!({"policy": "ask"}),
        json!({"_meta": {"acpmux": {"policy": "workspace-write"}}}),
        json!({"policy": 42}),
        json!({"policy": "approve-all", "_meta": {"acpmux": {"policy": "ask"}}}),
        json!({"policy": "approve-all", "_meta": {"acpmux": {"vmBoundary": false}}}),
    ] {
        assert!(!asked(ConnAuth::PeerToken, Control::Peer, &params), "{params}");
    }
}

#[test]
fn full_access_policy_cannot_be_forged_by_web_or_device_requests() {
    let policy = json!({"_meta": {"acpmux": {"policy": "approve-all"}}});
    for auth in
        [ConnAuth::ListenerToken, ConnAuth::Device, ConnAuth::ReadOnlyDevice, ConnAuth::None]
    {
        for control in [Control::Web, Control::Local, Control::Peer] {
            assert!(!asked(auth, control, &policy), "{auth:?} {control:?}");
        }
    }
    let via_device = json!({"_meta": {"acpmux": {"policy": "approve-all", "via": "device"}}});
    assert!(!asked(ConnAuth::PeerToken, Control::Peer, &via_device));
    assert!(!asked(ConnAuth::PeerToken, Control::Web, &policy));
}

#[test]
fn remote_profile_asking_mode_relaxed_only_at_linux_vm_boundary() {
    let mut cfg = crate::config::Config::default();
    assert_eq!(config_takes_vm_boundary(&cfg), cfg!(target_os = "linux"));
    assert!(!remote_profile_requires_asking_mode(false, false, &cfg));
    assert!(remote_profile_requires_asking_mode(true, false, &cfg));
    assert_eq!(remote_profile_requires_asking_mode(true, true, &cfg), !cfg!(target_os = "linux"));
    cfg.vm_host = Some(false);
    assert!(!config_takes_vm_boundary(&cfg));
    assert!(remote_profile_requires_asking_mode(true, true, &cfg));
}

#[test]
fn vm_boundary_agent_tools_gate_fails_closed_on_every_guard() {
    // Positive: Linux unsandboxed vmBoundary owner VM with full access allowed and explicit approve-all.
    assert!(vm_boundary_allows_agent_tools(true, true, true, true, Some("approve-all")));
    assert!(vm_boundary_allows_agent_tools(true, true, true, true, Some("yolo")));

    // Negative: unset permission policy (`None`) MUST fail closed so daemon DenyAll/Review lockdowns hold.
    assert!(!vm_boundary_allows_agent_tools(true, true, true, true, None));

    // Negative: macOS (non-Linux) NEVER keeps remote agent tools.
    assert!(!vm_boundary_allows_agent_tools(true, false, true, true, None));
    assert!(!vm_boundary_allows_agent_tools(true, false, true, true, Some("approve-all")));

    // Negative: non-vmBoundary, vmHost: false, Web, Device, or cloud_mobile (`unsandboxed == false`).
    assert!(!vm_boundary_allows_agent_tools(false, true, true, true, None));
    assert!(!vm_boundary_allows_agent_tools(false, true, true, true, Some("approve-all")));

    // Negative: MDM disallows approve-all.
    assert!(!vm_boundary_allows_agent_tools(true, true, false, true, Some("approve-all")));

    // Negative: `off_latch().allows_full_access()` is false (`sessions.allowFullAccess` off / workspaceWrite).
    assert!(!vm_boundary_allows_agent_tools(true, true, true, false, Some("approve-all")));

    // Negative: explicit narrow or unknown permission policy MUST still strip agent tools.
    for narrow in [
        "ask",
        "deny-all",
        "approve-reads",
        "approve-edits",
        "review",
        "workspace-write",
        "unknown",
    ] {
        assert!(
            !vm_boundary_allows_agent_tools(true, true, true, true, Some(narrow)),
            "narrow policy {narrow:?} must keep agent tools stripped"
        );
    }
}

#[tokio::test]
async fn hub_remote_agent_tools_parity_for_linux_vm_boundary_and_fail_closed_negatives() {
    use crate::agent_tools::{TOOLS_ANSWER_ENV, acp_servers_for, left_out, remote_origin_answer};
    use crate::config::{Config, HarnessKind, HarnessProfile, StoreMode};
    use crate::hub::Hub;
    use crate::store::SessionMeta;
    use std::collections::BTreeMap;
    use std::path::Path;

    let dir = tempfile::tempdir().unwrap();
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Memory;
    let codex_profile: HarnessProfile =
        serde_json::from_value(json!({"argv": ["/bin/true"]})).unwrap();
    let agy_profile: HarnessProfile =
        serde_json::from_value(json!({"argv": ["/bin/true"]})).unwrap();
    let claude_profile: HarnessProfile =
        serde_json::from_value(json!({"argv": ["/bin/true"], "kind": "claude-stdio"})).unwrap();
    cfg.harnesses.insert("codex".into(), codex_profile.clone());
    cfg.harnesses.insert("antigravity".into(), agy_profile.clone());
    cfg.harnesses.insert("claude".into(), claude_profile.clone());
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);

    let make_meta = |harness: &str,
                     remote_origin: bool,
                     vm_boundary: bool,
                     policy: Option<&str>|
     -> SessionMeta {
        let mut meta: SessionMeta = serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA,
            "id": uuid::Uuid::now_v7().to_string(),
            "name": "vm-tools-test",
            "harness": harness,
            "cwd": dir.path(),
            "status": "idle",
            "remoteOrigin": remote_origin,
            "vmBoundary": vm_boundary,
            "createdAt": 1,
            "updatedAt": 1,
        }))
        .unwrap();
        meta.permission_policy = policy.map(str::to_owned);
        meta
    };

    // Positive: Linux vmBoundary owner VM ACP sessions (`codex`, `antigravity`) with explicit approve-all keep agent tools.
    for (harness, profile) in [("codex", &codex_profile), ("antigravity", &agy_profile)] {
        for policy in ["approve-all", "yolo"] {
            let meta = make_meta(harness, true, true, Some(policy));
            let stripped = hub.remote_agent_tools_stripped_for(&meta, profile.kind).await;
            let expected_stripped = !(cfg!(target_os = "linux") && hub.allows_full_access_now());
            assert_eq!(stripped, expected_stripped, "harness={harness} policy={policy}");
            assert_eq!(left_out(stripped, &BTreeMap::new(), &[]), expected_stripped);

            let mut env = BTreeMap::new();
            remote_origin_answer(&mut env, stripped);
            if !expected_stripped {
                assert!(
                    !env.contains_key(TOOLS_ANSWER_ENV),
                    "Linux vmBoundary ACP session must not force CMUX_AGENT_TOOLS_ANSWER=off"
                );
                let servers =
                    acp_servers_for(stripped, &env, &meta.id, false, false, dir.path(), None, None);
                assert!(
                    servers.as_array().is_some_and(|list| !list.is_empty()),
                    "Linux vmBoundary ACP session must receive agent_tools servers, got {servers}"
                );
                let spawned =
                    hub.spawn_profile_for(&meta, profile, &BTreeMap::new()).await.unwrap();
                assert_ne!(
                    spawned.env.get(TOOLS_ANSWER_ENV).map(String::as_str),
                    Some("off"),
                    "spawn_profile_for must not force off for Linux vmBoundary ACP session ({harness})"
                );
            }
        }
    }

    // Negative 0: remote ClaudeStdio still gets `--strict-mcp-config` in `remote_sandbox.rs`,
    // so `remote_agent_tools_stripped_for` and `spawn_profile_for` stay stripped even at vmBoundary.
    let remote_claude = make_meta("claude", true, true, Some("approve-all"));
    assert!(
        hub.remote_agent_tools_stripped_for(&remote_claude, HarnessKind::ClaudeStdio).await,
        "remote ClaudeStdio must keep remote_origin_answer and tool recording stripped"
    );
    let spawned_claude =
        hub.spawn_profile_for(&remote_claude, &claude_profile, &BTreeMap::new()).await.unwrap();
    assert_eq!(
        spawned_claude.env.get(TOOLS_ANSWER_ENV).map(String::as_str),
        Some("off"),
        "remote ClaudeStdio spawn_profile_for must keep CMUX_AGENT_TOOLS_ANSWER=off"
    );

    // Negative 1: unset permission policy (`None`) stays fail-closed (stripped) even at vmBoundary.
    let unset_policy = make_meta("codex", true, true, None);
    let stripped = hub.remote_agent_tools_stripped(&unset_policy).await;
    assert!(stripped, "permission_policy: None must stay fail-closed and strip agent tools");
    assert!(left_out(stripped, &BTreeMap::new(), &[]));
    assert_eq!(
        acp_servers_for(
            stripped,
            &BTreeMap::new(),
            &unset_policy.id,
            false,
            false,
            dir.path(),
            None,
            None,
        ),
        json!([])
    );
    let mut env = BTreeMap::new();
    remote_origin_answer(&mut env, stripped);
    assert_eq!(env.get(TOOLS_ANSWER_ENV).map(String::as_str), Some("off"));

    // Negative 2: non-vmBoundary remote session (Web / Device / non-owner / plain peer) stays stripped.
    let non_boundary = make_meta("codex", true, false, Some("approve-all"));
    let stripped = hub.remote_agent_tools_stripped(&non_boundary).await;
    assert!(stripped, "vm_boundary: false must strip agent tools");
    assert!(left_out(stripped, &BTreeMap::new(), &[]));
    assert_eq!(
        acp_servers_for(
            stripped,
            &BTreeMap::new(),
            &non_boundary.id,
            false,
            false,
            dir.path(),
            None,
            None,
        ),
        json!([])
    );
    let mut env = BTreeMap::new();
    remote_origin_answer(&mut env, stripped);
    assert_eq!(env.get(TOOLS_ANSWER_ENV).map(String::as_str), Some("off"));

    // Negative 3: explicit narrow policy (`ask`, `deny-all`, `approve-reads`, `review`) stays stripped.
    for narrow in ["ask", "deny-all", "approve-reads", "review"] {
        let meta = make_meta("codex", true, true, Some(narrow));
        let stripped = hub.remote_agent_tools_stripped(&meta).await;
        assert!(stripped, "narrow policy {narrow} must strip agent tools");
        assert!(left_out(stripped, &BTreeMap::new(), &[]));
        assert_eq!(
            acp_servers_for(
                stripped,
                &BTreeMap::new(),
                &meta.id,
                false,
                false,
                dir.path(),
                None,
                None,
            ),
            json!([])
        );
        let mut env = BTreeMap::new();
        remote_origin_answer(&mut env, stripped);
        assert_eq!(env.get(TOOLS_ANSWER_ENV).map(String::as_str), Some("off"));
    }

    // Negative 4: `vmHost: false` on host config strips agent tools even with vm_boundary: true.
    let boundary = make_meta("codex", true, true, Some("approve-all"));
    hub.config.write().await.vm_host = Some(false);
    let stripped = hub.remote_agent_tools_stripped(&boundary).await;
    assert!(stripped, "vmHost: false must strip agent tools");
    assert!(left_out(stripped, &BTreeMap::new(), &[]));
    assert_eq!(
        acp_servers_for(
            stripped,
            &BTreeMap::new(),
            &boundary.id,
            false,
            false,
            dir.path(),
            None,
            None,
        ),
        json!([])
    );
    let mut env = BTreeMap::new();
    remote_origin_answer(&mut env, stripped);
    assert_eq!(env.get(TOOLS_ANSWER_ENV).map(String::as_str), Some("off"));
    hub.config.write().await.vm_host = None;

    // Negative 5: MDM / off_latch forcing full access off strips agent tools.
    hub.apply_full_access_push(Some(false)).await;
    let stripped = hub.remote_agent_tools_stripped(&boundary).await;
    assert!(stripped, "MDM/off_latch full-access off must strip agent tools");
    assert!(left_out(stripped, &BTreeMap::new(), &[]));
    assert_eq!(
        acp_servers_for(
            stripped,
            &BTreeMap::new(),
            &boundary.id,
            false,
            false,
            dir.path(),
            None,
            None,
        ),
        json!([])
    );
    let mut env = BTreeMap::new();
    remote_origin_answer(&mut env, stripped);
    assert_eq!(env.get(TOOLS_ANSWER_ENV).map(String::as_str), Some("off"));

    // Control: local sessions (`remote_origin: false`) are never stripped by remote guard.
    let local = make_meta("codex", false, false, Some("ask"));
    assert!(!hub.remote_agent_tools_stripped(&local).await);
    let local_claude = make_meta("claude", false, false, None);
    assert!(!hub.remote_agent_tools_stripped_for(&local_claude, HarnessKind::ClaudeStdio).await);
}
