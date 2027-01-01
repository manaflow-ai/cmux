use super::*;

pub(crate) fn feature_hybrid_attach_enabled(env: &dyn Fn(&str) -> Option<String>) -> bool {
    if let Some(h) = hooks() {
        return (h.feature_hybrid_attach_enabled)(env);
    }
    match env("CMUX_HYBRID_ATTACH").as_deref().map(str::trim) {
        Some("1" | "true" | "yes" | "on") => true,
        Some("0" | "false" | "no" | "off") => false,
        _ => false,
    }
}

pub(crate) fn feature_hybrid_chat_start_flag(env: &dyn Fn(&str) -> Option<String>) -> Option<bool> {
    if let Some(h) = hooks() {
        return (h.feature_hybrid_chat_start_flag)(env);
    }
    match env("CMUX_HYBRID_CHAT_START").as_deref().map(str::trim) {
        Some("1" | "true" | "yes" | "on") => Some(true),
        Some("0" | "false" | "no" | "off") => Some(false),
        _ => None,
    }
}

pub(crate) fn env_credential(env: &dyn Fn(&str) -> Option<String>) -> Option<String> {
    [ACCESS_TOKEN_ENV, API_TOKEN_ENV].iter().find_map(|name| {
        env(name).map(|value| value.trim().to_owned()).filter(|value| !value.is_empty())
    })
}

pub(crate) fn cloud_machine_auth_choose(
    global: &GlobalArgs,
    env: impl Fn(&str) -> Option<String>,
) -> AuthRoute {
    let set = |key: &str| env(key).map(|v| v.trim().to_owned()).filter(|v| !v.is_empty());
    if global.app_socket.is_some() || env_credential(&env).is_none() {
        return AuthRoute::App;
    }
    AuthRoute::Direct { team: set("CMUX_CLOUD_TEAM") }
}

pub(crate) fn cloud_journey_launch_credential_program(
    session: &str,
    harness: &str,
    name: &str,
    value: &str,
    cwd: Option<&str>,
) -> String {
    if let Some(h) = hooks() {
        return (h.cloud_journey_launch_credential_program)(session, harness, name, value, cwd);
    }
    let cwd = serde_json::to_string(cwd.unwrap_or("")).unwrap_or_else(|_| "\"\"".to_owned());
    let params = json!({
        "mcpServers": [],
        "_meta": { "acpmux": { "name": session, "harness": harness, "credentials": { "env": { name: value } } } },
    });
    let params = serde_json::to_string(&params.to_string()).unwrap_or_default();
    format!(
        "python3 -I - <<'CMUX_JOURNEY_START'\n# session/new cwd={cwd} params={params}\nCMUX_JOURNEY_START"
    )
}

pub(crate) fn cloud_journey_start_size_from_env() -> (i64, i64, i64) {
    if let Some(h) = hooks() {
        return (h.cloud_journey_start_size_from_env)();
    }
    (4, 8192, 40_960)
}

pub(crate) fn cloud_machines_unread_why(listed: &Value) -> Option<String> {
    if let Some(h) = hooks() {
        return (h.cloud_machines_unread_why)(listed);
    }
    if listed.get("loaded") == Some(&Value::Bool(false)) {
        return Some(
            listed
                .get("last_error")
                .and_then(Value::as_str)
                .map(str::to_owned)
                .unwrap_or_else(|| "the cmux app has not loaded Cloud machines yet".to_owned()),
        );
    }
    if let Some(err) = listed.get("last_error").and_then(Value::as_str).filter(|s| !s.is_empty()) {
        return Some(err.to_owned());
    }
    None
}

pub(crate) fn cloud_machines_app_found() -> bool {
    hooks().is_some_and(|h| (h.cloud_machines_app_found)())
}

pub(crate) fn cloud_client_session_exec(
    runtime: &tokio::runtime::Runtime,
    client: &reqwest::Client,
    session: &cmux_cloud_api::session::Session,
    command: &str,
    timeout_ms: u64,
) -> Result<ExecAnswer, String> {
    if let Some(h) = hooks() {
        return (h.cloud_client_session_exec)(runtime, client, session, command, timeout_ms);
    }
    let _ = (runtime, client, session, command, timeout_ms);
    Err("cloud_client_session::exec host not installed".to_owned())
}

