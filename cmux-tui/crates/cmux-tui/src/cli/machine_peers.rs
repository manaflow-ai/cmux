//! acpmux's machines in `cmux machine list`: the ones the hub reaches and the saved peers.

use std::time::Duration;

use serde_json::{Value, json};

use super::super::machine_join::clean;
use super::super::{GlobalArgs, OutputMode};

/// How long `machine list` waits for acpmux's own machines (`acp host ls`), a local read.
const PEER_READ_TIMEOUT: Duration = Duration::from_secs(5);

/// The machines acpmux reaches itself (`acpmux machine add HOST`), each a valid
/// `cmux chat --on NAME` (hq#11835: such a machine was in `acpmux machine ls` and took
/// chats from acpmux, but `machine list` and `--on` did not know it). `None` when no
/// acpmux runs here: it reaches no machine, and a list never starts one.
pub(super) fn read_peers() -> Option<Result<Vec<Value>, String>> {
    if !acpmux::config::socket_path().exists() {
        return None;
    }
    Some(
        super::super::acp_json(&["host", "ls", "--json"], None, PEER_READ_TIMEOUT)
            .map(|answer| crate::hub_rows::one_row_each(&answer))
            .map_err(|error| {
                let said = error.get("message").and_then(Value::as_str);
                said.unwrap_or("acpmux did not answer").to_owned()
            }),
    )
}

/// `result` with `peers` (a [`read_peers`]) added. Fails open with a note on stderr,
/// as the joined rows do; quiet mode says nothing.
pub(super) fn apply_peers(
    global: &GlobalArgs,
    result: Value,
    peers: Result<Vec<Value>, String>,
) -> Value {
    match peers {
        Ok(peers) => merge_peer_rows(result, &peers),
        Err(reason) => {
            if global.output != OutputMode::Quiet {
                eprintln!("cmux: acpmux's machines are not in this list: {reason}");
            }
            result
        }
    }
}

/// `result` (an array of rows, or `{"items": [...]}`) with acpmux's machines
/// (`hub_rows::one_row_each`): `kind: "hub"` for one the hub reaches, `kind: "peer"` for a
/// saved peer. A joined row with the machine's hub id (`meshPeerId`) is that machine: it takes
/// the live state and no row is added. A shared name is no proof, so both rows stay. The app
/// lists the Cloud machines.
pub(super) fn merge_peer_rows(mut result: Value, peers: &[Value]) -> Value {
    let listed = match &mut result {
        Value::Array(listed) => listed,
        Value::Object(object) => match object.get_mut("items") {
            Some(Value::Array(listed)) => listed,
            _ => return result,
        },
        _ => return result,
    };
    for peer in peers {
        let text = |key: &str| peer.get(key).and_then(Value::as_str);
        let on_hub = crate::hub_rows::is_hub(peer);
        if on_hub && text("where") == Some("cloud") {
            continue;
        }
        let Some(name) = text("name").map(clean).filter(|name| !name.is_empty()) else { continue };
        let hub_id = if on_hub { text("daemonId") } else { text("hubId") };
        let saved = if on_hub { peer.get("savedAs").cloned() } else { Some(json!([name])) };
        let joined = hub_id.and_then(|id| {
            listed.iter_mut().find(|row| row.get("meshPeerId").and_then(Value::as_str) == Some(id))
        });
        let connected = peer.get("connected").and_then(Value::as_bool) == Some(true);
        if let Some(row) = joined.and_then(Value::as_object_mut) {
            // A removed machine stays removed, however long the hub still lists it.
            if connected && row.get("state").and_then(Value::as_str) != Some("revoked") {
                row.insert("state".to_owned(), json!("online"));
            }
            if let Some(saved) = saved {
                row.insert("savedAs".to_owned(), saved);
            }
            continue;
        }
        let mut row = json!({
            "kind": if on_hub { "hub" } else { "peer" },
            "id": hub_id.filter(|_| on_hub).unwrap_or(&name),
            "name": name,
            "hostname": name,
            "origin": "acpmux",
            "status": if connected { "connected" } else { "offline" },
            "state": if connected { "online" } else { "offline" },
            "connectable": connected,
            "carrier": if on_hub { Some("hub") } else { text("carrier") },
            "target": name,
        });
        if let (true, Some(saved), Some(fields)) = (on_hub, saved, row.as_object_mut()) {
            fields.insert("savedAs".to_owned(), saved);
        }
        if let (Some(note), Some(fields)) = (crate::hub_rows::saved_note(peer), row.as_object_mut())
        {
            fields.insert("note".to_owned(), json!(note));
        }
        listed.push(row);
    }
    result
}

#[cfg(test)]
#[path = "machine_peers_tests.rs"]
mod tests;
