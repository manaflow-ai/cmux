use super::super::*;

fn test_hub(dir: &Path) -> Arc<Hub> {
    let profile = crate::config::HarnessProfile {
        kind: Default::default(),
        argv: vec!["true".into()],
        env: Default::default(),
        description: None,
        fallback: None,
        family: Some("codex".into()),
        models: vec![],
        model: None,
        effort: None,
        policy: None,
    };
    let mut cfg = crate::config::Config::default();
    cfg.harnesses.insert("codex".into(), profile);
    cfg.store.mode = crate::config::StoreMode::Local;
    Hub::new(cfg.clone(), crate::store::open(&cfg.store, dir).unwrap())
}

async fn xfer(hub: &Arc<Hub>, op: &str, params: &Value) -> Result<Value, RpcError> {
    hub.transfer_request(&format!("_acpmux/transfer_{op}"), params).await
}

async fn page_all(src: &Arc<Hub>, dst: &Arc<Hub>, begin: &Value, sentinel_secret: &str) -> String {
    let transfer_id = begin["transferId"].as_str().unwrap();
    let epoch = begin["epoch"].clone();
    let received = xfer(dst, "receive", &json!({"manifest": begin})).await.unwrap();
    let receive_id = received["receiveId"].as_str().unwrap().to_owned();
    let files = begin["files"].as_array().unwrap();
    for file in files {
        let path = file["path"].as_str().unwrap();
        let lower = path.to_ascii_lowercase();
        assert!(
            !lower.contains("auth.json")
                && !lower.contains("credentials.json")
                && !lower.contains("oauth-token")
                && !lower.contains(".claude.json"),
            "transfer manifest must never carry provider credential file: {path}"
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
            let text = String::from_utf8_lossy(&raw);
            assert!(
                !text.contains(sentinel_secret),
                "credential sentinel leaked into transferred file {path}"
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

/// Native transcript discovery locates only the session's own rollout/transcript files, never
/// `~/.codex/auth.json`, `~/.claude/.credentials.json`, `~/.claude.json`, or `oauth-token`.
#[test]
fn native_locate_never_collects_provider_oauth_or_auth_files() {
    let home = tempfile::tempdir().unwrap();
    let sid = "01999999-aaaa-7bbb-8ccc-dddddddddddd";

    // Plant realistic Codex & Claude OAuth credential files beside valid session transcripts.
    let codex_dir = home.path().join(".codex/sessions/2026/12/13");
    std::fs::create_dir_all(&codex_dir).unwrap();
    std::fs::write(home.path().join(".codex/auth.json"), "{\"refresh_token\":\"rt-chatgpt\"}")
        .unwrap();
    let rollout = codex_dir.join(format!("rollout-2026-12-13-{sid}.jsonl"));
    std::fs::write(&rollout, "{\"type\":\"session_meta\"}\n").unwrap();

    let claude_dir = home.path().join(".claude/projects/-Users-me-proj");
    std::fs::create_dir_all(&claude_dir).unwrap();
    std::fs::write(home.path().join(".claude/.credentials.json"), "{\"oauth\":\"secret\"}")
        .unwrap();
    std::fs::write(home.path().join(".claude.json"), "{\"oauthAccount\":\"secret\"}").unwrap();
    let oauth_dir = home.path().join(".config/claude");
    std::fs::create_dir_all(&oauth_dir).unwrap();
    std::fs::write(oauth_dir.join("oauth-token"), "sk-ant-oat01-secret").unwrap();
    let claude_transcript = claude_dir.join(format!("{sid}.jsonl"));
    std::fs::write(&claude_transcript, "{\"type\":\"user\"}\n").unwrap();

    for (harness, family, expected) in
        [("codex", "codex", rollout), ("claude", "claude", claude_transcript)]
    {
        let meta: SessionMeta = serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA,
            "id": "s-auth-check",
            "name": "auth-check",
            "harness": harness,
            "family": family,
            "cwd": "/Users/me/proj",
            "agentSessionId": sid,
            "status": "idle",
            "createdAt": 1,
            "updatedAt": 1,
        }))
        .unwrap();
        let located = crate::native::locate_in(&meta, home.path());
        assert_eq!(located.len(), 1, "{harness}: {located:?}");
        assert_eq!(located[0].1, expected);
    }
}

/// Isolated Mac A -> Mac B -> Mac A round-trip transfer proving:
/// 1. In-memory launch credentials on Mac A are never serialized into the transfer bundle.
/// 2. Source is strictly fenced (single-writer) once transfer_begin/commit runs.
/// 3. Round-trip move back replaces Mac A's tombstone with a higher ownership epoch and intact
///    transcript from both hosts.
/// 4. Replaying an older epoch manifest fails closed with `transfer.stale_epoch`.
#[tokio::test]
async fn roundtrip_mac_a_to_mac_b_and_back_fences_single_writer_with_zero_credential_leak() {
    let base = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(base.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let dir_a = base.path().join("mac-a");
    let dir_b = base.path().join("mac-b");
    let work_a = base.path().join("work-a");
    let work_b = base.path().join("work-b");
    std::fs::create_dir_all(&work_a).unwrap();
    std::fs::create_dir_all(&work_b).unwrap();

    let mac_a = test_hub(&dir_a);
    let mac_b = test_hub(&dir_b);

    let id = uuid::Uuid::now_v7().to_string();
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA,
        "id": id,
        "name": "mac-roundtrip",
        "harness": "codex",
        "family": "codex",
        "cwd": work_a,
        "status": "idle",
        "createdAt": 1,
        "updatedAt": 1,
    }))
    .unwrap();
    mac_a.insert_test_session(meta);
    let session_a = mac_a.resolve(&id).unwrap();
    mac_a.append(&session_a, "out", "text", json!({"text": "turn-1-on-mac-a"}));

    // Attach an in-memory provider credential on Mac A; it must never leak into transfer bytes.
    let sentinel = "sk-SENTINEL_NEVER_COPY_ACROSS_MACS_998877";
    let cred = crate::agent_credentials::AgentCredential::parse(&json!({
        "env": {"OPENAI_API_KEY": sentinel}
    }))
    .unwrap();
    *session_a.credential.lock().unwrap() = Some(cred);
    assert_eq!(mac_a.credential_status(&id).await.unwrap()["held"], true);

    // --- Hop 1: Mac A -> Mac B ---
    let begin_ab =
        xfer(&mac_a, "begin", &json!({"sessionId": id, "interrupt": true})).await.unwrap();
    let epoch_ab = begin_ab["epoch"].as_u64().unwrap();
    assert!(epoch_ab >= 1);

    // Single-writer freeze: a concurrent second begin on Mac A is refused while frozen.
    let dup_begin =
        xfer(&mac_a, "begin", &json!({"sessionId": id, "interrupt": true})).await.unwrap_err();
    assert!(
        dup_begin.message.contains("transfer.moving"),
        "expected transfer.moving while frozen, got: {}",
        dup_begin.message
    );

    let receive_b = page_all(&mac_a, &mac_b, &begin_ab, sentinel).await;
    let finished_b =
        xfer(&mac_b, "finish", &json!({"receiveId": receive_b, "cwd": work_b, "epoch": epoch_ab}))
            .await
            .unwrap();
    assert_eq!(finished_b["sessionId"], id);
    assert_eq!(
        mac_b.credential_status(&id).await.unwrap()["held"],
        false,
        "Mac B must use its own local auth, never a cloned credential from Mac A"
    );

    xfer(
        &mac_a,
        "commit",
        &json!({
            "sessionId": id,
            "transferId": begin_ab["transferId"],
            "epoch": epoch_ab,
            "to": {"host": "mac-b", "sessionId": id, "cwd": work_b}
        }),
    )
    .await
    .unwrap();
    assert!(mac_a.moved_away(&session_a), "Mac A must be fenced after commit");
    let after_commit =
        xfer(&mac_a, "begin", &json!({"sessionId": id, "interrupt": true})).await.unwrap_err();
    assert!(
        after_commit.message.contains("transfer.moved"),
        "fenced Mac A must refuse new moves: {}",
        after_commit.message
    );

    // Mac B records a turn while owning the session.
    let session_b = mac_b.resolve(&id).unwrap();
    mac_b.append(&session_b, "out", "text", json!({"text": "turn-2-on-mac-b"}));

    // --- Hop 2: Mac B -> Mac A (round-trip back) ---
    let begin_ba =
        xfer(&mac_b, "begin", &json!({"sessionId": id, "interrupt": true})).await.unwrap();
    let epoch_ba = begin_ba["epoch"].as_u64().unwrap();
    assert!(epoch_ba > epoch_ab, "return trip must carry a strictly newer fencing epoch");

    let receive_a = page_all(&mac_b, &mac_a, &begin_ba, sentinel).await;
    let finished_a =
        xfer(&mac_a, "finish", &json!({"receiveId": receive_a, "cwd": work_a, "epoch": epoch_ba}))
            .await
            .unwrap();
    assert_eq!(finished_a["sessionId"], id);

    xfer(
        &mac_b,
        "commit",
        &json!({
            "sessionId": id,
            "transferId": begin_ba["transferId"],
            "epoch": epoch_ba,
            "to": {"host": "mac-a", "sessionId": id, "cwd": work_a}
        }),
    )
    .await
    .unwrap();
    assert!(mac_b.moved_away(&session_b), "Mac B must now be fenced after return commit");

    // Verify Mac A is active again with both Mac A and Mac B transcript turns intact.
    let returned_a = mac_a.resolve(&id).unwrap();
    assert!(!mac_a.moved_away(&returned_a));
    let mut texts = Vec::new();
    mac_a
        .store
        .scan(&id, 0, &mut |ev: EventRecord| {
            if let Some(t) = ev.msg.get("text").and_then(Value::as_str) {
                texts.push(t.to_owned());
            }
            true
        })
        .unwrap();
    assert_eq!(texts, vec!["turn-1-on-mac-a", "turn-2-on-mac-b"]);

    // Replaying the older epoch (epoch_ab) back onto Mac B (now at epoch_ba) fails closed.
    let stale = xfer(&mac_b, "receive", &json!({"manifest": begin_ab})).await.unwrap_err();
    assert!(
        stale.message.contains("transfer.stale_epoch"),
        "older epoch replay must fail closed: {}",
        stale.message
    );
}
