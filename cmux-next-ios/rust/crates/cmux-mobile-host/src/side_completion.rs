//! One ordered request in flight per splice. Completion means a daemon reply,
//! not merely that the input task accepted or wrote the command.

use std::sync::{Arc, Mutex};

use serde_json::Value;
use tokio::sync::oneshot;

#[derive(Default)]
pub(crate) struct SideCompletion(Mutex<State>);

#[derive(Default)]
struct State {
    closed: bool,
    pending: Option<Pending>,
}

pub(crate) struct CompletionScope(Arc<SideCompletion>);

impl Drop for CompletionScope {
    fn drop(&mut self) {
        let mut state = self.0.0.lock().unwrap();
        state.closed = true;
        // Drop while holding the registration lock: closure cannot finish
        // before invalidation, and a racing prepare cannot install new work.
        drop(state.pending.take());
    }
}

struct Pending {
    id: Value,
    added_id: bool,
    original_id: Option<Value>,
    invalidates: Option<crate::workspace_cache::WorkspaceCache>,
    done: Option<oneshot::Sender<()>>,
    /// The request's command, for the log of a creation that failed or went unanswered
    /// (creation_log.rs).
    cmd: Option<String>,
    /// Answered by the daemon: its drop logs nothing.
    answered: bool,
}

impl Drop for Pending {
    fn drop(&mut self) {
        // The daemon may have applied this mutation even if its reply never
        // reached the splice. Dropping an unanswered request must not leave
        // its old snapshot available to another channel.
        if let Some(cache) = self.invalidates.take() {
            cache.invalidate();
        }
        // An unanswered creation dropped with its channel: the daemon may still make it.
        if !self.answered
            && let Some(record) = self.cmd.as_deref().and_then(|cmd| {
                crate::creation_log::unanswered(cmd, crate::creation_log::Outcome::ChannelEnded)
            })
        {
            crate::creation_log::log(&record);
        }
    }
}

impl SideCompletion {
    pub(crate) fn scope(self: &Arc<Self>) -> CompletionScope {
        CompletionScope(Arc::clone(self))
    }

    pub(crate) fn prepare(
        &self,
        line: Vec<u8>,
        invalidates: Option<crate::workspace_cache::WorkspaceCache>,
    ) -> Option<(Vec<u8>, oneshot::Receiver<()>)> {
        let mut state = self.0.lock().unwrap();
        if state.closed {
            return None;
        }
        let mut request: Value = serde_json::from_slice(&line).expect("policy checked request JSON");
        let cmd = request.get("cmd").and_then(Value::as_str).map(str::to_owned);
        let original_id = request.get("id").cloned();
        // The daemon treats an explicit null exactly like an omitted id. Both
        // need a concrete correlation id so the ordered worker can complete.
        let added_id = original_id.as_ref().is_none_or(Value::is_null);
        if added_id {
            request["id"] = Value::String(format!("mobile-side-{}", uuid::Uuid::new_v4()));
        }
        let (done, wait) = oneshot::channel();
        state.pending = Some(Pending {
            id: request["id"].clone(),
            added_id,
            original_id,
            invalidates,
            done: Some(done),
            cmd,
            answered: false,
        });
        let line = if added_id { serde_json::to_vec(&request).unwrap() } else { line };
        Some((line, wait))
    }

    /// The in-flight request's wait ran out (the splice then ends): a creation is logged as
    /// unanswered, and its drop with the channel logs nothing more.
    pub(crate) fn expired(&self) {
        let mut state = self.0.lock().unwrap();
        let Some(pending) = state.pending.as_mut() else { return };
        pending.answered = true;
        if let Some(record) = pending
            .cmd
            .as_deref()
            .and_then(|cmd| crate::creation_log::unanswered(cmd, crate::creation_log::Outcome::NoAnswer))
        {
            crate::creation_log::log(&record);
        }
    }

