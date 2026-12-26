//! `--machine <one of your Macs>` for every session verb, as cloud_route.rs does for a Cloud VM.
//!
//! The local daemon knows no machine but its own, so `--machine studio` answered
//! `selector.not_found` for a Mac the hub reaches. acpmux keeps a local socket for each such
//! machine (`_acpmux/machine_routes`), each connection of which is one encrypted circuit to that
//! Mac's session daemon; the request goes there whole, on that socket, as the app's own does.
//!
//! A machine is named by its hub id, by the name the hub lists, by a saved acpmux peer that
//! proved to be it (`savedAs`), or as `cmux machine list` shows it (`joined:ID`, its id, its
//! name). A name two machines share is refused with their ids.
//!
//! The target decides: `_acpmux/machine_route_probe` opens and closes one circuit first, and that
//! Mac admits it only while its person allows their other machines there. A refusal is printed
//! with its reason and nothing is sent. Until that person answered, the refused circuit is also
//! what makes that Mac ask them, once.

use cmux_json::JsonGet as _;
use serde_json::{Value, json};

use crate::remote_cli::Refusal;

const ROUTES: &str = "_acpmux/machine_routes";
const PROBE: &str = "_acpmux/machine_route_probe";

/// The local daemon's own words, and a Cloud VM's (cloud_route.rs): never a Mac.
fn is_elsewhere(selector: &str) -> bool {
    matches!(selector, "" | "current" | "local")
        || ["machine_", "machine:", "vm:", "vm_", "vm-"]
            .iter()
            .any(|prefix| selector.starts_with(prefix))
}

/// The socket and hub id `selector`'s requests go to, the error that says why they cannot, or
/// `None` when it names no machine of the hub's (the local daemon answers, as before).
///
/// `call`: one acpmux request. `account`: the account's machines (`kind: "joined"` rows), read
/// only for a name the hub does not know.
pub(super) fn decide(
    selector: &str,
    call: impl Fn(&str, Value) -> Result<Value, Refusal>,
    account: impl FnOnce() -> Result<Vec<Value>, String>,
) -> Option<Result<(String, String), Value>> {
    if is_elsewhere(selector) {
        return None;
    }
    let by_id = selector.strip_prefix("joined:");
    let routes = |name: &str| call(ROUTES, json!({"machine": name}));
    let answer = match routes(by_id.unwrap_or(selector)) {
        Ok(answer) => answer,
        // No acpmux here, or one from before the routes: it reaches no machine.
        Err(refusal) if refusal.is_quiet() => return None,
        Err(refusal) => return Some(Err(unreachable(selector, None, &refusal))),
    };
    // `joined:ID` is the account's id, never a host name.
    let known = if by_id.is_some() { Ok(None) } else { named(&answer, selector) };
    let (answer, row) = match known {
        Err(ids) => return Some(Err(ambiguous(selector, &ids))),
        Ok(Some(row)) => (answer.clone(), row),
        Ok(None) => {
            let rows = match account() {
                Ok(rows) => rows,
                Err(reason) => {
                    return by_id.map(|id| Err(account_unread(id, &reason)));
                }
            };
            let joined = match joined(by_id.unwrap_or(selector), by_id.is_some(), &rows) {
                Ok(joined) => joined?,
                Err(ids) => return Some(Err(ambiguous(selector, &ids))),
            };
            if joined.get_str("state") == Some("revoked") {
                return Some(Err(error(
                    "machine.revoked",
                    format!("{selector} was removed from your account"),
                    json!({"machine": selector}),
                    false,
                )));
            }
            let Some(key) = joined.get_str("meshPeerId") else {
                return Some(Err(offline(selector)));
            };
            let answer = match routes(key) {
                Ok(answer) => answer,
                Err(refusal) => return Some(Err(unreachable(selector, Some(key), &refusal))),
            };
            match named(&answer, key) {
                Ok(Some(row)) => (answer, row),
                _ => return Some(Err(offline(selector))),
            }
        }
    };
    Some(open(selector, &answer, &row, call))
}

/// The route of `row` once its machine admitted a circuit.
fn open(
    selector: &str,
    answer: &Value,
    row: &Value,
    call: impl Fn(&str, Value) -> Result<Value, Refusal>,
) -> Result<(String, String), Value> {
    let id = row.get_str("daemonId").unwrap_or_default();
    let refused = |refusal: &Refusal| unreachable(selector, Some(id), refusal);
    if answer.get("carrier").and_then(Value::as_bool) != Some(true) {
        let why = answer.get_str("carrierReason").unwrap_or("this machine is not connected");
        return Err(refused(&Refusal::new("carrier.off", why)));
    }
    let socket = row.get_str("socket").filter(|socket| !socket.is_empty());
    let Some(socket) = socket.filter(|_| row.get_str("route") == Some("unix")) else {
        let refusal = row.get("refusal").and_then(Refusal::of);
        return Err(refused(
            &refusal.unwrap_or_else(|| Refusal::new("route.unavailable", "it has no route here")),
        ));
    };
    call(PROBE, json!({"daemonId": id})).map_err(|refusal| refused(&refusal))?;
    Ok((id.to_owned(), socket.to_owned()))
}

