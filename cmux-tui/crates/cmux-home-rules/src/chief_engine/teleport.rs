//! A Chief move's step decisions and a command's text (`ChiefTeleportRunner.swift`), and what a read of the
//! home's marker changes (`ChiefTeleportModel.swift`). The processes, the dialogs and the files stay in Swift.

use crate::ops::{self, OpError};
use serde::{Deserialize, Serialize};
use serde_json::Value;

#[derive(Deserialize, Default)]
#[serde(default)]
struct OutputRequest {
    stdout: String,
    stderr: String,
}

/// A command's stdout and stderr as one text: the ones with something, joined by a line, without the
/// white space around them.
fn output_text(request: OutputRequest) -> String {
    let parts: Vec<&str> = [request.stdout.as_str(), request.stderr.as_str()]
        .into_iter()
        .filter(|part| !part.is_empty())
        .collect();
    parts.join("\n").trim().to_owned()
}

#[derive(Deserialize, Default)]
#[serde(default, rename_all = "camelCase")]
struct DryRunRequest {
    ok: bool,
    /// A person asked (a menu, the palette): the report is read and confirmed.
    interactive: bool,
    /// The person's answer to the confirmation (read only when interactive).
    confirmed: bool,
}

/// What the dry run's report leads to: `failed` (it did not pass), `declined` (the person said no) or
/// `move`.
fn dry_run(request: DryRunRequest) -> &'static str {
    if !request.ok {
        "failed"
    } else if request.interactive && !request.confirmed {
        "declined"
    } else {
        "move"
    }
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct SummaryRequest {
    moved: String,
    /// What the check on the target said (`None`: no check ran).
    reach: Option<String>,
}

/// The result a person reads: the move's text, then the target's check after a blank line.
fn summary(request: SummaryRequest) -> String {
    match request.reach {
        Some(reach) => format!("{}\n\n{reach}", request.moved),
        None => request.moved,
    }
}

#[derive(Deserialize, Default)]
#[serde(default, rename_all = "camelCase")]
struct RefreshRequest {
    /// The first read answered (its marks are the start, never an event).
    first: bool,
    /// The marks read equal the ones shown.
    unchanged: bool,
    /// The marker names another place than the one shown.
    moved: bool,
    /// An announcement exists for the change (`ChiefTeleportAnnouncement(from:to:)` is not nil).
    has_event: bool,
    /// The place read is not this Mac.
    away: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct RefreshReply {
    /// Show the marks read.
    apply: bool,
    /// Announce the change in the chat.
    announce: bool,
    /// Start the engine's `move watch` (`onMoved`).
    watch: bool,
}

/// What a read of the home's marker changes. A repeat of the shown marks changes nothing (but the first
/// read always counts); an event comes only after the first read; a Chief that went away starts the watch.
fn refresh(request: RefreshRequest) -> RefreshReply {
    let apply = request.first || !request.unchanged;
    RefreshReply {
        apply,
        announce: apply && !request.first && request.has_event,
        watch: apply && request.moved && request.away,
    }
}

pub(super) fn call(name: &str, request: &Value) -> Result<Value, OpError> {
    match name {
        "teleportOutputText" => ops::reply(&output_text(ops::parse(request)?)),
        "teleportDryRun" => ops::reply(&dry_run(ops::parse(request)?)),
        "teleportSummary" => ops::reply(&summary(ops::parse(request)?)),
        "teleportRefresh" => ops::reply(&refresh(ops::parse(request)?)),
        _ => Err(OpError::Unknown),
    }
}
