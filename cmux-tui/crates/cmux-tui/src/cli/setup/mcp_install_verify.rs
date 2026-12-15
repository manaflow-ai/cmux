//! Part of `mcp_install.rs`: `cmux mcp verify AGENT`. Starts the `cmux` server exactly as the
//! agent's config holds it (its command, args and env), as the agent would, and speaks MCP to it
//! on stdio: `initialize`, then `tools/list`. Then asks the same binary whether it reaches the
//! running cmux app (`app ping`), since a server that starts but finds no app answers every tool
//! with an error. Bounded throughout: a server that never answers is reported, not waited on.

use std::io::{BufRead as _, Write};
use std::path::Path;
use std::sync::mpsc;
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use super::{Agent, Env, NAME, State, find};

/// How long the server has to answer `initialize` and `tools/list`.
const HANDSHAKE: Duration = Duration::from_secs(20);
/// How long `app ping` may take.
const PING: Duration = Duration::from_secs(8);

/// The tool the server lists while the settings file keeps it off (cmux-tui `mcp/off.rs`).
const OFF_TOOL: &str = "cmux_tools_off";

pub(super) fn verify(env: &Env, agent: Agent) -> Value {
    let started = Instant::now();
    let found = find(env, agent);
    let mut report = json!({
        "id": agent.id(),
        "name": agent.name(),
        "ok": false,
        "tools": 0,
        "toolNames": [],
        "app": false,
        "ms": 0,
        "error": Value::Null,
    });
    let fail = |mut report: Value, why: String| {
        report["error"] = json!(why);
        report["ms"] = json!(started.elapsed().as_millis() as u64);
        report
    };
    let entry = match (found.state, found.entry.as_ref()) {
        (State::Connected | State::Outdated, Some(entry)) => entry.clone(),
        (State::Foreign, _) => {
            // cmux starts only a server it wrote: another program named cmux is the person's.
            return fail(report, found.detail.unwrap_or_else(|| "that entry is not cmux's".into()));
        }
        (State::Unreadable, _) => {
            return fail(report, found.detail.unwrap_or_else(|| "config can't be read".into()));
        }
        (State::NotInstalled, _) => {
            return fail(report, format!("{} is not on this Mac", agent.name()));
        }
        _ => {
            return fail(
                report,
                format!(
                    "{} has no {NAME} server yet; run `cmux mcp install {}`",
                    agent.name(),
                    agent.id()
                ),
            );
        }
    };
    let Some(command) = entry.get("command").and_then(Value::as_str).map(str::to_owned) else {
        return fail(report, "the entry names no command".into());
    };
    let args: Vec<String> = entry
        .get("args")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|a| a.as_str().map(str::to_owned))
        .collect();
    let vars: Vec<(String, String)> = entry
        .get("env")
        .and_then(Value::as_object)
        .into_iter()
        .flatten()
        .filter_map(|(k, v)| Some((k.clone(), v.as_str()?.to_owned())))
        .collect();
    let tools = match handshake(&command, &args, &vars) {
        Ok(tools) => tools,
        Err(why) => return fail(report, why),
    };
    let names: Vec<String> =
        tools.iter().filter_map(|t| t["name"].as_str().map(str::to_owned)).collect();
    report["tools"] = json!(names.len());
    report["toolNames"] = json!(names);
    if names.iter().any(|n| n == OFF_TOOL) {
        let why = tools
            .iter()
            .find(|t| t["name"] == OFF_TOOL)
            .and_then(|t| t["description"].as_str())
            .unwrap_or("cmux's MCP tools are turned off in cmux's settings")
            .to_owned();
        return fail(report, why);
    }
    // The cmux the entry runs, when it names one (not a package runner such as npx): else this one.
    let pinged = match super::super::cmux_serve::cmux_serve(&command, &args) {
        Some(super::super::cmux_serve::CmuxServe::Path(path)) if Path::new(path).is_absolute() => {
            path.to_owned()
        }
        _ => env.cli.clone(),
    };
    match ping(Path::new(&pinged), &vars) {
        Ok(()) => report["app"] = json!(true),
        Err(why) => {
            return fail(report, format!("the server starts, but it does not reach cmux: {why}"));
        }
    }
    report["ok"] = json!(true);
    report["ms"] = json!(started.elapsed().as_millis() as u64);
    report
}

