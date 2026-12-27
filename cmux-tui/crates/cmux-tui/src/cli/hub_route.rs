//! `--machine <one of your Macs>` for every session verb, as cloud_route.rs does for a Cloud VM.
//!
//! The local daemon knows no machine but its own, so `--machine studio` answered
//! `selector.not_found` for a Mac the hub reaches. acpmux keeps a local socket for each such
//! machine (`_acpmux/machine_routes`), each connection of which is one encrypted circuit to that
//! Mac's session daemon; the request goes there whole, on that socket, as the app's own does.
//!
//! A machine is named by its hub id, by the name the hub lists, by a saved acpmux peer whose
//! config names its key (`savedAs`), or as `cmux machine list` shows it (`joined:ID`, its id, its
//! name). A name two machines share is refused with their ids, also when one of them sleeps: the
//! hub lists only the connected ones, so the account's machines are read for every name. The id
//! behind a name is kept after its first use, and the name is refused once it means another
//! machine (known_names.rs).
//!
//! When the account or the Cloud VMs cannot be read, a machine of that name may be missing from
//! what is known. A command that changes something then needs the machine's id, unless a full
//! check found the name before; one that only reads goes on, and says so each time.
//!
//! The target decides: `_acpmux/machine_route_probe` opens and closes one circuit first, and that
//! Mac admits it only while its person allows their other machines there. A refusal is printed
//! with its reason and nothing is sent. Until that person answered, the refused circuit is also
//! what makes that Mac ask them, once.

use cmux_json::JsonGet as _;
use serde_json::{Value, json};

use super::known_names::KnownNames;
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
/// `None` when it names no machine of the hub's or the account's.
///
/// `call`: one acpmux request. `account`: read for everything but a hub id. `vms_unread`: why the
/// Cloud VMs could not be read. `reads`: the command changes nothing there.
fn decide(
    selector: &str,
    call: impl Fn(&str, Value) -> Result<Value, Refusal>,
    account: impl FnOnce() -> Account,
    known: &KnownNames,
    (vms_unread, reads): (Option<&str>, bool),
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
    if by_id.is_none()
        && let Some(row) = with_id(&answer, selector)
    {
        let opened = open(selector, &answer, &row, call);
        if opened.is_ok() {
            // The person named the machine itself: a name kept for another one follows.
            known.follow(names(&row).iter().map(String::as_str), selector);
        }
        return Some(opened);
    }
    let Account { rows, unread } = account();
    let own_id = |row: &&Value| row.get_str("id") == Some(by_id.unwrap_or(selector));
    let (key, by_name) = if let Some(row) = joined(&rows).find(own_id) {
        if row.get_str("state") == Some("revoked") {
            return Some(Err(revoked(selector)));
        }
        match row.get_str("meshPeerId") {
            Some(key) => (key.to_owned(), false),
            None => return Some(Err(offline(selector))),
        }
    } else if let Some(id) = by_id {
        return unread.map(|why| Err(account_unread(id, &why)));
    } else {
        match candidates(selector, &answer, &rows).as_slice() {
            [] if joined(&rows).any(|row| is_named(row, selector)) => {
                return Some(Err(revoked(selector)));
            }
            [] => return None,
            [one] => (one.clone(), true),
            ids => return Some(Err(ambiguous(selector, ids))),
        }
    };
    let unread = vms_unread.or(unread.as_deref()).filter(|_| by_name);
    if by_name {
        let checked = known.check(selector, &key).and_then(|()| {
            unread.map_or(Ok(()), |why| unchecked(selector, &key, why, reads, known))
        });
        if let Err(error) = checked {
            return Some(Err(error));
        }
    }
    let found = with_id(&answer, &key).map(|row| (answer, row));
    let (answer, row) = match found {
        Some(found) => found,
        None => match routes(&key) {
            Ok(answer) => match with_id(&answer, &key) {
                Some(row) => (answer, row),
                None => return Some(Err(offline(selector))),
            },
            Err(refusal) => return Some(Err(unreachable(selector, Some(&key), &refusal))),
        },
    };
    let opened = open(selector, &answer, &row, call);
    if opened.is_ok() && by_name && unread.is_none() {
        known.remember([selector], &key);
    }
    Some(opened)
}