    pub(crate) fn answer(&self, line: Vec<u8>) -> Vec<u8> {
        // Every daemon line passes here (a 5,000-workspace tree is ~1 MB). With no ordered
        // request in flight there is nothing to match: no parse at all.
        if self.0.lock().unwrap().pending.is_none() {
            return line;
        }
        // Only the head fields, never a tree of the reply's rows (`ReplyHead` skips them).
        let Ok(head) = serde_json::from_slice::<ReplyHead>(&line) else { return line };
        if head.event || !head.ok {
            return line;
        }
        let mut pending = {
            let mut state = self.0.lock().unwrap();
            if state.pending.as_ref().is_none_or(|pending| head.id.as_ref() != Some(&pending.id)) {
                return line;
            }
            // Serialize invalidation with scope teardown. Once pending is
            // removed, a racing scope drop may return; stale views must already
            // be cleared before that happens.
            if let Some(cache) = state.pending.as_mut().unwrap().invalidates.take() {
                cache.invalidate();
            }
            state.pending.take().unwrap()
        };
        pending.answered = true;
        // A creation the daemon refused: its reason in hostd's log. A creation's reply is small, so
        // only it is parsed whole; a list's tree never is.
        if let Some(record) =
            pending.cmd.as_deref().filter(|cmd| crate::creation_log::is_creation(cmd)).and_then(|cmd| {
                let reply = serde_json::from_slice::<Value>(&line).ok()?;
                crate::creation_log::daemon_refusal(cmd, &reply)
            })
        {
            crate::creation_log::log(&record);
        }
        // Invalidate synchronously before waking the worker or exposing this
        // reply to the phone. A request on any other channel after this ack
        // must wait for a snapshot newer than this completed mutation.
        if let Some(done) = pending.done.take() {
            let _ = done.send(());
        }
        if !pending.added_id {
            return line;
        }
        // Only a reply to an id hostd added is rewritten: the whole of it, once.
        let Ok(mut reply) = serde_json::from_slice::<Value>(&line) else { return line };
        match pending.original_id.take() {
            Some(id) => {
                reply["id"] = id;
            }
            None => {
                reply.as_object_mut().unwrap().remove("id");
            }
        }
        let mut line = serde_json::to_vec(&reply).unwrap();
        line.push(b'\n');
        line
    }
}

/// The fields of a daemon line `answer` reads. Every other field (a tree's rows) is skipped
/// as it is scanned, not built into a `Value`.
#[derive(serde::Deserialize)]
struct ReplyHead {
    #[serde(default)]
    id: Option<Value>,
    /// Present at all, as `Value::get(..).is_some()` read it (`null` counts).
    #[serde(default, deserialize_with = "present")]
    ok: bool,
    #[serde(default, deserialize_with = "present")]
    event: bool,
}

fn present<'de, D: serde::Deserializer<'de>>(deserializer: D) -> Result<bool, D::Error> {
    <serde::de::IgnoredAny as serde::Deserialize>::deserialize(deserializer).map(|_| true)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_matching_reply_completes_a_request() {
        let completion = SideCompletion::default();
        let (line, mut wait) =
            completion.prepare(br#"{"id":12,"cmd":"select-tab","surface":5}"#.to_vec(), None).unwrap();
        assert_eq!(serde_json::from_slice::<Value>(&line).unwrap()["id"], 12);
        completion.answer(br#"{"id":12,"event":"tree-changed"}"#.to_vec());
        completion.answer(br#"{"id":13,"ok":true}"#.to_vec());
        assert!(matches!(wait.try_recv(), Err(oneshot::error::TryRecvError::Empty)));
        let reply = br#"{"id":12,"ok":true}"#.to_vec();
        assert_eq!(completion.answer(reply.clone()), reply);
        assert!(wait.try_recv().is_ok());
    }

    #[test]
    fn missing_and_null_ids_complete_without_exposing_the_internal_id() {
        let completion = SideCompletion::default();
        for request in
            [serde_json::json!({"cmd":"identify"}), serde_json::json!({"id":null,"cmd":"identify"})]
        {
            let original_id = request.get("id").cloned();
            let (line, mut wait) = completion.prepare(request.to_string().into_bytes(), None).unwrap();
            let forwarded: Value = serde_json::from_slice(&line).unwrap();
            assert!(forwarded["id"].as_str().is_some_and(|id| id.starts_with("mobile-side-")));

            // An uncorrelated daemon reply must not unblock this request.
            completion.answer(br#"{"ok":true}"#.to_vec());
            completion.answer(br#"{"id":null,"ok":true}"#.to_vec());
            assert!(matches!(wait.try_recv(), Err(oneshot::error::TryRecvError::Empty)));

            let reply = serde_json::json!({"id":forwarded["id"],"ok":true});
            let reply = completion.answer(reply.to_string().into_bytes());
            let restored: Value = serde_json::from_slice(&reply).unwrap();
            assert_eq!(restored.get("id"), original_id.as_ref());
            assert_eq!(restored["ok"], true);
            assert!(wait.try_recv().is_ok());
        }
    }

    #[test]
    fn closed_scope_drops_pending_and_rejects_late_registration() {
        let completion = Arc::new(SideCompletion::default());
        let scope = completion.scope();
        let task_handle = Arc::clone(&completion);
        let (_, mut waiting) = completion.prepare(br#"{"cmd":"identify"}"#.to_vec(), None).unwrap();
        drop(scope);
        assert!(matches!(waiting.try_recv(), Err(oneshot::error::TryRecvError::Closed)));
        // A child task can outlive the service's scope, but cannot add work.
        assert!(task_handle.prepare(br#"{"cmd":"identify"}"#.to_vec(), None).is_none());
    }
}
