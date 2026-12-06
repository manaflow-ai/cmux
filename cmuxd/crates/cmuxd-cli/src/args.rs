use serde_json::{Value, json};
use std::path::PathBuf;

/// Remote Noise XX encrypted target for `cmuxd-cli --remote`.
#[derive(Debug, Clone, PartialEq)]
pub struct RemoteTarget {
    pub addr: String,
    pub noise_key: PathBuf,
    pub server_pub: String,
}

/// Parsed top-level CLI invocation produced by the zero-`clap` parser.
#[derive(Debug, Clone, PartialEq)]
pub struct ParsedInvocation {
    pub socket_path: PathBuf,
    pub remote: Option<RemoteTarget>,
    pub json_output: bool,
    pub action: CliAction,
}

#[derive(Debug, Clone, PartialEq)]
pub enum CliAction {
    Help,
    Version,
    Keygen { out: Option<PathBuf> },
    Resume { after_seq: u64 },
    Rpc { method: String, params: Value },
    Bench { iters: usize },
}

pub fn default_socket_path() -> PathBuf {
    cmuxd_net::default_local_endpoint()
}

/// Parse CLI arguments into an RPC dispatch command without heavy proc-macro derives.
pub fn parse_args(raw: &[String]) -> Result<ParsedInvocation, String> {
    let mut socket_path = default_socket_path();
    let mut remote_addr: Option<String> = None;
    let mut noise_key: Option<PathBuf> = None;
    let mut server_pub: Option<String> = None;
    let mut json_output = false;
    let mut positional: Vec<String> = Vec::new();

    let mut i = 0;
    while i < raw.len() {
        match raw[i].as_str() {
            "--socket" | "-s" => {
                i += 1;
                let val = raw.get(i).ok_or("--socket requires a path")?;
                socket_path = PathBuf::from(val);
            }
            "--remote" | "-r" => {
                i += 1;
                let val = raw.get(i).ok_or("--remote requires host:port")?;
                remote_addr = Some(val.clone());
            }
            "--noise-key" => {
                i += 1;
                let val = raw.get(i).ok_or("--noise-key requires a path")?;
                noise_key = Some(PathBuf::from(val));
            }
            "--server-pub" => {
                i += 1;
                let val = raw
                    .get(i)
                    .ok_or("--server-pub requires a base64 public key")?;
                server_pub = Some(val.clone());
            }
            "--json" => json_output = true,
            "--help" | "-h" if positional.is_empty() => {
                return Ok(ParsedInvocation {
                    socket_path,
                    remote: None,
                    json_output,
                    action: CliAction::Help,
                });
            }
            "--version" | "-V" if positional.is_empty() => {
                return Ok(ParsedInvocation {
                    socket_path,
                    remote: None,
                    json_output,
                    action: CliAction::Version,
                });
            }
            other => positional.push(other.to_string()),
        }
        i += 1;
    }

    let remote = match remote_addr {
        Some(addr) => Some(RemoteTarget {
            addr,
            noise_key: noise_key.ok_or("--remote requires --noise-key <path>")?,
            server_pub: server_pub.ok_or("--remote requires --server-pub <base64>")?,
        }),
        None => None,
    };

    if positional.is_empty() {
        return Ok(ParsedInvocation {
            socket_path,
            remote,
            json_output,
            action: CliAction::Help,
        });
    }

    let action = match positional[0].as_str() {
        "keygen" => parse_keygen(&positional[1..])?,
        "resume" => parse_resume(&positional[1..])?,
        "ping" => rpc("ping", json!({})),
        "identify" => rpc("identify", json!({})),
        "status" => rpc("daemon.stats", json!({})),
        "methods" => rpc("methods.list", json!({})),
        "list-workspaces" => rpc("workspace.list", json!({})),
        "new-workspace" => parse_workspace_create(&positional[1..])?,
        "send" => parse_term_write(&positional[1..])?,
        "call" => parse_raw_call(&positional[1..])?,
        "workspace" | "ws" => parse_workspace(&positional[1..])?,
        "pane" => parse_pane(&positional[1..])?,
        "tab" => parse_tab(&positional[1..])?,
        "term" | "terminal" => parse_term(&positional[1..])?,
        "agent" | "acp" => parse_agent(&positional[1..])?,
        "bench" => parse_bench(&positional[1..])?,
        other if other.contains('.') || other.starts_with("_acpmux/") => {
            parse_raw_call(&positional)?
        }
        other => {
            return Err(format!(
                "unknown command `{other}` (run `cmuxd-cli --help` or `cmuxd-cli methods`)"
            ));
        }
    };

    Ok(ParsedInvocation {
        socket_path,
        remote,
        json_output,
        action,
    })
}

