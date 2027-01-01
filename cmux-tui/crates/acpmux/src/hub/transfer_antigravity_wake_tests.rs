//! Continue a native move through the receiving hub's ordinary prompt path.
use super::*;

type TestResult<T = ()> = Result<T, Box<dyn std::error::Error>>;
const PROFILE: &str = "antigravity-6";

// The fake CLI reads its own local store. Its private previous turn never appears in the
// source hub's log, so replaying that log into a fresh session cannot satisfy the test.
const ACP: &str = r#"import json, pathlib, sqlite3, sys
root = pathlib.Path(__file__).parent
fault = (root / "fault").read_text()
previous = "empty"
for line in sys.stdin:
    m = json.loads(line)
    if "method" not in m or "id" not in m:
        continue
    op, p = m["method"], m.get("params", {})
    reply = {"jsonrpc":"2.0", "id":m["id"], "result":{}}
    def refuse():
        del reply["result"]
        reply["error"] = {"code":-32000, "message":"saved conversation unavailable"}
    if op == "initialize":
        reply["result"] = {"protocolVersion":1, "agentCapabilities":{"loadSession":fault != "unsupported"}}
    elif op == "session/load":
        sid = p["sessionId"]
        with (root / "loads").open("a") as log:
            print(sid, file=log)
        if fault == "interrupted":
            sys.exit(1)
        if fault == "conflict":
            reply["result"] = {"sessionId":"different"}
        elif (root / "profile").read_text() != sys.argv[1]:
            refuse()
        elif pathlib.Path(p["cwd"]).resolve() != (root / "work").resolve():
            refuse()
        else:
            db = root / "store" / "conversations" / (sid + ".db")
            with sqlite3.connect(db.as_uri()+"?mode=ro", uri=True) as conn:
                previous = conn.execute("SELECT payload FROM steps ORDER BY idx DESC LIMIT 1").fetchone()[0]
    elif op == "session/new":
        (root / "replacement").touch()
        reply["result"] = {"sessionId":"replacement"}
    elif op == "session/prompt":
        with (root / "prompts").open("a") as log:
            print(p["sessionId"], previous, file=log)
        reply["result"] = {"stopReason":"end_turn"}
    print(json.dumps(reply), flush=True)
"#;

async fn fixture(root: &Path) -> TestResult<Arc<Hub>> {
    std::fs::create_dir(root.join("work"))?;
    let script = root.join("fake.py");
    std::fs::write(&script, ACP)?;
    std::fs::write(root.join("fault"), "")?;
    let hub = agy_hub(root, PROFILE, PROFILE, root.join("store"));
    std::fs::write(root.join("profile"), PROFILE)?;
    {
        let mut cfg = hub.config.write().await;
        cfg.path = Some(root.join("config.json"));
        cfg.profile_sources.cmux_json = Some(root.join("cmux.json"));
        cfg.harnesses.get_mut(PROFILE).ok_or("missing profile")?.argv =
            vec!["python3".into(), script.display().to_string(), PROFILE.into()];
    }
    signed_in(&hub, true)?;
    Ok(hub)
}

fn signed_in(hub: &Hub, present: bool) -> TestResult {
    let auth = if present { "signedIn" } else { "signedOut" };
    hub.health.set_rows_for_test(vec![serde_json::from_value(json!({
        "id": PROFILE, "program":"agy", "path":"/usr/local/bin/agy",
        "channel":"native", "auth":auth, "outdated":false, "checkedAt":1
    }))?]);
    Ok(())
}

async fn send(hub: &Arc<Hub>, chat: &Arc<Session>) -> Result<Value, RpcError> {
    hub.prompt(chat, vec![json!({"type":"text","text":"continue"})], "test", false).await
}

