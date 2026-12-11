//! `workspace list` (the CLI and MCP `workspace_list`) also lists the
//! workspaces on the cmux Cloud machines the app is connected to.
//!
//! The local daemon answers `workspace.list` with its own session's
//! workspaces. A Cloud workspace lives in the Cloud machine's daemon, which
//! only the app is connected to (`services.machines`), and the local daemon
//! cannot route a read there (`--machine vm-…` was `selector.not_found`). So
//! a workspace `cmux cloud new-workspace` had just opened was in no list an
//! agent reads (Leo, 2026-11-02: "chief will be using this kind of flow").
//!
//! After the daemon answers, the app's `cloud.machines` (a main-actor read of
//! its stores, no network) adds one row per Cloud workspace, marked with its
//! machine: `machine_id` (the Cloud id `cloud new-workspace` answers),
//! `machine_name`, `target: machine:<id>` and `origin: "cloud"`, its
//! `workspace_id` (the durable id `cloud new-workspace` answers) and, on
//! registry daemons, its `ws_…` id as `id`. Machines made from one image can
//! list the same workspace ids, so a Cloud row is named by `machine_id` and
//! `id` together.
//!
//! `--machine <vm-…|machine:vm-…|title>` (MCP: `machine`) lists one Cloud
//! machine's workspaces. Reading the app fails open: with no app, or Cloud
//! off, the daemon's list stands alone.

use serde_json::{Map, Value, json};

/// Every Cloud workspace in the app's `cloud.machines` rows, as
/// `workspace list` rows.
pub(super) fn rows(machines: &[Value]) -> Vec<Value> {
    machines.iter().flat_map(machine_rows).collect()
}

/// One Cloud machine's workspaces as `workspace list` rows.
pub(super) fn machine_rows(machine: &Value) -> Vec<Value> {
    let Some(machine_id) = machine.get("id").and_then(Value::as_str).filter(|id| !id.is_empty())
    else {
        return Vec::new();
    };
    let text = |key: &str| machine.get(key).and_then(Value::as_str).filter(|text| !text.is_empty());
    let machine_name = text("title").unwrap_or(machine_id);
    let workspaces = machine.get("workspaces").and_then(Value::as_array);
    workspaces
        .into_iter()
        .flatten()
        .filter_map(|workspace| {
            let key = workspace.get("id").and_then(Value::as_str).filter(|id| !id.is_empty())?;
            let resource =
                workspace.get("resource_id").and_then(Value::as_str).filter(|id| !id.is_empty());
            let mut row = Map::new();
            row.insert("id".into(), json!(resource.unwrap_or(key)));
            row.insert("workspace_id".into(), json!(key));
            row.insert(
                "name".into(),
                workspace.get("name").filter(|name| name.is_string()).cloned().unwrap_or(json!("")),
            );
            row.insert("machine_id".into(), json!(machine_id));
            row.insert("machine_name".into(), json!(machine_name));
            row.insert("target".into(), json!(format!("machine:{machine_id}")));
            row.insert("origin".into(), json!("cloud"));
            row.insert("pinned".into(), workspace.get("pinned").cloned().unwrap_or(json!(false)));
            row.insert(
                "group_id".into(),
                workspace.get("group_id").cloned().unwrap_or(Value::Null),
            );
            row.insert(
                "group_name".into(),
                workspace.get("group_name").cloned().unwrap_or(Value::Null),
            );
            row.insert(
                "sidebar_position".into(),
                workspace.get("sidebar_position").cloned().unwrap_or(Value::Null),
            );
            if let Some(daemon) = text("daemon") {
                row.insert("daemon".into(), json!(daemon));
            }
            Some(Value::Object(row))
        })
        .collect()
}

/// The Cloud machine `selector` names: its Cloud id (`vm-…`), its target
/// (`machine:vm-…`) or its exact title. `Ok(None)`: no Cloud machine has it.
/// A title two machines share is ambiguous: name the machine by its id.
pub(super) fn find<'a>(machines: &'a [Value], selector: &str) -> Result<Option<&'a Value>, Value> {
    // `name:` is the CLI's escape for a name that is no plain selector (`build_box`).
    let selector = selector.strip_prefix("name:").unwrap_or(selector);
    let id = super::vm_words::bare_id(selector);
    if let Some(machine) =
        machines.iter().find(|machine| machine.get("id").and_then(Value::as_str) == Some(id))
    {
        return Ok(Some(machine));
    }
    let titled = machines
        .iter()
        .filter(|machine| machine.get("title").and_then(Value::as_str) == Some(selector))
        .collect::<Vec<_>>();
    match titled.as_slice() {
        [] => Ok(None),
        [machine] => Ok(Some(machine)),
        several => Err(json!({
            "code": "selector.ambiguous",
            "message": format!("more than one Cloud machine is named {selector:?}; use its id"),
            "details": {
                "scope": "machine",
                "candidates": several.iter().filter_map(|machine| machine.get("id")).collect::<Vec<_>>(),
            },
            "retryable": false,
        })),
    }
}