/// The one machine of a `machine_routes` answer `name` names: by id, else by host or saved
/// peer. Err: the ids of the machines that share the name.
fn named(answer: &Value, name: &str) -> Result<Option<Value>, Vec<String>> {
    let rows = answer.get("machines").and_then(Value::as_array).map_or(&[][..], Vec::as_slice);
    if let Some(row) = rows.iter().find(|row| row.get_str("daemonId") == Some(name)) {
        return Ok(Some(row.clone()));
    }
    let same = |text: Option<&str>| text.is_some_and(|text| text.eq_ignore_ascii_case(name));
    let found: Vec<&Value> = rows
        .iter()
        .filter(|row| {
            let saved = row.get("savedAs").and_then(Value::as_array);
            same(row.get_str("host"))
                || saved.is_some_and(|names| names.iter().any(|saved| same(saved.as_str())))
        })
        .collect();
    one(&found, "daemonId")
}

/// The account's machine `key` names: by id, else by name or host, a live one before a removed.
fn joined(key: &str, by_id: bool, rows: &[Value]) -> Result<Option<Value>, Vec<String>> {
    let rows = || rows.iter().filter(|row| row.get_str("kind").is_none_or(|kind| kind == "joined"));
    if let Some(row) = rows().find(|row| row.get_str("id") == Some(key)) {
        return Ok(Some(row.clone()));
    }
    if by_id {
        return Ok(None);
    }
    let same = |text: Option<&str>| text.is_some_and(|text| text.eq_ignore_ascii_case(key));
    let (gone, live): (Vec<&Value>, Vec<&Value>) = rows()
        .filter(|row| same(row.get_str("name")) || same(row.get_str("hostname")))
        .partition(|row| row.get_str("state") == Some("revoked"));
    one(if live.is_empty() { &gone } else { &live }, "id")
}

fn one(found: &[&Value], id: &str) -> Result<Option<Value>, Vec<String>> {
    match found {
        [] => Ok(None),
        [row] => Ok(Some((*row).clone())),
        rows => Err(rows.iter().filter_map(|row| row.get_str(id).map(str::to_owned)).collect()),
    }
}

fn error(code: &str, message: String, details: Value, retryable: bool) -> Value {
    json!({"code": code, "message": message, "details": details, "retryable": retryable})
}

fn ambiguous(selector: &str, ids: &[String]) -> Value {
    error(
        "selector.ambiguous",
        format!("{} machines are named {selector}; use an id: {}", ids.len(), ids.join(", ")),
        json!({"field": "machine", "candidates": ids}),
        false,
    )
}

fn offline(selector: &str) -> Value {
    error(
        "machine.offline",
        format!("{selector} is not connected; wake it or open cmux there, then run this again"),
        json!({"machine": selector}),
        true,
    )
}

fn account_unread(id: &str, reason: &str) -> Value {
    error(
        "machine.unverified",
        format!(
            "can't read your account's machines ({reason}); run `cmux login`, then run this again"
        ),
        json!({"machine": id}),
        true,
    )
}

/// `refusal` as an error: the target's consent answers have their own codes.
fn unreachable(selector: &str, id: Option<&str>, refusal: &Refusal) -> Value {
    let (code, retryable) = match refusal.reason.as_str() {
        acpmux::cloud_join::CONSENT_REQUIRED => ("machine.consent_required", true),
        "consent_declined" => ("machine.consent_declined", false),
        _ => ("machine.refused", true),
    };
    error(
        code,
        format!("{selector} did not take this: {}", refusal.error),
        json!({"machine": selector, "id": id, "reason": refusal.reason}),
        retryable,
    )
}

/// [`decide`] against the acpmux and the account of this machine.
pub(super) fn route(
    global: &super::super::GlobalArgs,
    selector: &str,
) -> Option<Result<(String, String), Value>> {
    decide(selector, crate::remote_cli::acpmux_call, || {
        super::super::chat_start::joined::account_rows(global)
    })
}

#[cfg(test)]
#[path = "hub_route_tests.rs"]
mod tests;
