//! The Chief registry actions' checks (`HomeChiefRegistryActions.swift`), the owner's process environment
//! (`ChiefConversationOwner.ownerEnvironment`) and the brain's answer to an `engine set computer` line
//! (`HomeChiefLocalEngine.setComputer`). The socket and the process stay in Swift.

use crate::ops::{self, OpError};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;

/// The longest Chief or agent id taken.
pub const MAXIMUM_ID: usize = 128;

/// What the brain says when it refuses a computer without a message of its own.
pub const COMPUTER_REFUSAL: &str = "The Chief did not take this computer.";

/// Swift's `trimmingCharacters(in: .whitespacesAndNewlines)`: Unicode white space.
fn trimmed(text: &str) -> &str {
    text.trim()
}

/// A Chief or agent id as the owner and Home's routes take it (`[A-Za-z0-9_-]+`, 128 at most), trimmed;
/// `None` otherwise.
pub fn id(text: Option<&str>) -> Option<String> {
    let id = trimmed(text?);
    let fits = !id.is_empty()
        && id.chars().count() <= MAXIMUM_ID
        && id.chars().all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-');
    fits.then(|| id.to_owned())
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct TextRequest {
    text: Option<String>,
}

/// The model a person typed, trimmed; `None` when nothing is left.
pub fn model(text: Option<&str>) -> Option<String> {
    let model = trimmed(text.unwrap_or_default());
    (!model.is_empty()).then(|| model.to_owned())
}

/// The effort picked (as picked, not trimmed); `None` when it is empty.
pub fn effort(text: Option<&str>) -> Option<String> {
    text.filter(|effort| !effort.is_empty()).map(str::to_owned)
}

#[derive(Deserialize, Default)]
#[serde(default, rename_all = "camelCase")]
struct EnvironmentRequest {
    /// The app's process environment.
    process: BTreeMap<String, String>,
    /// The Chief home's mux home.
    mux_home: String,
    /// The Chiefs' brains the owner runs (`brainsValue`); `None` leaves none in the environment.
    brains: Option<String>,
}

const TOOLS_SOCKET_KEY: &str = "CMUX_TUI_CHIEF_TOOLS_SOCKET";
const BRAINS_KEY: &str = "CMUX_TUI_CHIEF_BRAINS";

/// The owner's environment: the app's, plus the brain host's tools socket under the mux home and the
/// brains value (removed, not left from the app's own, when there is none).
fn owner_environment(request: EnvironmentRequest) -> BTreeMap<String, String> {
    let mut environment = request.process;
    let base = request.mux_home.trim_end_matches('/');
    environment.insert(TOOLS_SOCKET_KEY.to_owned(), format!("{base}/optchat/tools.sock"));
    match request.brains {
        Some(brains) => environment.insert(BRAINS_KEY.to_owned(), brains),
        None => environment.remove(BRAINS_KEY),
    };
    environment
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct RouteRequest {
    /// The set's fields: a key with `null` clears it.
    fields: BTreeMap<String, Option<String>>,
}

#[derive(Serialize)]
struct RouteReply {
    /// The set is one `computer` field, which goes to the brain's tools socket.
    computer: bool,
    /// The value that line sends (`default` clears it).
    value: String,
}

/// Whether a set is the lone `computer` field, which the daemon's catalog has no field for, and its value.
fn computer_route(request: RouteRequest) -> RouteReply {
    let only = request.fields.len() == 1;
    let value = request.fields.get("computer");
    RouteReply {
        computer: only && value.is_some(),
        value: value.cloned().flatten().unwrap_or_else(|| "default".to_owned()),
    }
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct ReplyRequest {
    /// What the brain wrote back (up to its newline); `None`: it did not answer.
    reply: Option<String>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct ReplyReply {
    /// `took`, `refused` or `silent`.
    outcome: &'static str,
    /// The refusal's words (`refused` only).
    message: Option<String>,
}

/// The brain's answer to the computer line: a JSON object without `error` took it, one with `error` refused
/// it (in its own `message` when it has one), anything else counts as no answer.
fn computer_reply(request: ReplyRequest) -> ReplyReply {
    let silent = ReplyReply { outcome: "silent", message: None };
    let Some(Ok(Value::Object(answer))) =
        request.reply.as_deref().map(|text| serde_json::from_str::<Value>(text.trim()))
    else {
        return silent;
    };
    let Some(error) = answer.get("error").and_then(Value::as_object) else {
        return ReplyReply { outcome: "took", message: None };
    };
    let message = error
        .get("message")
        .and_then(Value::as_str)
        .map_or_else(|| COMPUTER_REFUSAL.to_owned(), str::to_owned);
    ReplyReply { outcome: "refused", message: Some(message) }
}

pub(super) fn call(name: &str, request: &Value) -> Result<Value, OpError> {
    match name {
        "registryId" => ops::reply(&id(ops::parse::<TextRequest>(request)?.text.as_deref())),
        "registryModel" => ops::reply(&model(ops::parse::<TextRequest>(request)?.text.as_deref())),
        "registryEffort" => {
            ops::reply(&effort(ops::parse::<TextRequest>(request)?.text.as_deref()))
        }
        "ownerEnvironment" => ops::reply(&owner_environment(ops::parse(request)?)),
        "computerRoute" => ops::reply(&computer_route(ops::parse(request)?)),
        "computerReply" => ops::reply(&computer_reply(ops::parse(request)?)),
        _ => Err(OpError::Unknown),
    }
}
