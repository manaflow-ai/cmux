//! A started chat's Move to… destinations. This is the same placement reading and ranking as
//! `session move`, without its SSH probes or any side effects. A later probe may select a fallback.

use super::{Candidate, Work};
use cmux_tui_util::sort::SliceSortErased as _;
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};

/// Status shown for a paused Cloud V3 machine that wakes on demand when the user selects it.
pub(crate) const PAUSED_CLOUD_STATUS: &str = "paused · wakes on move";

/// Whether `row` is a paused Cloud V3 peer that can be woken on demand when the user selects it.
/// Outdated, hub-only, or non-paused offline/reconnecting/auth-failed peers remain excluded.
pub(crate) fn is_paused_cloud_peer(row: &Value) -> bool {
    if row.get("outdated").and_then(Value::as_bool) == Some(true)
        || row.get("via").and_then(Value::as_str) == Some("hub")
    {
        return false;
    }
    let link = row.get("link").and_then(Value::as_str);
    let state = row.get("state").and_then(Value::as_str);
    // `MachineLink::Paused` is specifically defined for paused Cloud machines (`protocol/peer_state.rs`).
    if link == Some("paused") {
        return true;
    }
    if state == Some("paused") {
        return is_cloud_peer(row);
    }
    false
}

/// Whether `row` carries explicit Cloud peer metadata (`leased`, `cloudRegistryId`,
/// `cloudMachineId`, `vmBoundary`, or `kind == "cloud"`).
fn is_cloud_peer(row: &Value) -> bool {
    row.get("leased").and_then(Value::as_bool) == Some(true)
        || row.get("vmBoundary").and_then(Value::as_bool) == Some(true)
        || row_cloud_registry_id(row).is_some()
        || row.get("kind").and_then(Value::as_str) == Some("cloud")
}

