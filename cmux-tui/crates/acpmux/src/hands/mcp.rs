//! `cmux-hands`: a chat's file and shell tools, run on another of the person's machines (Leo,
//! 2026-12-06: "you can just start from one machine and then just work on the other ones and have
//! that heavier load go elsewhere. All those tool calls and those outputs and that I/O").
//!
//! A chat started with a hands machine ([`HANDS_ENV`], `acpmux new --hands MACHINE`) keeps its
//! model loop here and gets this server in place of its harness's own Bash, Read, Write, Edit,
//! Glob and Grep ([`DISALLOWED`]): each call goes over the machine link to MACHINE's daemon
//! ([`super::link::call`]), which runs it in the chat's folder there under MACHINE's own policy.
//! The server is one of acpmux's own ([`crate::tools_mcp::SERVERS`]), answered in the daemon's
//! gateway, so a call costs this machine a request, never a process.
//!
//! A call whose machine cannot be reached fails with the reason after its bound; it never runs
//! here instead. A command's output past the target's cap stays on MACHINE in a file
//! ([`super::target::spill_dir`]), and the chat gets its head, tail and path.

use serde_json::{Value, json};
use std::time::Duration;

pub const SERVER_NAME: &str = "cmux-hands";
/// Its acpmux command word: its own stdio process, where the daemon's gateway does not serve it.
pub const COMMAND: &str = "hands-mcp";
/// The chat's session id, as the gateway gives each of acpmux's own servers.
pub const SESSION_ENV: &str = "ACPMUX_HANDS_SESSION";
/// The machine a chat's tool calls run on (an `acpmux machine` name). Unset: the chat's tools run
/// where it runs, as before.
pub const HANDS_ENV: &str = "ACPMUX_HANDS";
/// The chat's folder on the hands machine; unset: the same path as here.
pub const HANDS_DIR_ENV: &str = "ACPMUX_HANDS_DIR";

/// Claude Code's own tools that act on this machine's files or run its programs: off for a chat
/// with hands, which reaches them through this server.
pub const DISALLOWED: &[&str] = &[
    "Bash",
    "BashOutput",
    "KillShell",
    "Read",
    "Write",
    "Edit",
    "MultiEdit",
    "Glob",
    "Grep",
    "NotebookEdit",
];

/// The longest a tool call may take when it names no timeout, and the most it may ask for.
pub(crate) const DEFAULT_BOUND: Duration = Duration::from_secs(120);
pub(crate) const MAX_BOUND: Duration = Duration::from_secs(600);

/// The hands machine of a chat whose env is `env`, if it has one.
pub fn machine(env: &std::collections::BTreeMap<String, String>) -> Option<&str> {
    env.get(HANDS_ENV).map(String::as_str).map(str::trim).filter(|m| !m.is_empty())
}

/// A machine name a chat's env may carry: 1 to 128 of `[A-Za-z0-9._-]`.
pub fn is_machine_name(value: &str) -> bool {
    (1..=128).contains(&value.len())
        && value.bytes().all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
}

/// The line the chat's system prompt gets, so the model knows where its tools act.
pub fn prompt_line(machine: &str, dir: &str) -> String {
    format!(
        "Your file and shell tools (the {SERVER_NAME} server: bash, read, write, edit, glob, grep) \
         run on the machine \"{machine}\", in {dir}, not on the machine this chat runs on. Paths \
         and commands are that machine's. Output too large to return stays there in a file whose \
         path the result names."
    )
}

