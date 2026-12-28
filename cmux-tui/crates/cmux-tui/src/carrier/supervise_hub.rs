//! `cmux carrier supervise-hub`: every Cloud session's supervisor in one
//! process. The app used to start one `carrier supervise` per session, so a
//! Mac that knew 88 machines ran 88 supervisors (Leo's NIGHTLY, 2026-11-29);
//! the hub runs each session's supervisor ([`super::supervise::supervise`],
//! the same state machine and the same lines) as a task here, so the
//! supervisors cost one process however many machines the app knows.
//!
//! Contract:
//! - stdin, one JSON object per line, from the app:
//!   `{"open":S,"machine":"vm_…","socket":PATH}` starts session `S`'s
//!   supervisor (`S` unique per hub process; the machine and socket are
//!   `carrier supervise`'s flags, checked the same way);
//!   `{"to":S,"line":TEXT}` hands `TEXT` to session `S`'s supervisor as
//!   one stdin line of `carrier supervise`; `{"close":S}` is the end of
//!   that session's stdin (a stop). Any other line, and a line for a
//!   session that is not open, is skipped. The end of stdin ends every
//!   session's stdin.
//! - stderr, one JSON object per line, to the app: `{"from":S,"line":TEXT}`
//!   for each line session `S`'s supervisor writes (`carrier supervise`'s
//!   stderr contract); `{"exited":S,"code":N}` once that supervisor
//!   returned (its serve stopped and its child exited), after its last
//!   `from` line; `{"refused":S,"why":TEXT}` for an `open` whose flags
//!   `carrier supervise` would refuse (exit 64), or whose `S` is already
//!   open.
//! - Each session's serve runs in this process too
//!   ([`super::serve::in_hub`]), not as a child: with its supervisor's
//!   lines unchanged, the app's Cloud links cost this one cmux process
//!   however many machines it knows (2N processes for N machines before
//!   the hub, N + 1 with child serves). `CMUX_CARRIER_SERVE_IN_HUB=0` keeps
//!   a serve child per session.
//! - It exits 0 once stdin ended and every session's supervisor returned.

use crate::block_on::BlockOnErased as _;
use std::collections::HashMap;
use std::sync::Arc;
use std::time::Duration;

use cmux_scope::Scope;
use serde_json::{Value, json};
use tokio::io::AsyncBufReadExt as _;
use tokio::sync::mpsc;

use super::supervise::{self, Config, Out};

/// One app line, read.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum HubLine {
    Open { session: u64, machine: String, socket: String },
    To { session: u64, line: String },
    Close { session: u64 },
}

/// `line` as a hub line; None for a line the hub skips.
pub(super) fn parse_line(line: &str) -> Option<HubLine> {
    let object: Value = serde_json::from_str(line).ok()?;
    if let Some(session) = object.get("open").and_then(Value::as_u64) {
        let machine = object.get("machine")?.as_str()?.to_owned();
        let socket = object.get("socket")?.as_str()?.to_owned();
        return Some(HubLine::Open { session, machine, socket });
    }
    if let Some(session) = object.get("to").and_then(Value::as_u64) {
        let line = object.get("line")?.as_str()?.to_owned();
        return Some(HubLine::To { session, line });
    }
    let session = object.get("close")?.as_u64()?;
    Some(HubLine::Close { session })
}

/// The `carrier supervise` flags an `open` names: `(machine, socket)`, as
/// `carrier supervise` itself checks them.
fn checked(machine: &str, socket: &str) -> Option<(String, String)> {
    let args = ["supervise", "--machine", machine, "--socket", socket].map(str::to_owned);
    supervise::parse(&args)
}

/// What a session's supervisor is built from: the production serve child
/// by default; tests pass a stand-in.
pub(super) type MakeConfig = Arc<dyn Fn(&str, &str) -> Config + Send + Sync>;

/// Whether `args` (after `carrier`) is an argv `supervise-hub` runs: it takes no flags.
pub(super) fn takes(args: &[String]) -> bool {
    matches!(args, [only] if only == "supervise-hub")
}

/// `0` spawns each session's serve as a child instead of running it in the
/// hub's process.
pub(super) const SERVE_IN_HUB_ENV: &str = "CMUX_CARRIER_SERVE_IN_HUB";

