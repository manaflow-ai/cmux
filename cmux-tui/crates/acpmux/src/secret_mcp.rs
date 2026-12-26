//! `acpmux secret-mcp`: the agent's `request_secret` and `run_with_secret`
//! tools (cx-ncc.42), `request_elevation` (one sudo command, `hub/elevation.rs`) and `connect_mcp_server` (`hub/mcp_connect.rs`): every
//! tool here waits on a card only the person answers, an MCP stdio server for one agent session that
//! `agent_tools.rs` registers. Each call is one daemon request
//! (`hub/secrets.rs`) for the session in [`SESSION_ENV`]; the value never
//! passes through here, only the ref.

use crate::client::Client;
use crate::rpc::method;
use anyhow::Result;
use cmux_json::JsonSet as _;
use serde_json::{Value, json};
use std::future::Future;
use std::sync::Arc;

pub const SERVER_NAME: &str = "cmux-secrets";
/// The session the tools ask for, set in this server's own env.
pub const SESSION_ENV: &str = "ACPMUX_SECRET_SESSION";
/// The newest MCP protocol version our stdio servers speak.
pub const NEWEST_PROTOCOL_VERSION: &str = "2025-06-18";
/// The MCP protocol versions our stdio servers speak, newest first.
pub const PROTOCOL_VERSIONS: &[&str] = &[NEWEST_PROTOCOL_VERSION, "2025-03-26", "2024-11-05"];

/// The version an MCP `initialize` answers: the client's when we speak it,
/// else our newest (the client then decides whether to go on).
pub fn protocol_version(params: &Value) -> &'static str {
    let requested = params["protocolVersion"].as_str();
    PROTOCOL_VERSIONS
        .iter()
        .copied()
        .find(|v| Some(*v) == requested)
        .unwrap_or(NEWEST_PROTOCOL_VERSION)
}

/// `value[key]` without an index: `Null` for a missing key or a value that is not an object.
fn field<'a>(value: &'a Value, key: &str) -> &'a Value {
    value.get(key).unwrap_or(&Value::Null)
}

fn tools() -> Value {
    all_tools()
}

