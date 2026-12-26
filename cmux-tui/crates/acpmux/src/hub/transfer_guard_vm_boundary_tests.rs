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
    let guard = Guard {
        control: Control::Peer,
        roots: vec![work],
        owner: false,
        vm_boundary,
        from_peer: false,
    };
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
        from_peer: false,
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

fn hub_with_harnesses(dir: &std::path::Path, vm_host: Option<bool>) -> Arc<Hub> {
    let mut cfg: crate::config::Config = serde_json::from_value(json!({
        "harnesses": {
            "antigravity": {"argv": ["/usr/local/bin/agy", "acp"]},
            "claude": {"kind": "claude-stdio", "argv": ["/usr/local/bin/claude"]},
            "codex": {"argv": ["/usr/local/bin/codex", "app-server"]}
        }
    }))
    .unwrap();
    cfg.vm_host = vm_host;
    cfg.store.mode = crate::config::StoreMode::Memory;
    Hub::new(cfg.clone(), crate::store::open(&cfg.store, dir).unwrap())
}

#[tokio::test]
async fn antigravity_profile_maps_and_lands_at_linux_vm_boundary_while_web_and_plain_peer_refuse() {
    let dir = std::env::temp_dir().join(format!("acpmux-test-{}", uuid::Uuid::now_v7()));
    let work = dir.join("work");
    std::fs::create_dir_all(&work).unwrap();
    let work = std::fs::canonicalize(&work).unwrap();
    let hub = hub_with_harnesses(&dir, None);
    let manifest = json!({
        "schema": crate::transfer_preflight::TRANSFER_SCHEMA,
        "transferId": "t-agy-vm",
        "sessionId": uuid::Uuid::now_v7().to_string(),
        "harnessFamily": "antigravity-6",
        "harnessAgent": "antigravity",
        "session": {"harness": "antigravity-6"},
        "files": [{"path": "session.json", "size": 10}],
    });

    let vm_guard = Guard {
        control: Control::Peer,
        roots: vec![work.clone()],
        owner: false,
        vm_boundary: true,
        from_peer: false,
    };
    let admitted = hub.receive_admission(&manifest, Some(&vm_guard), None, false).await;
    if cfg!(target_os = "linux") {
        assert_eq!(admitted.unwrap().as_deref(), Some("antigravity"));
    } else {
        assert!(admitted.is_err(), "macOS must refuse non-asking antigravity receive");
    }

    let plain_peer = Guard {
        control: Control::Peer,
        roots: vec![work.clone()],
        owner: false,
        vm_boundary: false,
        from_peer: false,
    };
    let err = hub.receive_admission(&manifest, Some(&plain_peer), None, false).await.unwrap_err();
    assert_eq!(
        err.data.as_ref().and_then(|d| d.get("reason")),
        Some(&json!("remote.mode_not_asking"))
    );

    let web_guard = Guard {
        control: Control::Web,
        roots: vec![work.clone()],
        owner: false,
        vm_boundary: false,
        from_peer: false,
    };
    let err = hub.receive_admission(&manifest, Some(&web_guard), None, false).await.unwrap_err();
    assert_eq!(
        err.data.as_ref().and_then(|d| d.get("reason")),
        Some(&json!("remote.mode_not_asking"))
    );

    let disabled_hub = hub_with_harnesses(&dir, Some(false));
    let err =
        disabled_hub.receive_admission(&manifest, Some(&vm_guard), None, false).await.unwrap_err();
    assert_eq!(
        err.data.as_ref().and_then(|d| d.get("reason")),
        Some(&json!("remote.mode_not_asking"))
    );

    hub.apply_full_access_push(Some(false)).await;
    let err = hub.receive_admission(&manifest, Some(&vm_guard), None, false).await.unwrap_err();
    assert_eq!(
        err.data.as_ref().and_then(|d| d.get("reason")),
        Some(&json!("remote.mode_not_asking"))
    );

    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn vm_boundary_guard_session_grants_vm_host_approve_all_unless_explicit_policy_set() {
    let dir = std::env::temp_dir().join(format!("acpmux-test-{}", uuid::Uuid::now_v7()));
    let work = dir.join("work");
    std::fs::create_dir_all(&work).unwrap();
    let work = std::fs::canonicalize(&work).unwrap();
    let hub = hub_with_harnesses(&dir, None);
    let guard = Guard {
        control: Control::Peer,
        roots: vec![work.clone()],
        owner: false,
        vm_boundary: true,
        from_peer: false,
    };

    // Plain incoming chat without full-access / approve-all must NOT escalate to approve-all.
    let bundle_plain = dir.join("bundle-plain");
    std::fs::create_dir_all(&bundle_plain).unwrap();
    std::fs::write(
        bundle_plain.join("session.json"),
        json!({
            "schema": crate::store::META_SCHEMA,
            "id": uuid::Uuid::now_v7().to_string(),
            "name": "agy-plain",
            "harness": "antigravity",
            "cwd": work,
            "status": "idle",
            "createdAt": 1,
            "updatedAt": 1,
        })
        .to_string(),
    )
    .unwrap();
    let (meta_plain, _) =
        hub.guard_session(&bundle_plain, &guard, None, &json!({}), None).await.unwrap();
    assert_eq!(meta_plain.permission_policy.as_deref(), Some("ask"));

    // Incoming chat that explicitly ran in cmux full-access preserves approve-all + mode mark on Linux.
    let bundle_full = dir.join("bundle-full");
    std::fs::create_dir_all(&bundle_full).unwrap();
    let full_json = json!({
        "schema": crate::store::META_SCHEMA,
        "id": uuid::Uuid::now_v7().to_string(),
        "name": "agy-moved",
        "harness": "antigravity",
        "cwd": work,
        "status": "idle",
        "modes": {
            "currentModeId": "full-access",
            "availableModes": [{"id": "accept-edits"}, {"id": "full-access"}],
        },
        "modeSetByCmux": "full-access",
        "createdAt": 1,
        "updatedAt": 1,
    })
    .to_string();
    std::fs::write(bundle_full.join("session.json"), &full_json).unwrap();
    let (meta, _) = hub.guard_session(&bundle_full, &guard, None, &json!({}), None).await.unwrap();
    if cfg!(target_os = "linux") {
        assert_eq!(meta.permission_policy.as_deref(), Some("approve-all"));
        assert_eq!(meta.policy_source.as_deref(), Some(super::super::policy_source::VM_HOST));
        assert_eq!(meta.mode_set_by_cmux.as_deref(), Some("full-access"));
        assert!(meta.vm_boundary);
    } else {
        assert_eq!(meta.permission_policy.as_deref(), Some("ask"));
        assert!(!meta.vm_boundary);
    }

    // Disabling full access via off_latch must prevent guard_session from granting approve-all.
    let bundle_off = dir.join("bundle-off");
    std::fs::create_dir_all(&bundle_off).unwrap();
    std::fs::write(bundle_off.join("session.json"), &full_json).unwrap();
    hub.apply_full_access_push(Some(false)).await;
    let (meta_off, _) =
        hub.guard_session(&bundle_off, &guard, None, &json!({}), None).await.unwrap();
    assert_eq!(meta_off.permission_policy.as_deref(), Some("ask"));

    let bundle_ask = dir.join("bundle-ask");
    std::fs::create_dir_all(&bundle_ask).unwrap();
    std::fs::write(
        bundle_ask.join("session.json"),
        json!({
            "schema": crate::store::META_SCHEMA,
            "id": uuid::Uuid::now_v7().to_string(),
            "name": "claude-ask",
            "harness": "claude",
            "cwd": work,
            "permissionPolicy": "ask",
            "policySource": super::super::policy_source::SET,
            "status": "idle",
            "createdAt": 1,
            "updatedAt": 1,
        })
        .to_string(),
    )
    .unwrap();
    let (meta_ask, _) =
        hub.guard_session(&bundle_ask, &guard, None, &json!({}), None).await.unwrap();
    assert_eq!(meta_ask.permission_policy.as_deref(), Some("ask"));

    let cfg = hub.config.read().await;
    let mk_meta = |harness: &str, fam: &str| -> SessionMeta {
        serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA,
            "id": "roundtrip-1",
            "name": "roundtrip",
            "harness": harness,
            "family": fam,
            "cwd": work,
            "status": "closed",
            "createdAt": 1,
            "updatedAt": 1,
        }))
        .unwrap()
    };
    assert!(super::replaces_moved_session(
        &cfg,
        &mk_meta("antigravity-6", "antigravity-6"),
        &mk_meta("antigravity", "antigravity"),
    ));
    assert!(!super::replaces_moved_session(
        &cfg,
        &mk_meta("antigravity-6", "antigravity-6"),
        &mk_meta("codex", "codex"),
    ));

    let _ = std::fs::remove_dir_all(&dir);
}

