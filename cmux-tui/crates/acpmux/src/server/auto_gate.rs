//! Who may call the daemon's Auto methods (`auto_session/surface.rs`).
//!
//! The chat's own machine switches Auto, moves the chat and settles its kept changes, so none of
//! the four is served to a remote connection or a peer. On this machine they are the person's:
//!
//! - `set` copies the chat and its folder to the Cloud (the setting is the person's to turn on),
//!   `move` stops the chat's turn and changes the machine it runs on, and `leftover` with `apply`
//!   or `discard` changes the folder or deletes the kept changes. All three need the person: the
//!   app's pane, a connection that proved it is the person, or the local socket with no agent
//!   behind it. This is the line `_acpmux/set_turn_cap` draws.
//! - `wake` stops every Auto chat's processes until the store answers, so an agent's connection
//!   never sends it.
//! - `leftover` with `show` only reads, and any local connection may; so does `transcript`.
//! - `_acpmux/chat_move` is `set` by `mode` for anyone on this machine: the person or any agent,
//!   for any chat (`chat_place.rs`). The move's log line names who asked and why.

use std::sync::Arc;

use serde_json::Value;

use super::requests::person_asks;
use super::{Conn, Origin, session_key};
use crate::auto_session::surface::Ask;
use crate::hub::Hub;
use crate::rpc::{RpcError, method};

/// The person asks on `conn`, or nobody can tell: the local socket with no agent behind it (the
/// person's own terminal, a script of theirs).
fn persons(conn: &Conn) -> bool {
    person_asks(conn) || (conn.origin == Origin::Local && !conn.agent_side())
}

/// One of `_acpmux/auto_session/set`, `move`, `leftover` and `wake`, for `conn`.
pub(super) async fn request(
    hub: &Arc<Hub>,
    conn: &Conn,
    m: &str,
    params: &Value,
) -> Result<Value, RpcError> {
    if conn.origin.web_class() {
        return Err(RpcError::method_not_found(&format!(
            "{m} (not served to a remote WebSocket connection or a peer)"
        )));
    }
    if m == method::MUX_AUTO_SESSION_WAKE {
        if conn.agent_side() {
            return Err(conn.person_only("telling the daemon that this machine woke"));
        }
        return Ok(crate::auto_session::surface::wake(hub));
    }
    if m == method::MUX_AUTO_SESSION_TRANSCRIPT {
        let s = hub.resolve(session_key(params)?)?;
        return crate::auto_session::surface::transcript(hub, &s, params);
    }
    if m == method::MUX_CHAT_MOVE {
        return chat_move(hub, conn, params).await;
    }
    let (ask, what) = match m {
        method::MUX_AUTO_SESSION_SET => (Ask::Set, "switching Auto mode"),
        method::MUX_AUTO_SESSION_MOVE => (Ask::Move, "moving a chat"),
        _ => (Ask::Leftover, "settling a chat's kept changes"),
    };
    let reads =
        ask == Ask::Leftover && params.get("action").and_then(Value::as_str) == Some("show");
    if !reads && !persons(conn) {
        return Err(conn.person_only(what));
    }
    let s = hub.resolve(session_key(params)?)?;
    crate::auto_session::surface::chat(hub, &s, params, ask).await
}

/// `_acpmux/chat_move`: Local, Cloud or AutoCloud for one chat, by the person or any agent on
/// this machine, for any chat (`chat_place.rs`). A move is one Auto `set` by `mode`, the store's
/// fenced handoff.
async fn chat_move(hub: &Arc<Hub>, conn: &Conn, params: &Value) -> Result<Value, RpcError> {
    use crate::chat_place::{Place, already};
    // No move is asked of anyone any more: an app that still lists open asks gets none.
    if params.get("asks").and_then(Value::as_bool) == Some(true) {
        return Ok(serde_json::json!({"asks": []}));
    }
    let word = params.get("on").and_then(Value::as_str).unwrap_or_default();
    let to = Place::parse(word).ok_or_else(|| {
        RpcError::invalid_params(format!("on must be local or cloud (got {word:?})"))
    })?;
    let s = hub.resolve(session_key(params)?)?;
    let row = crate::auto_session::record::AutoRecord::row_of(hub.auto_record(&s).as_ref());
    let from = Place::of_row(&row);
    // labs.autoCloud gate (AutoCloud not ready for launch): no move to AutoCloud from this Mac.
    // A Cloud machine has no copy of the person's settings, so it keeps its own rules.
    let on_machine = hub.auto_holder.get().is_some_and(|holder| holder.on_machine());
    if to == Place::Auto && !on_machine && !crate::placement::labs_auto_cloud_on() {
        return Err(RpcError::invalid_params(crate::placement::LABS_AUTO_CLOUD_OFF));
    }
    // A chat kept in the Cloud that runs on this Mac with no move under way (it has not gone
    // yet, or the Cloud did not take it) is not there: asked again, it is moved.
    let machine = on_machine;
    let laptop = hub.auto_holder.get().is_some_and(|holder| !holder.on_machine());
    let waits_here = (from, to) == (Place::Cloud, Place::Cloud)
        && laptop
        && row["here"] == true
        && row.get("moving").is_none();
    if from == to && !waits_here {
        return Ok(already(from, to));
    }
    let reason = params.get("reason").and_then(Value::as_str).unwrap_or_default();
    // Who asked, for the log: the person, or the agent's chat (none for an agent's shell that
    // named no chat).
    let agent = (!persons(conn)).then(|| conn.caller().unwrap_or("agent"));
    make_move(hub, &s, from, to, machine, reason, agent).await
}

/// Moves chat `s` from `from` to `to`: one Auto `set` by `mode`. `agent`: the asking agent's chat
/// (`agent` for a shell that named none), or none for the person; logged with `reason`.
async fn make_move(
    hub: &Arc<Hub>,
    s: &Arc<crate::hub::Session>,
    from: crate::chat_place::Place,
    to: crate::chat_place::Place,
    machine: bool,
    reason: &str,
    agent: Option<&str>,
) -> Result<Value, RpcError> {
    use crate::chat_place::Place;
    let id = s.id.to_string();
    let by = agent.unwrap_or("person");
    tracing::info!(session = %id, from = from.as_str(), to = to.as_str(), by, reason, "chat move");
    // By `mode` (`surface.rs`): `cloud` moves the chat there now, and `local` brings a
    // chat the Cloud has home before Auto goes off.
    let set = to.set_params(&id);
    let mut answer = crate::auto_session::surface::chat(hub, s, &set, Ask::Set).await?;
    // The answer says what the chat's row says: `moving` while it is on its way, and
    // never `moved` for a chat whose setting did not change.
    let row = answer.get("autoSession").unwrap_or(&Value::Null);
    let reads = Place::of_row(row);
    // A Cloud machine brings a chat home as an Auto chat: the laptop notes "this Mac
    // only" once it is there (`runtime/moves.rs`).
    let home = machine && to == Place::Local && row["moving"] == "local";
    if reads != to && !home {
        let (reads, to) = (reads.as_str(), to.as_str());
        let why = format!("this chat was not moved to {to}: it is still set to {reads}");
        return Err(RpcError::internal(why));
    }
    let status = if row.get("moving").is_some() { "moving" } else { "moved" };
    if let Some(o) = answer.as_object_mut() {
        o.insert("status".into(), status.into());
        o.insert("from".into(), from.as_str().into());
        o.insert("to".into(), to.as_str().into());
        if home {
            let note = "on its way to the Mac, where it runs as auto; `cmux chat move \
                        --on local` there keeps it on the Mac only";
            o.insert("note".into(), note.into());
        }
    }
    Ok(answer)
}