fn all_tools() -> Value {
    json!([
        {
            "name": "request_secret",
            "description": "Ask the user for a secret (an API key, a token, a password) on a private card in cmux. The user pastes it there; you never see the value. Use this instead of asking the user to copy a token or reading the clipboard. To have it land in a file your tools read, pass saveTo. The call waits until the user fills or declines the card (it closes after 15 minutes, or with your turn); inside a cmux_exec script it waits at most 10 minutes, so call it in a script of its own. Returns a one-use secretRef for this chat's folder, good for an hour: pass it to run_with_secret to run one command with the secret in an environment variable. When the user also kept it as a key, keptAs names it: later commands get it with `cmux keys use NAME -- CMD`, without asking again. Never ask for a secret in chat.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "name": {"type": "string", "description": "The environment variable the secret goes in, e.g. STRIPE_API_KEY."},
                    "reason": {"type": "string", "description": "One sentence the card shows: what you will use it for."},
                    "saveTo": {"type": "string", "description": "An env file in your machine's home folder (e.g. ~/.secrets/slack.env) the value is written into as NAME=value (mode 0600, an older NAME line replaced). The card shows the file; you get savedTo and a fingerprint back, never the value. Then source the file in the command that needs it."},
                    "hint": {"type": "string", "description": "One line the card shows: where the user finds the value, e.g. \"Slack app > Basic Information > App-Level Tokens\"."},
                    "url": {"type": "string", "description": "The https page where the user gets the value; the card offers to open it."}
                },
                "required": ["name", "reason"]
            }
        },
        {
            "name": "run_with_secret",
            "description": "Run one command in this chat's folder with a secret from request_secret in an environment variable. It runs without your environment (only basics such as HOME, PATH and the locale, plus your login shell's variables), with no stdin, for at most 2 minutes (then it is killed and timedOut is true), and returns exitCode, stdout and stderr (about 64 KiB each at most) with the secret's value masked. The secretRef is spent once the command starts; one that could not start stays usable.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "secretRef": {"type": "string"},
                    "env": {"type": "string", "description": "The environment variable to set, e.g. STRIPE_API_KEY."},
                    "argv": {"type": "array", "items": {"type": "string"}, "description": "The command and its arguments, e.g. [\"sh\", \"-c\", \"curl -u \\\"$STRIPE_API_KEY:\\\" https://api.stripe.com/v1/balance\"]."}
                },
                "required": ["secretRef", "env", "argv"]
            }
        },
        {
            "name": "request_elevation",
            "description": "Ask the user to run one command as root (sudo) on this machine. cmux shows them a card with the exact argv, this chat and your reason, and they type their password there; you never see it and must never ask for it in chat. On Approve cmux runs `sudo -- argv` itself (no shell: pass argv, not a command line), leaves no cached sudo login behind, and returns exitCode, stdout and stderr (512 KiB each at most); a run past timeoutSecs is stopped and timedOut is true. outcome is approved, denied or cancelled. A deny is final: do not ask again for the same thing unless the user asks you to. Use it only for what needs root: a read-only diagnostic (fs_usage, dtruss, powermetrics, a protected log) or a fix the user asked for. The call waits for the user (10 minutes at most, or until your turn ends).",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "argv": {"type": "array", "items": {"type": "string"}, "description": "The command and its arguments, run by sudo as is, e.g. [\"fs_usage\", \"-w\", \"-f\", \"filesys\", \"-t\", \"10\"]. Bound a command that never ends on its own (fs_usage -t SECONDS)."},
                    "reason": {"type": "string", "description": "One sentence the card shows: why this needs root and what you will do with the output."},
                    "host": {"type": "string", "description": "The machine it runs on; must be this chat's own machine. Leave it out for this machine."},
                    "timeoutSecs": {"type": "integer", "minimum": 1, "maximum": 600, "description": "Stop the command after this many seconds (default 60)."}
                },
                "required": ["argv", "reason"]
            }
        },
        {
            "name": "connect_mcp_server",
            "description": "Ask the user to connect an MCP server (a known service such as linear, github, sentry or notion; an https:// URL; or a local command such as `npx -y @scope/server`). cmux checks it, then shows the user a card in this chat with the exact server, its publisher and the access it asks for; only the user can approve it, and they pick who gets it. You never see a token or key. The call waits until the user answers (15 minutes at most, or until your turn ends). Returns status approved (with the scope the user chose), declined, cancelled, or unknown (with near names to suggest). An address that is unsafe (a private network, http:// to another machine, a user name before the host) or a shell line is refused with the reason. Use it only when the user asked for the server.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "server": {"type": "string", "description": "What the user named: a service name, an https URL, or a command line."},
                    "scope": {"type": "string", "enum": ["chat", "chief", "allChiefs", "agents", "everywhere"], "description": "Your proposal of who gets it; the user decides. Default chat."},
                    "reason": {"type": "string", "description": "One sentence the card shows: what you will use it for."}
                },
                "required": ["server", "reason"]
            }
        }
    ])
}

/// The secret server for the session in its env, its calls on `daemon`'s connection.
pub(crate) fn served(daemon: &Arc<crate::tools_mcp::Daemon>) -> Result<crate::tools_mcp::Served> {
    crate::tools_mcp::served(
        SERVER_NAME,
        SESSION_ENV,
        tools(),
        None,
        daemon,
        |daemon, session, params| async move { call(&daemon, &session, &params).await },
    )
}

/// Runs the server on stdin and stdout.
pub async fn run() -> Result<()> {
    crate::tools_mcp::serve_one(served).await
}

/// An MCP stdio server for one agent session (the one in `session_env`):
/// `tools/call` is `call(daemon, session, params)` on the process's daemon
/// connection (`tools_mcp::Daemon`), and `instructions` the MCP `instructions` it gives at
/// `initialize`. The Cloud repository server (`cloud_repo_mcp.rs`) serves its with it.
pub(crate) async fn serve<F, Fut>(
    name: &'static str,
    session_env: &str,
    tools: Value,
    instructions: Option<String>,
    call: F,
) -> Result<()>
where
    F: Fn(Arc<Client>, String, Value) -> Fut + Clone + Send + 'static,
    Fut: Future<Output = Value> + Send + 'static,
{
    let daemon = Arc::default();
    let served = crate::tools_mcp::served(name, session_env, tools, instructions, &daemon, call)?;
    crate::tools_mcp::serve(vec![served]).await
}