pub(crate) fn tools() -> Value {
    let path = json!({"type": "string", "description": "A path on the hands machine; relative paths are from the chat's folder there."});
    json!([
        {
            "name": "bash",
            "description": "Run a shell command on the hands machine, in the chat's folder there. Returns stdout, stderr and the exit code; output too large to return is kept in a file there and named.",
            "inputSchema": {"type": "object", "properties": {
                "command": {"type": "string"},
                "timeout_ms": {"type": "integer", "description": "Up to 600000; default 120000."}
            }, "required": ["command"]}
        },
        {
            "name": "read",
            "description": "Read a text file on the hands machine. Large files: pass offset (first line, from 1) and limit (lines).",
            "inputSchema": {"type": "object", "properties": {
                "path": path, "offset": {"type": "integer"}, "limit": {"type": "integer"}
            }, "required": ["path"]}
        },
        {
            "name": "write",
            "description": "Write a whole file on the hands machine (atomic; folders made as needed).",
            "inputSchema": {"type": "object", "properties": {"path": path, "content": {"type": "string"}}, "required": ["path", "content"]}
        },
        {
            "name": "edit",
            "description": "Replace exact text in a file on the hands machine. old_string must occur once unless replace_all.",
            "inputSchema": {"type": "object", "properties": {
                "path": path, "old_string": {"type": "string"}, "new_string": {"type": "string"}, "replace_all": {"type": "boolean"}
            }, "required": ["path", "old_string", "new_string"]}
        },
        {
            "name": "glob",
            "description": "Paths on the hands machine matching a glob pattern, under path (default: the chat's folder there).",
            "inputSchema": {"type": "object", "properties": {"pattern": {"type": "string"}, "path": path}, "required": ["pattern"]}
        },
        {
            "name": "grep",
            "description": "Search file contents on the hands machine with a regular expression (ripgrep syntax).",
            "inputSchema": {"type": "object", "properties": {
                "pattern": {"type": "string", "description": "A Rust regex."}, "path": path, "glob": {"type": "string", "description": "Only files whose path matches this glob."},
                "ignore_case": {"type": "boolean"}, "files_only": {"type": "boolean"}, "max_results": {"type": "integer"}
            }, "required": ["pattern"]}
        }
    ])
}

/// The hands action a tool runs, and how long the call may take.
pub(crate) fn action(tool: &str, args: &Value) -> Option<(&'static str, Duration)> {
    let action = match tool {
        "bash" => "hands.bash",
        "read" => "hands.read",
        "write" => "hands.write",
        "edit" => "hands.edit",
        "glob" => "hands.glob",
        "grep" => "hands.grep",
        _ => return None,
    };
    let asked = args.get("timeout_ms").and_then(Value::as_u64).map(Duration::from_millis);
    let bound = match (tool, asked) {
        ("bash", Some(asked)) => asked.min(MAX_BOUND),
        _ => DEFAULT_BOUND,
    };
    // The link's own bound covers the trip as well as the run.
    Some((action, bound + Duration::from_secs(5)))
}

/// An MCP text result.
fn text(text: String, is_error: bool) -> Value {
    json!({"content": [{"type": "text", "text": text}], "isError": is_error})
}

/// The target's error answer (`{"error": {"code", "message"}}` or a string) as text, if it is one.
fn error_of(value: &Value) -> Option<String> {
    let e = value.get("error").filter(|e| !e.is_null())?;
    Some(match (e.get("code").and_then(Value::as_str), e.get("message").and_then(Value::as_str)) {
        (Some(code), Some(message)) => format!("{code}: {message}"),
        (_, Some(message)) => message.to_owned(),
        _ => e.as_str().map(str::to_owned).unwrap_or_else(|| e.to_string()),
    })
}

/// `hands.bash`'s answer as the text a shell tool gives: stdout, stderr, how it ended, and where
/// the whole of a cut stream is kept on the target.
pub(crate) fn bash_text(v: &Value) -> (String, bool) {
    let mut out = String::new();
    let stdout = v.get("stdout").and_then(Value::as_str).unwrap_or("");
    let stderr = v.get("stderr").and_then(Value::as_str).unwrap_or("");
    out.push_str(stdout);
    if !stderr.is_empty() {
        if !out.is_empty() && !out.ends_with('\n') {
            out.push('\n');
        }
        out.push_str(stderr);
    }
    let timed_out = v.get("timed_out").and_then(Value::as_bool) == Some(true);
    let exit = v.get("exit").and_then(Value::as_i64);
    if v.get("truncated").and_then(Value::as_bool) == Some(true) {
        for (stream, bytes, path) in
            [("stdout", "stdout_bytes", "stdout_path"), ("stderr", "stderr_bytes", "stderr_path")]
        {
            if let Some(path) = v.get(path).and_then(Value::as_str) {
                let n = v.get(bytes).and_then(Value::as_u64).unwrap_or(0);
                out.push_str(&format!("\n[{stream}: {n} bytes, cut in the middle; the whole of it is {path} on the hands machine]"));
            }
        }
    }
    if timed_out {
        out.push_str("\n[stopped: it ran past its timeout]");
    } else if let Some(code) = exit.filter(|c| *c != 0) {
        out.push_str(&format!("\n[exit code {code}]"));
    }
    (out, timed_out || exit.is_some_and(|c| c != 0))
}

