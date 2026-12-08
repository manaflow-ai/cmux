//! `cmux history [--since 1h] [--kind close] [--actor user|all|agent|chief] [--all] [--limit N] [--json]`:
//! reads the user & agent action journal (defaulting to `--actor user` so queries
//! show only the user's own actions inside cmux unless `--all` or `--actor` is given).
//! Queries the running macOS app first (`action_history.list`, flushing its lock-free
//! ring buffer off-main) and falls back to the session daemon (`action-history`).

use std::io::{BufRead, BufReader, Write};

use serde_json::{Map, Value, json};

use super::{
    AppCommand, GlobalArgs, Options, OutputMode, READ_TIMEOUT, UsageError, connect_command,
    request_with_retry,
};

/// App control socket method name (matched by `ActionJournalControl` in Swift).
pub(in crate::cli) const APP_METHOD: &str = "action_history.list";

#[derive(Debug, Clone, PartialEq, Eq)]
pub(in crate::cli) struct Request {
    pub since: Option<String>,
    pub kind: Option<String>,
    pub actor: Option<String>,
    pub target_kind: Option<String>,
    pub workspace: Option<String>,
    pub workspace_key: Option<String>,
    pub tab: Option<String>,
    pub limit: Option<usize>,
}

impl Request {
    pub(in crate::cli) fn to_params(&self) -> Map<String, Value> {
        let mut params = Map::new();
        if let Some(since) = &self.since {
            params.insert("since".into(), json!(since));
        }
        if let Some(kind) = &self.kind {
            params.insert("kind".into(), json!(kind));
        }
        if let Some(actor) = &self.actor {
            params.insert("actor".into(), json!(actor));
        }
        if let Some(target_kind) = &self.target_kind {
            params.insert("target_kind".into(), json!(target_kind));
        }
        if let Some(workspace) = &self.workspace {
            params.insert("workspace".into(), json!(workspace));
        }
        if let Some(workspace_key) = &self.workspace_key {
            params.insert("workspace_key".into(), json!(workspace_key));
        }
        if let Some(tab) = &self.tab {
            params.insert("tab".into(), json!(tab));
        }
        if let Some(limit) = self.limit {
            params.insert("limit".into(), json!(limit));
        }
        params
    }
}

pub(super) fn parse(rest: &[String]) -> Result<AppCommand, UsageError> {
    let tail = if rest.first().map(String::as_str) == Some("actions") {
        rest.get(1..).unwrap_or_default()
    } else {
        rest
    };
    let options = Options::parse(
        tail,
        &[
            "since",
            "kind",
            "actor",
            "target",
            "target-kind",
            "workspace",
            "workspace-key",
            "tab",
            "limit",
        ],
        &["all"],
    )?;
    if let Some(since) = options.value("since") {
        cmux_tui_core::action_journal::parse_since_ms(
            since,
            cmux_tui_core::action_journal::now_unix_ms(),
        )
        .map_err(UsageError::new)?;
    }
    let limit = match options.value("limit") {
        Some(raw) => {
            let parsed =
                raw.parse::<usize>().ok().filter(|n| (1..=5000).contains(n)).ok_or_else(|| {
                    UsageError::new("history: --limit must be an integer between 1 and 5000")
                })?;
            Some(parsed)
        }
        None => None,
    };
    let target_kind =
        options.value("target-kind").or_else(|| options.value("target")).map(str::to_owned);
    // Default to actor="user" so `cmux history` shows only the user's own actions
    // inside cmux unless `--all` or `--actor all|<actor>` is explicitly requested.
    let actor = if options.flag("all") {
        None
    } else {
        match options.value("actor") {
            Some(raw) if raw.eq_ignore_ascii_case("all") => None,
            Some(raw) => Some(raw.to_owned()),
            None => Some("user".to_owned()),
        }
    };
    Ok(AppCommand::ActionHistory(Request {
        since: options.value("since").map(str::to_owned),
        kind: options.value("kind").map(str::to_owned),
        actor,
        target_kind,
        workspace: options.value("workspace").map(str::to_owned),
        workspace_key: options.value("workspace-key").map(str::to_owned),
        tab: options.value("tab").map(str::to_owned),
        limit,
    }))
}

