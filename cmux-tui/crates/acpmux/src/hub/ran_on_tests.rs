//! A moved chat's links still name it after the machine it moved from is gone
//! (`SessionMeta::ran_on`, `transfer.rs` export, `locate.rs` `locate_opaque_with`).

use super::*;

fn hub() -> Arc<Hub> {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let mut config: Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake]}},
        "defaultHarness": "fake",
    }))
    .unwrap();
    config.store.mode = crate::config::StoreMode::Memory;
    Hub::new(
        config.clone(),
        crate::store::open(&config.store, std::path::Path::new("/unused")).unwrap(),
    )
}

/// ask-b45a73a2e3: a PR footer (`?id=aid-...`) minted while the chat ran on a lane VM hashes that
/// VM's name. The chat moves off (a drain before the VM is scaled down), the VM goes, and the
/// footer named nothing anywhere: only the old machine's row hashed to it. The move now carries
/// the machines the chat ran on, so the machine it lands on answers for them.
#[tokio::test]
async fn an_opaque_link_minted_before_a_move_resolves_where_the_chat_landed() {
    let dir = std::env::temp_dir().join(format!("acpmux-ran-on-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let source = hub();
    // It had already moved once, off `old-vm`, before it reached the source.
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "ran-on-chat", "name": "lane",
        "harness": "fake", "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 1,
        "agentSessionId": "native-ran-on", "ranOn": ["old-vm"]
    }))
    .unwrap();
    source.store.save(&meta).unwrap();
    let session = source.make_session(meta);
    source.append(&session, "mux", "created", json!({"harness": "fake"}));
    let bundle = source.export(&session, &dir).unwrap();
    let here_name = crate::pairing::machine_name();
    let carried: SessionMeta =
        serde_json::from_str(&std::fs::read_to_string(bundle.join("session.json")).unwrap())
            .unwrap();
    assert_eq!(carried.ran_on.first().map(String::as_str), Some("old-vm"), "{:?}", carried.ran_on);
    assert!(
        carried.ran_on.iter().any(|h| h.eq_ignore_ascii_case(&here_name)),
        "the export names the machine it left: {:?}",
        carried.ran_on
    );
    assert!(session.meta().ran_on == ["old-vm"], "the source's own record is unchanged");

    let target = hub();
    let imported = target.import(&bundle, None).await;
    let _ = std::fs::remove_dir_all(&dir);
    let imported = imported.unwrap();
    assert_eq!(imported.meta().ran_on, carried.ran_on, "the import keeps where it ran");
    let row = target.session_summary(&imported);
    assert_eq!(row["ranOn"][0], "old-vm", "{row}");

    let key = crate::opaque_agent_id::Key::from_bytes(b"0123456789abcdef0123456789abcdef");
    let own = "landed-vm";
    for host in ["old-vm", "OLD-VM"] {
        let id = key.id(host, "fake", "native-ran-on");
        let r = target.locate_opaque_with(&key, &id, &id, own, Some(own), false).unwrap();
        assert_eq!(r["session"]["sessionId"], "ran-on-chat", "minted on {host}: {r}");
    }
    // A machine it never ran on names nothing, and neither does another chat's id.
    for (host, native) in [("other-vm", "native-ran-on"), ("old-vm", "native-other")] {
        let id = key.id(host, "fake", native);
        assert!(target.locate_opaque_with(&key, &id, &id, own, Some(own), false).is_err());
    }
}

#[test]
fn ran_on_keeps_each_machine_once_newest_last_and_bounded() {
    let mut meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "x", "name": "x", "harness": "fake",
        "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 1
    }))
    .unwrap();
    meta.note_ran_on(["a", "", "  ", "b"]);
    meta.note_ran_on(["A"]);
    assert_eq!(meta.ran_on, ["b", "A"]);
    let many: Vec<String> = (0..20).map(|i| format!("vm-{i}")).collect();
    meta.note_ran_on(many.iter().map(String::as_str));
    assert_eq!(meta.ran_on.len(), crate::store::RAN_ON_KEPT);
    assert_eq!(meta.ran_on.last().map(String::as_str), Some("vm-19"));
    assert_eq!(meta.ran_on.first().map(String::as_str), Some("vm-12"));
}
