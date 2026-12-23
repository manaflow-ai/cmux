use super::super::{check, settle_web_session_mode, web_starts_asking};
use crate::config::{Config, HarnessProfile, PermissionPolicy, StoreMode};
use crate::hub::{Control, Hub};
use crate::rpc::method;
use crate::server::{ConnAuth, Origin};
use crate::store::SessionMeta;
use serde_json::json;
use std::path::Path;
use std::sync::Arc;

fn agy_hub(bin: &Path, vm_host: Option<bool>) -> Arc<Hub> {
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Memory;
    cfg.vm_host = vm_host;
    let profile: HarnessProfile = serde_json::from_value(json!({
        "argv": [bin.to_string_lossy(), "acp"],
    }))
    .unwrap();
    cfg.harnesses.insert("antigravity".into(), profile);
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

fn agy_session(hub: &Hub, cwd: &Path, vm_boundary: bool) -> Arc<crate::hub::Session> {
    agy_session_with_policy(hub, cwd, vm_boundary, None)
}

fn agy_session_with_policy(
    hub: &Hub,
    cwd: &Path,
    vm_boundary: bool,
    policy: Option<&str>,
) -> Arc<crate::hub::Session> {
    let id = uuid::Uuid::now_v7().to_string();
    let mut meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA,
        "id": id,
        "name": format!("agy-{vm_boundary}"),
        "harness": "antigravity",
        "cwd": cwd,
        "status": "idle",
        "remoteOrigin": true,
        "vmBoundary": vm_boundary,
        "modes": {
            "currentModeId": "accept-edits",
            "availableModes": [{"id": "accept-edits"}, {"id": "full-access"}],
        },
        "createdAt": 1,
        "updatedAt": 1,
    }))
    .unwrap();
    meta.permission_policy = policy.map(str::to_owned);
    hub.store.save(&meta).unwrap();
    hub.insert_test_session(meta)
}

#[tokio::test]
async fn web_starts_asking_allows_vm_host_peer_antigravity_and_refuses_web_or_non_boundary() {
    let dir = tempfile::tempdir().unwrap();
    let agy = dir.path().join("agy");
    let work = dir.path().join("work");
    std::fs::write(&agy, "#!/bin/sh\n").unwrap();
    std::fs::create_dir_all(&work).unwrap();
    let hub = agy_hub(&agy, None);

    // Positive: authenticated owner peer at Linux vmBoundary passes without pinning ask.
    let mut params = json!({"cwd": work, "_meta": {"acpmux": {"harness": "antigravity"}}});
    let res =
        web_starts_asking(&hub, Control::Peer, true, true, None, method::SESSION_NEW, &mut params)
            .await;
    assert!(res.is_ok(), "owner peer at Linux vmBoundary must pass web_starts_asking: {res:?}");
    assert!(params.get("policy").is_none(), "owner peer must not pin ask");

    // Negative: non-owner peer MUST still be refused even with vm_boundary: true.
    let mut non_owner_params =
        json!({"cwd": work, "_meta": {"acpmux": {"harness": "antigravity"}}});
    let err = web_starts_asking(
        &hub,
        Control::Peer,
        false,
        true,
        None,
        method::SESSION_NEW,
        &mut non_owner_params,
    )
    .await
    .unwrap_err();
    assert_eq!(
        err.data.as_ref().and_then(|d| d.get("reason")),
        Some(&json!("remote.mode_not_asking"))
    );

    // Negative: Control::Web is refused even if owner were mis-passed.
    let mut web_owner_params =
        json!({"cwd": work, "_meta": {"acpmux": {"harness": "antigravity"}}});
    let err = web_starts_asking(
        &hub,
        Control::Web,
        true,
        true,
        None,
        method::SESSION_NEW,
        &mut web_owner_params,
    )
    .await
    .unwrap_err();
    assert_eq!(
        err.data.as_ref().and_then(|d| d.get("reason")),
        Some(&json!("remote.mode_not_asking"))
    );

    let mut web_params = json!({"cwd": work, "_meta": {"acpmux": {"harness": "antigravity"}}});
    let err = web_starts_asking(
        &hub,
        Control::Web,
        false,
        true,
        None,
        method::SESSION_NEW,
        &mut web_params,
    )
    .await
    .unwrap_err();
    assert_eq!(
        err.data.as_ref().and_then(|d| d.get("reason")),
        Some(&json!("remote.mode_not_asking"))
    );

    let mut plain_params = json!({"cwd": work, "_meta": {"acpmux": {"harness": "antigravity"}}});
    let err = web_starts_asking(
        &hub,
        Control::Peer,
        false,
        false,
        None,
        method::SESSION_NEW,
        &mut plain_params,
    )
    .await
    .unwrap_err();
    assert_eq!(
        err.data.as_ref().and_then(|d| d.get("reason")),
        Some(&json!("remote.mode_not_asking"))
    );

    let off_hub = agy_hub(&agy, Some(false));
    let mut off_params = json!({"cwd": work, "_meta": {"acpmux": {"harness": "antigravity"}}});
    let err = web_starts_asking(
        &off_hub,
        Control::Peer,
        false,
        true,
        None,
        method::SESSION_NEW,
        &mut off_params,
    )
    .await
    .unwrap_err();
    assert_eq!(
        err.data.as_ref().and_then(|d| d.get("reason")),
        Some(&json!("remote.mode_not_asking"))
    );
}

