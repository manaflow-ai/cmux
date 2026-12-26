//! Whether the app is signed in to cmux Cloud, and what `cmux chat --on cloud|vm` says when the app
//! cannot tell.

use cmux_json::JsonSet as _;
use serde_json::{Value, json};

use super::super::GlobalArgs;
use super::{app_machines, at};

/// Whether the app is signed in to cmux Cloud now, as its own machine list answers
/// (`cloud list-machines`, the first step of every start).
///
/// A list the app did not give says nothing about the sign-in: its own error is the answer, never
/// "signed out", which sent signed-in people to `cmux login`.
pub(in crate::cli) fn app_signed_in(global: &GlobalArgs) -> Result<bool, Value> {
    app_machines(global).map(|listed| lists_signed_in(&listed)).map_err(no_cloud_start_here)
}

/// The app's Cloud machine list action, the first thing every start asks.
const LIST_ACTION: &str = "cloudListMachines";

/// The app's own "no handler" answer names an internal action and nothing a person can do, so it
/// becomes the way that works. Every other error (the app is closed, busy, a timeout, a refusal
/// with its own reason) stays as it is.
///
/// The app binds an action it has no handler for to a reason that quotes the action's id, in every
/// language (`MiscHandlerStrings.cloudUnbound`): the id in the reason, not the words, is the sign.
pub(in crate::cli) fn no_cloud_start_here(mut error: Value) -> Value {
    let no_handler = at(&error, "code").as_str() == Some("unavailable")
        && error.pointer("/data/action").and_then(Value::as_str) == Some(LIST_ACTION)
        && error
            .pointer("/data/reason")
            .and_then(Value::as_str)
            .is_some_and(|reason| reason.contains(LIST_ACTION));
    if no_handler {
        error.set(
            "message",
            json!(
                "This version of cmux can't start a chat in Cloud from the command line yet. \
                 Start it here, then run `cmux chat move SESSION_ID --on cloud`."
            ),
        );
    }
    error
}

/// Whether the app's machine list is a signed-in account's.
pub(in crate::cli) fn lists_signed_in(listed: &Value) -> bool {
    listed.pointer("/account/signed_in") != Some(&Value::Bool(false))
}

#[cfg(test)]
#[path = "sign_in_tests.rs"]
mod tests;
