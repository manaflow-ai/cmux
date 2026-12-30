use std::sync::{Arc, Mutex};

use tracing::instrument::WithSubscriber as _;

use super::*;

#[derive(Clone, Default)]
struct LogLines(Arc<Mutex<Vec<u8>>>);

impl std::io::Write for LogLines {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.0.lock().unwrap_or_else(|e| e.into_inner()).extend_from_slice(buf);
        Ok(buf.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

fn capture_subscriber(filter: &str, lines: LogLines) -> impl tracing::Subscriber {
    tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::new(filter))
        .with_ansi(false)
        .without_time()
        .with_target(false)
        .with_writer(move || lines.clone())
        .finish()
}

fn full_access_fixture() -> (tempfile::TempDir, Arc<Hub>, Arc<Session>) {
    let dir = tempfile::tempdir().unwrap();
    let mut config = Config { permission_policy: PermissionPolicy::Ask, ..Default::default() };
    config.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&config.store, dir.path()).unwrap();
    let hub = Hub::new(config, store);
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA,
        "id": "full-access-log-test",
        "name": "Full Access Log Test",
        "harness": "claude",
        "cwd": dir.path(),
        "status": "ready",
        "createdAt": 1,
        "updatedAt": 1,
        "modeSetByCmux": "full-access",
        "modes": {
            "currentModeId": "full-access",
            "availableModes": [{"id": "full-access", "name": "Full access"}]
        }
    }))
    .unwrap();
    hub.store.save(&meta).unwrap();
    let session = hub.make_session(meta);
    (dir, hub, session)
}

fn plain_tool_request(id: &str) -> Value {
    json!({
        "sessionId": "full-access-log-test",
        "toolCall": {"toolCallId": id, "title": "Run command", "kind": "execute"},
        "options": [
            {"optionId": "allow_once", "name": "Allow", "kind": "allow_once"},
            {"optionId": "reject_once", "name": "Reject", "kind": "reject_once"}
        ]
    })
}

#[tokio::test]
async fn full_access_auto_approval_logs_at_debug_and_keeps_transcript_record() {
    let (_dir, hub, session) = full_access_fixture();
    assert_eq!(
        full_access_allow(&session, &plain_tool_request("check"), None),
        Some(("full-access".to_owned(), "allow_once".to_owned()))
    );
    if !hub.full_access_allowed() {
        return;
    }
    let epoch = session.permission_epoch.load(Ordering::SeqCst);

    let info_buf = LogLines::default();
    let out = hub
        .handle_permission(&session, plain_tool_request("call-1"), epoch, None)
        .with_subscriber(capture_subscriber("info", info_buf.clone()))
        .await;
    assert_eq!(out["outcome"]["optionId"], "allow_once");
    let info_log = String::from_utf8_lossy(&info_buf.0.lock().unwrap()).into_owned();
    assert!(
        !info_log.contains("full access approved"),
        "hot-path full-access approval must not spam INFO logs:\n{info_log}"
    );

    let debug_buf = LogLines::default();
    let out = hub
        .handle_permission(&session, plain_tool_request("call-2"), epoch, None)
        .with_subscriber(capture_subscriber("debug", debug_buf.clone()))
        .await;
    assert_eq!(out["outcome"]["optionId"], "allow_once");
    let debug_log = String::from_utf8_lossy(&debug_buf.0.lock().unwrap()).into_owned();
    assert!(
        debug_log.contains("DEBUG")
            && debug_log.contains("full access approved a request the harness raised")
            && debug_log.contains("full-access"),
        "expected debug trace for full-access approval:\n{debug_log}"
    );

    let mut recorded = Vec::new();
    hub.store
        .scan_kinds(&session.id, &["permission_auto"], &mut |rec| {
            recorded.push(rec.msg);
            true
        })
        .unwrap();
    assert_eq!(recorded.len(), 2);
    assert!(recorded.iter().all(|m| m["fullAccess"] == "full-access"));
}