/// Regression test for live field catch: moving an `antigravity` chat in synthetic `full-access`
/// onto a `vmBoundary: true` Linux Home must preserve `mode_set_by_cmux = Some("full-access")`
/// and `approve-all` (`policySource: vmHost`) so cold start does not downgrade `full-access` to
/// its wire stand-in (`accept-edits`) or prompt on the first shell command. On macOS, Web guards,
/// non-`vmBoundary` peers, `vmHost: false`, or when full access / approve-all is disallowed,
/// `mode_set_by_cmux` MUST still be cleared and vmHost grants settled back to `ask`.
#[test]
fn move_arrival_preserves_full_access_and_approve_all_only_on_linux_vm_boundary() {
    let work = std::env::temp_dir();
    let agy_full = || -> SessionMeta {
        serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA,
            "id": "agy-full-1",
            "name": "agy-full",
            "harness": "antigravity",
            "family": "antigravity",
            "cwd": work,
            "status": "idle",
            "modes": {
                "currentModeId": "full-access",
                "availableModes": [
                    {"id": "default", "name": "Default"},
                    {"id": "accept-edits", "name": "Accept Edits"},
                    {"id": "full-access", "name": "Full Access"}
                ]
            },
            "modeSetByCmux": "full-access",
            "createdAt": 1,
            "updatedAt": 1,
        }))
        .unwrap()
    };

    // 1. Direct `session move` with caller vmBoundary: true on Linux Home -> preserved!
    let mut direct_linux = agy_full();
    super::settle_imported_mode_and_policy(&mut direct_linux, None, true, true, false, true, true);
    assert_eq!(direct_linux.mode_set_by_cmux.as_deref(), Some("full-access"));
    assert_eq!(direct_linux.permission_policy.as_deref(), Some("approve-all"));
    assert_eq!(direct_linux.policy_source.as_deref(), Some(super::super::policy_source::VM_HOST));

    // 1b. Incoming full-access chat carrying `policySource: vmHost` also preserves both
    //     `mode_set_by_cmux` and `approve-all` (`settle_imported_grant` runs before mark restore).
    let mut incoming_vm_host = agy_full();
    incoming_vm_host.permission_policy = Some("approve-all".into());
    incoming_vm_host.policy_source = Some(super::super::policy_source::VM_HOST.into());
    super::settle_imported_mode_and_policy(
        &mut incoming_vm_host,
        None,
        true,
        true,
        false,
        true,
        true,
    );
    assert_eq!(incoming_vm_host.mode_set_by_cmux.as_deref(), Some("full-access"));
    assert_eq!(incoming_vm_host.permission_policy.as_deref(), Some("approve-all"));
    assert_eq!(
        incoming_vm_host.policy_source.as_deref(),
        Some(super::super::policy_source::VM_HOST)
    );

    // 2. Guarded Control::Peer with vmBoundary: true on Linux Home -> preserved!
    let peer_vm = Guard {
        control: Control::Peer,
        roots: vec![work.clone()],
        owner: false,
        vm_boundary: true,
        from_peer: false,
    };
    let mut guarded_linux = agy_full();
    super::settle_imported_mode_and_policy(
        &mut guarded_linux,
        Some(&peer_vm),
        false,
        true,
        false,
        true,
        true,
    );
    assert_eq!(guarded_linux.mode_set_by_cmux.as_deref(), Some("full-access"));
    assert_eq!(guarded_linux.permission_policy.as_deref(), Some("approve-all"));
    assert_eq!(guarded_linux.policy_source.as_deref(), Some(super::super::policy_source::VM_HOST));

    // 3. Explicit narrow policies (`ask`, `deny-all`) MUST clear `mode_set_by_cmux` and
    //    `mode_held.set_by_cmux` even on a Linux VM boundary.
    let mut explicit_ask = agy_full();
    explicit_ask.permission_policy = Some("ask".into());
    explicit_ask.policy_source = Some(super::super::policy_source::SET.into());
    explicit_ask.mode_held =
        Some(serde_json::from_value(json!({"mode": "full-access", "setByCmux": true})).unwrap());
    super::settle_imported_mode_and_policy(&mut explicit_ask, None, true, true, false, true, true);
    assert_eq!(explicit_ask.permission_policy.as_deref(), Some("ask"));
    assert_eq!(explicit_ask.mode_set_by_cmux, None);
    assert!(explicit_ask.mode_held.as_ref().is_some_and(|h| !h.set_by_cmux));

    let mut explicit_deny = agy_full();
    explicit_deny.permission_policy = Some("deny-all".into());
    explicit_deny.policy_source = Some(super::super::policy_source::SET.into());
    super::settle_imported_mode_and_policy(&mut explicit_deny, None, true, true, false, true, true);
    assert_eq!(explicit_deny.permission_policy.as_deref(), Some("deny-all"));
    assert_eq!(explicit_deny.mode_set_by_cmux, None);

    // 3b. Never promote `mode_set_by_cmux: None` to `Some("full-access")`, and never default-enable
    //     `approve-all` on a plain chat that did not carry full-access or a cleared approve-all.
    let mut unmarked = agy_full();
    unmarked.mode_set_by_cmux = None;
    super::settle_imported_mode_and_policy(&mut unmarked, None, true, true, false, true, true);
    assert_eq!(unmarked.mode_set_by_cmux, None);
    assert_eq!(unmarked.permission_policy, None);

    let mut unmarked_with_approve = agy_full();
    unmarked_with_approve.mode_set_by_cmux = None;
    unmarked_with_approve.permission_policy = Some("approve-all".into());
    unmarked_with_approve.policy_source = Some(super::super::policy_source::SET.into());
    super::settle_imported_mode_and_policy(
        &mut unmarked_with_approve,
        None,
        true,
        true,
        false,
        true,
        true,
    );
    assert_eq!(unmarked_with_approve.mode_set_by_cmux, None);

    // 4. NEGATIVE: macOS MUST always clear `mode_set_by_cmux` and settle vmHost grant to `ask`.
    let mut mac = agy_full();
    mac.permission_policy = Some("approve-all".into());
    mac.policy_source = Some(super::super::policy_source::VM_HOST.into());
    super::settle_imported_mode_and_policy(&mut mac, Some(&peer_vm), true, true, true, true, true);
    assert_eq!(mac.mode_set_by_cmux, None);
    assert_eq!(mac.permission_policy.as_deref(), Some("ask"));

    // 5. NEGATIVE: Control::Web guard MUST always clear `mode_set_by_cmux`.
    let web = Guard {
        control: Control::Web,
        roots: vec![work.clone()],
        owner: false,
        vm_boundary: false,
        from_peer: false,
    };
    let mut web_meta = agy_full();
    super::settle_imported_mode_and_policy(
        &mut web_meta,
        Some(&web),
        true,
        true,
        false,
        true,
        true,
    );
    assert_eq!(web_meta.mode_set_by_cmux, None);

    // 6. NEGATIVE: non-vmBoundary peer / vmHost: false / MDM off / allowFullAccess off MUST clear.
    for (caller_vm, takes, approve_ok, full_ok) in [
        (false, true, true, true),
        (true, false, true, true),
        (true, true, false, true),
        (true, true, true, false),
    ] {
        let mut denied = agy_full();
        super::settle_imported_mode_and_policy(
            &mut denied,
            None,
            caller_vm,
            takes,
            false,
            approve_ok,
            full_ok,
        );
        assert_eq!(
            denied.mode_set_by_cmux, None,
            "caller_vm={caller_vm} takes={takes} approve_ok={approve_ok} full_ok={full_ok}"
        );
    }
}

