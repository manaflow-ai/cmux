//! `cmux link agent preflight --from-socket LOCAL --surface ID --to-socket MACHINE
//! [--vm-kind KIND]`: whether the machine would take tab `ID`'s chat, asked before anything
//! of a Move to Cloud runs (no machine update, no folder copy, no freeze). It reads the chat's
//! `_acpmux/info` from the source (`agent-transfer-info`), builds the manifest `acpmux session
//! move --dry-run` asks with (`acpmux::transfer_preflight::manifest`), and sends it to the
//! machine's `agent-transfer-preflight`, which answers with `transfer_receive`'s own check. A
//! refusal comes back with the machine's own code and words, so the app says why in about a
//! second instead of after the copy (Leo, 2026-12-03: "it is taking 40+ seconds with nothing
//! happening").
//!
//! Output: one JSON line, `{"ok":true,"takes":true,"env_lacking"?:[...],"agent"?,"total_ms"}`,
//! `{"ok":true,"unasked":true,"agent"?,"total_ms"}` (a daemon older than the question: the move
//! goes on and its own receive answers), or `{"ok":false,"error","error_code","side","total_ms"}`
//! (exit 1). Usage exits 64.
//!
//! `agent`: the agent the chat runs, as this Mac's acpmux reports it (its `_acpmux/info` family,
//! else its harness). The app picks the login the move carries by it: a chat started from the CLI
//! records no harness on its tab, and the app read that as Claude, so a Codex chat carried a
//! Claude login the machine refused ("this credential does not serve this chat's agent",
//! 2026-12-05).

use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use cmux_json::JsonSet as _;
use cmux_tui_core::server::agent_transfer::AGENT_TRANSFER_PREFLIGHT_CAPABILITY;
use serde_json::{Value, json};

use super::daemon::{CallError, Daemon};

pub(super) const USAGE: &str = "usage: cmux link agent preflight --from-socket LOCAL_DAEMON_SOCKET \
--surface SURFACE_ID --to-socket REMOTE_CONNECT_SOCKET [--vm-kind KIND]";

/// Each call's bound: every one is a read of the daemon's own memory or its acpmux config, so a
/// daemon silent this long is reported unreachable and the move goes on to its own checks.
const ASK_TIMEOUT: Duration = Duration::from_secs(10);

pub(super) struct Args {
    from: PathBuf,
    surface: u64,
    to: PathBuf,
    vm_kind: Option<String>,
}

pub(super) fn parse(args: &[String]) -> Option<Args> {
    let (mut from, mut surface, mut to, mut vm_kind) = (None, None, None, None);
    let mut rest = args.iter();
    while let Some(arg) = rest.next() {
        match arg.as_str() {
            "--from-socket" => from = Some(PathBuf::from(rest.next()?)),
            "--surface" => surface = Some(rest.next()?.parse::<u64>().ok()?),
            "--to-socket" => to = Some(PathBuf::from(rest.next()?)),
            "--vm-kind" => vm_kind = Some(rest.next()?.clone()),
            _ => return None,
        }
    }
    Some(Args { from: from?, surface: surface?, to: to?, vm_kind })
}

/// What the machine said.
#[derive(Debug, PartialEq)]
pub(super) enum Said {
    Takes { lacking: Vec<String> },
    Unasked,
}

/// A refusal or an unanswered call: its code, words and side.
#[derive(Debug, PartialEq)]
pub(super) struct Refused {
    pub(super) code: String,
    pub(super) error: String,
    pub(super) side: &'static str,
}

fn refused(side: &'static str, error: CallError) -> Refused {
    match error {
        CallError::Refused { code, message, .. } => Refused { code, error: message, side },
        CallError::Lost(message) => {
            Refused { code: format!("{side}_unreachable"), error: message, side }
        }
    }
}

/// Whether a daemon's refusal says it does not know the verb (it predates
/// `agent-transfer-preflight-v1`): an unknown `agent-transfer-*` verb is a bad request there.
fn predates(error: &CallError) -> bool {
    matches!(error, CallError::Refused { code, .. } if code == "agent_transfer.bad_request")
}

/// Asks: the chat's info from the source, then the machine's capabilities and the machine. Also
/// answers the chat's agent whenever the source told it, whatever the machine said.
pub(super) fn ask(args: &Args) -> (Result<Said, Refused>, Option<String>) {
    let info = source_info(&args.from, args.surface);
    let agent = info.as_ref().ok().and_then(|info| agent(&info["info"]));
    (verdict(args, info), agent)
}

/// The agent the chat's `_acpmux/info` names: its family, else its harness.
pub(super) fn agent(info: &Value) -> Option<String> {
    ["family", "harness"]
        .iter()
        .find_map(|key| info.get(*key).and_then(Value::as_str).filter(|value| !value.is_empty()))
        .map(str::to_owned)
}

