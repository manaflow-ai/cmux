//! acpmux's machines, one row for each real machine (`cmux machine list`, `cmux device list`).
//!
//! `acpmux host ls` lists what acpmux holds: a row per machine the hub reaches (`via: "hub"`)
//! and a row per saved peer (`acpmux machine add`). A Mac that is up through the hub and has an
//! old ssh entry is in it twice, the second time as offline; one whose ssh entry has the hub's
//! name for it is in it once, as offline only.
//!
//! [`one_row_each`] joins them by identity and nothing else: the hub id of a machine
//! (`daemonId`, its node key) is in the answer's `hubMachines`, and a saved peer carries the id
//! its own machine reported (`hubId`). A saved peer with no known id, or another one, stays a
//! row of its own, whatever its name. Nothing is written: the saved entries stay as they are.

use serde_json::{Value, json};

/// The rows of `answer` (`acpmux host ls --json`), one for each machine. A hub row carries its
/// `daemonId` and the names of the saved peers that are the same machine (`savedAs`).
pub(crate) fn one_row_each(answer: &Value) -> Vec<Value> {
    let (peers, machines) = (list(answer, "peers"), list(answer, "hubMachines"));
    let id_of = |machine: &Value| text(machine, "daemonId").map(str::to_owned);
    let mut rows = Vec::with_capacity(peers.len());
    let mut shown: Vec<&str> = Vec::new();
    for peer in peers {
        let proven = text(peer, "hubId");
        if !is_hub(peer) {
            // The same machine as a hub row: folded into it below.
            if proven.is_none() || !machines.iter().any(|m| text(m, "daemonId") == proven) {
                rows.push(peer.clone());
            }
            continue;
        }
        // One hub row per host name; each machine that has the name is a row.
        let Some(name) = text(peer, "name") else { continue };
        let of_name = || machines.iter().filter(|m| text(m, "host") == Some(name));
        if of_name().next().is_none() {
            rows.push(peer.clone());
            continue;
        }
        shown.push(name);
        rows.extend(of_name().map(|machine| hub_row(peer.clone(), id_of(machine), peers)));
    }
    // The machines acpmux left out of `peers` because a saved peer has their name.
    for machine in machines {
        let Some(host) = text(machine, "host").filter(|host| !shown.contains(host)) else {
            continue;
        };
        let row = json!({"name": host, "via": "hub", "where": machine.get("where"),
                         "connected": true, "state": "connected"});
        rows.push(hub_row(row, id_of(machine), peers));
    }
    rows
}

/// `row` as the hub machine `id`, with the saved peers that proved to be it.
fn hub_row(mut row: Value, id: Option<String>, peers: &[Value]) -> Value {
    let Some(fields) = row.as_object_mut() else { return row };
    let same: Vec<&Value> = peers
        .iter()
        .filter(|p| !is_hub(p) && id.is_some() && text(p, "hubId") == id.as_deref())
        .collect();
    let names: Vec<&str> = same.iter().filter_map(|peer| text(peer, "name")).collect();
    if !names.is_empty() {
        fields.insert("savedAs".to_owned(), json!(names));
    }
    // The hub's row says nothing of the kind of machine; its own link did.
    if let Some(device) = same.iter().find_map(|peer| peer.pointer("/health/device")) {
        fields.insert("device".to_owned(), device.clone());
    }
    fields.insert("daemonId".to_owned(), json!(id));
    row
}

fn text<'a>(row: &'a Value, key: &str) -> Option<&'a str> {
    row.get(key).and_then(Value::as_str).filter(|text| !text.is_empty())
}

fn list<'a>(answer: &'a Value, key: &str) -> &'a [Value] {
    answer.get(key).and_then(Value::as_array).map_or(&[], Vec::as_slice)
}

pub(crate) fn is_hub(row: &Value) -> bool {
    text(row, "via") == Some("hub")
}

#[cfg(test)]
#[path = "hub_rows_tests.rs"]
mod tests;
