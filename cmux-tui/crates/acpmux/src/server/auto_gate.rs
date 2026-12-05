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
//! - `_acpmux/chat_move` is `set` by `mode` for the person, and for a chat's own agent the moves
//!   `chat_place::consent` allows it; any other move a person may make is asked of them in the
//!   app (`hub/move_ask.rs`), and the call answers `asked` with the ask's id.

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
    // A guest's fork of someone's shared chat lands as a new chat of the person's, in their Cloud.
    if m == method::MUX_SHARE_FORK_LAND {
        if !persons(conn) {
            return Err(conn.person_only("landing a fork of a shared chat"));
        }
        return crate::hub::share_fork_land::land(hub, params).await;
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

/// `_acpmux/chat_move`: Local, Cloud or AutoCloud for one chat, by the person or by the chat's
/// own agent within `chat_place::consent`. A move is one Auto `set` by `mode`, the store's
/// fenced handoff. A move only the person may make is asked of them in the app
/// (`hub/move_ask.rs`), never refused bare: the answer is `asked` with the ask's id, or with
/// `wait` the move's own answer once the person answered.
async fn chat_move(hub: &Arc<Hub>, conn: &Conn, params: &Value) -> Result<Value, RpcError> {
    use crate::chat_place::{Asker, Consent, Place, agent_moves_enabled, already, asked, consent};
    if params.get("asks").and_then(Value::as_bool) == Some(true) {
        let open: Vec<Value> = hub.move_asks_open().iter().map(|a| a.to_json()).collect();
        return Ok(serde_json::json!({"asks": open}));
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
    // yet, or the Cloud did not take it) is not there: asked again, it is moved, by the rules
    // for a chat set to auto.
    let machine = hub.auto_holder.get().is_some_and(|holder| holder.on_machine());
    let laptop = hub.auto_holder.get().is_some_and(|holder| !holder.on_machine());
    let waits_here = (from, to) == (Place::Cloud, Place::Cloud)
        && laptop
        && row["here"] == true
        && row.get("moving").is_none();
    // `ask`: the app relays an agent's ask for a chat no tab shows (`CloudMoveAsks`): the person
    // decides on the chat's card, even though the app's connection is theirs.
    let relayed = params.get("ask").and_then(Value::as_bool) == Some(true);
    let asker = if relayed || (!persons(conn) && conn.caller().is_none()) {
        // An agent's shell that named no chat, or an ask the app relays: the person decides.
        Asker::Unnamed
    } else if persons(conn) {
        Asker::Person
    } else {
        Asker::Agent {
            own_chat: conn.caller() == Some(s.id.as_str()),
            // On a Cloud machine the chat is there because the person sent it (`chat_place`).
            auto_cloud: machine || crate::placement::auto_cloud_on(),
            enabled: agent_moves_enabled(),
        }
    };
    let verdict = consent(if waits_here { Place::Auto } else { from }, to, asker);
    let id = s.id.to_string();
    let reason = params.get("reason").and_then(Value::as_str).unwrap_or_default();
    match verdict {
        Consent::Go => {
            let agent = !matches!(asker, Asker::Person);
            let answer = make_move(hub, &s, from, to, machine, reason, agent).await?;
            // A move made another way answers the chat's open ask.
            if let Some(open) = hub.move_asks_open().into_iter().find(|a| a.session == id) {
                hub.move_ask_settle(&open.id, answer.clone());
            }
            Ok(answer)
        }
        Consent::NeedsPerson(why) => {
            let opened = hub.move_ask_open(&id, from, to, why, reason);
            let ask = opened.ask.clone();
            tracing::info!(session = %id, ask = %ask.id, from = from.as_str(), to = to.as_str(),
                fresh = opened.fresh, why, "chat move asked of the person");
            if opened.fresh {
                // The hub owns the card's task: it ends with the person's answer or the ask's WAIT.
                let (owner, hub, s, ask) = (hub.clone(), hub.clone(), s.clone(), ask.clone());
                owner.scope.spawn_named("chat-move-ask", async move {
                    let outcome = if hub.move_ask_card(&s, &ask).await {
                        // The person's Move: their own move, from where the chat is now.
                        let row = crate::auto_session::record::AutoRecord::row_of(
                            hub.auto_record(&s).as_ref(),
                        );
                        let now = Place::of_row(&row);
                        if now == ask.to {
                            already(now, ask.to)
                        } else {
                            match make_move(&hub, &s, now, ask.to, machine, &ask.reason, false)
                                .await
                            {
                                Ok(answer) => answer,
                                Err(e) => serde_json::json!({"status": "failed", "askId": ask.id,
                                    "from": now.as_str(), "to": ask.to.as_str(), "error": e.message}),
                            }
                        }
                    } else {
                        serde_json::json!({"status": "declined", "askId": ask.id,
                            "from": ask.from.as_str(), "to": ask.to.as_str()})
                    };
                    hub.move_ask_settle(&ask.id, outcome);
                });
            }
            if params.get("wait").and_then(Value::as_bool) != Some(true) {
                return Ok(asked(&ask));
            }
            let mut outcome = opened.outcome;
            let answer = outcome.wait_for(Option::is_some).await.ok().and_then(|v| v.clone());
            let mut answer = answer.unwrap_or_else(|| {
                serde_json::json!({"status": "declined", "askId": ask.id,
                    "from": from.as_str(), "to": to.as_str()})
            });
            if let Some(o) = answer.as_object_mut() {
                o.entry("askId").or_insert(ask.id.clone().into());
            }
            Ok(answer)
        }
        Consent::Refused(why) => Err(RpcError::invalid_params(format!(
            "not moved: {why}. The person moves any chat with `{}`",
            crate::chat_place::person_command(&id, to)
        ))
        .with_data(serde_json::json!({"reason": "chat_move.not_own_chat"}))),
        Consent::Already => Ok(already(from, to)),
    }
}

/// Moves chat `s` from `from` to `to`: one Auto `set` by `mode`. `agent`: whether an agent's own
/// move (logged).
async fn make_move(
    hub: &Arc<Hub>,
    s: &Arc<crate::hub::Session>,
    from: crate::chat_place::Place,
    to: crate::chat_place::Place,
    machine: bool,
    reason: &str,
    agent: bool,
) -> Result<Value, RpcError> {
    use crate::chat_place::Place;
    let id = s.id.to_string();
    tracing::info!(session = %id, from = from.as_str(), to = to.as_str(), agent, reason, "chat move");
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
