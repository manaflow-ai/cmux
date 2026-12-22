//! Attachment visibility and read-free hold filters.

use super::*;

/// Validate the read-free `_acpmux/attach {hold:true}` shape and return its exact-kind filter.
pub(super) fn hold_attach_filter(params: &Value) -> Result<crate::hub::EventFilter, RpcError> {
    if params.get("eventStream") != Some(&Value::Bool(true)) {
        return Err(RpcError::invalid_params("hold attach requires eventStream: true"));
    }
    let kinds = params.get("kinds").and_then(Value::as_array).ok_or_else(|| {
        RpcError::invalid_params("hold attach requires kinds to be an array of exact kinds")
    })?;
    if kinds.len() > 16
        || kinds.iter().any(|kind| {
            kind.as_str().is_none_or(|kind| {
                kind.is_empty() || matches!(kind, "transcript" | "mux" | "wire" | "all")
            })
        })
    {
        return Err(RpcError::invalid_params(
            "hold attach kinds must contain at most 16 non-empty exact kinds",
        ));
    }
    for name in [
        "limit",
        "afterSeq",
        "beforeSeq",
        "maxBytes",
        "toolOutputMaxBytes",
        "joinChunks",
        "settled",
    ] {
        if params.get(name).is_some() {
            return Err(RpcError::invalid_params(format!("hold attach does not accept {name}")));
        }
    }
    crate::hub::EventFilter::parse(Some(&Value::Array(kinds.clone())))
}

/// Whether an `_acpmux/attach` opens the chat on someone's screen, so a hibernated agent wakes
/// for it (`hub/idle.rs` `wake_for`, cause `click`): it says `visible: true`, or it says nothing
/// and is no acpmux CLI (the app's pages say; cmux-tui's and the phone's opens say nothing and
/// were always opens). An acpmux CLI that says nothing is a read (`session tail`, `wait
/// --match`, a send's reply stream), not an open: on cmux NIGHTLY (2026-11-15) the tools that
/// tail lanes every few minutes woke 11 idle Chief sub-sessions and about 20 other chats each
/// pass, a Claude process each for two minutes. `acpmux attach` says `visible: true`.
pub(super) fn attach_shows(conn: &Conn, params: &Value) -> bool {
    match params.get("visible") {
        Some(Value::Bool(visible)) => *visible,
        _ => conn.declared().is_none(),
    }
}
