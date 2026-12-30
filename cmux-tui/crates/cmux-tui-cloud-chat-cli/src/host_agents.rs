use super::*;

pub(crate) fn acpmux_validate_session_name(name: &str) -> Result<(), String> {
    if let Some(h) = hooks() {
        return (h.acpmux_validate_session_name)(name);
    }
    if name.is_empty() || name.len() > 80 {
        return Err("session name must be 1 to 80 characters".into());
    }
    if !name.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.')) {
        return Err("session name may contain letters, digits, '-', '_' and '.'".into());
    }
    if name.starts_with('.') || name.starts_with('-') {
        return Err("session name may not start with '.' or '-'".into());
    }
    Ok(())
}

pub(crate) fn acpmux_valid_role(address: &str) -> bool {
    if let Some(h) = hooks() {
        return (h.acpmux_valid_role)(address);
    }
    let Some((prefix, rest)) = address.split_once(':') else { return false };
    !prefix.is_empty()
        && prefix.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
        && (1..=128).contains(&rest.len())
        && rest.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

pub(crate) fn acpmux_transient_cause(error: &str) -> Option<&'static str> {
    if let Some(h) = hooks() {
        return (h.acpmux_transient_cause)(error);
    }
    let lower = error.to_ascii_lowercase();
    if lower.contains("no non-exhausted")
        || lower.contains("overloaded")
        || lower.contains("529")
        || lower.contains("503")
        || lower.contains("service unavailable")
        || lower.contains("at capacity")
    {
        return Some("capacity");
    }
    None
}

pub(crate) fn acpmux_retry_after_ms(error: &str) -> Option<u64> {
    if let Some(h) = hooks() {
        return (h.acpmux_retry_after_ms)(error);
    }
    let lower = error.to_ascii_lowercase();
    // retry-prompt-ok: parses upstream rate-limit error text, not a user prompt
    for marker in ["retry after", "retry-after", "retry_after"] {
        let Some(at) = lower.find(marker) else { continue };
        let Some(tail) = error.get(at + marker.len()..) else { continue };
        let tail =
            tail.trim_start_matches(|c: char| c == ':' || c == '=' || c.is_ascii_whitespace());
        let digits = tail.bytes().take_while(|b| b.is_ascii_digit()).count();
        if digits == 0 {
            continue;
        }
        let Some((num_str, rest)) = tail.split_at_checked(digits) else { continue };
        let Ok(n) = num_str.parse::<u64>() else { continue };
        let unit = rest.trim_start();
        if unit.starts_with("ms") {
            return Some(n);
        }
        return n.checked_mul(1_000);
    }
    None
}

pub(crate) fn acpmux_transcript_stop_and_reply(
    records: &[Value],
) -> (Option<String>, Option<String>) {
    if let Some(h) = hooks() {
        return (h.acpmux_transcript_stop_and_reply)(records);
    }
    let mut stop: Option<String> = None;
    let mut reply = String::new();
    for record in records {
        let dir = record.get("dir").and_then(Value::as_str).unwrap_or("");
        let kind = record.get("kind").and_then(Value::as_str).unwrap_or("");
        let msg = record.get("msg").unwrap_or(&Value::Null);
        if dir == "in" && msg.get("method").and_then(Value::as_str) == Some("session/update") {
            if let Some(update) = msg.pointer("/params/update")
                && update.get("sessionUpdate").and_then(Value::as_str)
                    == Some("agent_message_chunk")
                && let Some(text) = update.pointer("/content/text").and_then(Value::as_str)
            {
                reply.push_str(text);
            }
        } else if dir == "mux" && matches!(kind, "turn_result" | "turn_end") {
            if let Some(s) = msg
                .get("stopReason")
                .or_else(|| msg.pointer("/result/stopReason"))
                .and_then(Value::as_str)
            {
                stop = Some(s.to_owned());
            }
        } else if dir == "mux" && kind == "turn_error" {
            stop = Some("failed".to_owned());
        }
    }
    let reply = if reply.trim().is_empty() { None } else { Some(reply.trim().to_owned()) };
    (stop, reply)
}

pub(crate) fn acpmux_auto_cloud_on() -> bool {
    hooks().is_some_and(|h| (h.acpmux_auto_cloud_on)())
}

pub(crate) fn auto_place_route(
    global: &GlobalArgs,
    start: &crate::chat_start::Start,
) -> AutoPlaceRoute {
    if let Some(h) = hooks() {
        return (h.auto_place_route)(global, start);
    }
    let _ = (global, start);
    AutoPlaceRoute::Here
}

pub(crate) fn auto_place_agent_vm_for_cloud(
    listed: &Value,
) -> Option<crate::cloud_start_chat::Machine> {
    if let Some(h) = hooks() {
        return (h.auto_place_agent_vm_for_cloud)(listed);
    }
    match crate::chat_start::agent_vm::pick(listed) {
        crate::chat_start::agent_vm::AgentVm::On(machine) => Some(machine),
        crate::chat_start::agent_vm::AgentVm::Making => None,
    }
}