#[tokio::test]
async fn settle_web_session_mode_keeps_antigravity_only_for_linux_vm_boundary_peer() {
    let dir = tempfile::tempdir().unwrap();
    let agy = dir.path().join("agy");
    let work = dir.path().join("work");
    std::fs::write(&agy, "#!/bin/sh\n").unwrap();
    std::fs::create_dir_all(&work).unwrap();
    let hub = agy_hub(&agy, None);

    let s_vm = agy_session(&hub, &work, true);
    let res = settle_web_session_mode(&hub, &s_vm, true, false).await;
    if cfg!(target_os = "linux") {
        assert!(res.is_ok(), "Linux vm_boundary peer must not kill antigravity: {res:?}");
    } else {
        assert!(res.is_err(), "macOS must refuse settling non-asking antigravity");
    }

    let s_web = agy_session(&hub, &work, true);
    let err = settle_web_session_mode(&hub, &s_web, false, false).await.unwrap_err();
    assert_eq!(
        err.data.as_ref().and_then(|d| d.get("reason")),
        Some(&json!("remote.mode_not_asking"))
    );

    let s_mob = agy_session(&hub, &work, true);
    let err = settle_web_session_mode(&hub, &s_mob, true, true).await.unwrap_err();
    assert_eq!(
        err.data.as_ref().and_then(|d| d.get("reason")),
        Some(&json!("remote.mode_not_asking"))
    );

    let s_plain = agy_session(&hub, &work, false);
    let err = settle_web_session_mode(&hub, &s_plain, true, false).await.unwrap_err();
    assert_eq!(
        err.data.as_ref().and_then(|d| d.get("reason")),
        Some(&json!("remote.mode_not_asking"))
    );

    let off_hub = agy_hub(&agy, Some(false));
    let s_off = agy_session(&off_hub, &work, true);
    let err = settle_web_session_mode(&off_hub, &s_off, true, false).await.unwrap_err();
    assert_eq!(
        err.data.as_ref().and_then(|d| d.get("reason")),
        Some(&json!("remote.mode_not_asking"))
    );

    // Negative: explicit narrow policy (`ask` / `deny-all`) must NOT skip settling.
    for narrow in ["ask", "deny-all"] {
        let s_narrow = agy_session_with_policy(&hub, &work, true, Some(narrow));
        let err = settle_web_session_mode(&hub, &s_narrow, true, false).await.unwrap_err();
        assert_eq!(
            err.data.as_ref().and_then(|d| d.get("reason")),
            Some(&json!("remote.mode_not_asking")),
            "narrow policy {narrow} must not skip settle_web_session_mode"
        );
    }

    // Negative: MDM / settings off_latch disabling full access must NOT skip settling.
    hub.apply_full_access_push(Some(false)).await;
    let s_latch = agy_session(&hub, &work, true);
    let err = settle_web_session_mode(&hub, &s_latch, true, false).await.unwrap_err();
    assert_eq!(
        err.data.as_ref().and_then(|d| d.get("reason")),
        Some(&json!("remote.mode_not_asking"))
    );
}

