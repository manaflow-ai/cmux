//! `attach-surface` of a terminal that was closed (Aziz's NIGHTLY, 2026-12-06):
//! the app had stopped hearing the daemon's events, so the views of tabs the
//! daemon had closed re-attached every few seconds for good. Each attempt was
//! refused with the text "unknown surface N" and no `error_code`, the same
//! reply a view gets while a daemon is not ready, so the view could not tell
//! "this terminal no longer exists" from "ask again" and its pane said "Still
//! starting. The session is not answering."
//!
//! The refusal now carries `surface.not_found` when the daemon has neither a
//! runtime nor a tab for the surface (a closed tab whose terminal the reaper
//! ended). A surface whose tab is still placed keeps the reply without a
//! code: its shell can start again.
//!
//! test-category: guard why=a definite attach refusal must stay distinguishable from a transient one

use super::*;
use crate::server::MuxClientRegistryExt as _;

/// The reply to one `attach-surface` line of a new connection (a stream's
/// events come before it and are skipped).
fn attach_reply(mux: &Arc<Mux>, surface: SurfaceId) -> Value {
    let (writer, outbound) = captured_writer();
    let client = mux.control_clients().register(ClientTransport::Unix, writer.clone());
    handle_message(
        mux,
        client,
        &json!({"id": 7, "cmd": "attach-surface", "surface": surface}).to_string(),
        &writer,
    );
    let reply = loop {
        let message = pop_json(&outbound);
        if message["id"] == 7 {
            break message;
        }
    };
    disconnect_client(mux, client, false);
    reply
}

#[test]
fn attaching_a_closed_terminal_is_refused_as_not_found() {
    let mux = test_mux();
    let kept = mux.new_workspace(None, Some((80, 24))).unwrap();
    let closed = mux.new_tab(None, None, Some((80, 24))).unwrap();
    let terminal =
        mux.resource_terminal_host_identity(&closed).expect("a hosted terminal").terminal_id;
    assert!(mux.close_surface(closed.id).unwrap());
    // A closed tab's terminal runs on for its reap grace (the tab can be reopened), then ends.
    let reaped = mux.reap_unplaced_terminal(&terminal).unwrap();
    assert!(
        mux.surface(closed.id).is_none_or(|surface| surface.is_dead()),
        "the closed tab's terminal still runs: {reaped:?}"
    );

    let reply = attach_reply(&mux, closed.id);
    assert_eq!(reply["id"], 7, "{reply}");
    assert_eq!(reply["ok"], false, "{reply}");
    assert_eq!(reply["error_code"], responses::SURFACE_NOT_FOUND_CODE, "{reply}");
    // The text older clients and the request log read is unchanged.
    assert_eq!(reply["error"], format!("unknown surface {}", closed.id), "{reply}");
    // Asking again gets the same answer: the refusal is not a state that passes.
    assert_eq!(attach_reply(&mux, closed.id)["error_code"], responses::SURFACE_NOT_FOUND_CODE);
    // A surface this daemon never had is as definite.
    assert_eq!(attach_reply(&mux, 999_999)["error_code"], responses::SURFACE_NOT_FOUND_CODE);

    // The terminal beside it still attaches.
    let reply = attach_reply(&mux, kept.id);
    assert_eq!(reply["ok"], true, "{reply}");
    mux.shutdown();
}

/// A surface without a live runtime whose tab is still in the layout (a shell
/// that ended and was kept, a parked tab whose start outlasted the wake wait)
/// is not gone: the refusal has no code, and a view keeps re-attaching.
#[test]
fn a_placed_surface_without_a_runtime_is_refused_without_the_code() {
    let placed = responses::unknown_surface(12, true);
    assert_eq!(placed.to_string(), "unknown surface 12");
    assert_eq!(response_error_code(&placed), None);

    let gone = responses::unknown_surface(12, false);
    assert_eq!(gone.to_string(), "unknown surface 12");
    assert_eq!(response_error_code(&gone).as_deref(), Some(responses::SURFACE_NOT_FOUND_CODE));
    // Under a caller's context too (`with_context` on a resource path).
    let wrapped = gone.context("attach view");
    assert_eq!(response_error_code(&wrapped).as_deref(), Some(responses::SURFACE_NOT_FOUND_CODE));
}
