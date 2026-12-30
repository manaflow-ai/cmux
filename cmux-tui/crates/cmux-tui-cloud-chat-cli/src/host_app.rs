use super::*;

pub(crate) fn print_local_error(error: &Value, output: OutputMode, exit_code: i32) -> i32 {
    if let Some(h) = hooks() {
        return (h.print_local_error)(error, output, exit_code);
    }
    let _ = (error, output);
    exit_code
}

pub(crate) fn print_local_success(value: &Value, output: OutputMode) -> i32 {
    if let Some(h) = hooks() {
        return (h.print_local_success)(value, output);
    }
    let _ = (value, output);
    0
}

pub(crate) fn sanitize_remote_text(value: &str) -> String {
    if let Some(h) = hooks() {
        return (h.sanitize_remote_text)(value);
    }
    standalone_sanitize_text(value, false)
}

pub(crate) fn sanitize_remote_cell(value: &str) -> String {
    if let Some(h) = hooks() {
        return (h.sanitize_remote_cell)(value);
    }
    standalone_sanitize_text(value, true)
}

fn standalone_sanitize_text(value: &str, single_line: bool) -> String {
    let mut out = String::with_capacity(value.len());
    let mut chars = value.chars().peekable();
    while let Some(ch) = chars.next() {
        if ch == '\x1b' {
            match chars.peek().copied() {
                Some('[') => {
                    let _ = chars.next();
                    for c in chars.by_ref() {
                        if ('@'..='~').contains(&c) {
                            break;
                        }
                    }
                }
                Some(']') => {
                    let _ = chars.next();
                    while let Some(c) = chars.next() {
                        if c == '\x07' || (c == '\x1b' && chars.peek() == Some(&'\\')) {
                            if c == '\x1b' {
                                let _ = chars.next();
                            }
                            break;
                        }
                    }
                }
                _ => {}
            }
            continue;
        }
        if single_line && matches!(ch, '\n' | '\r') {
            out.push_str("\\n");
        } else if ch == '\n' || ch == '\t' || (!ch.is_control() && ch != '\u{007f}') {
            out.push(ch);
        }
    }
    out
}

pub(crate) fn app_failure(code: &str, message: &str, output: OutputMode, exit_code: i32) -> i32 {
    if let Some(h) = hooks() {
        return (h.app_failure)(code, message, output, exit_code);
    }
    let error = json!({ "code": code, "message": message, "details": {}, "retryable": false });
    print_local_error(&error, output, exit_code)
}

pub(crate) fn app_socket_path(global: &GlobalArgs) -> Result<PathBuf, String> {
    if let Some(h) = hooks() {
        return (h.app_socket_path)(global);
    }
    global.app_socket.clone().ok_or_else(|| "no app socket".to_owned())
}

pub(crate) fn app_caller_absolute(text: &str) -> Option<String> {
    if let Some(h) = hooks() {
        return (h.app_caller_absolute)(text);
    }
    let path = Path::new(text);
    if text == "-" || text.is_empty() || path.is_absolute() || text.starts_with('~') {
        return None;
    }
    let cwd = std::env::current_dir().ok()?;
    let joined: PathBuf = cwd
        .join(path)
        .components()
        .filter(|part| !matches!(part, std::path::Component::CurDir))
        .collect();
    Some(joined.to_string_lossy().into_owned())
}

pub(crate) fn app_connect_ok(global: &GlobalArgs) -> bool {
    hooks().is_some_and(|h| (h.app_connect_ok)(global))
}

pub(crate) fn app_action_help_append(scope: &str, usage: &str) -> Option<String> {
    hooks().and_then(|h| (h.app_action_help_append)(scope, usage))
}

pub(crate) fn wire_resolve_socket_with_origin(
    global: &GlobalArgs,
) -> Result<(PathBuf, bool), String> {
    if let Some(h) = hooks() {
        return (h.wire_resolve_socket_with_origin)(global);
    }
    if let Some(sock) = &global.socket {
        return Ok((sock.clone(), false));
    }
    let session = global.session.as_deref().unwrap_or("main");
    default_socket_path(session)
        .map(|p| (p, true))
        .ok_or_else(|| "cannot resolve default socket path".to_owned())
}