pub(crate) fn agents_run_if_requested(words: &[String]) -> Option<i32> {
    hooks().and_then(|h| (h.agents_run_if_requested)(words))
}

pub(crate) fn agents_chat_page_of_events(
    chat: &str,
    events: &[Value],
    after: u64,
    limit: usize,
    more_before: bool,
) -> Value {
    if let Some(h) = hooks() {
        return (h.agents_chat_page_of_events)(chat, events, after, limit, more_before);
    }
    let mut items = Vec::new();
    let mut assistant = String::new();
    for ev in events {
        let dir = ev.get("dir").and_then(Value::as_str).unwrap_or("");
        let kind = ev.get("kind").and_then(Value::as_str).unwrap_or("");
        let msg = ev.get("msg").unwrap_or(&Value::Null);
        if dir == "mux" && kind == "user_message" {
            if !assistant.is_empty() {
                items.push(json!({"kind": "assistant", "text": std::mem::take(&mut assistant)}));
            }
            if let Some(text) = msg.get("text").and_then(Value::as_str) {
                items.push(json!({"kind": "user", "text": text}));
            }
        } else if dir == "in"
            && msg.get("method").and_then(Value::as_str) == Some("session/update")
            && let Some(update) = msg.pointer("/params/update")
            && update.get("sessionUpdate").and_then(Value::as_str) == Some("agent_message_chunk")
            && let Some(text) = update.pointer("/content/text").and_then(Value::as_str)
        {
            assistant.push_str(text);
        }
    }
    if !assistant.is_empty() {
        items.push(json!({"kind": "assistant", "text": assistant}));
    }
    let mut page = json!({
        "chat": chat,
        "after": after,
        "limit": limit,
        "items": items,
    });
    if more_before && let Some(obj) = page.as_object_mut() {
        obj.insert("older_not_read".into(), json!(true));
    }
    page
}

pub(crate) fn agents_chat_peers(global: &GlobalArgs) -> Result<Value, String> {
    if let Some(h) = hooks() {
        return (h.agents_chat_peers)(global);
    }
    Err("acpmux peers host is not installed".to_owned())
}

pub(crate) fn agents_chat_parse_read(
    words: &[&str],
) -> Result<Option<ChatReadCommand>, UsageError> {
    if let Some(h) = hooks() {
        return (h.agents_chat_parse_read)(words);
    }
    let mut target = None;
    let mut after = 0u64;
    let mut limit = 200usize;
    let mut i = 0;
    while let Some(&word) = words.get(i) {
        match word {
            "read" if i == 0 => {
                i += 1;
            }
            "--after" => {
                let raw =
                    words.get(i + 1).ok_or_else(|| UsageError::new("missing value for --after"))?;
                after =
                    raw.parse().map_err(|_| UsageError::new(format!("invalid --after: {raw}")))?;
                i += 2;
            }
            "--limit" => {
                let raw =
                    words.get(i + 1).ok_or_else(|| UsageError::new("missing value for --limit"))?;
                limit =
                    raw.parse().map_err(|_| UsageError::new(format!("invalid --limit: {raw}")))?;
                i += 2;
            }
            w if w.starts_with('-') => return Err(UsageError::new(format!("unknown flag: {w}"))),
            w => {
                target = Some(w.to_owned());
                i += 1;
            }
        }
    }
    let Some(target) = target else {
        return Err(UsageError::new("missing chat target"));
    };
    Ok(Some(ChatReadCommand { target, after, limit }))
}

pub(crate) fn agents_chat_control_checked_attachments(
    paths: &[String],
) -> Result<Vec<PathBuf>, Value> {
    if let Some(h) = hooks() {
        return (h.agents_chat_control_checked_attachments)(paths);
    }
    paths
        .iter()
        .map(|given| {
            let path = std::path::absolute(given).map_err(|e| {
                json!({
                    "code": "attach.not_found",
                    "message": format!("cannot attach {given}: {e}; nothing was sent"),
                    "details": {"path": given},
                    "retryable": false,
                })
            })?;
            let meta = std::fs::metadata(&path).map_err(|e| {
                json!({
                    "code": "attach.not_found",
                    "message": format!("cannot attach {given}: {e}; nothing was sent"),
                    "details": {"path": given},
                    "retryable": false,
                })
            })?;
            if !meta.is_file() {
                return Err(json!({
                    "code": "attach.not_file",
                    "message": format!("cannot attach {given}: not a regular file; nothing was sent"),
                    "details": {"path": given},
                    "retryable": false,
                }));
            }
            Ok(path)
        })
        .collect()
}