#[tokio::test]
async fn hub_import_ignores_forged_sibling_marker_and_rejects_symlink_marker() {
    let dir = std::env::temp_dir().join(format!("acpmux-test-{}", uuid::Uuid::now_v7()));
    let work = dir.join("work");
    let bundle = dir.join("bundle");
    std::fs::create_dir_all(&work).unwrap();
    std::fs::create_dir_all(&bundle).unwrap();
    let work = std::fs::canonicalize(&work).unwrap();
    let hub = hub_with_harnesses(&dir, None);

    // Forge a sibling `vm-boundary` file beside `bundle/` and import via `Hub::import` (`Live::No`).
    std::fs::write(dir.join(super::VM_BOUNDARY_MARKER), b"1").unwrap();
    std::fs::write(
        bundle.join("session.json"),
        json!({
            "schema": crate::store::META_SCHEMA,
            "id": uuid::Uuid::now_v7().to_string(),
            "name": "forged-import",
            "harness": "antigravity",
            "family": "antigravity",
            "cwd": work,
            "status": "idle",
            "modes": {
                "currentModeId": "full-access",
                "availableModes": [{"id": "accept-edits"}, {"id": "full-access"}],
            },
            "modeSetByCmux": "full-access",
            "permissionPolicy": "approve-all",
            "policySource": super::super::policy_source::VM_HOST,
            "createdAt": 1,
            "updatedAt": 1,
        })
        .to_string(),
    )
    .unwrap();
    let imported = hub.import(&bundle, None).await.unwrap();
    let meta = imported.meta();
    assert_eq!(meta.mode_set_by_cmux, None, "Hub::import must ignore sibling vm-boundary files");
    assert_eq!(
        meta.permission_policy.as_deref(),
        Some("ask"),
        "Hub::import must settle vmHost approve-all to ask"
    );

    // `read_vm_boundary_marker` accepts a regular file and rejects symlinks.
    assert!(super::read_vm_boundary_marker(&dir));
    #[cfg(unix)]
    {
        let link_dir = dir.join("link-receive");
        std::fs::create_dir_all(&link_dir).unwrap();
        std::os::unix::fs::symlink(
            dir.join(super::VM_BOUNDARY_MARKER),
            link_dir.join(super::VM_BOUNDARY_MARKER),
        )
        .unwrap();
        assert!(
            !super::read_vm_boundary_marker(&link_dir),
            "read_vm_boundary_marker must reject symlink markers"
        );
    }
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn direct_cli_move_sets_vm_boundary_for_remote_origin_while_hub_import_clears_it() {
    let dir = std::env::temp_dir().join(format!("acpmux-test-{}", uuid::Uuid::now_v7()));
    let work = dir.join("work");
    std::fs::create_dir_all(&work).unwrap();
    let work = std::fs::canonicalize(&work).unwrap();
    let hub = hub_with_harnesses(&dir, None);

    let write_bundle = |name: &str| {
        let bundle = dir.join(name);
        std::fs::create_dir_all(&bundle).unwrap();
        std::fs::write(
            bundle.join("session.json"),
            json!({
                "schema": crate::store::META_SCHEMA,
                "id": uuid::Uuid::now_v7().to_string(),
                "name": name,
                "harness": "antigravity",
                "family": "antigravity",
                "cwd": work,
                "remoteOrigin": true,
                "vmBoundary": true,
                "status": "idle",
                "modes": {
                    "currentModeId": "full-access",
                    "availableModes": [{"id": "accept-edits"}, {"id": "full-access"}],
                },
                "modeSetByCmux": "full-access",
                "permissionPolicy": "approve-all",
                "policySource": super::super::policy_source::VM_HOST,
                "createdAt": 1,
                "updatedAt": 1,
            })
            .to_string(),
        )
        .unwrap();
        bundle
    };

    // Direct CLI move (`Live::MovedVm`) onto Linux `takes_vm_boundary()` host preserves `vm_boundary`.
    let b_move = write_bundle("cli-moved-vm");
    let moved = hub
        .import_into(
            &b_move,
            None,
            super::super::transfer::Live::MovedVm(None),
            None,
            false,
            false,
            None,
        )
        .await
        .unwrap();
    let meta = moved.meta();
    if cfg!(target_os = "linux") {
        assert!(meta.vm_boundary, "Live::MovedVm on Linux must set meta.vm_boundary");
        assert_eq!(meta.mode_set_by_cmux.as_deref(), Some("full-access"));
        assert_eq!(meta.permission_policy.as_deref(), Some("approve-all"));
    } else {
        assert!(!meta.vm_boundary, "macOS must never set meta.vm_boundary");
        assert_eq!(meta.mode_set_by_cmux, None);
    }

    // `vmHost: false` never sets `meta.vm_boundary` even for `Live::MovedVm`.
    let off_hub = hub_with_harnesses(&dir, Some(false));
    let b_off = write_bundle("cli-moved-off");
    let moved_off = off_hub
        .import_into(
            &b_off,
            None,
            super::super::transfer::Live::MovedVm(None),
            None,
            false,
            false,
            None,
        )
        .await
        .unwrap();
    assert!(!moved_off.meta().vm_boundary);
    assert_eq!(moved_off.meta().mode_set_by_cmux, None);

    // Plain `Hub::import` (`Live::No`) MUST still clear `meta.vm_boundary` even if bundle claims true.
    let b_import = write_bundle("plain-import");
    let imported = hub.import(&b_import, None).await.unwrap();
    assert!(!imported.meta().vm_boundary, "Hub::import must never trust bundle vmBoundary");
    assert_eq!(imported.meta().mode_set_by_cmux, None);

    let _ = std::fs::remove_dir_all(&dir);
}
