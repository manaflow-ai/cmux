use super::super::{check, settle_web_session_mode, web_starts_asking};
use crate::config::{Config, HarnessKind, HarnessProfile, StoreMode};
use crate::hub::{Control, Hub};
use crate::rpc::method;
use crate::server::{ConnAuth, Origin};
use crate::store::SessionMeta;
use serde_json::json;
use std::collections::BTreeMap;
use std::path::Path;
use std::sync::Arc;

fn agy_hub(bin: &Path, vm_host: Option<bool>) -> Arc<Hub> {
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Memory;
    cfg.vm_host = vm_host;
    cfg.harnesses.insert(
        "antigravity".into(),
        HarnessProfile {
            kind: HarnessKind::Acp,
            argv: vec![bin.to_string_lossy().into_owned(), "acp".into()],
            env: BTreeMap::new(),
            description: None,
            fallback: None,
            family: None,
            models: vec![],
            model: None,
            effort: None,
            policy: None,
        },
    );
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

fn agy_session(hub: &Hub, cwd: &Path, vm_boundary: bool) -> Arc<crate::hub::Session> {
    let id = uuid::Uuid::now_v7().to_string();
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA,
        "id": id,
        "name": format!("agy-{vm_boundary}"),
        "harness": "antigravity",
        "cwd": cwd,
        "status": "idle",
        "remoteOrigin": true,
        "vmBoundary": vm_boundary,
        "createdAt": 1,
        "updatedAt": 1,
    }))
    .unwrap();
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

    let mut params = json!({"cwd": work, "_meta": {"acpmux": {"harness": "antigravity"}}});
    let res = web_starts_asking(
        &hub,
        Control::Peer,
        false,
        true,
        None,
        method::SESSION_NEW,
        &mut params,
    )
    .await;
    if cfg!(target_os = "linux") {
        assert!(res.is_ok(), "Linux vm_host_peer must pass web_starts_asking: {res:?}");
        assert!(params.get("policy").is_none(), "vm_host_peer must not pin ask");
    } else {
        assert!(res.is_err(), "macOS must still refuse non-asking antigravity");
    }

    // Negative: Web caller MUST still be refused even if vm_boundary flag is passed.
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

    // Negative: Peer without vmBoundary (owner=false) MUST still be refused.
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

    // Negative: vmHost: false on Linux MUST still refuse.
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

    // Negative: Web caller (peer=false) MUST be refused.
    let s_web = agy_session(&hub, &work, true);
    let err = settle_web_session_mode(&hub, &s_web, false, false).await.unwrap_err();
    assert_eq!(
        err.data.as_ref().and_then(|d| d.get("reason")),
        Some(&json!("remote.mode_not_asking"))
    );

    // Negative: cloud_mobile MUST be refused even with peer=true.
    let s_mob = agy_session(&hub, &work, true);
    let err = settle_web_session_mode(&hub, &s_mob, true, true).await.unwrap_err();
    assert_eq!(
        err.data.as_ref().and_then(|d| d.get("reason")),
        Some(&json!("remote.mode_not_asking"))
    );

    // Negative: session without vmBoundary MUST be refused.
    let s_plain = agy_session(&hub, &work, false);
    let err = settle_web_session_mode(&hub, &s_plain, true, false).await.unwrap_err();
    assert_eq!(
        err.data.as_ref().and_then(|d| d.get("reason")),
        Some(&json!("remote.mode_not_asking"))
    );

    // Negative: vmHost: false MUST be refused.
    let off_hub = agy_hub(&agy, Some(false));
    let s_off = agy_session(&off_hub, &work, true);
    let err = settle_web_session_mode(&off_hub, &s_off, true, false).await.unwrap_err();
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

    // Negative: Web caller refused.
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

    // Negative: non-owner Peer refused.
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

    // Negative: non-vmBoundary session refused even for owner peer.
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