fn parse_keygen(args: &[String]) -> Result<CliAction, String> {
    let mut out: Option<PathBuf> = None;
    let mut i = 0;
    while i < args.len() {
        if args[i] == "--out" || args[i] == "-o" {
            i += 1;
            let val = args.get(i).ok_or("--out requires a path")?;
            out = Some(PathBuf::from(val));
        }
        i += 1;
    }
    Ok(CliAction::Keygen { out })
}

fn parse_resume(args: &[String]) -> Result<CliAction, String> {
    let mut after_seq = 0u64;
    let mut i = 0;
    while i < args.len() {
        if args[i] == "--after-seq" {
            i += 1;
            let raw = args.get(i).ok_or("--after-seq requires an integer")?;
            after_seq = raw.parse().map_err(|_| "invalid --after-seq value")?;
        }
        i += 1;
    }
    Ok(CliAction::Resume { after_seq })
}

fn rpc(method: &str, params: Value) -> CliAction {
    CliAction::Rpc {
        method: method.to_string(),
        params,
    }
}

fn parse_raw_call(args: &[String]) -> Result<CliAction, String> {
    let method = args
        .first()
        .ok_or("usage: cmuxd-cli call <method> [json-params]")?;
    let params = match args.get(1) {
        Some(raw) => serde_json::from_str(raw).map_err(|e| format!("invalid JSON params: {e}"))?,
        None => json!({}),
    };
    Ok(rpc(method, params))
}

fn parse_workspace(args: &[String]) -> Result<CliAction, String> {
    match args.first().map(String::as_str) {
        Some("list") | None => Ok(rpc("workspace.list", json!({}))),
        Some("create") | Some("new") => parse_workspace_create(&args[1..]),
        Some("focus") => {
            let id = args.get(1).ok_or("usage: workspace focus <workspace_id>")?;
            Ok(rpc("workspace.focus", json!({ "workspace_id": id })))
        }
        Some("close") => {
            let id = args.get(1).ok_or("usage: workspace close <workspace_id>")?;
            Ok(rpc("workspace.close", json!({ "workspace_id": id })))
        }
        Some(other) => Err(format!("unknown workspace subcommand `{other}`")),
    }
}

fn parse_workspace_create(args: &[String]) -> Result<CliAction, String> {
    let title = args.first().cloned().unwrap_or_else(|| "workspace".into());
    let cwd = args.get(1).cloned().unwrap_or_else(|| {
        std::env::current_dir()
            .map(|p| p.display().to_string())
            .unwrap_or_else(|_| "/tmp".into())
    });
    Ok(rpc(
        "workspace.create",
        json!({ "title": title, "cwd": cwd }),
    ))
}

fn parse_pane(args: &[String]) -> Result<CliAction, String> {
    match args.first().map(String::as_str) {
        Some("list") | None => Ok(rpc("pane.list", json!({}))),
        Some("split") => {
            let dir = args.get(1).map(String::as_str).unwrap_or("vertical");
            let pane_id = args.get(2).cloned();
            Ok(rpc(
                "pane.split",
                json!({ "direction": dir, "pane_id": pane_id }),
            ))
        }
        Some("focus") => {
            let id = args.get(1).ok_or("usage: pane focus <pane_id>")?;
            Ok(rpc("pane.focus", json!({ "pane_id": id })))
        }
        Some("close") => {
            let id = args.get(1).ok_or("usage: pane close <pane_id>")?;
            Ok(rpc("pane.close", json!({ "pane_id": id })))
        }
        Some(other) => Err(format!("unknown pane subcommand `{other}`")),
    }
}

fn parse_tab(args: &[String]) -> Result<CliAction, String> {
    match args.first().map(String::as_str) {
        Some("list") | None => Ok(rpc("tab.list", json!({}))),
        Some("create") | Some("new") => {
            let title = args.get(1).cloned().unwrap_or_else(|| "tab".into());
            let kind = args.get(2).map(String::as_str).unwrap_or("terminal");
            Ok(rpc("tab.create", json!({ "title": title, "kind": kind })))
        }
        Some("close") => {
            let id = args.get(1).ok_or("usage: tab close <tab_id>")?;
            Ok(rpc("tab.close", json!({ "tab_id": id })))
        }
        Some("undo") => Ok(rpc("tab.undo", json!({}))),
        Some(other) => Err(format!("unknown tab subcommand `{other}`")),
    }
}