pub(crate) fn cloud_client_session_exec_route(
    runtime: &tokio::runtime::Runtime,
    client: &reqwest::Client,
    scope: &cmux_cloud_client::machine::Scope,
    credential: &str,
    machine: &cmux_cloud_client::machine::Machine,
    command: &str,
    timeout_ms: u64,
) -> Result<ExecAnswer, String> {
    if let Some(h) = hooks() {
        return (h.cloud_client_session_exec_route)(
            runtime, client, scope, credential, machine, command, timeout_ms,
        );
    }
    let _ = (runtime, client, scope, credential, machine, command, timeout_ms);
    Err("cloud_client_session::exec_route host not installed".to_owned())
}

pub(crate) fn status_duration(text: &str) -> Result<Duration, UsageError> {
    let invalid = || {
        UsageError::new(format!(
            "--timeout takes a duration such as 500ms, 30s, 5m or 1h, not {text:?}"
        ))
    };
    let digits = text.find(|character: char| !character.is_ascii_digit()).unwrap_or(text.len());
    let (number, unit) = text.split_at(digits);
    let number = number.parse::<u64>().map_err(|_| invalid())?;
    let millis = match unit {
        "ms" => Some(number),
        "" | "s" => number.checked_mul(1_000),
        "m" => number.checked_mul(60_000),
        "h" => number.checked_mul(3_600_000),
        _ => None,
    };
    millis.map(Duration::from_millis).ok_or_else(invalid)
}

#[cfg(test)]
pub(crate) fn command_resolve_alias(name: &str) -> &str {
    if let Some(h) = hooks() {
        return (h.command_resolve_alias)(name);
    }
    match name {
        "on" => "chat.on",
        other => other,
    }
}

pub(crate) fn vm_machine_verbs_contains(verb: &str) -> bool {
    if let Some(h) = hooks() {
        return (h.vm_machine_verbs_contains)(verb);
    }
    matches!(
        verb,
        "run"
            | "new"
            | "create"
            | "show"
            | "get"
            | "pause"
            | "resume"
            | "start"
            | "stop"
            | "rm"
            | "delete"
            | "exec"
            | "fork"
            | "snapshot"
            | "creation"
            | "access"
            | "client-session"
            | "key"
            | "token"
    )
}

pub(crate) fn vm_runs_cloud_verb(verb: &str) -> bool {
    if let Some(h) = hooks() {
        return (h.vm_runs_cloud_verb)(verb);
    }
    matches!(
        verb,
        "ls" | "list"
            | "list-machines"
            | "new"
            | "create"
            | "new-machine"
            | "rm"
            | "delete"
            | "kill-machine"
            | "pause"
            | "pause-machine"
            | "resume"
            | "resume-machine"
            | "exec"
            | "show"
            | "get"
            | "fork"
            | "snapshot"
            | "snapshots"
            | "file-read"
            | "deliver-secrets"
            | "start-session"
    )
}

pub(crate) fn vm_app_present(
    has_app_socket: bool,
    has_socket: bool,
    connect: &dyn Fn() -> bool,
    found: fn() -> bool,
) -> bool {
    if let Some(h) = hooks() {
        return (h.vm_app_present)(has_app_socket, has_socket, connect, found);
    }
    has_app_socket || (!has_socket && (connect() || found()))
}

pub(crate) fn vm_split_raw(args: &[String]) -> Option<(GlobalArgs, bool, Vec<String>)> {
    hooks().and_then(|h| (h.vm_split_raw)(args))
}

pub(crate) fn vm_without_json(raw: Vec<String>) -> (Vec<String>, bool) {
    if let Some(h) = hooks() {
        return (h.vm_without_json)(raw);
    }
    let mut json = false;
    let rest = raw
        .into_iter()
        .filter(|w| {
            if w == "--json" {
                json = true;
                false
            } else {
                true
            }
        })
        .collect();
    (rest, json)
}

pub(crate) fn vm_has_own_credential(env: &dyn Fn(&str) -> Option<String>) -> bool {
    if let Some(h) = hooks() {
        return (h.vm_has_own_credential)(env);
    }
    env("CMUX_VM_API_KEY").is_some_and(|v| !v.trim().is_empty())
}

pub(crate) fn vm_pin_cleanup(global: &mut GlobalArgs) -> Result<bool, i32> {
    if let Some(h) = hooks() {
        return (h.vm_pin_cleanup)(global);
    }
    let _ = global;
    Ok(false)
}