/// `cmux carrier supervise-hub`: the exit code.
pub(super) fn run(args: &[String]) -> i32 {
    if !takes(args) {
        return super::usage("usage: cmux carrier supervise-hub");
    }
    let Ok(exe) = std::env::current_exe() else {
        return super::usage("cmux carrier supervise-hub: this executable's path is unknown");
    };
    let runtime = match super::runtime() {
        Ok(runtime) => runtime,
        Err(code) => return code,
    };
    // Each session's serve runs as a task of this process: one cmux process
    // for every Cloud machine. `CMUX_CARRIER_SERVE_IN_HUB=0` spawns a serve
    // child per session instead.
    let here = std::env::var(SERVE_IN_HUB_ENV).map_or(true, |value| value.trim() != "0");
    let make: MakeConfig = Arc::new(move |machine: &str, socket: &str| match here {
        true => Config::serve_here(exe.clone(), machine, socket),
        false => Config::serve(exe.clone(), machine, socket),
    });
    let code = runtime.block_on_erased(async move {
        let (lines, app) = mpsc::unbounded_channel();
        let stdin = Scope::new("carrier supervise-hub stdin");
        stdin.spawn_until_cancelled("app lines", async move {
            let mut input = tokio::io::BufReader::new(tokio::io::stdin()).lines();
            while let Ok(Some(line)) = input.next_line().await {
                if lines.send(line).is_err() {
                    return;
                }
            }
        });
        let out: Out = Arc::new(|line: String| super::reply(&format!("{line}\n")));
        let code = hub(app, out, make).await;
        let _ = stdin.close(Duration::from_millis(100)).await;
        code
    });
    runtime.shutdown_timeout(super::STDIO_SHUTDOWN_TIMEOUT);
    code
}

/// Runs a supervisor per open session for the app's lines on `app` until
/// `app` ended and every supervisor returned; 0.
pub(super) async fn hub(
    mut app: mpsc::UnboundedReceiver<String>,
    out: Out,
    make: MakeConfig,
) -> i32 {
    let scope = Scope::new("carrier supervise-hub");
    let mut sessions: HashMap<u64, mpsc::UnboundedSender<String>> = HashMap::new();
    let (ended_tx, mut ended) = mpsc::unbounded_channel::<u64>();
    let mut running = 0usize;
    let mut app_open = true;
    while app_open || running > 0 {
        tokio::select! {
            line = app.recv(), if app_open => {
                let Some(line) = line else {
                    app_open = false;
                    // Each session's stdin ends: a stop.
                    sessions.clear();
                    continue;
                };
                match parse_line(&line) {
                    Some(HubLine::Open { session, machine, socket }) => {
                        if sessions.contains_key(&session) {
                            out(json!({"refused": session, "why": "this session is open already"}).to_string());
                            continue;
                        }
                        let Some((machine, socket)) = checked(&machine, &socket) else {
                            out(json!({"refused": session, "why": "the machine id or socket path is not one carrier supervise takes"}).to_string());
                            continue;
                        };
                        let (tx, rx) = mpsc::unbounded_channel();
                        sessions.insert(session, tx);
                        running += 1;
                        let config = make(&machine, &socket);
                        let (out, ended_tx) = (out.clone(), ended_tx.clone());
                        scope.spawn_named("carrier supervise-hub session", async move {
                            let tagged = out.clone();
                            let tagged: Out = Arc::new(move |line: String| {
                                tagged(json!({"from": session, "line": line}).to_string());
                            });
                            let code = supervise::supervise(config, rx, tagged).await;
                            out(json!({"exited": session, "code": code}).to_string());
                            let _ = ended_tx.send(session);
                        });
                    }
                    Some(HubLine::To { session, line }) => {
                        if let Some(tx) = sessions.get(&session) {
                            let _ = tx.send(line);
                        }
                    }
                    Some(HubLine::Close { session }) => {
                        sessions.remove(&session);
                    }
                    None => {}
                }
            }
            Some(session) = ended.recv() => {
                running = running.saturating_sub(1);
                // A supervisor that returned on its own (a stop line) takes no more lines.
                sessions.remove(&session);
            }
        }
    }
    let _ = scope.close(Duration::from_secs(2)).await;
    0
}

#[cfg(test)]
#[path = "supervise_hub_tests.rs"]
mod tests;
