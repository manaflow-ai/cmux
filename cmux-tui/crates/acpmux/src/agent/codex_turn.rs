//! The turn a Codex app-server says is running, read off the lines acpmux exchanges with it,
//! so a prompt it refuses as busy can interrupt that turn and go again.

use super::*;
use tokio::sync::Notify;

#[derive(Default)]
pub(super) struct Turns {
    /// The turn the app-server says is currently running, including a turn restored by
    /// `thread/resume` after the app-server outlived acpmux.
    active_turn: std::sync::Mutex<Option<(String, String)>>,
    /// The latest completion retained long enough for an interrupt response that races it.
    completed_turn: std::sync::Mutex<Option<(String, String)>>,
    /// The methods of requests written to the app-server's stdin, keyed by the JSON-RPC ids
    /// the app-server sees (the translator numbers its own requests; acpmux's ACP ids never
    /// reach the app-server). A `thread` result only restores a turn when it answers
    /// `thread/resume`.
    requests: std::sync::Mutex<HashMap<String, String>>,
    completion: Notify,
}

impl Turns {
    pub(super) fn observe(&self, raw: &Value) {
        if let Some(method) = raw.get("method").and_then(Value::as_str) {
            match method {
                "turn/started" => self.observe_started(raw),
                "turn/completed" => self.observe_completed(raw),
                _ => {}
            }
            return;
        }
        if raw.get("result").is_none() && raw.get("error").is_none() {
            return;
        }
        let Some(id) = raw.get("id") else { return };
        let is_resume = self
            .requests
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&key(id))
            .is_some_and(|method| method == "thread/resume");
        if is_resume {
            self.observe_resumed(raw);
        }
    }

    /// Remember the method of a line written to the app-server when it is a request.
    pub(super) fn register_line(&self, line: &Value) {
        let (Some(id), Some(method)) = (line.get("id"), line.get("method").and_then(Value::as_str))
        else {
            return;
        };
        self.register_request(id, method);
    }

    fn register_request(&self, id: &Value, method: &str) {
        let mut requests = self.requests.lock().unwrap_or_else(|e| e.into_inner());
        if requests.len() >= 64 {
            if let Some(oldest) = requests.keys().next().cloned() {
                requests.remove(&oldest);
            }
        }
        requests.insert(key(id), method.to_owned());
    }

    fn observe_started(&self, raw: &Value) {
        let Some(ids) = turn_ids(raw.get("params").unwrap_or(raw)) else { return };
        *self.active_turn.lock().unwrap_or_else(|e| e.into_inner()) = Some(ids);
        *self.completed_turn.lock().unwrap_or_else(|e| e.into_inner()) = None;
    }

    fn observe_completed(&self, raw: &Value) {
        let Some(ids) = turn_ids(raw.get("params").unwrap_or(raw)) else { return };
        let mut active = self.active_turn.lock().unwrap_or_else(|e| e.into_inner());
        let matched = active.as_ref() == Some(&ids);
        if matched {
            *active = None;
        }
        drop(active);
        let mut completed = self.completed_turn.lock().unwrap_or_else(|e| e.into_inner());
        if matched || completed.is_none() {
            *completed = Some(ids);
        }
        drop(completed);
        self.completion.notify_waiters();
    }

    fn observe_resumed(&self, raw: &Value) {
        let Some(thread) = raw.pointer("/result/thread") else { return };
        let Some(thread_id) = thread.get("id").and_then(Value::as_str) else { return };
        let turn = thread
            .get("turns")
            .and_then(Value::as_array)
            .and_then(|turns| {
                turns.iter().find(|turn| {
                    turn.get("status")
                        .and_then(Value::as_str)
                        .is_some_and(|status| matches!(status, "inProgress" | "in_progress"))
                })
            })
            .and_then(|turn| turn.get("id").and_then(Value::as_str));
        *self.active_turn.lock().unwrap_or_else(|e| e.into_inner()) =
            turn.map(|turn_id| (thread_id.to_owned(), turn_id.to_owned()));
        *self.completed_turn.lock().unwrap_or_else(|e| e.into_inner()) = None;
    }

    pub(super) fn active_turn(&self) -> Option<(String, String)> {
        self.active_turn.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    pub(super) fn completed(&self, expected: &(String, String)) -> bool {
        self.completed_turn.lock().unwrap_or_else(|e| e.into_inner()).as_ref() == Some(expected)
    }

    pub(super) async fn wait_for_completion_until(
        &self,
        expected: &(String, String),
        deadline: tokio::time::Instant,
    ) -> bool {
        loop {
            if self.completed(expected) {
                return true;
            }
            let mut notified = Box::pin(self.completion.notified());
            notified.as_mut().enable();
            if self.completed(expected) {
                return true;
            }
            if tokio::time::timeout_at(deadline, &mut notified).await.is_err() {
                return false;
            }
        }
    }
}

fn turn_ids(value: &Value) -> Option<(String, String)> {
    let thread_id = value.get("threadId").and_then(Value::as_str)?;
    let turn_id = value
        .get("turn")
        .and_then(|turn| turn.get("id"))
        .or_else(|| value.get("turnId"))
        .and_then(Value::as_str)?;
    Some((thread_id.to_owned(), turn_id.to_owned()))
}
