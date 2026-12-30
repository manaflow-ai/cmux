//! What a chat's Full access answers without the person, and what no policy may answer for them.

use super::*;

/// The Full access mode chat `m` runs in now: its current mode, when the shared rule
/// (`spec/full-access-modes.json`, `start_mode::is_full_access`) names it full access and cmux set
/// it itself (`SessionMeta::mode_set_by_cmux`: the person's pick or start mode, never a mode the
/// harness reported on its own, `trust_wait.rs` `full_access_by_cmux`).
pub(super) fn full_access_mode(m: &SessionMeta) -> Option<String> {
    let mode = crate::web_modes::mode_of(m)?;
    (m.mode_set_by_cmux.as_deref() == Some(mode.as_str())
        && crate::hub::start_mode::is_full_access(&mode))
    .then_some(mode)
}

/// Whether the agent's own reviewer left `request` to the person (Ollama's Auto,
/// `ollama/agent.rs`): no policy answers it. Any agent may say so, as it only asks more.
pub(super) fn asks_person(request: &Value) -> bool {
    request.pointer("/toolCall/_meta/cmux/asksPerson").and_then(Value::as_bool) == Some(true)
}

/// The Full access mode and the one-time allow with which a chat in Full access answers `request`
/// unasked (Leo, 2026-10-25, on what Claude Code still asks in bypassPermissions, such as
/// "Dangerous rm operation on statically-unresolvable target": "i think it should... idk like if
/// it is on bypass permissions, that's not auto"): bypass means no prompts, for the harness's own
/// guards and plain tool approvals alike. Only a plain tool ask (`plain_tool_ask`: never a
/// question, a plan approval or a folder-trust card, which stay the person's), only while the
/// current mode is Full access (a chat switched out of it asks again from its next request), and
/// only with a one-time allow: never an "always" option, which writes a rule. The caller keeps
/// deny-all, rules and Web turns ahead of it. `start`: the full-access mode new chats of its
/// profile start in now, when the chat ran it as the ask began (`Hub::plain_session_is`), which
/// counts as cmux's own while the chat still runs it and no narrower mode cmux set stands.
/// `standin`: full access's stand-in the chat ran as the ask began (`Hub::is_start_standin`), on a
/// harness with no full-access mode; it counts while the chat still runs it.
pub(super) fn full_access_allow(
    session: &Session,
    request: &Value,
    start: Option<&str>,
) -> Option<(String, String)> {
    if !crate::hub::permission_groups::plain_tool_ask(request) {
        return None;
    }
    let meta = session.meta();
    let mode = full_access_mode(&meta).or_else(|| {
        // Only with no mark at all: a narrower mode cmux set (the person's pick) still holds.
        meta.mode_set_by_cmux
            .is_none()
            .then(|| crate::web_modes::mode_of(&meta))
            .flatten()
            .filter(|now| start == Some(now.as_str()))
    })?;
    Some((mode, crate::hub::permission_groups::option(request, "allow_once")?))
}

#[cfg(all(test, acpmux_tests_hub))]
mod tests {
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
}