fn parse_term(args: &[String]) -> Result<CliAction, String> {
    match args.first().map(String::as_str) {
        Some("list") | None => Ok(rpc("terminal.list", json!({}))),
        Some("spawn") => {
            let program = args.get(1).cloned();
            Ok(rpc("terminal.spawn", json!({ "program": program })))
        }
        Some("write") => parse_term_write(&args[1..]),
        Some("read") => {
            let id = args.get(1).ok_or("usage: term read <terminal_id>")?;
            Ok(rpc("terminal.read", json!({ "terminal_id": id })))
        }
        Some("snapshot") => {
            let id = args.get(1).ok_or("usage: term snapshot <terminal_id>")?;
            Ok(rpc("terminal.snapshot", json!({ "terminal_id": id })))
        }
        Some("resize") => {
            let id = args.get(1).ok_or("usage: term resize <id> <cols> <rows>")?;
            let cols: u16 = args
                .get(2)
                .ok_or("missing cols")?
                .parse()
                .map_err(|_| "invalid cols")?;
            let rows: u16 = args
                .get(3)
                .ok_or("missing rows")?
                .parse()
                .map_err(|_| "invalid rows")?;
            Ok(rpc(
                "terminal.resize",
                json!({ "terminal_id": id, "cols": cols, "rows": rows }),
            ))
        }
        Some("close") => {
            let id = args.get(1).ok_or("usage: term close <terminal_id>")?;
            Ok(rpc("terminal.close", json!({ "terminal_id": id })))
        }
        Some(other) => Err(format!("unknown term subcommand `{other}`")),
    }
}

fn parse_term_write(args: &[String]) -> Result<CliAction, String> {
    let id = args.first().ok_or("usage: send <terminal_id> <text>")?;
    let data = args.get(1).ok_or("usage: send <terminal_id> <text>")?;
    Ok(rpc(
        "terminal.write",
        json!({ "terminal_id": id, "data": data }),
    ))
}

fn parse_agent(args: &[String]) -> Result<CliAction, String> {
    match args.first().map(String::as_str) {
        Some("list") | None => Ok(rpc("agent.list", json!({}))),
        Some("start") => {
            let kind = args.get(1).map(String::as_str).unwrap_or("mock");
            let title = args.get(2).cloned().unwrap_or_else(|| "agent".into());
            Ok(rpc("agent.start", json!({ "kind": kind, "title": title })))
        }
        Some("send") => {
            let sid = args
                .get(1)
                .ok_or("usage: agent send <session_id> <prompt>")?;
            let prompt = args[2..].join(" ");
            if prompt.is_empty() {
                return Err("usage: agent send <session_id> <prompt>".into());
            }
            Ok(rpc(
                "agent.send",
                json!({ "session_id": sid, "prompt": prompt }),
            ))
        }
        Some("status") => {
            let sid = args.get(1).ok_or("usage: agent status <session_id>")?;
            Ok(rpc("agent.status", json!({ "session_id": sid })))
        }
        Some("approve") => {
            let sid = args
                .get(1)
                .ok_or("usage: agent approve <session_id> <request_id> [allow|deny]")?;
            let rid = args
                .get(2)
                .ok_or("usage: agent approve <session_id> <request_id> [allow|deny]")?;
            let decision = args.get(3).map(String::as_str).unwrap_or("allow");
            Ok(rpc(
                "agent.approve",
                json!({ "session_id": sid, "request_id": rid, "decision": decision }),
            ))
        }
        Some("cancel") => {
            let sid = args.get(1).ok_or("usage: agent cancel <session_id>")?;
            Ok(rpc("agent.cancel", json!({ "session_id": sid })))
        }
        Some("transcript") => {
            let sid = args.get(1).ok_or("usage: agent transcript <session_id>")?;
            Ok(rpc("agent.transcript", json!({ "session_id": sid })))
        }
        Some(other) => Err(format!("unknown agent subcommand `{other}`")),
    }
}

fn parse_bench(args: &[String]) -> Result<CliAction, String> {
    let mut iters = 200usize;
    let mut i = 0;
    while i < args.len() {
        if args[i] == "--iters" || args[i] == "-n" {
            i += 1;
            let raw = args.get(i).ok_or("--iters requires a positive integer")?;
            iters = raw.parse().map_err(|_| "invalid --iters value")?;
        }
        i += 1;
    }
    Ok(CliAction::Bench {
        iters: iters.max(1),
    })
}

pub fn help_text() -> &'static str {
    "cmuxd-cli — thin schema-driven CLI for cmuxd v2\n\n\
     GLOBAL FLAGS:\n\
       --socket, -s <path>   Unix socket path (default: $CMUXD_SOCKET_PATH)\n\
       --remote, -r <addr>   Remote Noise XX TCP address (host:port)\n\
       --noise-key <path>    Client X25519 static key file for --remote\n\
       --server-pub <b64>    Expected remote daemon X25519 public key (base64)\n\
       --json                Emit compact JSON output\n\
       --help, -h            Show this help\n\
       --version, -V         Show version\n\n\
     COMMANDS:\n\
       keygen [--out <path>]\n\
       resume [--after-seq N]\n\
       ping | identify | status | methods\n\
       call <method> [json-params]\n\
       workspace [list|create|focus|close]\n\
       list-workspaces | new-workspace [title] [cwd]\n\
       pane [list|split|focus|close]\n\
       tab [list|create|close|undo]\n\
       term [list|spawn|write|read|resize|snapshot|close]\n\
       send <terminal_id> <text>\n\
       agent|acp [list|start|send|status|approve|cancel|transcript]\n\
       bench [--iters N]\n"
}