#[cfg(test)]
pub(crate) fn wire_resolve_socket_with_env(
    global: &GlobalArgs,
    env: impl Fn(&str) -> Option<String>,
) -> Result<(PathBuf, bool), String> {
    if let Some(h) = hooks() {
        return (h.wire_resolve_socket_with_env)(global, &env);
    }
    if let Some(sock) = &global.socket {
        return Ok((sock.clone(), false));
    }
    if let Some(session) = global.session.as_deref().filter(|s| !s.is_empty()) {
        return default_socket_path(session)
            .map(|p| (p, true))
            .ok_or_else(|| "cannot resolve default socket path".to_owned());
    }
    if let Some(sock) = env("CMUX_TUI_SOCKET").filter(|s| !s.is_empty()) {
        return Ok((PathBuf::from(sock), false));
    }
    let session =
        env("CMUX_TUI_SESSION").filter(|s| !s.is_empty()).unwrap_or_else(|| "main".to_owned());
    default_socket_path(&session)
        .map(|p| (p, true))
        .ok_or_else(|| "cannot resolve default socket path".to_owned())
}

pub(crate) fn default_socket_path(session: &str) -> Option<PathBuf> {
    if let Some(h) = hooks() {
        return (h.default_socket_path)(session);
    }
    let base = cmux_tui_platform::platform::workspace_state_dir()?;
    Some(base.join("sessions").join(format!("{session}.sock")))
}

pub(crate) fn restore_default_termination_signals() -> std::io::Result<()> {
    if let Some(h) = hooks() {
        return (h.restore_default_termination_signals)();
    }
    #[cfg(unix)]
    {
        // SAFETY: SIG_DFL is a valid signal disposition for SIGTERM and SIGINT.
        unsafe {
            libc::signal(libc::SIGTERM, libc::SIG_DFL);
            libc::signal(libc::SIGINT, libc::SIG_DFL);
        }
    }
    Ok(())
}

pub(crate) fn reap_own_children() {
    if let Some(h) = hooks() {
        (h.reap_own_children)();
        return;
    }
    #[cfg(unix)]
    {
        // SAFETY: SIG_DFL installs no handler code; it restores default child reaping.
        unsafe {
            libc::signal(libc::SIGCHLD, libc::SIG_DFL);
        }
    }
}

pub(crate) fn fault_drill_run_if_requested(global: &GlobalArgs, rest: &[String]) -> Option<i32> {
    hooks().and_then(|h| (h.fault_drill_run_if_requested)(global, rest))
}

pub(crate) fn state_push_wait(
    global: &GlobalArgs,
    id: &str,
    team: Option<&str>,
    max: Duration,
) -> Option<String> {
    hooks().and_then(|h| (h.state_push_wait)(global, id, team, max))
}

pub(crate) fn start_stages_print_table(wanted: bool, answer: &Value) {
    if let Some(h) = hooks() {
        (h.start_stages_print_table)(wanted, answer);
    }
}

pub(crate) fn start_stages_traced(
    mut outcome: crate::cloud_start_chat::Outcome,
) -> crate::cloud_start_chat::Outcome {
    if let Some(h) = hooks() {
        return (h.start_stages_traced)(outcome);
    }
    let valid_id = |id: &str| {
        id.len() == 32
            && id.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
            && id.bytes().any(|b| b != b'0')
    };
    let id = std::env::var("CMUX_TRACE_ID")
        .ok()
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| valid_id(s))
        .or_else(|| {
            std::env::var("TRACEPARENT")
                .ok()
                .and_then(|tp| tp.trim().split('-').nth(1).map(|s| s.to_ascii_lowercase()))
                .filter(|s| valid_id(s))
        })
        .unwrap_or_else(|| uuid::Uuid::new_v4().simple().to_string());
    const SPANS: &[(&str, &[&str])] = &[
        ("select", &[]),
        ("vm_running", &["running", "created"]),
        ("session_start", &["session_start"]),
        ("session_ready", &["session_ready"]),
        ("sent", &["sent"]),
        ("first_token", &["first_token"]),
        ("first_text", &["first_text"]),
    ];
    match &mut outcome {
        crate::cloud_start_chat::Outcome::Done(answer) => {
            let stages = answer.get("stages");
            let mut spans = Vec::new();
            let mut phases = Map::new();
            let mut before = 0u64;
            for (name, ends) in SPANS {
                let end = if ends.is_empty() {
                    Some(0)
                } else {
                    ends.iter()
                        .find_map(|mark| stages.and_then(|s| s.get(*mark)).and_then(Value::as_u64))
                };
                if let Some(end) = end {
                    let ms = end.saturating_sub(before);
                    spans.push(json!({"name": name, "start_ms": before, "end_ms": end, "ms": ms}));
                    phases.insert((*name).to_owned(), json!(ms));
                    before = before.max(end);
                }
            }
            let trace = json!({"trace_id": id, "spans": spans, "phases_ms": phases});
            if let Some(obj) = answer.as_object_mut() {
                obj.insert("trace_id".to_owned(), json!(id));
                obj.insert("trace".to_owned(), trace);
            }
        }
        crate::cloud_start_chat::Outcome::Failed { error, .. } => {
            if let Some(details) = error.get_mut("details").and_then(Value::as_object_mut) {
                details.entry("trace_id").or_insert_with(|| json!(id));
            }
        }
    }
    outcome
}

