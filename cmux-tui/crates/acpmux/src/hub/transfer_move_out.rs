//! A `move_out` asked of the chat's holder over the pair's `TransferSource` circuit, before the
//! hub's control queue (`transfer_pull.rs` `transfer_hub_move_out`).
//!
//! Through the hub the ask is two relayed legs, and the holder's relay inbox takes it on its next
//! poll (at least `min_poll_gap`, 1 s, apart): the return move of the 2026-12-01 06:48Z
//! session-move probe spent about 2.8 s of its 8421 ms before the holder's move began
//! (`totalMs` 5655). The asker already holds a circuit to the holder: the outbound move's page
//! server warmed it (`transfer_service.rs` `warm_return`). The ask rides it as one request,
//! `moveOut`, and its answer is the row the hub path would carry.
//!
//! The holder grants it exactly as its relay hook grants the hub's `move_out`: an entry of its
//! `meshRelay.controlFrom` that lists `move` for the person's own machines (`sameUser`), and a
//! person recorded here. The circuit's gate already proved the dialer's key and that the hub's
//! book lists it as one of this person's machines (`ConfiguredTransferGate::admit`), which is
//! what the hub's stamp proves on the relay path.
//!
//! An answer refused before the holder took it (an older holder's `method_not_found` or
//! `not_yours`, no grant, a bad body) or a circuit that could not be opened goes to the hub as
//! before. A request sent and never answered is never asked again over the hub: the holder may
//! have started the move, and a second ask would race it.

use super::transfer_pull::TransferDial;
use super::*;

/// The circuit method of the ask.
pub const MOVE_OUT_METHOD: &str = "moveOut";

/// How long the circuit's dial may take before the hub is asked instead. A warm circuit opens a
/// stream at once; a cold one is a full dial, which the hub path's own legs about match.
// timeout: a dial past this falls back to the hub path, so it bounds only the fast route, never the move
pub const DIAL_WAIT: std::time::Duration = std::time::Duration::from_secs(3);

/// What the circuit did with one ask.
#[derive(Debug)]
pub enum Asked {
    /// The holder's row.
    Answered(Value),
    /// Not taken: ask the hub. Carries why, for the log.
    ToHub(String),
    /// Sent and not answered: the move's state is unknown.
    Unknown(RpcError),
}

/// Asks `holder` for `body` (the `move_out` control body, `version` and all) over a circuit
/// `dial` opens, waiting `wait` for the row.
pub async fn ask(
    dial: &dyn TransferDial,
    holder: &str,
    body: &Value,
    wait: std::time::Duration,
) -> Asked {
    let mut pages = match tokio::time::timeout(DIAL_WAIT, dial.open(holder)).await {
        Ok(Ok(pages)) => pages,
        Ok(Err(e)) => return Asked::ToHub(format!("no circuit: {e}")),
        Err(_) => return Asked::ToHub(format!("no circuit within {DIAL_WAIT:?}")),
    };
    classify(pages.call_within(MOVE_OUT_METHOD, body.clone(), wait).await)
}

/// A circuit answer as [`Asked`]: the page source's own failures (`transfer.unreachable`,
/// `transfer.read`) mean the request may have reached the holder.
fn classify(answered: Result<Value, RpcError>) -> Asked {
    match answered {
        Ok(row) => Asked::Answered(row),
        Err(e)
            if e.message.starts_with("transfer.unreachable")
                || e.message.starts_with("transfer.read") =>
        {
            Asked::Unknown(
                super::transfer_pull::pull_error(
                    "unknown",
                    format!(
                        "the holder did not answer the move_out over its circuit: {}",
                        e.message
                    ),
                )
                .with_data(json!({"unknown": true})),
            )
        }
        Err(e) => Asked::ToHub(e.message),
    }
}

/// The holder's side: whether this machine's relay grants `move` to the person's own machines,
/// as its relay hook would for the hub's `move_out` (`server/mesh_relay.rs`).
pub async fn granted(hub: &Hub, from: &str) -> bool {
    let Some(relay) = hub.config.read().await.mesh_relay.clone() else { return false };
    let mut entries = relay.control_from;
    if relay.credential.as_deref() == Some("join") {
        crate::mesh_relay_config::upgrade_join_entries(&mut entries);
    }
    let Some(own) = crate::machine_record::machine_user_id().filter(|u| !u.is_empty()) else {
        return false;
    };
    granted_by(&entries, from, &own)
}

/// [`granted`] of `entries`: the dialer is this person's (the circuit's gate proved that), so it
/// is asked as a sender stamped with the person `own` and its key `from`.
pub fn granted_by(
    entries: &[crate::mesh_relay_config::MeshControlFrom],
    from: &str,
    own: &str,
) -> bool {
    let sender = crate::mesh::Sender {
        daemon_id: Some(from.to_owned()),
        user: Some(own.to_owned()),
        ..Default::default()
    };
    crate::mesh_relay_config::control_cap(
        entries,
        &sender,
        Some(own),
        crate::mesh_relay_config::MOVE_OUT_OP,
    )
    .is_some()
}

/// The holder's answer to `moveOut` from the circuit's proven `from`, whose host the hub's book
/// names `host`: the move's row, as the relay path's `move_out` answers it.
#[cfg(feature = "hub-carrier")]
pub async fn answer(hub: &Arc<Hub>, from: &str, params: Value) -> Result<Value, RpcError> {
    if !granted(hub, from).await {
        return Err(RpcError::new(-32001, "mesh.control_not_allowed"));
    }
    let host = hub.mesh_book_machine(from);
    answer_granted(hub, from, host.as_deref(), params).await
}

/// [`answer`] past its grant.
pub async fn answer_granted(
    hub: &Arc<Hub>,
    from: &str,
    host: Option<&str>,
    params: Value,
) -> Result<Value, RpcError> {
    if params.get("version").and_then(Value::as_u64) != Some(1) {
        return Err(RpcError::invalid_params(super::transfer_pull::OLD_VERSION_REFUSAL));
    }
    let mut args = crate::mesh_control::MoveOutParams::parse(params, "version")
        .map_err(RpcError::invalid_params)?;
    // The asker's own key, as the hub's stamp names it on the relay path.
    let sender = if args.to.eq_ignore_ascii_case("local") {
        args.to = from.to_owned();
        Some(crate::server::mesh_relay::local_move_target(from, host))
    } else {
        None
    };
    crate::cli::run::session_move::move_out(hub, args, sender)
        .await
        .map_err(|e| super::transfer_pull::pull_error("move_out", format!("{e:#}")))
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "transfer_move_out_tests.rs"]
mod tests;

/// The holder asked first over the pair's circuit, from `transfer_hub_move_out`: `None` sends
/// the ask to the hub as before (an older or refusing holder, or no circuit in time).
pub async fn first(
    hub: &Hub,
    source: &str,
    body: &Value,
    wait: std::time::Duration,
) -> Option<Result<Value, RpcError>> {
    let dial = hub.transfer_dial()?;
    match ask(dial.as_ref(), source, body, wait).await {
        Asked::Answered(row) => Some(Ok(row)),
        Asked::Unknown(e) => Some(Err(e)),
        Asked::ToHub(why) => {
            tracing::debug!(holder = source, "move_out: asked through the hub: {why}");
            None
        }
    }
}