/// The machines of the account (`kind: "joined"` rows), and why a machine may be missing there.
#[derive(Default)]
struct Account {
    rows: Vec<Value>,
    unread: Option<String>,
}

/// `name` seems to be `id`, but another machine of that name may be one nobody could read (`why`).
/// A command that changes something is refused, unless a full check found the name before.
fn unchecked(
    name: &str,
    id: &str,
    why: &str,
    reads: bool,
    known: &KnownNames,
) -> Result<(), Value> {
    let why = acpmux::shown_name::clean(why);
    if reads || known.knows(name) {
        eprintln!("cmux: can't check for another machine named {name}: {why}");
        return Ok(());
    }
    Err(error(
        "machine.unverified",
        format!(
            "can't check that {name} is one machine only ({why}), and this command can change \
             something, so nothing was sent; name the machine by its id: `--machine {id}` is the \
             {name} seen from here, and `cmux machine list` shows the ids"
        ),
        json!({"machine": name, "id": id}),
        true,
    ))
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
    probe(selector, id, call)?;
    Ok((id.to_owned(), socket.to_owned()))
}

/// One circuit to the machine `id`, opened and closed: its refusal, if it refuses.
pub(super) fn probe(
    selector: &str,
    id: &str,
    call: impl Fn(&str, Value) -> Result<Value, Refusal>,
) -> Result<(), Value> {
    call(PROBE, json!({"daemonId": id}))
        .map(drop)
        .map_err(|refusal| unreachable(selector, Some(id), &refusal))
}

fn with_id(answer: &Value, id: &str) -> Option<Value> {
    hub_rows(answer).iter().find(|row| row.get_str("daemonId") == Some(id)).cloned()
}

fn hub_rows(answer: &Value) -> &[Value] {
    answer.get("machines").and_then(Value::as_array).map_or(&[][..], Vec::as_slice)
}

/// The account's machines in `rows`.
fn joined(rows: &[Value]) -> impl Iterator<Item = &Value> {
    rows.iter().filter(|row| row.get_str("kind").is_none_or(|kind| kind == "joined"))
}

/// Every name `row` goes by, of the hub's list or of the account's.
fn names(row: &Value) -> Vec<String> {
    let saved = row.get("savedAs").and_then(Value::as_array).into_iter().flatten();
    ["host", "name", "hostname"]
        .iter()
        .filter_map(|key| row.get_str(key))
        .chain(saved.filter_map(Value::as_str))
        .map(acpmux::shown_name::clean)
        .filter(|name| !name.is_empty())
        .collect()
}

fn is_named(row: &Value, name: &str) -> bool {
    names(row).iter().any(|own| own.to_lowercase() == name.to_lowercase())
}

/// The ids of every machine named `name`, connected or not, each once: the hub's id, or
/// `joined:ID` for a machine of the account that has none. A removed machine is none of them.
fn candidates(name: &str, answer: &Value, account: &[Value]) -> Vec<String> {
    let hub = hub_rows(answer).iter().filter(|row| is_named(row, name));
    let mut ids: Vec<String> =
        hub.filter_map(|row| row.get_str("daemonId").map(str::to_owned)).collect();
    let live = joined(account)
        .filter(|row| is_named(row, name) && row.get_str("state") != Some("revoked"));
    for row in live {
        let id = row.get_str("meshPeerId").map(str::to_owned);
        let Some(id) = id.or_else(|| Some(format!("joined:{}", row.get_str("id")?))) else {
            continue;
        };
        if !ids.contains(&id) {
            ids.push(id);
        }
    }
    ids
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

fn revoked(selector: &str) -> Value {
    error(
        "machine.revoked",
        format!("{selector} was removed from your account"),
        json!({"machine": selector}),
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
        format!("{selector} did not take this: {}", acpmux::shown_name::clean(&refusal.error)),
        json!({"machine": selector, "id": id, "reason": refusal.reason}),
        retryable,
    )
}

/// One command's `--machine`.
pub(super) struct Ask<'a> {
    pub(super) global: &'a super::super::GlobalArgs,
    pub(super) selector: &'a str,
    /// It changes nothing there.
    pub(super) reads: bool,
    /// Why the Cloud VMs could not be read.
    pub(super) vms_unread: Option<String>,
}

