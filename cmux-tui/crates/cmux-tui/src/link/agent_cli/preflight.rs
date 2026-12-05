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
//! Output: one JSON line, `{"ok":true,"takes":true,"env_lacking"?:[...],"total_ms"}`,
//! `{"ok":true,"unasked":true,"total_ms"}` (a daemon older than the question: the move goes on
//! and its own receive answers), or `{"ok":false,"error","error_code","side","total_ms"}`
//! (exit 1). Usage exits 64.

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

/// The words a Move to Cloud of a chat the person's config keeps here stops with, before
/// anything moves.
pub(super) const STAYS_LOCAL: &str = "This chat's setup keeps it on this Mac.";

/// The words a Move to Cloud stops with when the acpmux config exists but cannot be read: the
/// rules it holds are unknown, so the chat stays (fails closed).
pub(super) const CONFIG_UNREAD: &str =
    "This chat stays on this Mac: its agent config could not be read.";

/// The `moveStaysLocal` entries and each harness profile's program, read straight from the
/// acpmux config file (no harness discovery: this runs before every Move to Cloud).
#[derive(Debug, Default, PartialEq)]
pub(super) struct StaysLocal {
    pub(super) entries: Vec<String>,
    pub(super) programs: std::collections::BTreeMap<String, String>,
}

impl StaysLocal {
    /// No file: no rules, every chat may move. A file that cannot be read or parsed, or whose
    /// `moveStaysLocal` is not a list: `Err`, and the move is refused.
    pub(super) fn read(path: &Path) -> Result<Self, String> {
        match std::fs::read_to_string(path) {
            Ok(text) => {
                let config: Value = serde_json::from_str(&text)
                    .map_err(|error| format!("parse {}: {error}", path.display()))?;
                Self::parse(&config)
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(Self::default()),
            Err(error) => Err(format!("read {}: {error}", path.display())),
        }
    }

    pub(super) fn parse(config: &Value) -> Result<Self, String> {
        let entries = match &config["moveStaysLocal"] {
            Value::Null => Vec::new(),
            Value::Array(list) => list
                .iter()
                .filter_map(Value::as_str)
                .map(str::trim)
                .filter(|entry| !entry.is_empty())
                .map(str::to_owned)
                .collect(),
            _ => return Err("moveStaysLocal is not a list".to_owned()),
        };
        let mut programs = std::collections::BTreeMap::new();
        let profiles = config.get("harnesses").or_else(|| config.get("agents"));
        for (name, profile) in profiles.and_then(Value::as_object).into_iter().flatten() {
            if let Some(program) = profile["argv"][0].as_str() {
                programs.insert(name.clone(), program.to_owned());
            }
        }
        Ok(Self { entries, programs })
    }

    /// Whether the chat whose `_acpmux/info` is `info` stays here: its harness profile is named
    /// by an entry, its profile's program's file name is one, or its route or sign-in label
    /// (`acpmux::session_status`) starts with one.
    pub(super) fn keeps(&self, info: &Value) -> bool {
        let harness = info["harness"].as_str().unwrap_or_default();
        let program = self.programs.get(harness).map(|program| {
            Path::new(program.trim()).file_name().and_then(|n| n.to_str()).unwrap_or_default()
        });
        let label = |key: &str| info[key].as_str().unwrap_or_default();
        self.entries.iter().any(|entry| {
            harness == entry
                || program == Some(entry.as_str())
                || label("route").starts_with(entry.as_str())
                || label("authSource").starts_with(entry.as_str())
        })
    }
}

/// Asks: the chat's info from the source (a chat `moveStaysLocal` keeps stops here), the machine's
/// capabilities, then the machine.
pub(super) fn ask(args: &Args) -> Result<Said, Refused> {
    let info = match source_info(&args.from, args.surface) {
        Ok(info) => info,
        Err(error) if predates(&error) => return Ok(Said::Unasked),
        Err(error) => return Err(refused("source", error)),
    };
    match StaysLocal::read(&acpmux::config::Config::path()) {
        Ok(stays) if stays.keeps(&info["info"]) => {
            let error = STAYS_LOCAL.into();
            return Err(Refused { code: "move.stays_local".into(), error, side: "source" });
        }
        Ok(_) => {}
        Err(_) => {
            let error = CONFIG_UNREAD.into();
            return Err(Refused { code: "move.config_unread".into(), error, side: "source" });
        }
    }
    let mut target = Daemon::connect(&args.to).map_err(|e| refused("target", e))?;
    let identity =
        target.call("identify", json!({}), ASK_TIMEOUT).map_err(|e| refused("target", e))?;
    let serves = super::super::machine_gate::served(&identity)
        .is_some_and(|served| served.contains(&AGENT_TRANSFER_PREFLIGHT_CAPABILITY));
    if !serves {
        return Ok(Said::Unasked);
    }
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
    let said = ask(&args);
    let total_ms = start.elapsed().as_millis();
    let (line, status) = line(said, total_ms);
    println!("{line}");
    status
}

pub(super) fn line(said: Result<Said, Refused>, total_ms: u128) -> (Value, i32) {
    match said {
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
    }
}

#[cfg(test)]
#[path = "preflight_tests.rs"]
mod tests;