/// One `tools/call` of the chat whose env [`crate::tool_env`] holds.
pub(crate) async fn call(params: &Value) -> Value {
    let tool = params.get("name").and_then(Value::as_str).unwrap_or("");
    let args = params.get("arguments").cloned().unwrap_or_else(|| json!({}));
    let Some(machine) = crate::tool_env::var(HANDS_ENV).filter(|m| !m.trim().is_empty()) else {
        return text(format!("this chat has no hands machine ({HANDS_ENV} is not set)"), true);
    };
    let Some((action, bound)) = action(tool, &args) else {
        return text(format!("{SERVER_NAME} has no tool {tool:?}"), true);
    };
    let dir = crate::tool_env::var(HANDS_DIR_ENV)
        .or_else(|| crate::tool_env::caller_cwd().map(|p| p.to_string_lossy().into_owned()))
        .unwrap_or_else(|| ".".to_owned());
    match act(&machine, tool, action, &args, &dir, bound).await {
        Ok(result) => result,
        Err(why) => {
            text(format!("hands machine {machine}: {why} (nothing ran on this machine)"), true)
        }
    }
}

/// A path the model gave, from the chat's folder on the target when it is relative.
fn at(dir: &str, path: Option<&str>) -> String {
    match path.filter(|p| !p.is_empty()) {
        Some(p) if p.starts_with('/') => p.to_owned(),
        Some(p) => format!("{}/{p}", dir.trim_end_matches('/')),
        None => dir.to_owned(),
    }
}

async fn ask(machine: &str, action: &str, params: Value, bound: Duration) -> Result<Value, String> {
    let v =
        super::link::call(machine, action, params, bound).await.map_err(|e| format!("{e:#}"))?;
    match error_of(&v) {
        Some(e) => Err(e),
        None => Ok(v),
    }
}