pub(crate) fn start_stages_claim_to_bound(answer: &Value) -> Option<Value> {
    if let Some(h) = hooks() {
        return (h.start_stages_claim_to_bound)(answer);
    }
    let stages =
        ["stages_ms", "claim_to_bound", "claimToBound"].iter().find_map(|key| answer.get(*key))?;
    let entries = stages.as_array().or_else(|| stages.get("steps").and_then(Value::as_array))?;
    let mut out = Map::new();
    let mut total = 0.0;
    for stage in entries {
        let Some(ms) = stage.get("ms").and_then(Value::as_f64) else { continue };
        total += ms;
        let name =
            stage.get("step").or_else(|| stage.get("name")).and_then(Value::as_str).unwrap_or("");
        let key = match name {
            "machine" | "claim" | "claim_answer" => "claim_answer_ms",
            "join" => "join_ms",
            "guest_bind" | "bind" => "guest_bind_ms",
            "connect_info" | "connect" => "connect_info_ms",
            "bound" => "bound_ms",
            _ => continue,
        };
        out.insert(key.to_owned(), json!(total.round() as u64));
    }
    (!out.is_empty()).then_some(Value::Object(out))
}

pub(crate) fn start_stages_chat(
    trace: &Value,
    taken: &StartMarks,
    answer: &Value,
    link_joined_ms: Option<u64>,
) -> StartMarks {
    if let Some(h) = hooks() {
        return (h.start_stages_chat)(trace, taken, answer, link_joined_ms);
    }
    let mut marks = taken.clone();
    let steps = trace.get("steps").and_then(Value::as_array).map_or(&[][..], Vec::as_slice);
    let start = steps.iter().rev().find(|step| {
        step.get("step").and_then(Value::as_str) == Some("cloud start-session")
            && step.get("code").and_then(Value::as_i64) == Some(0)
    });
    if let Some(start) = start {
        let mut at = start.get("at").and_then(Value::as_u64).unwrap_or(0);
        let parts = start.get("parts").and_then(Value::as_array).map_or(&[][..], Vec::as_slice);
        for part in parts {
            let name = part.get("step").and_then(Value::as_str).unwrap_or_default();
            if name.contains('.') {
                continue;
            }
            at = at.saturating_add(part.get("ms").and_then(Value::as_u64).unwrap_or(0));
            let mark = match name {
                "machine" => "created",
                "connect" => "connect",
                "tab" => "session_start",
                "start" => "session_ready",
                _ => continue,
            };
            if mark == "connect"
                && let Some(joined) = link_joined_ms
            {
                let began = at.saturating_sub(part.get("ms").and_then(Value::as_u64).unwrap_or(0));
                marks.set("daemon_up", Duration::from_millis(at.saturating_sub(joined).max(began)));
            }
            marks.set(mark, Duration::from_millis(at));
        }
        if parts.is_empty()
            && let Some(ms) = start.get("ms").and_then(Value::as_u64)
        {
            marks.set("session_ready", Duration::from_millis(at.saturating_add(ms)));
        }
    }
    if let Some(send) = marks.get("send")
        && let Some(first) = answer.pointer("/turn_ms/first_output").and_then(Value::as_u64)
    {
        marks.set("first_text", Duration::from_millis(send.saturating_add(first)));
    }
    marks
}

