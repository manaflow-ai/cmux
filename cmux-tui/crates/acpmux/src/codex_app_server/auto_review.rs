//! Codex native `auto-review` ("Approve for me") mode bridged to `codex app-server` v2
//! `approvalsReviewer`: `"auto_review"` (vs `"user"` for explicit `agent` / "Ask for approval").
//!
//! `cmux-codex-acp` models workspace-write + on-request approval as `"agent"`. This thin layer:
//! - advertises `"auto-review"` beside `"agent"` in `availableModes` and `configOptions[id=mode]`,
//! - maps `session/set_mode` / `session/set_config_option` for `"auto-review"` onto `"agent"` while
//!   recording that the session uses `approvalsReviewer = "auto_review"`,
//! - rewrites echoed `"agent"` mode updates back to `"auto-review"` while active, and
//! - stamps `params.approvalsReviewer` (`"auto_review"` or `"user"`) on outgoing `turn/start`,
//!   `thread/resume`, and `thread/fork` requests unless `approvalPolicy` is `"never"`.

use cmux_codex_acp::Out;
use serde_json::{Value, json};
use std::collections::HashMap;

pub(crate) const AUTO_REVIEW_ID: &str = "auto-review";
const AUTO_REVIEW_NAME: &str = "Approve for me";
const AUTO_REVIEW_DESCRIPTION: &str = "Ask only if risky";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Reviewer {
    User,
    AutoReview,
}

impl Reviewer {
    fn wire(self) -> &'static str {
        match self {
            Self::User => "user",
            Self::AutoReview => "auto_review",
        }
    }
}

#[derive(Default)]
pub(crate) struct AutoReview {
    sessions: HashMap<String, Reviewer>,
    /// Request ids of `session/set_config_option` calls mapped to their session id, so the
    /// synchronous `{configOptions}` response rewrites `"agent"` back to `"auto-review"`.
    pending_config_replies: HashMap<String, String>,
}

impl AutoReview {
    /// Inspects an incoming hub ACP message before `cmux-codex-acp` sees it. Returns a rewritten
    /// message when `"auto-review"` must be mapped to `"agent"` for the inner translator.
    pub(crate) fn on_client(&mut self, msg: &Value) -> Option<Value> {
        let method = msg.get("method").and_then(Value::as_str)?;
        let params = msg.get("params")?;
        let session_id = params.get("sessionId").and_then(Value::as_str)?;
        match method {
            "session/set_mode" => {
                let mode = params.get("modeId").and_then(Value::as_str)?;
                self.record_mode(session_id, mode);
                if mode == AUTO_REVIEW_ID {
                    let mut rewritten = msg.clone();
                    if let Some(p) = rewritten.get_mut("params").and_then(Value::as_object_mut) {
                        p.insert("modeId".into(), json!("agent"));
                    }
                    return Some(rewritten);
                }
                None
            }
            "session/set_config_option" => {
                if params.get("configId").and_then(Value::as_str) != Some("mode") {
                    return None;
                }
                let mode = params.get("value").and_then(Value::as_str)?;
                self.record_mode(session_id, mode);
                if let Some(id_key) = msg.get("id").map(id_key) {
                    self.pending_config_replies.insert(id_key, session_id.to_owned());
                }
                if mode == AUTO_REVIEW_ID {
                    let mut rewritten = msg.clone();
                    if let Some(p) = rewritten.get_mut("params").and_then(Value::as_object_mut) {
                        p.insert("value".into(), json!("agent"));
                    }
                    return Some(rewritten);
                }
                None
            }
            _ => None,
        }
    }

    fn record_mode(&mut self, session_id: &str, mode: &str) {
        match mode {
            AUTO_REVIEW_ID => {
                self.sessions.insert(session_id.to_owned(), Reviewer::AutoReview);
            }
            "agent" => {
                self.sessions.insert(session_id.to_owned(), Reviewer::User);
            }
            _ => {
                self.sessions.remove(session_id);
            }
        }
    }

    /// Rewrites outgoing messages in both directions: injects/echoes `auto-review` on `Out::Client`
    /// and stamps `approvalsReviewer` on `Out::Server`.
    pub(crate) fn rewrite_outgoing(&mut self, out: &mut [Out]) {
        for item in out {
            match item {
                Out::Client(msg) => self.rewrite_client(msg),
                Out::Server(req) => self.rewrite_server(req),
            }
        }
    }

