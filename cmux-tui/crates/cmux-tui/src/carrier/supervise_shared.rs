//! `cmux carrier supervise --shared`: one process for every Cloud machine's
//! link (cmux#68465). The per-machine mode ([`super::supervise`]) ran one
//! process per listed machine, so the app's process count grew with the team's
//! machine list (434 on one Mac, 11-29). This mode runs each link's
//! [`supervise`] state machine as a task in one runtime, so the count is one
//! however many machines are listed; a `carrier serve` child still runs only
//! while a link is connected.
//!
//! Contract: the per-machine mode's lines, each tagged with its link.
//! - stdin: every line carries `"link":N` (unique per app process, one per
//!   app session of a machine), `"machine":"vm_…"` and `"socket":PATH` (each
//!   checked as `--machine` and `--socket` are), plus a per-machine line.
//!   A link's first line starts its state machine. `{"link":N,"end":true}`
//!   (with its machine and socket) is that link's end of stdin: a stop. The
//!   end of stdin ends every link.
//! - stderr: each per-machine line with `"link":N` added, and
//!   `{"link":N,"exited":0}` once that link's serve stopped and every child it
//!   started exited; a later line for that link is skipped. A line whose link,
//!   machine or socket does not check is skipped with a `log` line naming why.
//! - The process exits 0 once stdin ended and every link exited.

use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use cmux_scope::Scope;
use serde_json::{Value, json};
use tokio::io::AsyncBufReadExt as _;
use tokio::sync::mpsc;
use tokio::task::JoinSet;

use super::contract;
use super::supervise::{Config, Out, supervise};

const USAGE: &str = "usage: cmux carrier supervise --shared";

/// `supervise --shared`.
pub(super) fn parse(args: &[String]) -> bool {
    matches!(args, [verb, flag] if verb == "supervise" && flag == "--shared")
}

/// `cmux carrier supervise --shared`: the exit code.
pub(super) fn run(args: &[String]) -> i32 {
    if !parse(args) {
        return super::usage(USAGE);
    }
    let Ok(exe) = std::env::current_exe() else {
        return super::usage("cmux carrier supervise: this executable's path is unknown");
    };
    let runtime = match super::runtime() {
        Ok(runtime) => runtime,
        Err(code) => return code,
    };
    let code = runtime.block_on(async move {
        let (lines, app) = mpsc::unbounded_channel();
        let stdin = Scope::new("carrier supervise shared stdin");
        stdin.spawn_until_cancelled("app lines", async move {
            let mut input = tokio::io::BufReader::new(tokio::io::stdin()).lines();
            while let Ok(Some(line)) = input.next_line().await {
                if lines.send(line).is_err() {
                    return;
                }
            }
        });
        let out: Out = Arc::new(|line: String| super::reply(&format!("{line}\n")));
        let config = move |machine: &str, socket: &str| Config::serve(exe.clone(), machine, socket);
        let code = shared(config, app, out).await;
        let _ = stdin.close(Duration::from_millis(100)).await;
        code
    });
    runtime.shutdown_timeout(super::STDIO_SHUTDOWN_TIMEOUT);
    code
}

/// The machine's and socket's checks, as `--machine` and `--socket` are.
pub(super) fn valid(machine: &str, socket: &str) -> bool {
    let path = Path::new(socket);
    contract::valid_machine(machine) && path.is_absolute() && cmux_unix_socket::fits(path)
}

/// `line` (a JSON object) with `"link":link` first.
pub(super) fn tagged(link: u64, line: &str) -> String {
    match line.strip_prefix('{').map(str::trim_start) {
        Some(rest) if rest.starts_with('}') => format!("{{\"link\":{link}}}"),
        Some(rest) => format!("{{\"link\":{link},{rest}"),
        None => json!({"link": link, "log": "an untagged line"}).to_string(),
    }
}

/// Routes the app's lines on `app` to one [`supervise`] per link, with
/// `config` for its machine and socket, until stdin ended and every link
/// exited; 0.
pub(super) async fn shared<F>(config: F, mut app: mpsc::UnboundedReceiver<String>, out: Out) -> i32
where
    F: Fn(&str, &str) -> Config,
{
    let mut links: HashMap<u64, mpsc::UnboundedSender<String>> = HashMap::new();
    // Links whose state machine exited: their later lines are skipped.
    let mut ended: HashSet<u64> = HashSet::new();
    let mut tasks: JoinSet<u64> = JoinSet::new();
    let mut open = true;
    loop {
        tokio::select! {
            line = app.recv(), if open => {
                let Some(line) = line else {
                    open = false;
                    // The end of stdin is every link's stop.
                    links.clear();
                    continue;
                };
                let Ok(Value::Object(mut object)) = serde_json::from_str::<Value>(&line) else {
                    continue;
                };
                let Some(link) = object.remove("link").and_then(|v| v.as_u64()) else {
                    out(json!({"log": "a line without a link was skipped"}).to_string());
                    continue;
                };
                if ended.contains(&link) {
                    continue;
                }
                let machine = object.remove("machine").and_then(|v| v.as_str().map(str::to_owned));
                let socket = object.remove("socket").and_then(|v| v.as_str().map(str::to_owned));
                let end = object.remove("end").is_some();
                if !links.contains_key(&link) {
                    let (Some(machine), Some(socket)) = (machine, socket) else {
                        out(tagged(link, &json!({"log": "a link's first line names no machine or socket"}).to_string()));
                        continue;
                    };
                    if !valid(&machine, &socket) {
                        out(tagged(link, &json!({"log": "a link's machine or socket did not check"}).to_string()));
                        continue;
                    }
                    if end {
                        // A link that ends before it starts has nothing to stop.
                        ended.insert(link);
                        out(tagged(link, r#"{"exited":0}"#));
                        continue;
                    }
                    let (tx, rx) = mpsc::unbounded_channel();
                    let sink = out.clone();
                    let tagged_out: Out = Arc::new(move |line: String| sink(tagged(link, &line)));
                    let config = config(&machine, &socket);
                    tasks.spawn(async move {
                        supervise(config, rx, tagged_out).await;
                        link
                    });
                    links.insert(link, tx);
                }
                if end {
                    links.remove(&link);
                } else if let Some(tx) = links.get(&link) {
                    let _ = tx.send(Value::Object(object).to_string());
                }
            }
            Some(done) = tasks.join_next() => {
                if let Ok(link) = done {
                    links.remove(&link);
                    ended.insert(link);
                    out(tagged(link, r#"{"exited":0}"#));
                }
            }
            else => break,
        }
        if !open && tasks.is_empty() {
            break;
        }
    }
    0
}

#[cfg(test)]
#[path = "supervise_shared_tests.rs"]
mod tests;

