//! `--machine <Cloud VM>` for every session verb (`terminal list`, `tab list`, `pane …`).
//!
//! The local daemon has no Cloud VM in its catalog, so copying `--machine vm:ID` into its
//! request answered `selector.not_found` (or `validation.invalid` for a `vm_…` id) for every
//! verb but `workspace list`, which the app's rows answered (cloud_workspaces.rs). The VM's own
//! daemon answers every verb, and the app already holds a link to it: `cloud.machine_stream
//! {machine}` answers a local socket each connection of which reaches that daemon (the socket
//! `cmux chat --on vm:… --wait` observes, cloud_start_chat.rs). So a request whose `--machine`
//! names a Cloud VM goes there whole: the same request, on that socket, without the `machine`
//! selector (the VM's daemon is its own `current` machine).
//!
//! A VM is named as everywhere else: `vm:ID`, its `vm_…` id, `machine:ID`, or its one title in
//! the app's list. `vm:ID` is a VM whatever the app says; any other word is one only when the
//! app lists it. Every other word may name one of the person's Macs (hub_route.rs). Which
//! commands go there, and that none runs here instead, is machine_gate.rs.

use serde_json::{Value, json};

#[path = "hub_route.rs"]
mod hub_route;
#[path = "known_names.rs"]
mod known_names;

/// Where a request with `--machine` goes.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum Route {
    /// No machine of that name anywhere but, maybe, this one.
    Local,
    /// The VM's daemon, through the app's link socket.
    /// `mac`: one of the person's Macs, over the hub.
    Link { machine_id: String, socket: String, mac: bool },
    /// A Cloud VM was named but cannot be reached: the error to print.
    Refused(Value),
}

/// Whether `selector` says it is a Cloud VM whatever the app lists: `vm:ID`.
fn definite_vm(selector: &str) -> Option<&str> {
    selector.strip_prefix("vm:").filter(|id| !id.is_empty())
}

/// Whether `selector` looks like a Cloud VM's id (`vm_…`, `vm-…`, `machine:…`), so a VM the app
/// does not list is a VM it does not know, not a local machine's name.
fn vm_shaped(selector: &str) -> bool {
    selector.starts_with("vm:")
        || selector.starts_with("vm_")
        || selector.starts_with("vm-")
        || selector.starts_with("machine:")
}

/// The route for `--machine selector`. `machines`: the app's `cloud.machines` rows (`None`
/// with no app); `stream`: the app's link socket for a machine id, or its refusal.
pub(super) fn decide(
    selector: &str,
    machines: impl FnOnce() -> Option<Result<Value, String>>,
    stream: impl FnOnce(&str) -> Result<String, Value>,
) -> Route {
    // The local daemon's own words: `current`, and its `machine_…` ids.
    if selector == "current" || selector.starts_with("machine_") {
        return Route::Local;
    }
    let Some(listed) = machines() else {
        if !vm_shaped(selector) {
            return Route::Local;
        }
        let id = definite_vm(selector).unwrap_or_else(|| super::vm_words::bare_id(selector));
        return Route::Refused(error(
            "cloud.app_required",
            format!("vm:{id} is a Cloud VM, and only the cmux app reaches one; open the cmux app"),
            json!({"machine": selector}),
        ));
    };
    let rows = listed
        .as_ref()
        .ok()
        .and_then(|reply| reply.get("machines"))
        .and_then(Value::as_array)
        .map_or(&[][..], Vec::as_slice);
    let machine_id = match super::cloud_workspaces::find(rows, selector) {
        Ok(Some(machine)) => machine.get("id").and_then(Value::as_str).map(str::to_owned),
        Ok(None) => None,
        Err(ambiguous) => return Route::Refused(ambiguous),
    };
    use super::cloud_machines::{Lookup, lookup};
    let Some(machine_id) = machine_id else {
        if vm_shaped(selector) {
            let id = super::vm_words::bare_id(selector);
            // A degraded list says nothing about a VM missing from it: never "no such VM".
            if let Lookup::Unknown(why) = lookup(None::<()>, listed.as_ref().map_err(Clone::clone))
            {
                let mut refusal = error(
                    "cloud.list_unread",
                    format!(
                        "can't tell whether vm:{id} is one of your Cloud VMs: {why}; run this again in a moment"
                    ),
                    json!({"scope": "machine", "selector": selector}),
                );
                if let Some(fields) = refusal.as_object_mut() {
                    fields.insert("retryable".to_owned(), json!(true));
                }
                return Route::Refused(refusal);
            }
            return Route::Refused(error(
                "selector.not_found",
                format!("no Cloud VM of yours has the id {id}; run `cmux vm ls` for your VMs"),
                json!({"scope": "machine", "selector": selector, "next": "cmux vm ls"}),
            ));
        }
        return Route::Local;
    };
    match stream(&machine_id) {
        Ok(socket) => Route::Link { machine_id, socket, mac: false },
        Err(refusal) => {
            let reason = refusal
                .get("message")
                .and_then(Value::as_str)
                .unwrap_or("the app has no link to it")
                .to_owned();
            Route::Refused(error(
                "machine.unreachable",
                format!(
                    "vm:{machine_id} has no link from the cmux app ({reason}); resume it with \
                     `cmux vm resume {machine_id}` or open it in the app, then run this again"
                ),
                json!({"machine": machine_id, "app": refusal}),
            ))
        }
    }
}