    fn rewrite_client(&mut self, msg: &mut Value) {
        if msg.get("method").and_then(Value::as_str) == Some("session/update") {
            let Some(session_id) =
                msg.pointer("/params/sessionId").and_then(Value::as_str).map(str::to_owned)
            else {
                return;
            };
            let active = self.sessions.get(&session_id).copied() == Some(Reviewer::AutoReview);
            if let Some(update) = msg.pointer_mut("/params/update") {
                match update.get("sessionUpdate").and_then(Value::as_str) {
                    Some("current_mode_update") if active => {
                        if update.get("currentModeId").and_then(Value::as_str) == Some("agent") {
                            update["currentModeId"] = json!(AUTO_REVIEW_ID);
                        }
                    }
                    Some("config_option_update") => {
                        if let Some(options) = update.get_mut("configOptions") {
                            inject_config_options(options, active);
                        }
                    }
                    _ => {}
                }
            }
            return;
        }

        let Some(result) = msg.get("result") else {
            return;
        };
        let session_id =
            result.get("sessionId").and_then(Value::as_str).map(str::to_owned).or_else(|| {
                msg.get("id").map(id_key).and_then(|k| self.pending_config_replies.remove(&k))
            });
        let active = session_id.as_deref().and_then(|id| self.sessions.get(id).copied())
            == Some(Reviewer::AutoReview);

        if let Some(result) = msg.get_mut("result") {
            if let Some(modes) = result.get_mut("modes") {
                inject_available_modes(modes, active);
            }
            if let Some(options) = result.get_mut("configOptions") {
                inject_config_options(options, active);
            }
        }
    }

    fn rewrite_server(&self, req: &mut Value) {
        let Some(method) = req.get("method").and_then(Value::as_str) else {
            return;
        };
        if !matches!(method, "turn/start" | "thread/resume" | "thread/fork") {
            return;
        }
        let Some(params) = req.get_mut("params").and_then(Value::as_object_mut) else {
            return;
        };
        if params.get("approvalPolicy").and_then(Value::as_str) == Some("never") {
            return;
        }
        let Some(thread_id) = params.get("threadId").and_then(Value::as_str) else {
            return;
        };
        if let Some(reviewer) = self.sessions.get(thread_id).copied() {
            params.insert("approvalsReviewer".into(), json!(reviewer.wire()));
        }
    }
}

fn id_key(id: &Value) -> String {
    id.to_string()
}

fn inject_available_modes(modes: &mut Value, active: bool) {
    if let Some(list) = modes.get_mut("availableModes").and_then(Value::as_array_mut) {
        let has_agent = list.iter().any(|m| m.get("id").and_then(Value::as_str) == Some("agent"));
        let has_auto_review =
            list.iter().any(|m| m.get("id").and_then(Value::as_str) == Some(AUTO_REVIEW_ID));
        if has_agent && !has_auto_review {
            let entry = json!({
                "id": AUTO_REVIEW_ID,
                "name": AUTO_REVIEW_NAME,
                "description": AUTO_REVIEW_DESCRIPTION,
            });
            if let Some(pos) = list
                .iter()
                .position(|m| m.get("id").and_then(Value::as_str) == Some("agent-full-access"))
            {
                list.insert(pos, entry);
            } else {
                list.push(entry);
            }
        }
    }
    if active && modes.get("currentModeId").and_then(Value::as_str) == Some("agent") {
        modes["currentModeId"] = json!(AUTO_REVIEW_ID);
    }
}

fn inject_config_options(options: &mut Value, active: bool) {
    let Some(list) = options.as_array_mut() else {
        return;
    };
    for opt in list {
        if opt.get("id").and_then(Value::as_str) != Some("mode") {
            continue;
        }
        if let Some(choices) = opt.get_mut("options").and_then(Value::as_array_mut) {
            let has_agent =
                choices.iter().any(|c| c.get("value").and_then(Value::as_str) == Some("agent"));
            let has_auto_review = choices
                .iter()
                .any(|c| c.get("value").and_then(Value::as_str) == Some(AUTO_REVIEW_ID));
            if has_agent && !has_auto_review {
                let entry = json!({
                    "value": AUTO_REVIEW_ID,
                    "name": AUTO_REVIEW_NAME,
                    "description": AUTO_REVIEW_DESCRIPTION,
                });
                if let Some(pos) = choices.iter().position(|c| {
                    c.get("value").and_then(Value::as_str) == Some("agent-full-access")
                }) {
                    choices.insert(pos, entry);
                } else {
                    choices.push(entry);
                }
            }
        }
        if active && opt.get("currentValue").and_then(Value::as_str) == Some("agent") {
            opt["currentValue"] = json!(AUTO_REVIEW_ID);
        }
    }
}