#[tokio::test]
async fn set_mode_at_vm_boundary_allows_owner_peer_and_refuses_web_or_non_owner() {
    let dir = tempfile::tempdir().unwrap();
    let agy = dir.path().join("agy");
    let work = dir.path().join("work");
    std::fs::write(&agy, "#!/bin/sh\n").unwrap();
    std::fs::create_dir_all(&work).unwrap();
    let hub = agy_hub(&agy, None);
    let s_vm = agy_session(&hub, &work, true);
    let s_plain = agy_session(&hub, &work, false);

    let mut ok_params = json!({"sessionId": s_vm.id, "modeId": "agent"});
    let res = web_starts_asking(
        &hub,
        Control::Peer,
        true,
        true,
        None,
        method::SESSION_SET_MODE,
        &mut ok_params,
    )
    .await;
    if cfg!(target_os = "linux") {
        assert!(res.is_ok(), "owner peer at Linux vmBoundary may switch modes: {res:?}");
    } else {
        assert!(res.is_err());
    }

    let mut web_params = json!({"sessionId": s_vm.id, "modeId": "agent"});
    assert!(
        web_starts_asking(
            &hub,
            Control::Web,
            false,
            true,
            None,
            method::SESSION_SET_MODE,
            &mut web_params,
        )
        .await
        .is_err()
    );

    let mut non_owner = json!({"sessionId": s_vm.id, "modeId": "agent"});
    assert!(
        web_starts_asking(
            &hub,
            Control::Peer,
            false,
            true,
            None,
            method::SESSION_SET_MODE,
            &mut non_owner,
        )
        .await
        .is_err()
    );

    let mut plain_params = json!({"sessionId": s_plain.id, "modeId": "agent"});
    assert!(
        web_starts_asking(
            &hub,
            Control::Peer,
            true,
            false,
            None,
            method::SESSION_SET_MODE,
            &mut plain_params,
        )
        .await
        .is_err()
    );

    // Negative: MDM / settings off_latch disabling full access refuses mode switches too.
    hub.apply_full_access_push(Some(false)).await;
    let mut latch_params = json!({"sessionId": s_vm.id, "modeId": "agent"});
    assert!(
        web_starts_asking(
            &hub,
            Control::Peer,
            true,
            true,
            None,
            method::SESSION_SET_MODE,
            &mut latch_params,
        )
        .await
        .is_err()
    );
}

#[test]
fn transfer_receive_vm_boundary_refuses_local_agent_caller() {
    for params in [
        json!({"vmBoundary": true}),
        json!({"guard": {"control": "peer", "roots": ["/work"], "vmBoundary": true}}),
    ] {
        assert!(
            super::super::super::chats::admit_transfer_params(
                "_acpmux/transfer_receive",
                &params,
                Some("agent-session-1"),
            )
            .is_err(),
            "local agent caller must not assert vmBoundary on _acpmux/transfer_receive: {params}"
        );
        assert!(
            super::super::super::chats::admit_transfer_params(
                "_acpmux/transfer_receive",
                &params,
                None,
            )
            .is_ok(),
            "unattributed local owner socket may pass vmBoundary on _acpmux/transfer_receive: {params}"
        );
    }
}

