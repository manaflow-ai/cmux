//! Use the same snapshot and text as `acpmux who`. A shortened link can point at
//! another session, so trim display text and drop whole rows before cutting IDs.

use super::who_else::{BRIEF_SESSIONS, MAX_CHARS};
use super::{arg, error_result, ok, refusal};
use crate::cli::who;
use crate::client::Client;
use crate::rpc::method;
use serde_json::{Value, json};
use std::sync::Arc;

pub(super) const NAME: &str = "workspace_roster";

pub(super) fn tool() -> Value {
    json!({
        "name": NAME,
        "description": "Find agent chats and empty tabs by workspace ID or link (default: yours), or resolve a tab ID or link. Shows harness, model, process status, lane_state, failure category and quota reset time (resets_at in Unix ms) when known. Up to 12 rows and 6000 characters. Set detail for all.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "workspace": {"type": "string"},
                "tab": {"type": "string"},
                "detail": {"type": "boolean"}
            }
        }
    })
}

pub(super) async fn call(daemon: &Arc<Client>, session: &str, args: &Value) -> Value {
    for key in ["workspace", "tab"] {
        if args.get(key).is_some() && arg(args, key).is_none() {
            return error_result(format!("{key} must be a nonempty ID or link"));
        }
    }
    let params =
        match who::params_for_session(arg(args, "workspace"), arg(args, "tab"), session).await {
            Ok(params) => params,
            Err(e) => return refusal(e),
        };
    match daemon.request(method::MUX_WORKSPACE_ROSTER, params).await {
        Ok(answer) => result(answer, args.get("detail").and_then(Value::as_bool) == Some(true)),
        Err(e) => refusal(e),
    }
}

fn result(mut answer: Value, detail: bool) -> Value {
    if !detail {
        bound(&mut answer);
    }
    let mut text = who::text(&answer);
    if let Some(omitted) = answer.get("omitted") {
        text.push_str(&format!(
            "\n{} rows left out, {} fields shortened. Pass detail: true for the full roster.",
            omitted["sessions"], omitted["fields"]
        ));
    }
    ok(text, answer)
}

/// Only serialize the first page. Large workspaces can include many ended chats.
fn bound(answer: &mut Value) {
    let Some(rows) = answer.get_mut("sessions").and_then(Value::as_array_mut) else { return };
    let total = rows.len();
    rows.truncate(BRIEF_SESSIONS);
    let mut cuts = Vec::new();
    for row in rows {
        let mut clipped = 0usize;
        for key in ["name", "title", "host_name", "model"] {
            if let Some(field) = row.get_mut(key)
                && let Some(s) = field.as_str()
                && s.chars().nth(120).is_some()
            {
                *field = json!(format!("{}…", s.chars().take(120).collect::<String>()));
                clipped += 1;
            }
        }
        cuts.push(clipped);
    }
    loop {
        let fields: usize = cuts.iter().sum();
        if let Some(obj) = answer.as_object_mut()
            && (total > cuts.len() || fields > 0)
        {
            obj.insert(
                "omitted".into(),
                json!({
                    "sessions": total - cuts.len(), "fields": fields,
                    "bound": MAX_CHARS, "how": "pass detail: true for the full roster"
                }),
            );
        }
        if answer.to_string().chars().count() <= MAX_CHARS {
            return;
        }
        if cuts.pop().is_none() {
            // Even the metadata (for example, peer errors) exceeded the budget.
            *answer = json!({"sessions": [], "omitted": {
                "sessions": total, "fields": 0, "metadata": true, "how": "pass detail: true"
            }});
            return;
        }
        if let Some(rows) = answer.get_mut("sessions").and_then(Value::as_array_mut) {
            rows.pop();
        }
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "acpmux_mcp_workspace_roster_tests.rs"]
mod tests;
