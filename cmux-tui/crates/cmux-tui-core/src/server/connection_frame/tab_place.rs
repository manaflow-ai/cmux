//! `tab-place`: where one tab is, for a reader that names one tab.
//!
//! `{id, cmd:"tab-place", surface}` answers `{place}`: the tab's
//! `{surface, kind, workspace: {id, key, name, title}}`, each value the one `list-workspaces`
//! holds at that place for a connection that reads every tab kind, or `null` for a tab the
//! tree does not list. The phone bridge's push watch names a notification's tab with it; it
//! read the whole tree for these values (6.7 MB in a session of 1,488 workspaces, after every
//! tree event). The reply is one tab's, whatever the session holds.
//!
//! Only a local connection may ask (`tab_place.not_trusted` otherwise): the answer names a
//! workspace, and a remote device's view of the tree goes through its own gates.

use serde_json::{Value, json};

use super::super::line_value::LineValue;
use super::super::{MessageWriter, Response, send_response};
use crate::Mux;
use crate::server::remote_relay::MuxRemoteRelayExt;

pub(super) fn try_handle(
    mux: &Mux,
    client: u64,
    line: &LineValue<'_>,
    writer: &MessageWriter,
) -> Option<bool> {
    if line.cmd()? != "tab-place" {
        return None;
    }
    let object = line.object()?;
    let id = object.get("id").cloned();
    let refuse = |code: &str, error: &str| Response {
        id: id.clone(),
        ok: false,
        data: None,
        error: Some(error.to_owned()),
        error_code: Some(code.to_owned()),
        error_delivery: None,
    };
    if !mux.control_clients().is_unix(client) || mux.is_remote_client(client) {
        let refusal = refuse("tab_place.not_trusted", "tab-place is for a local connection");
        return Some(send_response(writer, refusal));
    }
    let Some(surface) = object.get("surface").and_then(Value::as_u64) else {
        let refusal =
            refuse("tab_place.bad_request", "bad request: tab-place takes surface (a number)");
        return Some(send_response(writer, refusal));
    };
    let presentation = mux.presentation_snapshot();
    let place =
        mux.with_state(|state| crate::tree_wire::tab_place_json(state, &presentation, surface));
    Some(send_response(
        writer,
        Response {
            id,
            ok: true,
            data: Some(json!({ "place": place })),
            error: None,
            error_code: None,
            error_delivery: None,
        },
    ))
}

#[cfg(all(test, unix))]
#[path = "tab_place_tests.rs"]
mod tests;
