use super::*;

/// A guarded receive of a benchecho chat under a `peer` guard: whether it landed at the VM
/// boundary, and whether this machine takes the boundary now.
async fn landed_at_boundary(vm_boundary: bool) -> (bool, bool, bool) {
    let dir = std::env::temp_dir().join(format!("acpmux-test-{}", uuid::Uuid::now_v7()));
    let work = dir.join("work");
    std::fs::create_dir_all(&work).unwrap();
    let work = std::fs::canonicalize(&work).unwrap();
    // From JSON, as a profile file gives it: a field another change adds keeps its serde default.
    let profile: crate::config::HarnessProfile =
        serde_json::from_value(json!({ "argv": ["true"] })).unwrap();
    let mut cfg = crate::config::Config::default();
    cfg.harnesses.insert("benchecho".into(), profile);
    cfg.store.mode = crate::config::StoreMode::Local;
    let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, &dir).unwrap());
    let bundle = dir.join("bundle");
    std::fs::create_dir_all(&bundle).unwrap();
    // A bundle's own `vmBoundary` never counts: only the guard's.
    let meta = json!({
        "schema": crate::store::META_SCHEMA, "id": uuid::Uuid::now_v7().to_string(),
        "name": "moved", "harness": "benchecho", "cwd": work, "vmBoundary": true,
        "status": "idle", "createdAt": 1, "updatedAt": 1,
    });
    std::fs::write(bundle.join("session.json"), meta.to_string()).unwrap();
    let guard = Guard { control: Control::Peer, roots: vec![work], owner: false, vm_boundary };
    let (meta, _) = hub.guard_session(&bundle, &guard, None, &json!({}), None).await.unwrap();
    let takes = hub.takes_vm_boundary().await;
    let _ = std::fs::remove_dir_all(&dir);
    (meta.remote_origin, meta.vm_boundary, takes)
}

/// The NIGHTLY 784da23 move probe, 2026-12-03: a chat moved to its owner's own Cloud VM
/// landed remote and outside the VM boundary, so its agent ran in bwrap, which refused the
/// projected folder (`fuse.cmux`) and failed the first turn ("the sandbox canary shows no
/// sandbox"). A `peer` guard that says `vmBoundary` lands it at the boundary where this machine
/// takes it (Linux), as a chat started there; without it, or on a Mac, it keeps the sandbox.
#[tokio::test]
async fn a_peer_guard_with_vm_boundary_lands_the_chat_at_the_boundary() {
    let (remote, boundary, takes) = landed_at_boundary(true).await;
    assert!(remote, "a guarded move still lands remote");
    assert_eq!(boundary, takes, "at the boundary exactly where this machine takes it");
    let (remote, boundary, _) = landed_at_boundary(false).await;
    assert!(remote && !boundary, "no vmBoundary: the sandbox stays");
}

#[tokio::test]
async fn vm_boundary_is_a_boolean_on_a_peer_guard_only_and_is_stored() {
    let dir = std::env::temp_dir().join(format!("acpmux-test-{}", uuid::Uuid::now_v7()));
    let home = dirs::home_dir().unwrap();
    let root = home.join(format!("acpmux-vm-boundary-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(&root).unwrap();
    std::fs::create_dir_all(&dir).unwrap();
    let r = root.to_string_lossy().into_owned();
    let peer =
        Guard::parse(&json!({"control": "peer", "roots": [r], "vmBoundary": true})).await.unwrap();
    assert!(peer.vm_boundary);
    peer.store(&dir).unwrap();
    assert!(Guard::stored(&dir).unwrap().unwrap().vm_boundary, "kept with the receive");
    let plain = Guard::parse(&json!({"control": "peer", "roots": [r]})).await.unwrap();
    assert!(!plain.vm_boundary);
    for bad in [
        json!({"control": "web", "roots": [r], "vmBoundary": true}),
        json!({"control": "peer", "roots": [r], "vmBoundary": "yes"}),
    ] {
        assert!(Guard::parse(&bad).await.is_err(), "{bad}");
    }
    let off =
        Guard::parse(&json!({"control": "web", "roots": [r], "vmBoundary": false})).await.unwrap();
    assert!(!off.vm_boundary);
    let _ = std::fs::remove_dir_all(&dir);
    let _ = std::fs::remove_dir_all(&root);
}

/// The move probe of 2026-12-04 09:23Z (VM on 7aa2720, #73972 in): the receive's guard said
/// `vmBoundary` and `guard_session` wrote it, but the import cleared it again, so the chat ran in
/// bwrap and its first turn failed on the projected folder. The import keeps what its own guard
/// set, and nothing else.
#[tokio::test]
async fn the_import_keeps_the_boundary_its_own_guard_set() {
    let work = std::env::temp_dir();
    let guard = |owner: bool, vm_boundary: bool| Guard {
        control: Control::Peer,
        roots: vec![work.clone()],
        owner,
        vm_boundary,
    };
    let at = guard(false, true);
    assert!(
        super::super::transfer::kept_vm_boundary(true, Some(&at)),
        "the guard's boundary stays"
    );
    assert!(
        !super::super::transfer::kept_vm_boundary(false, Some(&at)),
        "not where guard_session left it off"
    );
    let plain = guard(false, false);
    assert!(
        !super::super::transfer::kept_vm_boundary(true, Some(&plain)),
        "a bundle's own flag never counts"
    );
    let hub_move = guard(true, true);
    assert!(!super::super::transfer::kept_vm_boundary(true, Some(&hub_move)));
    assert!(!super::super::transfer::kept_vm_boundary(true, None), "an unguarded import never");
}