pub(super) fn run(global: &GlobalArgs, request: &Request) -> i32 {
    let params = request.to_params();

    // 1. Prefer the running macOS app so unflushed UI events in its lock-free ring are included.
    let params_val = Value::Object(params.clone());
    if let Ok(mut stream) = connect_command(global)
        && let Ok(reply) = request_with_retry(&mut stream, APP_METHOD, &params_val, READ_TIMEOUT)
    {
        match reply {
            Ok(result) => return print_result(&result, global.output),
            Err(error) => {
                let code = error.get("code").and_then(Value::as_str);
                if code != Some("method_not_found") {
                    return super::super::wire::print_operation_error(&error, global.output);
                }
            }
        }
    }

    // 2. Fallback to the session daemon (`action-history` command).
    match query_daemon(global, params) {
        Ok(data) => print_result(&data, global.output),
        Err(error) => super::super::wire::print_local_error(&error, global.output, 3),
    }
}

fn query_daemon(global: &GlobalArgs, mut params: Map<String, Value>) -> Result<Value, Value> {
    let (socket, derived) =
        crate::cli::wire::resolve_socket_with_origin(global).map_err(|err| {
            json!({
                "code": "socket.unreachable",
                "message": crate::cli::wire::resolve_failure_message(&err),
            })
        })?;
    let mut stream =
        cmux_tui_core::server::connect_session_socket(&socket, derived).map_err(|err| {
            json!({
                "code": "socket.unreachable",
                "message": crate::cli::wire::connect_failure(&socket, &err),
            })
        })?;
    let _ = stream.set_read_timeout(Some(READ_TIMEOUT));
    let _ = stream.set_write_timeout(Some(READ_TIMEOUT));
    params.insert("cmd".into(), json!("action-history"));
    params.insert("id".into(), json!("action-history-1"));
    let mut line = serde_json::to_string(&Value::Object(params)).map_err(
        |err| json!({ "code": "encode_failed", "message": format!("encode request: {err}") }),
    )?;
    line.push('\n');
    stream.write_all(line.as_bytes()).map_err(
        |err| json!({ "code": "io_error", "message": format!("write daemon request: {err}") }),
    )?;
    let _ = stream.flush();

    let mut reader = BufReader::new(stream);
    let mut response_line = String::new();
    let read = reader.read_line(&mut response_line).map_err(
        |err| json!({ "code": "io_error", "message": format!("read daemon response: {err}") }),
    )?;
    if read == 0 {
        return Err(json!({ "code": "eof", "message": "daemon closed connection" }));
    }
    let reply: Value = serde_json::from_str(&response_line).map_err(|err| {
        json!({ "code": "decode_failed", "message": format!("invalid daemon response: {err}") })
    })?;
    if reply.get("ok").and_then(Value::as_bool) == Some(true) {
        Ok(reply.get("data").cloned().unwrap_or_else(|| json!({})))
    } else {
        Err(json!({
            "code": reply.get("error_code").and_then(Value::as_str).unwrap_or("operation_failed"),
            "message": reply.get("error").and_then(Value::as_str).unwrap_or("action-history failed"),
        }))
    }
}

fn print_result(result: &Value, output: OutputMode) -> i32 {
    if output == OutputMode::Json {
        if let Ok(text) = serde_json::to_string_pretty(result) {
            println!("{text}");
        }
        return 0;
    }
    let formatted = format_text(result);
    if !formatted.is_empty() {
        println!("{formatted}");
    }
    0
}