/// `result` (the daemon's rows: an array, or `{"items": [...]}`) with
/// `rows` appended.
pub(super) fn append(mut result: Value, rows: Vec<Value>) -> Value {
    if rows.is_empty() {
        return result;
    }
    match &mut result {
        Value::Array(listed) => listed.extend(rows),
        Value::Object(object) => {
            if let Some(Value::Array(listed)) = object.get_mut("items") {
                listed.extend(rows);
            }
        }
        _ => {}
    }
    result
}

/// Keep Cloud workspace rows for the shared `workspace.list --pinned` filter.
pub(super) fn filter_pinned(result: Value, pinned: Option<bool>) -> Value {
    let Some(pinned) = pinned else { return result };
    match result {
        Value::Array(rows) => Value::Array(
            rows.into_iter()
                .filter(|row| row.get("pinned").and_then(Value::as_bool).unwrap_or(false) == pinned)
                .collect(),
        ),
        Value::Object(mut object) => {
            if let Some(Value::Array(rows)) = object.remove("items") {
                object.insert(
                    "items".into(),
                    Value::Array(
                        rows.into_iter()
                            .filter(|row| {
                                row.get("pinned").and_then(Value::as_bool).unwrap_or(false)
                                    == pinned
                            })
                            .collect(),
                    ),
                );
            }
            Value::Object(object)
        }
        other => other,
    }
}

/// The app's `cloud.machines` rows from a reply, `None` when it has none
/// (an older app, a refusal).
pub(super) fn machines_of(reply: &Value) -> Option<Vec<Value>> {
    reply.get("machines").and_then(Value::as_array).cloned()
}

/// The CLI's best-effort read of the app's Cloud machines: `None` with no
/// app, an explicit daemon route the app does not own, or a failed read.
pub(super) fn read(global: &super::GlobalArgs) -> Option<Vec<Value>> {
    if global.app_socket.is_none() && !super::cloud_machines::app_found() {
        return None;
    }
    let socket = super::app::socket_path(global).ok()?;
    super::cloud_machines::read_by_deadline(socket).ok()
}

/// The app's whole `cloud.machines` answer, or why it could not be read; `None` with no
/// app or an explicit daemon route the app does not own (as [`read`]).
pub(super) fn read_reply(global: &super::GlobalArgs) -> Option<Result<Value, String>> {
    if global.app_socket.is_none() && !super::cloud_machines::app_found() {
        return None;
    }
    Some(super::app::socket_path(global).and_then(super::cloud_machines::reply_by_deadline))
}

/// Whether a `workspace list` result takes the Cloud rows: the session the
/// app owns (no `--machine`, no `--socket`, and no `--session` but the app's
/// own: the bundled `cmux --session cmux-app-nightly` is still its app's).
fn joins(global: &super::GlobalArgs) -> bool {
    global.machine.is_none()
        && global.socket.is_none()
        && global.session.as_deref().is_none_or(|session| app_session().as_deref() == Some(session))
}

/// The daemon session of the cmux app this `cmux` belongs to, if any.
fn app_session() -> Option<String> {
    let exe = std::env::current_exe().ok();
    crate::app_identity::AppIdentity::detect(|key| std::env::var(key).ok(), exe.as_deref())?
        .daemon_session()
}

/// The Cloud rows `workspace list` appends for this invocation: none when it
/// names its own daemon route, or the app answers no Cloud machines. A
/// `--workspace` selector resolves over the daemon's rows and these
/// (`agents chat new`, agents/chat_control.rs): the set the list prints.
pub(super) fn listed_rows(global: &super::GlobalArgs) -> Vec<Value> {
    if !joins(global) {
        return Vec::new();
    }
    read(global).map(|machines| printed(rows(&machines))).unwrap_or_default()
}

/// The daemon's `workspace list` with the app's Cloud workspaces appended.
pub(super) fn merge(global: &super::GlobalArgs, result: Value) -> Value {
    append(result, listed_rows(global))
}

/// `--machine <Cloud machine> workspace list`: the local daemon has no such
/// machine (`selector.not_found`, or `validation.invalid` for a title such as
/// `build_box`), so the app's rows for it answer. `None` for a machine the
/// app does not have, whose daemon error then stands.
pub(super) fn for_machine(
    global: &super::GlobalArgs,
    plan: &super::command::RequestPlan,
    error: &Value,
) -> Option<Result<Value, Value>> {
    use super::command::WireOperation;
    use cmux_tui_core::resource::ResourceOperation;
    if !matches!(plan.operation, WireOperation::Typed(ResourceOperation::WorkspaceList))
        || !matches!(error["code"].as_str(), Some("selector.not_found" | "validation.invalid"))
    {
        return None;
    }
    let selector = global.machine.as_deref()?;
    let machines = read(global)?;
    match find(&machines, selector) {
        Ok(Some(machine)) => Some(Ok(Value::Array(printed(machine_rows(machine))))),
        Ok(None) => None,
        Err(ambiguous) => Some(Err(ambiguous)),
    }
}

/// Rows as the CLI prints them: each `target` is `vm:ID` (vm_words.rs); MCP keeps the app's.
fn printed(rows: Vec<Value>) -> Vec<Value> {
    rows.into_iter()
        .map(|mut row| {
            if let Some(Value::String(target)) = row.get_mut("target") {
                *target = super::vm_words::respell(target);
            }
            row
        })
        .collect()
}

#[cfg(test)]
mod tests;
