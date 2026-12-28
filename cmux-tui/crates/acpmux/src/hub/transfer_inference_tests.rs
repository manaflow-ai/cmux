use super::*;
use crate::config::{Config, StoreMode};
use crate::hub::transfer_guard::Guard;
use crate::hub::{Control, Hub, Session};
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64;
use serde_json::json;
use std::path::Path;
use std::sync::Arc;

fn daemon() -> Arc<Hub> {
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"benchecho": {"argv": ["true"]}, "cmux": {"argv": ["true"]}},
        "defaultHarness": "benchecho",
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, Path::new("/unused")).unwrap();
    Hub::new(cfg, store)
}

fn chat(hub: &Arc<Hub>, cwd: &Path, harness: &str, key: &str, mode: &str) -> Arc<Session> {
    let id = uuid::Uuid::now_v7().to_string();
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": id, "name": id, "harness": harness,
        "cwd": cwd, "status": "idle", "createdAt": 1, "updatedAt": 1,
        "sessionEnv": {(key): mode, "CMUX_WORKSPACE_ID": "source-only"},
    }))
    .unwrap();
    hub.store.save(&meta).unwrap();
    let session = hub.make_session(meta);
    hub.sessions.lock().unwrap().insert(session.id.clone(), session.clone());
    session
}

/// A legacy destination accepts only transfer.v1 and v2. Its refusal returns the same chat
/// to the sender, retaining both active cmux choices and history carried by a different agent.
#[tokio::test]
async fn inference_moves_require_a_new_receiver_before_import_or_precopy() {
    let dir = tempfile::tempdir().unwrap();
    let source = daemon();
    let target = daemon();
    for (harness, key) in [("cmux", inference::KEY), ("benchecho", inference::HISTORY)] {
        let session = chat(&source, dir.path(), harness, key, "zdr");
        let ask = json!({"sessionId": session.id});
        let info = source.session_summary(&session);
        let preview = crate::transfer_preflight::manifest(&session.id, &info);
        assert_eq!(preview["schema"], "acpmux.transfer.v3");
        target.transfer_preflight(&json!({"manifest": preview})).await.unwrap();
        let pre = source.transfer_request("_acpmux/transfer_prepare", &ask).await.unwrap();
        assert_eq!(pre["schema"], "acpmux.transfer.prefix.v2");
        let begin = source.transfer_request("_acpmux/transfer_begin", &ask).await.unwrap();
        assert_eq!(begin["schema"], preview["schema"]);
        assert_eq!(begin["session"]["inferenceMode"], "zdr");
        for schema in [TRANSFER_SCHEMA, DURABLE_TRANSFER_SCHEMA] {
            let mut old = begin.clone();
            old["schema"] = json!(schema);
            let r = target.transfer_receive(&json!({"manifest": old})).await;
            assert!(r.unwrap_err().message.starts_with("transfer.schema"));
        }
        let mut stripped = begin.clone();
        stripped["session"].as_object_mut().unwrap().remove("inferenceMode");
        assert!(target.transfer_receive(&json!({"manifest": stripped})).await.is_err());
        source.transfer_request("_acpmux/transfer_abort", &begin).await.unwrap();
        assert_eq!(session.transfer_blocked(), Some(false));
        assert_eq!(session.meta().session_env[key], "zdr");
        let prepared = pre["prepareId"].as_str().unwrap();
        let _ = crate::home_fs::remove_dir_all(
            crate::hub::transfer_out::transfers_dir().join(prepared),
        );
    }
}

/// Exercise the two actual receive paths. The Cloud bridge strips sessionEnv from the
/// session page, while a direct sibling-daemon move keeps the original page.
#[tokio::test]
async fn inference_moves_keep_the_selected_mode_with_and_without_a_guard() {
    let dir = tempfile::tempdir().unwrap();
    let work = std::fs::canonicalize(dir.path()).unwrap();
    for (harness, key, mode, guarded) in [
        ("cmux", inference::KEY, "free_zdr", true),
        ("benchecho", inference::HISTORY, "zdr", true),
        ("cmux", inference::KEY, "free", false),
        ("benchecho", inference::HISTORY, "free_zdr", false),
    ] {
        let source = daemon();
        let target = daemon();
        let session = chat(&source, &work, harness, key, mode);
        let mut begin = source
            .transfer_request("_acpmux/transfer_begin", &json!({"sessionId": session.id}))
            .await
            .unwrap();
        let mut pages = vec![];
        let (tid, epoch) = (begin["transferId"].clone(), begin["epoch"].clone());
        for entry in begin["files"].as_array_mut().unwrap() {
            let path = entry["path"].as_str().unwrap().to_owned();
            let read = json!({"transferId": tid, "epoch": epoch, "path": path});
            let page = source.transfer_request("_acpmux/transfer_read", &read).await.unwrap();
            assert_eq!(page["eof"], true);
            let mut data = BASE64.decode(page["data"].as_str().unwrap()).unwrap();
            if path == "session.json" {
                let mut body: Value = serde_json::from_slice(&data).unwrap();
                assert_eq!(body["inferenceMode"], mode);
                if guarded {
                    body.as_object_mut().unwrap().remove("sessionEnv");
                    data = serde_json::to_vec(&body).unwrap();
                    entry["size"] = json!(data.len());
                }
                let mut old = json!({"schema": TRANSFER_SCHEMA, "session": {"harness": harness}});
                assert!(check_bundle(&old, &data, guarded).is_err());
                old["schema"] = json!(INFERENCE_TRANSFER_SCHEMA);
                old["session"]["inferenceMode"] =
                    json!(if mode == "free" { "zdr" } else { "free" });
                assert!(check_bundle(&old, &data, guarded).is_err());
            }
            pages.push((path, data));
        }
        let guard = guarded.then(|| Guard {
            control: Control::Peer,
            roots: vec![work.clone()],
            owner: true,
            vm_boundary: false,
        });
        let receive = target.receive_guarded(&json!({"manifest": begin}), guard).await.unwrap();
        let receive_id = &receive["receiveId"];
        for (path, data) in pages {
            let write = json!({"receiveId": receive_id, "epoch": epoch, "path": path,
                               "offset": 0, "data": BASE64.encode(data)});
            target.transfer_write(&write).unwrap();
        }
        let finish = json!({"receiveId": receive_id, "epoch": epoch});
        let moved = target.transfer_request("_acpmux/transfer_finish", &finish).await.unwrap();
        assert_eq!(moved["inferenceMode"], mode);
        let kept = target.resolve(&session.id).unwrap().meta().session_env;
        assert_eq!(kept[key], mode);
        assert_eq!(kept.contains_key("CMUX_WORKSPACE_ID"), !guarded);
        source.transfer_request("_acpmux/transfer_commit", &begin).await.unwrap();
    }
}
