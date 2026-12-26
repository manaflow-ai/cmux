//! `_acpmux/machine_routes` and `_acpmux/machine_route_probe` (`machine_routes.rs`): the app's
//! read of the person's other machines it can open a workspace on, and New Workspace's first
//! ask. This machine's own socket only (the app, or the person's own CLI): a route is a way into
//! another machine's session, so no paired device, web page or peer gets one.

use std::sync::Arc;

use serde_json::{Value, json};

use super::{Conn, Origin};
use crate::hub::Hub;
use crate::no_panic::JsonExt as _;
use crate::rpc::{RpcError, method};

/// The route methods: `None` for every other method.
pub(super) async fn dispatch(
    hub: &Arc<Hub>,
    conn: &Conn,
    m: &str,
    params: &Value,
) -> Option<Result<Value, RpcError>> {
    if !matches!(
        m,
        method::MUX_MACHINE_ROUTES | method::MUX_MACHINE_ROUTE_PROBE | method::MUX_MACHINE_ECHO
    ) {
        return None;
    }
    if conn.origin != Origin::Local || conn.origin.web_class() {
        return Some(Err(RpcError::method_not_found(&format!("{m} (local socket only)"))));
    }
    Some(match m {
        method::MUX_MACHINE_ROUTES => {
            Ok(routes(hub, params.get("machine").and_then(Value::as_str)).await)
        }
        method::MUX_MACHINE_ECHO => echo(hub, params).await,
        _ => probe(hub, params).await,
    })
}

/// Every route, and with `asked` (a `daemonId`, a host, or a saved peer's name) the ones it
/// names that an ssh peer of the same name hides from the app's list too. A saved peer names a
/// machine only by the hub key its config names (`hubId`), and the row says so (`savedAs`).
async fn routes(hub: &Arc<Hub>, asked: Option<&str>) -> Value {
    let all = hub.mesh_book_machines();
    let mut machines = hub.mesh_book_route_machines();
    let saved: Vec<(String, String)> =
        asked.into_iter().flat_map(|asked| hub.hub_ids_of_peers_named(asked)).collect();
    if let Some(asked) = asked {
        for row in named(&all, &saved, asked) {
            if !machines.contains(&row) {
                machines.push(row);
            }
        }
    }
    let daemon_socket = crate::config::socket_path();
    let mut listed = hub.machine_routes.reconcile(hub, &daemon_socket, &machines, &all).await;
    let places = hub.mesh_book_machine_rows();
    for row in &mut listed {
        let place = places.iter().find(|place| place.get("daemonId") == row.get("daemonId"));
        row.set("where", json!(place.and_then(|place| place.get("where"))));
        let key = row.get("daemonId").and_then(Value::as_str).unwrap_or_default();
        let names: Vec<&String> =
            saved.iter().filter(|(_, id)| id == key).map(|(name, _)| name).collect();
        if !names.is_empty() {
            row.set("savedAs", json!(names));
        }
    }
    let carrier = hub.hub_carrier.get();
    // Why this machine is unreachable through the carrier while it cannot heal on its own
    // (`credential-unavailable`), and the action; null while it registers or is registered.
    let reason = carrier.as_ref().and_then(|c| c.serve_reason());
    json!({
        "machines": listed,
        "carrier": carrier.is_some(),
        "carrierReason": reason,
        "carrierAction": reason.map(crate::protocol::peer_state::OfflineReason::action),
    })
}

/// The rows of `listed` (`(daemonId, host)`) `asked` names: its id, its host (any case), or a
/// saved peer (`(name, hub id)`) whose config names its key.
fn named(
    listed: &[(String, String)],
    saved: &[(String, String)],
    asked: &str,
) -> Vec<(String, String)> {
    listed
        .iter()
        .filter(|(key, host)| {
            key == asked
                || host.eq_ignore_ascii_case(asked)
                || saved.iter().any(|(_, id)| id == key)
        })
        .cloned()
        .collect()
}