pub(crate) fn start_stages_running_at(running_since_ms: u64, began_wall_ms: u64) -> Duration {
    Duration::from_millis(running_since_ms.saturating_sub(began_wall_ms))
}

pub(crate) fn link_split_mark() -> Option<u64> {
    hooks().and_then(|h| (h.link_split_mark)())
}

pub(crate) fn link_split_since(
    mark: Option<u64>,
    machine_id: &str,
) -> Option<(Option<u64>, Value)> {
    hooks().and_then(|h| (h.link_split_since)(mark, machine_id))
}

pub(crate) fn account_limit_explain(error: &mut Value, said: &str, harness: &str) {
    if let Some(h) = hooks() {
        (h.account_limit_explain)(error, said, harness);
        return;
    }
    standalone_account_limit_explain(error, said, harness);
}

pub(crate) fn account_limit_explain_outcome(
    outcome: crate::cloud_start_chat::Outcome,
    agent: &str,
) -> crate::cloud_start_chat::Outcome {
    if let Some(h) = hooks() {
        return (h.account_limit_explain_outcome)(outcome, agent);
    }
    match outcome {
        crate::cloud_start_chat::Outcome::Failed { mut error, exit }
            if error.get("code").and_then(Value::as_str) == Some("chat.turn_failed") =>
        {
            let said = error.get("message").and_then(Value::as_str).unwrap_or_default().to_owned();
            standalone_account_limit_explain(&mut error, &said, agent);
            crate::cloud_start_chat::Outcome::Failed { error, exit }
        }
        other => other,
    }
}

fn standalone_account_limit_explain(error: &mut Value, said: &str, harness: &str) {
    let lower = said.to_ascii_lowercase();
    let (kind, window, resets) = if lower.contains("organization has been disabled")
        || lower.contains("account has been disabled")
    {
        ("account.disabled", None, None)
    } else if lower.contains("weekly limit") {
        let r = said
            .split_once("resets ")
            .map(|(_, rest)| rest.trim().trim_end_matches('.').to_owned());
        ("usage.limit", Some("weekly"), r)
    } else if lower.contains("usage limit") {
        let r = said
            // retry-prompt-ok: parses upstream usage-limit message, not a user prompt
            .split_once("try again at ")
            .or_else(|| said.split_once("resets "))
            .map(|(_, rest)| rest.trim().trim_end_matches('.').to_owned());
        ("usage.limit", None, r)
    } else {
        return;
    };
    let harness = if harness.is_empty() { "claude" } else { harness };
    let base = harness.split(['/', '@']).next().unwrap_or(harness);
    let (name, other, other_name) = match base {
        "codex" => ("Codex", "claude", "Claude"),
        _ => ("Claude", "codex", "Codex"),
    };
    let sign_in = format!("cmux harness login {base}");
    let what = if kind == "account.disabled" {
        format!("{name}'s account was turned off by its provider.")
    } else {
        let w = window.map_or(String::new(), |w| format!("{w} "));
        match &resets {
            Some(r) => format!("{name}'s account hit its {w}usage limit; it resets {r}."),
            None => format!("{name}'s account hit its {w}usage limit."),
        }
    };
    let until = if kind == "usage.limit" { " until it resets" } else { "" };
    let msg = format!(
        "{what} Sending again fails the same way{until}. To go on now, ask {other_name} instead \
         (--agent {other}), or sign {name} in with another account (`{sign_in}`) and ask again."
    );
    if let Some(obj) = error.as_object_mut() {
        obj.insert("message".into(), json!(msg));
        let details = obj.entry("details").or_insert_with(|| json!({}));
        if !details.is_object() {
            *details = json!({});
        }
        if let Some(d) = details.as_object_mut() {
            d.insert("errorKind".into(), json!(kind));
            d.insert("agent_error".into(), json!(said));
            d.insert("harness".into(), json!(harness));
            d.insert("switch_agent".into(), json!(other));
            d.insert("sign_in".into(), json!(sign_in));
            if let Some(r) = resets {
                d.insert("resets".into(), json!(r));
            }
            if let Some(w) = window {
                d.insert("limitWindow".into(), json!(w));
            }
        }
    }
}