/// `initialize` and `tools/list` over the server's stdio; its tools. The server is a
/// `cmux_process` child (ended with its process group when this returns), and its stdout is read
/// on a scoped thread, joined once the child is gone, so a server that never answers is a timeout
/// here, not a hang.
fn handshake(
    command: &str,
    args: &[String],
    vars: &[(String, String)],
) -> Result<Vec<Value>, String> {
    let mut child = cmux_process::Command::new(command)
        .args(args)
        .envs(vars.iter().map(|(k, v)| (k, v)))
        .stdin(cmux_process::Stdio::piped())
        .stdout(cmux_process::Stdio::piped())
        .stderr(cmux_process::Stdio::null())
        // Its own process group, so ending it ends what it started too (an npx or a launcher's
        // node), which may hold its stdout open.
        .process_group(0)
        .spawn()
        .map_err(|error| format!("could not start {command}: {error}"))?;
    let mut stdin = child.stdin.take().ok_or("no stdin")?;
    let stdout = child.stdout.take().ok_or("no stdout")?;
    let (tx, rx) = mpsc::channel::<String>();
    std::thread::scope(|scope| {
        scope.spawn(move || {
            for line in std::io::BufReader::new(stdout).lines() {
                let Ok(line) = line else { break };
                if tx.send(line).is_err() {
                    break;
                }
            }
        });
        let result = talk(&mut stdin, &rx);
        // The reader ends when the pipe closes: end the server's whole group (the `cmux_process`
        // drop: SIGTERM, then SIGKILL) before the scope joins the reader.
        drop(stdin);
        drop(child);
        result
    })
}

fn talk(stdin: &mut impl Write, rx: &mpsc::Receiver<String>) -> Result<Vec<Value>, String> {
    let deadline = Instant::now() + HANDSHAKE;
    let mut send = |message: Value| -> Result<(), String> {
        writeln!(stdin, "{message}")
            .and_then(|()| stdin.flush())
            .map_err(|e| format!("the server closed its input: {e}"))
    };
    send(json!({
        "jsonrpc": "2.0", "id": 1, "method": "initialize",
        "params": {
            "protocolVersion": "2025-06-18",
            "capabilities": {},
            "clientInfo": {"name": "cmux-mcp-verify", "version": "1"},
        },
    }))?;
    answer(rx, 1, deadline)?;
    send(json!({"jsonrpc": "2.0", "method": "notifications/initialized"}))?;
    send(json!({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}}))?;
    let list = answer(rx, 2, deadline)?;
    Ok(list["tools"].as_array().cloned().unwrap_or_default())
}

/// The result of the response with `id`; other lines (notifications, logs) are skipped.
fn answer(rx: &mpsc::Receiver<String>, id: u64, deadline: Instant) -> Result<Value, String> {
    loop {
        let left = deadline.saturating_duration_since(Instant::now());
        let line = match rx.recv_timeout(left) {
            Ok(line) => line,
            Err(mpsc::RecvTimeoutError::Timeout) => {
                return Err(format!("the server did not answer in {}s", HANDSHAKE.as_secs()));
            }
            Err(mpsc::RecvTimeoutError::Disconnected) => {
                return Err("the server exited before it answered".into());
            }
        };
        let Ok(message) = serde_json::from_str::<Value>(&line) else { continue };
        if message["id"] != json!(id) {
            continue;
        }
        if let Some(error) = message.get("error") {
            return Err(format!(
                "the server refused: {}",
                error["message"].as_str().unwrap_or("no reason given")
            ));
        }
        return Ok(message["result"].clone());
    }
}

/// `<command> app ping` with the entry's env: whether that cmux reaches its running app.
fn ping(command: &Path, vars: &[(String, String)]) -> Result<(), String> {
    let status = cmux_process::Command::new(command)
        .args(["--json", "app", "ping"])
        .envs(vars.iter().map(|(k, v)| (k, v)))
        .stdin(cmux_process::Stdio::null())
        .stdout(cmux_process::Stdio::null())
        .stderr(cmux_process::Stdio::null())
        .status_within(PING);
    match status {
        Ok(status) if status.success() => Ok(()),
        Ok(_) => Err("cmux is not running (open cmux, then test again)".into()),
        Err(error) if error.kind() == std::io::ErrorKind::TimedOut => {
            Err(format!("cmux did not answer in {}s", PING.as_secs()))
        }
        Err(error) => Err(format!("could not run {}: {error}", command.display())),
    }
}