/// The tool's run on the target: its params in the target's `fs.*` and `hands.bash` shapes, and
/// its answer as the tool's text.
async fn act(
    machine: &str,
    tool: &str,
    action: &str,
    args: &Value,
    dir: &str,
    bound: Duration,
) -> Result<Value, String> {
    let s = |k: &str| args.get(k).and_then(Value::as_str);
    let path = at(dir, s("path"));
    Ok(match tool {
        "bash" => {
            let mut p = json!({"command": s("command").unwrap_or(""), "cwd": dir});
            if let Some(ms) = args.get("timeout_ms").and_then(Value::as_u64) {
                p["timeout_ms"] = json!(ms.min(MAX_BOUND.as_millis() as u64));
            }
            let v = ask(machine, action, p, bound).await?;
            let (out, failed) = bash_text(&v);
            text(out, failed)
        }
        "read" => {
            let mut p = json!({"path": path});
            if let Some(start) = args.get("offset").and_then(Value::as_u64) {
                p["start_line"] = json!(start.max(1));
            }
            if let Some(n) = args.get("limit").and_then(Value::as_u64) {
                let start = args.get("offset").and_then(Value::as_u64).unwrap_or(1).max(1);
                p["end_line"] = json!(start + n.saturating_sub(1));
            }
            let v = ask(machine, action, p, bound).await?;
            text(v.get("text").and_then(Value::as_str).unwrap_or("").to_owned(), false)
        }
        "write" => {
            let v = ask(
                machine,
                action,
                json!({"path": path, "text": s("content").unwrap_or("")}),
                bound,
            )
            .await?;
            let bytes = v.get("bytes").and_then(Value::as_u64).unwrap_or(0);
            text(format!("wrote {path} ({bytes} bytes) on {machine}"), false)
        }
        "edit" => {
            // The target's edit needs the file's hash and exactly one match; replace_all needs
            // any number. So: read, replace here, write back under the hash it had.
            let old = s("old_string").unwrap_or("");
            let new = s("new_string").unwrap_or("");
            if old.is_empty() {
                return Ok(text("old_string is empty".into(), true));
            }
            let read = ask(machine, "hands.read", json!({"path": path}), bound).await?;
            let current = read.get("text").and_then(Value::as_str).unwrap_or("");
            let sha = read.get("sha256").and_then(Value::as_str).unwrap_or("");
            let n = current.matches(old).count();
            let all = args.get("replace_all").and_then(Value::as_bool) == Some(true);
            if n == 0 || (n > 1 && !all) {
                return Ok(text(
                    format!(
                        "old_string found {n} times in {path} (needs exactly 1, or replace_all)"
                    ),
                    true,
                ));
            }
            let edited =
                if all { current.replace(old, new) } else { current.replacen(old, new, 1) };
            ask(
                machine,
                "hands.write",
                json!({"path": path, "text": edited, "expect_sha256": sha}),
                bound,
            )
            .await?;
            text(
                format!("edited {path} on {machine} ({} replaced)", if all { n } else { 1 }),
                false,
            )
        }
        "glob" => {
            let mut p = json!({"root": path, "pattern": s("pattern").unwrap_or("*")});
            p["limit"] = json!(500);
            let v = ask(machine, action, p, bound).await?;
            let paths: Vec<&str> = v
                .get("paths")
                .and_then(Value::as_array)
                .map(|a| a.iter().filter_map(Value::as_str).collect())
                .unwrap_or_default();
            let mut out = paths.join("\n");
            if v.get("truncated").and_then(Value::as_bool) == Some(true) {
                out.push_str("\n[more paths match: narrow the pattern]");
            }
            text(out, false)
        }
        "grep" => {
            let mut pattern = s("pattern").unwrap_or("").to_owned();
            if args.get("ignore_case").and_then(Value::as_bool) == Some(true) {
                pattern = format!("(?i){pattern}");
            }
            let mut p = json!({"root": path, "pattern": pattern});
            if let Some(g) = s("glob") {
                p["glob"] = json!(g);
            }
            if let Some(n) = args.get("max_results").and_then(Value::as_u64) {
                p["limit"] = json!(n);
            }
            let v = ask(machine, action, p, bound).await?;
            let hits = v.get("matches").and_then(Value::as_array).cloned().unwrap_or_default();
            let files_only = args.get("files_only").and_then(Value::as_bool) == Some(true);
            let mut seen = std::collections::BTreeSet::new();
            let mut lines = Vec::new();
            for h in &hits {
                let file = h.get("path").and_then(Value::as_str).unwrap_or("");
                if files_only {
                    if seen.insert(file.to_owned()) {
                        lines.push(file.to_owned());
                    }
                } else {
                    let line = h.get("line").and_then(Value::as_u64).unwrap_or(0);
                    let shown = h.get("text").and_then(Value::as_str).unwrap_or("");
                    lines.push(format!("{file}:{line}:{shown}"));
                }
            }
            let mut out = lines.join("\n");
            if v.get("truncated").and_then(Value::as_bool) == Some(true) {
                out.push_str("\n[more matches: narrow the pattern or pass max_results]");
            }
            text(out, false)
        }
        _ => text(format!("{SERVER_NAME} has no tool {tool:?}"), true),
    })
}

/// The server for the session in the env, as one of acpmux's own
/// ([`crate::tools_mcp::SERVERS`]), answered in the daemon's gateway.
pub(crate) fn served(
    daemon: &std::sync::Arc<crate::tools_mcp::Daemon>,
) -> anyhow::Result<crate::tools_mcp::Served> {
    crate::tools_mcp::served(
        SERVER_NAME,
        SESSION_ENV,
        tools(),
        None,
        daemon,
        |_daemon, _session, params| async move { call(&params).await },
    )
}

/// Its own stdio process (`acpmux hands-mcp`), where no gateway serves it.
pub async fn run() -> anyhow::Result<()> {
    crate::secret_mcp::serve(
        SERVER_NAME,
        SESSION_ENV,
        tools(),
        None,
        |_daemon, _session, params| async move { call(&params).await },
    )
    .await
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "mcp_tests.rs"]
mod tests;