pub(super) fn format_text(result: &Value) -> String {
    let entries =
        result.get("entries").and_then(Value::as_array).map(Vec::as_slice).unwrap_or_default();
    if entries.is_empty() {
        return "No matching actions.".to_owned();
    }
    let mut lines = Vec::with_capacity(entries.len());
    for entry in entries {
        let at = entry.get("at").and_then(Value::as_str).unwrap_or("-");
        let actor = entry.get("actor").and_then(Value::as_str).unwrap_or("-");
        let kind = entry.get("kind").and_then(Value::as_str).unwrap_or("-");
        let target_kind = entry.get("target_kind").and_then(Value::as_str).unwrap_or("-");
        let action_id = entry.get("action_id").and_then(Value::as_str).unwrap_or("-");
        let mut extras = Vec::new();
        if let Some(ws) = entry.get("workspace_id").and_then(Value::as_str) {
            extras.push(format!("workspace={ws}"));
        } else if let Some(key) = entry.get("workspace_key").and_then(Value::as_str) {
            extras.push(format!("workspace_key={key}"));
        }
        if let Some(tab) = entry.get("tab_id").and_then(Value::as_str) {
            extras.push(format!("tab={tab}"));
        }
        if let Some(pane) = entry.get("pane_id").and_then(Value::as_str) {
            extras.push(format!("pane={pane}"));
        }
        if let Some(surface) = entry.get("surface_id").and_then(Value::as_str) {
            extras.push(format!("surface={surface}"));
        }
        if let Some(surface_kind) = entry.get("surface_kind").and_then(Value::as_str) {
            extras.push(format!("surface_kind={surface_kind}"));
        }
        if let Some(title) = entry.get("title").and_then(Value::as_str)
            && !title.is_empty()
        {
            extras.push(format!("title={title:?}"));
        }
        if let Some(detail) = entry.get("detail").and_then(Value::as_str)
            && !detail.is_empty()
        {
            extras.push(detail.to_owned());
        }
        if extras.is_empty() {
            lines.push(format!("{at}\t{actor}\t{kind}\t{target_kind}\t{action_id}"));
        } else {
            lines.push(format!(
                "{at}\t{actor}\t{kind}\t{target_kind}\t{action_id}\t{}",
                extras.join(" ")
            ));
        }
    }
    lines.join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_history_flags_directly_and_with_actions_subverb() {
        let direct = parse(&[
            "--since".into(),
            "1h".into(),
            "--kind".into(),
            "close".into(),
            "--actor".into(),
            "user".into(),
            "--limit".into(),
            "25".into(),
        ]);
        assert_eq!(
            direct,
            Ok(AppCommand::ActionHistory(Request {
                since: Some("1h".into()),
                kind: Some("close".into()),
                actor: Some("user".into()),
                target_kind: None,
                workspace: None,
                workspace_key: None,
                tab: None,
                limit: Some(25),
            }))
        );

        let subverb = parse(&["actions".into(), "--kind".into(), "typing".into()]);
        assert!(matches!(
            subverb,
            Ok(AppCommand::ActionHistory(Request { kind: Some(k), actor: Some(a), .. }))
                if k == "typing" && a == "user"
        ));

        let all_flag = parse(&["--all".into()]);
        assert!(matches!(all_flag, Ok(AppCommand::ActionHistory(Request { actor: None, .. }))));

        let actor_all = parse(&["--actor".into(), "all".into()]);
        assert!(matches!(actor_all, Ok(AppCommand::ActionHistory(Request { actor: None, .. }))));

        let actor_agent = parse(&["--actor".into(), "agent".into()]);
        assert!(matches!(
            actor_agent,
            Ok(AppCommand::ActionHistory(Request { actor: Some(a), .. })) if a == "agent"
        ));
    }

    #[test]
    fn rejects_invalid_since_and_limit() {
        assert!(parse(&["--since".into(), "notaduration".into()]).is_err());
        assert!(parse(&["--limit".into(), "0".into()]).is_err());
    }

    #[test]
    fn formats_entries_without_panicking() {
        let text = format_text(&json!({
            "entries": [{
                "at": "2026-12-08T08:00:00.000Z",
                "actor": "user",
                "kind": "command",
                "target_kind": "terminal",
                "action_id": "terminal.command",
                "surface_id": "term_1",
                "title": "cargo test",
                "detail": "cwd=/repo exit=0"
            }]
        }));
        assert!(text.contains("user\tcommand\tterminal\tterminal.command"));
        assert!(text.contains("surface=term_1"));
        assert!(text.contains("cwd=/repo exit=0"));
    }
}