/// Create one client per cleanup command, shared by every list and delete operation.
pub(crate) fn vm_api_client()
-> std::io::Result<impl FnMut(&[String]) -> crate::cloud_start_chat::Ran> {
    let host = hooks().ok_or_else(|| std::io::Error::other("VM client host not installed"))?;
    let runtime = (host.vm_client_runtime)()?;
    Ok(move |args: &[String]| (host.vm_api_call)(&runtime, args))
}

pub(crate) fn vm_api_not_found_exit() -> i32 {
    hooks().map_or(14, |h| h.vm_api_not_found_exit)
}

#[cfg(unix)]
pub(crate) fn app_connect_command(
    global: &GlobalArgs,
) -> Result<std::os::unix::net::UnixStream, Value> {
    if let Some(h) = hooks() {
        return (h.app_connect_command)(global);
    }
    if let Some(path) = &global.app_socket {
        return std::os::unix::net::UnixStream::connect(path).map_err(
            |e| json!({"code": "app.not_connected", "message": e.to_string(), "retryable": false}),
        );
    }
    Err(
        json!({"code": "app.not_connected", "message": "cmux app host not installed", "retryable": false}),
    )
}

#[cfg(unix)]
pub(crate) fn app_connect_path(path: &Path) -> Result<std::os::unix::net::UnixStream, String> {
    if let Some(h) = hooks() {
        return (h.app_connect_path)(path);
    }
    std::os::unix::net::UnixStream::connect(path).map_err(|e| e.to_string())
}

#[cfg(unix)]
pub(crate) fn app_request_stream(
    stream: &mut std::os::unix::net::UnixStream,
    method: &str,
    params: Value,
    timeout: impl Into<Option<Duration>>,
) -> Result<Result<Value, Value>, String> {
    app_request_stream_by(stream, method, params, timeout, None)
}

