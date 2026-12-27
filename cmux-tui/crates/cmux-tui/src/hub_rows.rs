//! acpmux's machines, one row for each real machine (`cmux machine list`, `cmux device list`).
//!
//! `acpmux host ls` lists what acpmux holds: a row per machine the hub reaches (`via: "hub"`)
//! and a row per saved peer (`acpmux machine add`). A Mac that is up through the hub and has an
//! old ssh entry is in it twice, the second time as offline; one whose ssh entry has the hub's
//! name for it is in it once, as offline only.
//!
//! [`one_row_each`] joins them by identity and nothing else: the hub id of a machine
//! (`daemonId`, its node key) is in the answer's `hubMachines`, and a saved peer carries the key
//! its config names (`hubId`), never one its host only claims. A saved peer with no key, or
//! another one, stays a row of its own, whatever its name. Nothing is written: the saved
//! entries stay as they are.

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
    // A machine names itself: no list prints that name as it came.
    rows.iter_mut().for_each(acpmux::shown_name::clean_all);
    rows
}

/// `row` as the hub machine `id`, with the saved peers whose config names its key.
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

/// How the platform's refusal of a sign-in starts (`machine_join.rs`): expired or revoked.
pub(crate) const NOT_ACCEPTED: &str = "the cmux platform did not accept your sign-in";

/// Why the account's Macs that are not connected now are missing from a list, and the command
/// that shows them, on one line. `refusal`: why the account could not be read (None: no sign-in
/// was given); None when that is no matter of the sign-in. acpmux lists only connected Macs.
pub(crate) fn offline_macs_note(
    refusal: Option<&str>,
    env: impl Fn(&str) -> Option<String>,
) -> Option<String> {
    const WHAT: &str = "offline Macs of your account are not shown";
    let Some(refusal) = refusal else {
        return Some(format!(
            "{WHAT}: this command has no cmux sign-in; run `export CMUX_TOKEN=\"$(cmux auth \
             token)\"` (with no cmux app here: `eval \"$(cmux login --device)\"`), then run it again"
        ));
    };
    if !refusal.starts_with(NOT_ACCEPTED) {
        return None;
    }
    let set = |key: &&str| env(key).is_some_and(|value| !value.trim().is_empty());
    let fix = match ["CMUX_CLOUD_ACCESS_TOKEN", "CMUX_TOKEN"].iter().find(|key| set(key)) {
        Some(key) => format!("run `export {key}=\"$(cmux auth token)\"`"),
        None => "pass a new token from `cmux auth token`".to_owned(),
    };
    Some(format!("{WHAT}: your cmux sign-in expired or was refused; {fix}, then run it again"))
}

/// [`offline_macs_note`] for a refused read, or `what` with the reason of any other failure.
pub(crate) fn account_note(what: &str, reason: &str) -> String {
    offline_macs_note(Some(reason), |key| std::env::var(key).ok())
        .unwrap_or_else(|| acpmux::shown_name::clean(&format!("{what}: {reason}")))
}

/// Says on stderr, `when` a list was read with no sign-in, what it leaves out.
pub(crate) fn say_signed_out(when: bool) {
    if let Some(note) = offline_macs_note(None, |_| None).filter(|_| when) {
        eprintln!("cmux: {note}");
    }
}

/// What a saved peer that is down is, and the exact command that removes it. None for a peer
/// that is up, or one of another address than ssh that acpmux still redials.
pub(crate) fn saved_note(peer: &Value) -> Option<String> {
    let down = peer.get("connected").and_then(Value::as_bool) != Some(true);
    let ssh = text(peer, "url").is_some_and(|url| url.starts_with("ssh://"));
    let parked = peer.get("parked").and_then(Value::as_bool) == Some(true);
    let name = text(peer, "name").filter(|_| !is_hub(peer) && down && (ssh || parked))?;
    let what = if ssh { "saved SSH entry" } else { "saved entry" };
    let id = crate::devices::shell_word(&format!("peer:{name}"));
    Some(format!("{what}; to remove it: cmux device remove {id}"))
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