fn verdict(args: &Args, info: Result<Value, CallError>) -> Result<Said, Refused> {
    let mut target = Daemon::connect(&args.to).map_err(|e| refused("target", e))?;
    let identity =
        target.call("identify", json!({}), ASK_TIMEOUT).map_err(|e| refused("target", e))?;
    let serves = super::super::machine_gate::served(&identity)
        .is_some_and(|served| served.contains(&AGENT_TRANSFER_PREFLIGHT_CAPABILITY));
    if !serves {
        return Ok(Said::Unasked);
    }
    let info = match info {
        Ok(info) => info,
        Err(error) if predates(&error) => return Ok(Said::Unasked),
        Err(error) => return Err(refused("source", error)),
    };
    let session = info["session"].as_str().unwrap_or_default();
    let manifest = acpmux::transfer_preflight::manifest(session, &info["info"]);
    let mut params = json!({"manifest": manifest});
    if let Some(kind) = &args.vm_kind {
        params.set("vm_kind", json!(kind));
    }
    match target.call("agent-transfer-preflight", params, ASK_TIMEOUT) {
        Ok(answer) if answer["unasked"] == json!(true) => Ok(Said::Unasked),
        Ok(answer) => Ok(Said::Takes { lacking: lacking(&answer) }),
        Err(error) if predates(&error) => Ok(Said::Unasked),
        Err(error) => Err(refused("target", error)),
    }
}

fn source_info(from: &Path, surface: u64) -> Result<Value, CallError> {
    super::daemon::call_once(from, "agent-transfer-info", json!({"surface": surface}), ASK_TIMEOUT)
}

fn lacking(answer: &Value) -> Vec<String> {
    answer["env_lacking"]
        .as_array()
        .map(|names| names.iter().filter_map(Value::as_str).map(str::to_owned).collect())
        .unwrap_or_default()
}

/// The command: one JSON line, exit 0, 1 or 64.
pub(super) fn run(args: &[String]) -> i32 {
    if args.iter().any(|arg| matches!(arg.as_str(), "-h" | "--help")) {
        println!("{USAGE}");
        return 0;
    }
    let Some(args) = parse(args) else {
        eprintln!("{USAGE}");
        return 64;
    };
    let start = Instant::now();
    let (said, agent) = ask(&args);
    let total_ms = start.elapsed().as_millis();
    let (line, status) = line(said, agent.as_deref(), total_ms);
    println!("{line}");
    status
}

pub(super) fn line(
    said: Result<Said, Refused>,
    agent: Option<&str>,
    total_ms: u128,
) -> (Value, i32) {
    let (mut line, status) = match said {
        Ok(Said::Takes { lacking }) => {
            let mut line = json!({"ok": true, "takes": true, "total_ms": total_ms});
            if !lacking.is_empty() {
                line.set("env_lacking", json!(lacking));
            }
            (line, 0)
        }
        Ok(Said::Unasked) => (json!({"ok": true, "unasked": true, "total_ms": total_ms}), 0),
        Err(Refused { code, error, side }) => (
            json!({"ok": false, "error": error, "error_code": code, "side": side,
                   "total_ms": total_ms}),
            1,
        ),
    };
    if let Some(agent) = agent.filter(|_| status == 0) {
        line.set("agent", json!(agent));
    }
    (line, status)
}

#[cfg(test)]
#[path = "preflight_tests.rs"]
mod tests;

/// The receive refusals of a rule a newer acpmux changed: an older target that gives one may take
/// the chat once it runs this client's build (`transfer.harness`: a chat on a custom profile lands
/// on the target's profile for the same agent since cmux#73327).
const RULE_REFUSALS: [&str; 2] = ["transfer.harness:", "transfer.schema:"];

impl super::Failed {
    /// [`Self::judged_by_age`] by whether the daemon at `to` runs an older build than this client.
    pub(super) fn judged_against(self, to: &Path) -> Self {
        self.judged_by_age(|| super::super::machine_gate::older(to))
    }

    /// A target's refusal of the chat by a rule a newer acpmux changed ([`RULE_REFUSALS`]), from a
    /// target `older` than this client: the machine is outdated, so the app updates it to its own
    /// build and moves again (`CloudMove.updatingFirst`) instead of showing the old rule. Leo
    /// 2026-12-03, after cmux#73327 shipped: his chat on a custom Claude profile was still refused
    /// (`transfer.harness`) by a new Cloud machine whose image baked a build from before it, and
    /// whose updater's staged rollout had not reached it. `older` is asked only for such a refusal.
    pub(super) fn judged_by_age(self, older: impl FnOnce() -> bool) -> Self {
        let ruled = RULE_REFUSALS.iter().any(|code| self.error.contains(code));
        if self.code == super::super::machine_gate::OUTDATED || !ruled || !older() {
            return self;
        }
        let mut failed = Self::new(
            super::super::machine_gate::OUTDATED,
            format!(
                "the machine runs an older cmux-tui that refused this chat ({}); update it",
                self.error
            ),
        );
        failed.side = Some("target");
        failed
    }
}