/// The Cloud machine registry id carried directly on `row` (`cloudRegistryId` or `cloudMachineId`).
fn row_cloud_registry_id(row: &Value) -> Option<&str> {
    row.get("cloudRegistryId")
        .or_else(|| row.get("cloudMachineId"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|id| !id.is_empty())
}

/// Authoritative Cloud machine registry id carried on `row` or recorded on `registry` for the peer.
pub(crate) fn cloud_registry_id(row: &Value, registry: Option<&Value>) -> Option<String> {
    if let Some(id) = row_cloud_registry_id(row) {
        return Some(id.to_owned());
    }
    let name = row.get("name").and_then(Value::as_str)?;
    registry_cloud_id(registry, name)
}

/// Authoritative Cloud machine registry id recorded on `registry` for `name` (by canonical alias).
pub(crate) fn registry_cloud_id(registry: Option<&Value>, name: &str) -> Option<String> {
    let canonical = super::canonical(name);
    registry?
        .get("machines")?
        .as_object()?
        .iter()
        .find(|(key, machine)| super::machine_names(key, machine).contains(&canonical))
        .and_then(|(_, machine)| {
            machine
                .get("cloudRegistryId")
                .or_else(|| machine.get("cloudMachineId"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|id| !id.is_empty())
                .map(str::to_owned)
        })
}

/// Connected machines and paused Cloud V3 peers, once each and excluding the source. Non-SSH peers
/// remain visible with an explanation because `session move` currently reaches the target daemon
/// only through SSH. Paused Cloud V3 peers remain selectable as named targets (they wake on move),
/// while Auto only picks connected SSH machines so waking a VM is strictly user-initiated.
/// Named SSH targets allow a busy or interactive machine; Auto follows the move's stricter filter.
pub(crate) fn targets(
    rows: &[Value],
    source: Option<&str>,
    source_kind: Option<&str>,
    registry: Option<&Value>,
) -> Value {
    // Cloud's existing transfer path must bring the chat here before session move can reach it.
    // An omitted kind keeps older callers' local/SSH behavior unchanged.
    let source_reason =
        (source_kind == Some("cloud")).then_some("Move this chat to This Mac first");
    let source = source.map(|name| identity(registry, name));
    let mut seen = HashSet::new();
    let mut peers: Vec<&Value> = rows
        .iter()
        .filter(|row| super::link_down(row).is_none() || is_paused_cloud_peer(row))
        .filter(|row| {
            let Some(name) = row.get("name").and_then(Value::as_str).filter(|n| !n.is_empty())
            else {
                return false;
            };
            let name = identity(registry, name);
            source.as_ref() != Some(&name) && seen.insert(name)
        })
        .collect();
    peers.sort_by_key_erased(|row| {
        row.get("name").and_then(Value::as_str).unwrap_or_default().to_lowercase()
    });
    // Only connected peers enter placement ranking so Auto never silently wakes a paused Cloud VM.
    let candidates: Vec<Candidate> = peers
        .iter()
        .filter(|row| !is_paused_cloud_peer(row))
        .filter_map(|row| Candidate::peer(row))
        .collect();
    let verdict = super::place(&candidates, registry, Work::Agent);
    let hosts = verdict.get("hosts").and_then(Value::as_array).cloned().unwrap_or_default();
    let by_name: HashMap<&str, &Value> =
        hosts.iter().filter_map(|host| Some((host.get("name")?.as_str()?, host))).collect();
    let mut entries: Vec<Value> = peers
        .iter()
        .filter_map(|row| {
            let name = row.get("name")?.as_str()?;
            let paused = is_paused_cloud_peer(row);
            let host = by_name.get(name).copied().unwrap_or(&Value::Null);
            let url = row.get("url").and_then(Value::as_str).filter(|u| !u.is_empty());
            let ssh = url.is_some_and(|url| crate::hub_parts::ssh::ssh_target(url).is_ok());
            let registry_id = cloud_registry_id(row, registry);
            let paused_ssh_capable = paused && (ssh || url.is_none());
            let reason = if let Some(reason) = source_reason {
                Some(reason.to_owned())
            } else if paused {
                if !paused_ssh_capable {
                    Some("Moving to this machine requires an SSH connection".to_owned())
                } else if registry_id.is_none() {
                    Some("Resume this Cloud machine before moving chats to it".to_owned())
                } else {
                    super::held(registry, name)
                }
            } else if ssh {
                super::held(registry, name)
            } else {
                Some("Moving to this machine requires an SSH connection".to_owned())
            };
            let kind = if paused {
                "cloud"
            } else if ssh {
                "ssh"
            } else {
                "remote"
            };
            let status = if paused { PAUSED_CLOUD_STATUS.to_owned() } else { room_words(host) };
            let mut entry = json!({
                "id": name,
                "machine": name,
                "label": name,
                "kind": kind,
                "status": status,
                "room": if paused { None } else { host.get("room") },
                "reason": reason,
            });
            if paused && let Some(obj) = entry.as_object_mut() {
                obj.insert("paused".to_owned(), Value::Bool(true));
                if let Some(id) = registry_id {
                    obj.insert("cloudRegistryId".to_owned(), json!(id));
                }
            }
            Some(entry)
        })
        .collect();
    let by_name: HashMap<&str, &Value> =
        entries.iter().filter_map(|entry| Some((entry.get("id")?.as_str()?, entry))).collect();
    let (order, _) = ranked(&hosts, &HashMap::new(), |name| {
        if super::interactive(registry, name) {
            return Some("Auto leaves machines in use by a person out".to_owned());
        }
        if let Some(why) = super::auto_move_refusal(registry, name) {
            return Some(format!("Auto leaves it out: {why}"));
        }
        let entry = by_name.get(name)?;
        entry.get("reason").and_then(Value::as_str).map(str::to_owned)
    });
    let pick = order.first();
    let picked = pick.and_then(|name| by_name.get(name.as_str()).copied());
    let status = picked.map(|entry| {
        format!(
            "{} · {}",
            entry.get("label").and_then(Value::as_str).unwrap_or_default(),
            entry.get("status").and_then(Value::as_str).unwrap_or_default()
        )
    });
    let auto = json!({"id": "auto", "label": "Auto", "kind": "auto", "machine": pick,
        "status": status.unwrap_or_else(|| source_reason
            .unwrap_or("No connected machine can take this chat").to_owned()),
        "room": picked.and_then(|entry| entry.get("room")),
        "reason": source_reason.or_else(|| pick.is_none()
            .then_some("Connect an SSH machine to move this chat automatically"))});
    entries.insert(0, auto);
    json!({"targets": entries, "pick": pick})
}

/// Registry aliases describe one machine, even when saved peers use different host names.
pub(crate) fn identity(registry: Option<&Value>, name: &str) -> String {
    let canonical = super::canonical(name);
    registry
        .and_then(|r| r.get("machines"))
        .and_then(Value::as_object)
        .and_then(|machines| {
            machines
                .iter()
                .find(|(key, machine)| super::machine_names(key, machine).contains(&canonical))
                .map(|(key, _)| super::canonical(key))
        })
        .unwrap_or(canonical)
}

/// Room is counted by placement, never estimated by the menu. A missing health reading remains
/// unknown, and load/pressure is a warning rather than a reason to refuse a named move.
fn room_words(host: &Value) -> String {
    if host.get("load").and_then(Value::as_bool) == Some(true) {
        return "busy".to_owned();
    }
    match host.get("room").and_then(Value::as_f64) {
        Some(room) => format!("room for {room:.0}"),
        None => "room unknown".to_owned(),
    }
}

/// The hosts that may take the move, best first, and every other host with why it was passed
/// over: hosts that take the work first (`ok`), else those passed over only for load (`load`,
/// as `place` does: load caps only warn), by most room left, less the chats this run put there,
/// then fewer agents. Never this machine, never one placement refuses for its role or
/// `unusable` names a reason for.
pub(crate) fn ranked(
    hosts: &[Value],
    placed: &HashMap<String, f64>,
    unusable: impl Fn(&str) -> Option<String>,
) -> (Vec<String>, Vec<(String, String)>) {
    let name = |h: &Value| h.get("name").and_then(Value::as_str).unwrap_or_default().to_owned();
    let mine = |h: &Value| placed.get(&name(h)).copied().unwrap_or(0.0);
    let room = |h: &Value| h.get("room").and_then(Value::as_f64).unwrap_or(-1.0) - mine(h);
    // Fewer agents (live there, plus this run's) breaks a tie in room.
    let busy = |h: &Value| h.get("live").and_then(Value::as_f64).unwrap_or(f64::MAX) + mine(h);
    let mut usable_hosts: Vec<&Value> = Vec::new();
    let mut skipped = Vec::new();
    for h in hosts {
        if h.get("local").and_then(Value::as_bool) == Some(true) {
            continue;
        }
        let ok = h.get("ok").and_then(Value::as_bool) == Some(true);
        let load = h.get("load").and_then(Value::as_bool) == Some(true);
        if !ok && !load {
            let why = h.get("refused").and_then(Value::as_str).unwrap_or("refused by placement");
            skipped.push((name(h), why.to_owned()));
            continue;
        }
        if let Some(why) = unusable(&name(h)) {
            skipped.push((name(h), why));
            continue;
        }
        usable_hosts.push(h);
    }
    usable_hosts.sort_by_erased(|a, b| {
        let fits = |h: &Value| h.get("ok").and_then(Value::as_bool) == Some(true) && room(h) >= 1.0;
        fits(b).cmp(&fits(a)).then(room(b).total_cmp(&room(a))).then(busy(a).total_cmp(&busy(b)))
    });
    (usable_hosts.iter().map(|h| name(h)).collect(), skipped)
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "move_targets_tests.rs"]
mod tests;