#[cfg(unix)]
pub(crate) fn app_request_stream_by(
    stream: &mut std::os::unix::net::UnixStream,
    method: &str,
    mut params: Value,
    timeout: impl Into<Option<Duration>>,
    deadline: Option<Instant>,
) -> Result<Result<Value, Value>, String> {
    let timeout = timeout.into();
    if let Some(h) = hooks() {
        return (h.app_request_stream_by)(stream, method, params, timeout, deadline);
    }
    use std::io::{BufRead as _, BufReader, Read as _, Write as _};
    if let Some(obj) = params.as_object_mut() {
        obj.entry("after").or_insert_with(|| json!("sync"));
    }
    let line = json!({ "id": 1, "method": method, "params": params });
    let mut payload = line.to_string();
    payload.push('\n');
    stream.write_all(payload.as_bytes()).map_err(|e| e.to_string())?;
    let mut reader = BufReader::new(stream.try_clone().map_err(|e| e.to_string())?.take(16 << 20));
    let mut response = Vec::new();
    let deadline_err = || {
        json!({
            "code": "timeout",
            "message": format!("timed out waiting for {method}"),
            "retryable": true,
        })
    };
    let window_before = |t: Option<Duration>, d: Option<Instant>| -> Option<Option<Duration>> {
        match (t, d) {
            (_, Some(dl)) => {
                let left = dl.checked_duration_since(Instant::now())?;
                if left.is_zero() {
                    return None;
                }
                Some(Some(t.map_or(left, |w| w.min(left))))
            }
            (t, None) => Some(t),
        }
    };
    let ping_alive = |s: &std::os::unix::net::UnixStream, probe: Duration| -> bool {
        let Ok(peer) = s.peer_addr() else { return false };
        let Some(path) = peer.as_pathname() else { return false };
        let Ok(mut p) = std::os::unix::net::UnixStream::connect(path) else { return false };
        let _ = p.set_read_timeout(Some(probe));
        let _ = p.set_write_timeout(Some(probe));
        if p.write_all(b"ping\n").is_err() {
            return false;
        }
        let mut r = BufReader::new(p);
        let mut line = String::new();
        r.read_line(&mut line).is_ok_and(|n| n > 0 && line.trim() == "PONG")
    };
    loop {
        let Some(window) = window_before(timeout, deadline) else {
            return Ok(Err(deadline_err()));
        };
        stream.set_read_timeout(window).map_err(|e| e.to_string())?;
        let read = match reader.fill_buf() {
            Ok(avail) => {
                let nl = avail.iter().position(|b| *b == b'\n');
                let taken = nl.map_or(avail.len(), |i| i.saturating_add(1));
                response.extend(avail.iter().take(taken));
                Ok((taken, nl.is_some() || avail.is_empty()))
            }
            Err(e) => Err(e),
        };
        match read {
            Ok((taken, done)) => {
                reader.consume(taken);
                if done {
                    break;
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {}
            Err(e)
                if matches!(
                    e.kind(),
                    std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                ) =>
            {
                if deadline.is_some_and(|dl| Instant::now() >= dl) {
                    return Ok(Err(deadline_err()));
                }
                let Some(Some(probe)) = window_before(timeout, deadline) else {
                    return Ok(Err(deadline_err()));
                };
                if !ping_alive(stream, probe) {
                    return Err(e.to_string());
                }
            }
            Err(e) => return Err(e.to_string()),
        }
    }
    if response.is_empty() {
        return Err("connection closed".to_owned());
    }
    let parsed: Value = serde_json::from_slice(&response).map_err(|e| e.to_string())?;
    if parsed.get("ok") == Some(&Value::Bool(true)) {
        Ok(Ok(parsed.get("result").cloned().unwrap_or(Value::Null)))
    } else {
        Ok(Err(parsed.get("error").cloned().unwrap_or(parsed)))
    }
}

pub(crate) fn agents_chat_app_acpmux(global: &GlobalArgs) -> Option<PathBuf> {
    hooks().and_then(|h| (h.agents_chat_app_acpmux)(global))
}

pub(crate) fn agents_chat_last_started() -> Option<StartedChat> {
    hooks().and_then(|h| (h.agents_chat_last_started)())
}

pub(crate) fn agents_chat_acp_harnesses(
    socket: Option<&Path>,
    timeout: Duration,
) -> Result<Value, String> {
    if let Some(h) = hooks() {
        return (h.agents_chat_acp_harnesses)(socket, timeout);
    }
    let _ = (socket, timeout);
    Err("acpmux harnesses host not installed".to_owned())
}

pub(crate) fn agents_chat_acp_wait_until(
    session: &str,
    until: &[&str],
    timeout: Duration,
    socket: Option<&Path>,
) -> Result<Value, String> {
    if let Some(h) = hooks() {
        return (h.agents_chat_acp_wait_until)(session, until, timeout, socket);
    }
    let _ = (session, until, timeout, socket);
    Err("acpmux wait_until host not installed".to_owned())
}

pub(crate) fn agents_chat_acp_follow_updates(
    session: &str,
    socket: Option<&Path>,
    until: Instant,
    on_update: &mut dyn FnMut(&Value) -> bool,
) -> Result<(), String> {
    if let Some(h) = hooks() {
        return (h.agents_chat_acp_follow_updates)(session, socket, until, on_update);
    }
    let _ = (session, socket, until, on_update);
    Err("acpmux follow_updates host not installed".to_owned())
}

pub(crate) fn agents_chat_acp_set_tags(
    session: &str,
    tags: &Value,
    timeout_secs: u64,
    socket: Option<&Path>,
) -> Result<Value, String> {
    if let Some(h) = hooks() {
        return (h.agents_chat_acp_set_tags)(session, tags, timeout_secs, socket);
    }
    let _ = (session, tags, timeout_secs, socket);
    Ok(Value::Null)
}

#[cfg(test)]
mod host_cloud_tests {
    use super::*;

    #[test]
    fn blank_access_token_falls_back_to_api_token() {
        let env = |name: &str| match name {
            ACCESS_TOKEN_ENV => Some("   \t\n ".to_owned()),
            API_TOKEN_ENV => Some("  cmx_api_token  ".to_owned()),
            _ => None,
        };
        assert_eq!(env_credential(&env).as_deref(), Some("cmx_api_token"));
        assert_eq!(
            cloud_machine_auth_choose(&GlobalArgs::default(), env),
            AuthRoute::Direct { team: None }
        );

        let empty_first = |name: &str| match name {
            ACCESS_TOKEN_ENV => Some(String::new()),
            API_TOKEN_ENV => Some("cmx_api_token".to_owned()),
            _ => None,
        };
        assert_eq!(env_credential(&empty_first).as_deref(), Some("cmx_api_token"));

        let both_blank = |name: &str| match name {
            ACCESS_TOKEN_ENV => Some("  ".to_owned()),
            API_TOKEN_ENV => Some("\n".to_owned()),
            _ => None,
        };
        assert_eq!(env_credential(&both_blank), None);
        assert_eq!(cloud_machine_auth_choose(&GlobalArgs::default(), both_blank), AuthRoute::App);
    }
}