fn error(code: &str, message: String, details: Value) -> Value {
    json!({"code": code, "message": message, "details": details, "retryable": false})
}

/// Where `--machine selector` goes, read from the app and from acpmux here: a Cloud VM, else one
/// of the person's Macs. A name both have is refused with the ids. `reads`: the command changes
/// nothing there, so it may go to a name that only some of the lists could be asked about.
pub(super) fn route(global: &super::GlobalArgs, selector: &str, reads: bool) -> Route {
    let vms_unread = std::cell::RefCell::new(None);
    let found = decide(
        selector,
        || {
            let listed = super::cloud_workspaces::read_reply(global);
            vms_unread.replace(vms_unread_why(listed.as_ref()));
            listed
        },
        |machine| link_socket(global, machine),
    );
    let ask = hub_route::Ask { global, selector, reads, vms_unread: vms_unread.into_inner() };
    match found {
        Route::Local => match hub_route::route(&ask) {
            Some(Ok((machine_id, socket))) => Route::Link { machine_id, socket, mac: true },
            Some(Err(error)) => Route::Refused(error),
            None => Route::Local,
        },
        Route::Link { machine_id, socket, mac }
            if super::vm_words::bare_id(selector) != machine_id =>
        {
            match hub_route::also_named(&ask, &machine_id) {
                Ok(()) => Route::Link { machine_id, socket, mac },
                Err(error) => Route::Refused(error),
            }
        }
        found => found,
    }
}

/// Why the app's list of Cloud VMs cannot say that none has a name.
fn vms_unread_why(listed: Option<&Result<Value, String>>) -> Option<String> {
    match listed {
        None => Some("no cmux app to read your Cloud VMs from".to_owned()),
        Some(Err(why)) => Some(why.clone()),
        Some(Ok(listed)) => super::cloud_machines::unread_why(listed),
    }
}

/// The app's link socket to Cloud machine `machine` (`cloud.machine_stream`).
pub(super) fn link_socket(global: &super::GlobalArgs, machine: &str) -> Result<String, Value> {
    let mut stream = super::app::connect_command(global)?;
    let answer = super::app::request(
        &mut stream,
        "cloud.machine_stream",
        json!({"machine": machine}),
        std::time::Duration::from_secs(10),
    )
    .map_err(|message| json!({"code": "app.transport", "message": message}))?;
    let answer = answer?;
    answer.get("socket").and_then(Value::as_str).map(str::to_owned).ok_or_else(
        || json!({"code": "machine_stream.unavailable", "message": "the app answered no socket"}),
    )
}

/// Asks the Mac `machine_id` again whether it takes this machine's commands: its refusal.
pub(super) fn ask_again(selector: &str, machine_id: &str) -> Result<(), Value> {
    hub_route::probe(selector, machine_id, crate::remote_cli::acpmux_call)
}

#[cfg(test)]
mod tests;