/// [`serve`] for a session (or bridge address, `acpmux_mcp_bridge.rs`) given, not read from the
/// env. `call(session, params)` connects to the daemon itself, only if it needs it.
pub(crate) async fn serve_as<F, Fut>(
    name: &'static str,
    session: String,
    tools: Value,
    instructions: Option<String>,
    call: F,
) -> Result<()>
where
    F: Fn(String, Value) -> Fut + Clone + Send + 'static,
    Fut: Future<Output = Value> + Send + 'static,
{
    let call = crate::tools_mcp::boxed(call);
    crate::tools_mcp::serve(vec![crate::tools_mcp::Served {
        name,
        session,
        tools,
        instructions,
        call,
        on_initialize: None,
        list: None,
        handle: None,
    }])
    .await
}

pub(crate) fn error_result(text: String) -> Value {
    json!({"content": [{"type": "text", "text": text}], "isError": true})
}

async fn call(daemon: &Client, session: &str, params: &Value) -> Value {
    let arguments = params.get("arguments").cloned().unwrap_or_else(|| json!({}));
    let (m, mut request) = match params["name"].as_str() {
        Some("request_secret") => (
            method::MUX_SECRET_REQUEST,
            json!({
                "name": arguments["name"], "reason": arguments["reason"],
                "saveTo": field(&arguments, "saveTo"), "hint": field(&arguments, "hint"),
                "url": field(&arguments, "url"),
            }),
        ),
        Some("request_elevation") => (
            method::MUX_ELEVATION_REQUEST,
            json!({
                "argv": field(&arguments, "argv"), "reason": field(&arguments, "reason"),
                "host": field(&arguments, "host"), "timeoutSecs": field(&arguments, "timeoutSecs"),
            }),
        ),
        Some("connect_mcp_server") => (
            method::MUX_MCP_CONNECT_REQUEST,
            json!({
                "server": field(&arguments, "server"), "scope": field(&arguments, "scope"),
                "reason": field(&arguments, "reason"),
            }),
        ),
        Some("run_with_secret") => (
            method::MUX_SECRET_RUN,
            json!({
                "secretRef": arguments["secretRef"], "env": arguments["env"], "argv": arguments["argv"],
            }),
        ),
        other => {
            let name = other.unwrap_or_default();
            return error_result(crate::mcp_hint::unknown_tool(
                name,
                crate::mcp_hint::names(&tools()),
            ));
        }
    };
    request.set("sessionId", Value::String(session.to_owned()));
    match daemon.request(m, request).await {
        Ok(result) => {
            let text = if *field(&result, "outcome") == "denied" {
                "The user denied this command. The deny is final: do not ask again for it unless they ask you to.".to_owned()
            } else if *field(&result, "outcome") == "cancelled" {
                "The card closed before the user answered (the turn stopped, or a newer ask replaced it).".to_owned()
            } else if *field(&result, "status") == "cancelled" {
                "The connect card closed before the user answered (the turn stopped, or a newer ask replaced it).".to_owned()
            } else if *field(&result, "status") == "declined" {
                "The user declined to connect this server.".to_owned()
            } else if result["declined"] == true {
                "The user declined to give this secret.".to_owned()
            } else if let Some(file) = field(&result, "savedTo").as_str() {
                format!(
                    "The user gave {name}; it is saved in {file} as {name}=… (fingerprint {print}). \
                     Use it from that file in the command that needs it (`set -a; . {file}; set +a`); \
                     never print it. secretRef {secret_ref} also runs one command with it.",
                    name = field(&result, "name").as_str().unwrap_or("the secret"),
                    print = field(&result, "fingerprint").as_str().unwrap_or("?"),
                    secret_ref = field(&result, "secretRef").as_str().unwrap_or("?"),
                )
            } else if *field(&result, "connect") == "signInNeeded" {
                format!(
                    "The user approved {} (scope {}). The server needs a sign-in before it lists tools: \
                     ask the user to sign in on the card. The sign-in happens on the user's side; no \
                     token or code comes to you, so never ask for one.",
                    field(&result, "name").as_str().unwrap_or("the server"),
                    field(&result, "scope").as_str().unwrap_or("chat"),
                )
            } else if *field(&result, "connect") == "keyNeeded" {
                format!(
                    "The user approved {}. It needs a key, which the user types only into the card's \
                     secure field; never ask for it in the chat.",
                    field(&result, "name").as_str().unwrap_or("the server"),
                )
            } else {
                result.to_string()
            };
            json!({"content": [{"type": "text", "text": text}], "structuredContent": result, "isError": false})
        }
        Err(e) => error_result(format!("{e:#}")),
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "secret_mcp_tests.rs"]
mod tests;
