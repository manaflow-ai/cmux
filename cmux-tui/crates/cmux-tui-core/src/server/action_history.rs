//! Wire adapter for querying the action journal (`action-history`,
//! `action-history-check-closed`).

use std::sync::Arc;

use serde::Deserialize;
use serde_json::{Value, json};

use super::{MessageWriter, Response, send_response};
use crate::action_journal::{ActionQuery, now_unix_ms, parse_since_ms};
use crate::mux::Mux;

#[derive(Deserialize)]
#[serde(tag = "cmd")]
enum Command {
    #[serde(rename = "action-history")]
    List {
        #[serde(default)]
        since: Option<String>,
        #[serde(default)]
        since_ms: Option<u64>,
        #[serde(default)]
        kind: Option<String>,
        #[serde(default)]
        actor: Option<String>,
        #[serde(default)]
        target_kind: Option<String>,
        #[serde(default)]
        workspace: Option<String>,
        #[serde(default)]
        workspace_key: Option<String>,
        #[serde(default)]
        tab: Option<String>,
        #[serde(default)]
        limit: Option<usize>,
    },
    #[serde(rename = "action-history-check-closed")]
    CheckClosed {
        #[serde(default)]
        workspace: Option<String>,
        #[serde(default)]
        workspace_key: Option<String>,
        #[serde(default)]
        tab: Option<String>,
    },
}

#[derive(Deserialize)]
struct Request {
    #[serde(default)]
    id: Option<Value>,
    #[serde(flatten)]
    command: Command,
}

fn is_action_history_message(message: &str) -> bool {
    message.contains("\"action-history\"") || message.contains("\"action-history-check-closed\"")
}

pub(super) fn try_handle(
    mux: &Arc<Mux>,
    _client: u64,
    message: &str,
    writer: &MessageWriter,
) -> Option<bool> {
    if !is_action_history_message(message) {
        return None;
    }
    let request: Request = match serde_json::from_str(message) {
        Ok(req) => req,
        Err(err) => {
            return Some(send_response(
                writer,
                Response {
                    id: None,
                    ok: false,
                    data: None,
                    error: Some(format!("invalid action-history request: {err}")),
                    error_code: Some("invalid_request".to_owned()),
                    error_delivery: None,
                },
            ));
        }
    };

    let response = match request.command {
        Command::List {
            since,
            since_ms,
            kind,
            actor,
            target_kind,
            workspace,
            workspace_key,
            tab,
            limit,
        } => {
            let resolved_since = match (since_ms, since.as_deref()) {
                (Some(ms), _) => Ok(Some(ms)),
                (None, Some(text)) => parse_since_ms(text, now_unix_ms()).map(Some),
                (None, None) => Ok(None),
            };
            match resolved_since {
                Ok(since_ms) => {
                    let query = ActionQuery {
                        since_ms,
                        kind,
                        actor,
                        target_kind,
                        workspace_id: workspace,
                        workspace_key,
                        tab_id: tab,
                        limit: Some(limit.unwrap_or(200)),
                    };
                    let result = mux.action_journal.query(&query);
                    let data = serde_json::to_value(result).unwrap_or_else(|_| json!({}));
                    Response {
                        id: request.id,
                        ok: true,
                        data: Some(data),
                        error: None,
                        error_code: None,
                        error_delivery: None,
                    }
                }
                Err(error) => Response {
                    id: request.id,
                    ok: false,
                    data: None,
                    error: Some(error),
                    error_code: Some("invalid_params".to_owned()),
                    error_delivery: None,
                },
            }
        }
        Command::CheckClosed { workspace, workspace_key, tab } => {
            let ws_closed = (workspace.is_some() || workspace_key.is_some())
                && mux
                    .action_journal
                    .was_workspace_closed_by_user(workspace.as_deref(), workspace_key.as_deref());
            let tab_closed = tab
                .as_deref()
                .is_some_and(|tab_id| mux.action_journal.was_tab_closed_by_user(tab_id));
            Response {
                id: request.id,
                ok: true,
                data: Some(json!({
                    "closed_by_user": ws_closed || tab_closed,
                    "workspace_closed_by_user": ws_closed,
                    "tab_closed_by_user": tab_closed,
                })),
                error: None,
                error_code: None,
                error_delivery: None,
            }
        }
    };

    Some(send_response(writer, response))
}