async fn probe(hub: &Arc<Hub>, params: &Value) -> Result<Value, RpcError> {
    let key = params
        .get("daemonId")
        .and_then(Value::as_str)
        .filter(|k| !k.is_empty())
        .ok_or_else(|| RpcError::invalid_params("daemonId is required"))?;
    match crate::machine_routes::dial(hub, key).await {
        Ok(circuit) => {
            drop(circuit);
            hub.machine_routes.record(key, None);
            Ok(json!({"ok": true}))
        }
        Err(refusal) => {
            hub.machine_routes.record(key, Some(refusal.clone()));
            let message =
                refusal.get("error").and_then(Value::as_str).unwrap_or("refused").to_owned();
            Err(RpcError::new(-32000, message).with_data(refusal))
        }
    }
}

/// How many round trips `_acpmux/machine_echo` runs when the call names none.
const ECHO_DEFAULT: usize = 20;

/// `_acpmux/machine_echo {machine, count?}`: `count` round trips on one stream to the machine's
/// echo service, through the same carrier path every other circuit to it takes (a placed relay
/// first, RFD 0060 move 4). `machine` is a host `acpmux machine ls` lists via the hub, or its
/// `daemonId`.
async fn echo(hub: &Arc<Hub>, params: &Value) -> Result<Value, RpcError> {
    let machine = params
        .get("machine")
        .and_then(Value::as_str)
        .filter(|m| !m.is_empty())
        .ok_or_else(|| RpcError::invalid_params("machine is required"))?;
    let count = match params.get("count") {
        None | Some(Value::Null) => ECHO_DEFAULT,
        Some(v) => v
            .as_u64()
            .filter(|n| (1..=crate::hub_carrier::ECHO_ROUNDS_MAX as u64).contains(n))
            .ok_or_else(|| {
                RpcError::invalid_params(format!(
                    "count is a whole number from 1 to {}",
                    crate::hub_carrier::ECHO_ROUNDS_MAX
                ))
            })? as usize,
    };
    let key = machine_key(&hub.mesh_book_machines(), machine)?;
    let carrier = hub.hub_carrier.get().ok_or_else(|| {
        RpcError::new(
            -32000,
            "this machine's hub carrier is off (not joined, or no WireGuard key)".to_owned(),
        )
    })?;
    let rounds = carrier.echo_rounds(&key, count).await.map_err(|e| {
        RpcError::new(-32000, format!("{machine} did not echo: {e}"))
            .with_data(crate::machine_routes::refusal_of(&e))
    })?;
    Ok(echo_reply(machine, &key, &rounds))
}

/// The `daemonId` of `machine` among the book's `(daemonId, host)`: an id as given, else the one
/// machine with that host. A host two machines share names neither: each goes by its id.
pub(crate) fn machine_key(listed: &[(String, String)], machine: &str) -> Result<String, RpcError> {
    if listed.iter().any(|(key, _)| key == machine) {
        return Ok(machine.to_owned());
    }
    let named: Vec<&String> =
        listed.iter().filter(|(_, host)| host == machine).map(|(key, _)| key).collect();
    match named.as_slice() {
        [key] => Ok((*key).clone()),
        [] => Err(RpcError::invalid_params(format!(
            "the hub lists no machine named {machine} for this account (`acpmux machine ls`)"
        ))),
        _ => Err(RpcError::invalid_params(format!(
            "{} machines are named {machine}: name one by its daemonId",
            named.len()
        ))),
    }
}

/// The reply: each round trip in ms and their p50, p95 and p99 (nearest rank).
pub(crate) fn echo_reply(
    machine: &str,
    key: &str,
    rounds: &crate::hub_carrier::EchoRounds,
) -> Value {
    let ms = |d: &std::time::Duration| (d.as_secs_f64() * 1000.0 * 100.0).round() / 100.0;
    let trips: Vec<f64> = rounds.round_trips.iter().map(ms).collect();
    let mut sorted = trips.clone();
    sorted.sort_by(f64::total_cmp);
    let rank = |q: f64| {
        let i = ((q * sorted.len() as f64).ceil() as usize).clamp(1, sorted.len().max(1)) - 1;
        sorted.get(i).copied()
    };
    json!({
        "machine": machine,
        "daemonId": key,
        "openMs": ms(&rounds.open),
        "count": trips.len(),
        "roundTripsMs": trips,
        "p50Ms": rank(0.50),
        "p95Ms": rank(0.95),
        "p99Ms": rank(0.99),
        "minMs": sorted.first(),
        "maxMs": sorted.last(),
        "paths": rounds.paths,
    })
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "machine_routes_tests.rs"]
mod tests;