#[tokio::test]
async fn peer_add_with_vm_boundary_stays_unix_socket_only() {
    let dir = tempfile::tempdir().unwrap();
    let agy = dir.path().join("agy");
    std::fs::write(&agy, "#!/bin/sh\n").unwrap();
    let hub = agy_hub(&agy, None);
    for (origin, auth) in [
        (Origin::Web, ConnAuth::ListenerToken),
        (Origin::LocalApp, ConnAuth::LocalApp),
        (Origin::Peer, ConnAuth::PeerToken),
    ] {
        let mut params = json!({"name": "vm", "url": "ssh://vm", "vmBoundary": true});
        assert!(
            check(&hub, origin, auth, None, "_acpmux/peer_add", &mut params, false, false)
                .await
                .is_err(),
            "_acpmux/peer_add must stay refused for {origin:?}/{auth:?}"
        );
    }
}

#[tokio::test]
async fn mode_switch_at_vm_boundary_refuses_narrow_policy_and_allows_unrestricted() {
    let dir = tempfile::tempdir().unwrap();
    let agy = dir.path().join("agy");
    let work = dir.path().join("work");
    std::fs::write(&agy, "#!/bin/sh\n").unwrap();
    std::fs::create_dir_all(&work).unwrap();
    let hub = agy_hub(&agy, None);

    // Negative: narrow or unrecognized policies must fail closed on mode / config switches,
    // even for an authenticated owner peer at a Linux vmBoundary.
    let narrow_policies = [
        PermissionPolicy::Review.to_string(),
        PermissionPolicy::DenyAll.to_string(),
        PermissionPolicy::Ask.to_string(),
        PermissionPolicy::ApproveReads.to_string(),
        PermissionPolicy::ApproveEdits.to_string(),
        "unknown-policy".to_owned(),
    ];
    for policy in &narrow_policies {
        let s = agy_session_with_policy(&hub, &work, true, Some(policy.as_str()));
        for target_mode in ["full-access", "approve-all"] {
            let mut set_mode = json!({"sessionId": s.id, "modeId": target_mode});
            assert!(
                web_starts_asking(
                    &hub,
                    Control::Peer,
                    true,
                    true,
                    None,
                    method::SESSION_SET_MODE,
                    &mut set_mode,
                )
                .await
                .is_err(),
                "narrow policy {policy} must refuse session/set_mode -> {target_mode}"
            );

            let mut set_cfg = json!({
                "sessionId": s.id,
                "configId": "mode",
                "value": target_mode,
            });
            assert!(
                web_starts_asking(
                    &hub,
                    Control::Peer,
                    true,
                    true,
                    None,
                    method::SESSION_SET_CONFIG_OPTION,
                    &mut set_cfg,
                )
                .await
                .is_err(),
                "narrow policy {policy} must refuse session/set_config_option -> {target_mode}"
            );
        }
    }

    // Positive: explicit ApproveAll or unset (None) policy preserves Linux vmBoundary owner peer
    // mode switches (and remains refused on macOS).
    let approve_all = PermissionPolicy::ApproveAll.to_string();
    for policy in [None, Some(approve_all.as_str())] {
        let s = agy_session_with_policy(&hub, &work, true, policy);
        let mut set_mode = json!({"sessionId": s.id, "modeId": "full-access"});
        let res_mode = web_starts_asking(
            &hub,
            Control::Peer,
            true,
            true,
            None,
            method::SESSION_SET_MODE,
            &mut set_mode,
        )
        .await;

        let mut set_cfg = json!({
            "sessionId": s.id,
            "configId": "mode",
            "value": "approve-all",
        });
        let res_cfg = web_starts_asking(
            &hub,
            Control::Peer,
            true,
            true,
            None,
            method::SESSION_SET_CONFIG_OPTION,
            &mut set_cfg,
        )
        .await;

        if cfg!(target_os = "linux") {
            assert!(
                res_mode.is_ok(),
                "unrestricted policy {policy:?} at Linux vmBoundary must allow session/set_mode: {res_mode:?}"
            );
            assert!(
                res_cfg.is_ok(),
                "unrestricted policy {policy:?} at Linux vmBoundary must allow session/set_config_option: {res_cfg:?}"
            );
        } else {
            assert!(res_mode.is_err(), "macOS must refuse session/set_mode for {policy:?}");
            assert!(res_cfg.is_err(), "macOS must refuse session/set_config_option for {policy:?}");
        }
    }
}