pub(crate) fn agents_chat_control_parse_new(words: &[&str]) -> Result<(), UsageError> {
    if let Some(h) = hooks() {
        return (h.agents_chat_control_parse_new)(words);
    }
    let mut has_attach = false;
    let mut has_prompt = false;
    let mut i = 0;
    while let Some(&w) = words.get(i) {
        if w == "--" {
            if words.get(i + 1).is_some_and(|p| !p.trim().is_empty()) {
                has_prompt = true;
            }
            break;
        }
        if w == "--cwd" {
            let Some(val) = words.get(i + 1) else {
                return Err(UsageError::new("missing value for --cwd"));
            };
            if !Path::new(val).is_absolute() {
                return Err(UsageError::new(format!("--cwd must be an absolute path: {val}")));
            }
            i += 2;
        } else if let Some(val) = w.strip_prefix("--cwd=") {
            if !Path::new(val).is_absolute() {
                return Err(UsageError::new(format!("--cwd must be an absolute path: {val}")));
            }
            i += 1;
        } else if w == "--attach" {
            has_attach = true;
            i += 2;
        } else if w.starts_with("--attach=") {
            has_attach = true;
            i += 1;
        } else if matches!(
            w,
            "--harness"
                | "--model"
                | "--effort"
                | "--mode"
                | "--peer"
                | "--name"
                | "--role"
                | "--workspace"
                | "--tab"
        ) {
            i += 2;
        } else if w.starts_with("--") {
            i += 1;
        } else {
            has_prompt = true;
            i += 1;
        }
    }
    if has_attach && !has_prompt {
        return Err(UsageError::new("--attach requires a prompt"));
    }
    Ok(())
}

pub(crate) fn agents_turn_run(
    global: &GlobalArgs,
    begin: &TurnBegin,
    timeout: Duration,
) -> TurnOutcome {
    if let Some(h) = hooks() {
        return (h.agents_turn_run)(global, begin, timeout);
    }
    let _ = (global, begin, timeout);
    TurnOutcome::Failed {
        error: json!({"code": "internal", "message": "turn host not installed"}),
        exit: 1,
    }
}

pub(crate) fn agents_turn_report(outcome: &TurnOutcome, output: OutputMode) -> i32 {
    if let Some(h) = hooks() {
        return (h.agents_turn_report)(outcome, output);
    }
    match outcome {
        TurnOutcome::Done(answer) => print_local_success(answer, output),
        TurnOutcome::Failed { error, exit } => print_local_error(error, output, *exit),
    }
}

pub(crate) fn mcp_agent_app(
    global: &GlobalArgs,
    method: &str,
    params: Value,
    timeout: Duration,
) -> Result<Value, Value> {
    if let Some(h) = hooks() {
        return (h.mcp_agent_app)(global, method, params, timeout);
    }
    Err(json!({"code": "app.not_connected", "message": "mcp agent_app host not installed"}))
}

pub(crate) fn hybrid_read_plan_answer() -> Option<Value> {
    hooks().and_then(|h| (h.hybrid_read_plan_answer)())
}

pub(crate) fn auth_token_request(team: Option<&str>) -> Map<String, Value> {
    if let Some(h) = hooks() {
        return (h.auth_token_request)(team);
    }
    let mut map = Map::new();
    if let Some(team) = team {
        map.insert("teamId".into(), json!(team));
    }
    map
}

pub(crate) fn auth_token_line(answer: &Value) -> Option<String> {
    if let Some(h) = hooks() {
        return (h.auth_token_line)(answer);
    }
    answer.get("token").and_then(Value::as_str).map(str::to_owned)
}

pub(crate) fn machine_join_device_credential(
    file: Option<PathBuf>,
    stdin: bool,
) -> Result<Option<String>, String> {
    if let Some(h) = hooks() {
        return (h.machine_join_device_credential)(file, stdin);
    }
    read_device_credential_from(file, stdin, &mut std::io::stdin().lock())
}

pub(crate) fn read_device_credential_from(
    file: Option<PathBuf>,
    stdin: bool,
    reader: &mut dyn std::io::BufRead,
) -> Result<Option<String>, String> {
    let raw = if stdin {
        let mut line = String::new();
        reader
            .read_line(&mut line)
            .map_err(|e| format!("the credential on stdin could not be read ({:?})", e.kind()))?;
        line
    } else if let Some(path) = file {
        std::fs::read_to_string(&path)
            .map_err(|e| format!("the --cloud-token-file could not be read ({:?})", e.kind()))?
    } else {
        return Ok(crate::host::env_credential(&|key| std::env::var(key).ok()));
    };
    let credential = raw.trim().to_owned();
    if credential.is_empty() {
        return Err("the cmux credential is empty".into());
    }
    Ok(Some(credential))
}

pub(crate) fn joined_machine_rows(
    platform: Option<&str>,
    credential: Option<String>,
) -> Option<Result<Vec<Value>, String>> {
    hooks().and_then(|h| (h.joined_machine_rows)(platform, credential))
}

pub(crate) fn joined_machine_credential(
    token_file: Option<PathBuf>,
    token_stdin: bool,
) -> Result<Option<String>, String> {
    if let Some(h) = hooks() {
        return (h.joined_machine_credential)(token_file, token_stdin);
    }
    machine_join_device_credential(token_file, token_stdin)
}

pub(crate) fn link_live_stop_chat(chat: &str) -> Result<bool, String> {
    if let Some(h) = hooks() {
        return (h.link_live_stop_chat)(chat);
    }
    let _ = chat;
    Ok(false)
}