#[tokio::test]
async fn moved_antigravity_load_failure_keeps_the_session_for_retry() -> TestResult {
    let (a, b) = (private_tempdir(), private_tempdir());
    let (src, dst) = (fixture(a.path()).await?, fixture(b.path()).await?);
    let _wal = seed_wal_db(&a.path().join("store"), AGY_SID, &[(1, "only-in-native-db")]);
    let id =
        insert_agy_session(&src, "wake", PROFILE, PROFILE, &a.path().join("work"), AGY_SID, None);
    let original = src.resolve(&id)?;
    let preview = json!({"manifest":{
        "schema":crate::transfer_preflight::TRANSFER_SCHEMA,
        "sessionId":id,"session":{"harness":PROFILE},"files":[]
    }});
    signed_in(&dst, false)?;
    assert!(
        xfer(&dst, "preflight", &preview).await.unwrap_err().message.starts_with("transfer.auth:")
    );
    signed_in(&dst, true)?;
    assert_eq!(xfer(&dst, "preflight", &preview).await?["auth"], "signedIn");

    let start = json!({"sessionId":id, "interrupt":true});
    let cancelled = xfer(&src, "begin", &start).await?;
    xfer(
        &src,
        "abort",
        &json!({"sessionId":id, "transferId":cancelled["transferId"],"epoch":cancelled["epoch"]}),
    )
    .await?;
    assert!(dst.resolve(&id).is_err());
    assert_eq!(send(&src, &original).await?["stopReason"], "end_turn");
    assert!(!a.path().join("replacement").exists());

    let begin = xfer(&src, "begin", &start).await?;
    let epoch = &begin["epoch"];
    let recv = page_all(&src, &dst, &begin, None, None, "never-export").await;
    let cwd = b.path().join("work");
    xfer(&dst, "finish", &json!({"receiveId":recv,"cwd":cwd,"epoch":epoch})).await?;
    xfer(
        &src,
        "commit",
        &json!({"sessionId":id,"transferId":begin["transferId"],
        "epoch":epoch,"to":{"host":"other","sessionId":id,"cwd":cwd}}),
    )
    .await?;
    assert!(send(&src, &original).await.unwrap_err().message.starts_with("transfer.moved:"));
    assert!(original.child.lock().await.is_none());
    let chat = dst.resolve(&id)?;
    assert_eq!(chat.meta().harness, PROFILE);
    assert_eq!(chat.meta().cwd, cwd);
    assert!(chat.ownership_epoch() > 0);
    let fault = b.path().join("fault");
    let profile = b.path().join("profile");
    let mut loads = String::new();
    for failure in ["profile", "unsupported", "conflict", "interrupted", "project"] {
        std::fs::write(&profile, if failure == "profile" { "antigravity-2" } else { PROFILE })?;
        if failure == "project" {
            chat.meta.lock().unwrap_or_else(|e| e.into_inner()).cwd = b.path().to_path_buf();
        }
        std::fs::write(&fault, failure)?;
        let result = send(&dst, &chat).await;
        assert!(!b.path().join("replacement").exists(), "{failure}: opened a new session");
        assert!(result.is_err(), "{failure}: {result:?}");
        if failure != "unsupported" {
            loads.push_str(AGY_SID);
            loads.push('\n');
        }
        assert_eq!(std::fs::read_to_string(b.path().join("loads"))?, loads, "{failure}");
        assert!(!b.path().join("prompts").exists());
        assert!(chat.child.lock().await.is_none());
        assert_eq!(chat.meta().agent_session_id.as_deref(), Some(AGY_SID));
    }
    chat.meta.lock().unwrap_or_else(|e| e.into_inner()).cwd = cwd;
    std::fs::write(fault, "")?;
    assert_eq!(send(&dst, &chat).await?["stopReason"], "end_turn");
    assert_eq!(chat.meta().agent_session_id.as_deref(), Some(AGY_SID));
    assert_eq!(std::fs::read_to_string(b.path().join("loads"))?, format!("{loads}{AGY_SID}\n"));
    for root in [a.path(), b.path()] {
        assert!(!root.join("replacement").exists());
        assert_eq!(
            std::fs::read_to_string(root.join("prompts"))?,
            format!("{AGY_SID} only-in-native-db\n")
        );
    }
    dst.kill(&chat, false).await?;
    Ok(())
}