/// [`decide`] against the acpmux and the account of this machine.
pub(super) fn route(ask: &Ask) -> Option<Result<(String, String), Value>> {
    let account = || account(ask.global);
    let lists = (ask.vms_unread.as_deref(), ask.reads);
    let known = KnownNames::of_this_user();
    decide(ask.selector, crate::remote_cli::acpmux_call, account, &known, lists)
}

/// The account's machines as the platform lists them now. The app's own list says nothing about
/// a read that failed, so it is used only when the platform does not answer, and is no full one.
fn account(global: &super::super::GlobalArgs) -> Account {
    use super::super::chat_start::joined::{app_joined_rows, app_token};
    use crate::cli::{joined_machine_credential, joined_machine_rows};
    let credential = match joined_machine_credential(None, false) {
        Ok(Some(credential)) => Ok(credential),
        Ok(None) => app_token(global),
        Err(why) => Err(why),
    };
    let rows = credential.and_then(|credential| {
        let rows = joined_machine_rows(None, Some(credential));
        rows.unwrap_or_else(|| Err("not signed in".to_owned()))
    });
    match rows {
        Ok(rows) => Account { rows, unread: None },
        Err(why) => {
            Account { rows: app_joined_rows(global).unwrap_or_default(), unread: Some(why) }
        }
    }
}

/// Whether `ask`'s name, the title of the Cloud VM `vm`, may stand for that VM: Err when one of
/// the person's Macs has it too, when it meant another machine before, or when that cannot be
/// checked. A Cloud machine the hub lists too is that VM or another VM, which the app's list
/// answers.
pub(super) fn also_named(ask: &Ask, vm: &str) -> Result<(), Value> {
    let name = ask.selector;
    let vm = format!("vm:{vm}");
    let known = KnownNames::of_this_user();
    known.check(name, &vm)?;
    let (answer, no_routes) = match crate::remote_cli::acpmux_call(ROUTES, json!({"machine": name}))
    {
        Ok(answer) => (answer, None),
        Err(refusal) => (Value::Null, (!refusal.is_quiet()).then_some(refusal.error)),
    };
    let Account { rows, unread } = account(ask.global);
    let macs = macs_named(name, &answer, &rows);
    if !macs.is_empty() {
        let ids: Vec<String> = std::iter::once(vm).chain(macs).collect();
        return Err(ambiguous(name, &ids));
    }
    match ask.vms_unread.clone().or(unread).or(no_routes) {
        Some(why) => unchecked(name, &vm, &why, ask.reads, &known),
        None => Ok(()),
    }
}

/// The Macs that `name` names, or whose id it is.
fn macs_named(name: &str, answer: &Value, account: &[Value]) -> Vec<String> {
    let mut ids = candidates(name, answer, account);
    let own = with_id(answer, name).is_some()
        || joined(account)
            .any(|row| [row.get_str("id"), row.get_str("meshPeerId")].contains(&Some(name)));
    if own && !ids.iter().any(|id| id == name) {
        ids.push(name.to_owned());
    }
    ids.retain(|id| with_id(answer, id).is_none_or(|row| row.get_str("where") == Some("device")));
    ids
}

#[cfg(test)]
#[path = "hub_route_tests.rs"]
mod tests;
