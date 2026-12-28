//! `settings.*` and `keybindings.*`: the config owners (plans/cmux-next/settings-react.md
//! section 3). Requests become `cmux_config` ops; refusals become catalog
//! errors with the owner's data in `details`.

use std::path::Path;
use std::sync::Arc;

use cmux_config::keybindings::edit::Target as KeybindingTarget;
use cmux_config::{
    Edit, EditKind, KeybindingsOp, KeybindingsRefusal, MAX_EDITS, Op, Origin, Refusal, Target,
    WriteMeta,
};
use serde_json::{Map, Value, json};

use super::{ParsedResourceRequest, mutation_result, validation_error};
use crate::resource::{ResourceError, ResourceOperation, WireDecimal};
use crate::workspace_registry::Actor;
use crate::{Mux, ResourceTarget};

pub(super) fn dispatch(
    mux: &Arc<Mux>,
    request: ParsedResourceRequest,
) -> Result<Value, ResourceError> {
    mux.resolve_resource_path(ResourceTarget::Session, &request.selectors)?;
    let operation = request.envelope.operation;
    let fields = &request.fields;
    match operation {
        ResourceOperation::SettingsSchema => Ok(schema_json()),
        ResourceOperation::SettingsList => {
            let section = fields.get("section").and_then(Value::as_str);
            Ok(mux.with_settings(|state| {
                Value::Array(state.list(section).iter().map(|row| row.to_json()).collect())
            }))
        }
        // `explain`: every layer's value, the winner and the last write (`cmux settings explain`).
        ResourceOperation::SettingsGet if fields.get("explain") == Some(&Value::Bool(true)) => {
            let target = target(fields)?;
            let layer = match fields.contains_key("project") {
                true => {
                    let folder = project_folder(fields)?;
                    let home = std::env::var_os("HOME").map(std::path::PathBuf::from);
                    cmux_config::project::find(&folder, home.as_deref()).map(|found| {
                        cmux_config::project::ProjectLayer::read(
                            &found,
                            cmux_config::Schema::embedded(),
                        )
                    })
                }
                false => None,
            };
            let history = mux.settings_history();
            Ok(mux.with_settings(|state| state.explain(&target, &history, layer.as_ref())))
        }
        ResourceOperation::SettingsGet if fields.contains_key("project") => {
            let (folder, key) = (project_folder(fields)?, project_key(fields)?);
            let home = std::env::var_os("HOME").map(std::path::PathBuf::from);
            let schema = cmux_config::Schema::embedded();
            let layer = cmux_config::project::find(&folder, home.as_deref())
                .map(|found| cmux_config::project::ProjectLayer::read(&found, schema));
            Ok(mux.with_settings(|state| {
                cmux_config::project::get_json(state, &key, &folder, layer.as_ref())
            }))
        }
        ResourceOperation::SettingsGet => {
            let target = target(fields)?;
            Ok(mux.with_settings(|state| state.get(&target).to_json()))
        }
        ResourceOperation::SettingsSnapshot => Ok(mux.settings_snapshot()),
        // Newest first, without each entry's file text.
        ResourceOperation::SettingsHistory => {
            let entries = mux.settings_history();
            Ok(json!({
                "entries": entries.iter().map(cmux_config::HistoryEntry::summary_json).collect::<Vec<_>>(),
            }))
        }
        ResourceOperation::SettingsEdit => {
            let file = edit_file(fields)?;
            let op = Op::Edit {
                edits: edits(fields)?,
                meta: meta(fields, request.envelope.idempotency_key.clone(), &request.actor, mux)?,
            };
            // The owner's file is fixed for its life, so this check holds for the apply after it.
            if let Some(file) = file
                && let Some(served) = mux.settings_file_mismatch(Path::new(file))
            {
                return Err(file_mismatch(file, &served));
            }
            match mux.settings_apply(op) {
                Ok(outcome) => mutation_result(
                    mux,
                    json!({"keys": outcome.keys, "applied": outcome.applied}),
                    outcome.revision,
                    outcome.replayed,
                ),
                Err(refusal) => Err(refusal_error(operation, &refusal)),
            }
        }
        ResourceOperation::SettingsSet | ResourceOperation::SettingsReset
            if fields.contains_key("project") =>
        {
            // A project write goes to `<project>/.cmux/cmux-next.json`, never the user's file
            // (cmux_config::project); the owner's state answers the schema and managed checks.
            let (folder, key) = (project_folder(fields)?, project_key(fields)?);
            let value = (operation == ResourceOperation::SettingsSet)
                .then(|| fields.get("value").cloned().unwrap_or(Value::Null));
            let origin = meta(fields, None, &request.actor, mux)?.origin;
            let revision = mux
                .with_settings(|state| {
                    cmux_config::project::write(state, &folder, &key, value, origin)
                        .map(|_| state.revision())
                })
                .map_err(|refusal| refusal_error(operation, &refusal))?;
            mutation_result(mux, json!({"keys": [key]}), revision, false)
        }
        ResourceOperation::SettingsSet
        | ResourceOperation::SettingsReset
        | ResourceOperation::SettingsResetAll
        | ResourceOperation::SettingsUndo
        | ResourceOperation::SettingsRestore
        | ResourceOperation::SettingsResetGroup => {
            let op = write_op(
                operation,
                fields,
                request.envelope.idempotency_key.clone(),
                &request.actor,
                mux,
            )?;
            match mux.settings_apply(op) {
                Ok(outcome) => mutation_result(
                    mux,
                    json!({"keys": outcome.keys}),
                    outcome.revision,
                    outcome.replayed,
                ),
                Err(refusal) => Err(refusal_error(operation, &refusal)),
            }
        }
        ResourceOperation::KeybindingsGet => Ok(mux.with_keybindings(|store| {
            let parsed = store.parsed();
            json!({
                "path": store.path().to_string_lossy(),
                "revision": WireDecimal::new(store.revision()),
                "entries": parsed.entries,
                "diagnostics": parsed.diagnostics,
            })
        })),
        ResourceOperation::KeybindingsSet
        | ResourceOperation::KeybindingsRemove
        | ResourceOperation::KeybindingsReset => {
            let op = keybindings_op(operation, fields)?;
            let origin = meta(fields, None, &request.actor, mux)?.origin.recorded();
            match mux.keybindings_apply(op, origin, request.envelope.idempotency_key.clone()) {
                Ok(outcome) => mutation_result(mux, json!({}), outcome.revision, outcome.replayed),
                Err(refusal) => Err(keybindings_error(operation, &refusal)),
            }
        }
        other => Err(ResourceError::operation_failed(
            other.wire_name().to_owned(),
            "not a settings operation",
            json!({}),
        )),
    }
}

/// The embedded schema without the conformance samples.
fn schema_json() -> Value {
    let schema = cmux_config::Schema::embedded();
    let rows = schema
        .rows
        .iter()
        .map(|row| {
            let mut raw = row.raw();
            if let Some(members) = raw.as_object_mut() {
                members.remove("accepts");
                members.remove("refuses");
            }
            raw
        })
        .collect::<Vec<_>>();
    json!({
        "version": schema.version,
        "schema_hash": schema.schema_hash,
        "sections": schema.sections,
        "rows": rows,
    })
}

fn target(fields: &Map<String, Value>) -> Result<Target, ResourceError> {
    if let Some(key) = fields.get("key").and_then(Value::as_str) {
        return Ok(Target::Key(key.to_owned()));
    }
    let path = fields
        .get("path")
        .and_then(Value::as_array)
        .ok_or_else(|| validation_error("settings need key or path", json!({"field":"key"})))?;
    let path = path
        .iter()
        .map(|part| part.as_str().map(str::to_owned))
        .collect::<Option<Vec<_>>>()
        .ok_or_else(|| validation_error("path holds strings", json!({"field":"path"})))?;
    Ok(Target::Path(path))
}

/// `project`: the absolute folder a project read or write names.
fn project_folder(fields: &Map<String, Value>) -> Result<std::path::PathBuf, ResourceError> {
    let folder = fields.get("project").and_then(Value::as_str).map(std::path::PathBuf::from);
    folder.filter(|folder| folder.is_absolute()).ok_or_else(|| {
        validation_error("project is an absolute folder path", json!({"field":"project"}))
    })
}

/// A project read or write names one settings key (`key`, never `path`).
fn project_key(fields: &Map<String, Value>) -> Result<String, ResourceError> {
    match target(fields)? {
        Target::Key(key) => Ok(key),
        Target::Path(path) => Ok(path.join(".")),
    }
}

/// `settings.edit`'s optional `file`: the settings file the caller means. An
/// owner serving another file refuses with `settings.file_mismatch`.
fn edit_file(fields: &Map<String, Value>) -> Result<Option<&str>, ResourceError> {
    match fields.get("file") {
        None => Ok(None),
        Some(Value::String(file)) if !file.is_empty() => Ok(Some(file)),
        Some(_) => {
            Err(validation_error("file is a non-empty path string", json!({"field":"file"})))
        }
    }
}

/// `settings.file_mismatch`: this owner reads and writes `served`, not `file`;
/// nothing was written.
fn file_mismatch(file: &str, served: &Path) -> ResourceError {
    ResourceError::new(
        "settings.file_mismatch",
        format!(
            "this daemon's settings owner serves {}, not {file}; nothing was written",
            served.display()
        ),
        json!({"file": file, "path": served.to_string_lossy()}),
        false,
    )
}

/// `settings.edit`'s `edits`: `{op, key | path, value?}` each, where `op` is
/// `set`, `set_exact`, `set_unset`, `reset` or `reset_unchanged`; `value` is
/// the value to set or the value expected, and `reset` takes none.
fn edits(fields: &Map<String, Value>) -> Result<Vec<Edit>, ResourceError> {
    let items = fields
        .get("edits")
        .and_then(Value::as_array)
        .ok_or_else(|| validation_error("settings.edit needs edits", json!({"field":"edits"})))?;
    if items.is_empty() || items.len() > MAX_EDITS {
        return Err(validation_error(
            &format!("edits holds 1 to {MAX_EDITS} edits"),
            json!({"field":"edits"}),
        ));
    }
    items.iter().enumerate().map(|(index, item)| edit(index, item)).collect()
}

fn edit(index: usize, item: &Value) -> Result<Edit, ResourceError> {
    let field = |name: &str| json!({"field": format!("edits[{index}].{name}")});
    let members = item.as_object().ok_or_else(|| {
        validation_error(
            "an edit is {op, key | path, value?}",
            json!({"field": format!("edits[{index}]")}),
        )
    })?;
    if let Some(extra) =
        members.keys().find(|name| !matches!(name.as_str(), "op" | "key" | "path" | "value"))
    {
        return Err(validation_error("an edit takes op, key, path and value", field(extra)));
    }
    if members.contains_key("key") == members.contains_key("path") {
        return Err(validation_error("an edit names exactly one of key and path", field("key")));
    }
    let target = target(members)?;
    let value = members.get("value").cloned();
    let op = members.get("op").and_then(Value::as_str);
    let kind = match (op, value) {
        (Some("set"), Some(value)) => EditKind::Set(value),
        (Some("set_exact"), Some(value)) => EditKind::SetExact(value),
        (Some("set_unset"), Some(value)) => EditKind::SetUnset(value),
        (Some("reset_unchanged"), Some(value)) => EditKind::ResetUnchanged(value),
        (Some("reset"), None) => EditKind::Reset,
        (Some("reset"), Some(_)) => {
            return Err(validation_error("a reset edit takes no value", field("value")));
        }
        (Some("set" | "set_exact" | "set_unset" | "reset_unchanged"), None) => {
            return Err(validation_error("this edit needs value", field("value")));
        }
        _ => {
            return Err(validation_error(
                "op is set, set_exact, set_unset, reset or reset_unchanged",
                field("op"),
            ));
        }
    };
    Ok(Edit { target, kind })
}

fn meta(
    fields: &Map<String, Value>,
    key: Option<String>,
    actor: &Actor,
    mux: &Mux,
) -> Result<WriteMeta, ResourceError> {
    let if_revision = fields
        .get("if_revision")
        .map(|value| {
            serde_json::from_value::<WireDecimal>(value.clone()).map(WireDecimal::get).map_err(
                |_| {
                    validation_error(
                        "if_revision is a decimal string",
                        json!({"field":"if_revision"}),
                    )
                },
            )
        })
        .transpose()?;
    // A sandboxed app, a peer on another machine or a helper app is an
    // agent, whatever it declares.
    let declared = Origin::parse(fields.get("origin").and_then(Value::as_str));
    let origin = match actor {
        Actor::App { .. } | Actor::Peer { .. } | Actor::Helper { .. } => Origin::Mcp,
        // The app writes as `app` once it saw the person: its `user` (an undo it asks about first)
        // changes no security setting.
        Actor::Frontend { .. } if declared == Origin::App => declared,
        Actor::Daemon => declared,
        // Where a cmux app can prove itself, a caller that did not is a terminal, or another
        // machine's client through its circuit here: saying `user` makes neither the person.
        _ if mux.control_clients().app_trust_can_prove() => declared.unproved(),
        _ => declared,
    };
    Ok(WriteMeta { origin, idempotency_key: key, if_revision })
}

fn write_op(
    operation: ResourceOperation,
    fields: &Map<String, Value>,
    key: Option<String>,
    actor: &Actor,
    mux: &Mux,
) -> Result<Op, ResourceError> {
    Ok(match operation {
        ResourceOperation::SettingsSet => Op::Set {
            target: target(fields)?,
            value: fields.get("value").cloned().unwrap_or(Value::Null),
            meta: meta(fields, key, actor, mux)?,
        },
        ResourceOperation::SettingsReset => {
            Op::Reset { target: target(fields)?, meta: meta(fields, key, actor, mux)? }
        }
        ResourceOperation::SettingsUndo => Op::Undo { meta: meta(fields, key, actor, mux)? },
        ResourceOperation::SettingsRestore => Op::Restore {
            revision: restore_revision(fields)?,
            meta: meta(fields, key, actor, mux)?,
        },
        ResourceOperation::SettingsResetGroup => Op::ResetGroup {
            group: fields
                .get("group")
                .and_then(Value::as_str)
                .filter(|group| !group.is_empty())
                .map(str::to_owned)
                .ok_or_else(|| {
                    validation_error(
                        "settings.reset_group needs group (a section or section.group)",
                        json!({"field":"group"}),
                    )
                })?,
            meta: meta(fields, key, actor, mux)?,
        },
        _ => Op::ResetAll { meta: meta(fields, key, actor, mux)? },
    })
}

/// `settings.restore`'s `revision`: a history entry's revision, a decimal string.
fn restore_revision(fields: &Map<String, Value>) -> Result<u64, ResourceError> {
    fields
        .get("revision")
        .cloned()
        .and_then(|value| serde_json::from_value::<WireDecimal>(value).ok())
        .map(WireDecimal::get)
        .ok_or_else(|| {
            validation_error(
                "settings.restore needs revision, a decimal string (see settings.history)",
                json!({"field":"revision"}),
            )
        })
}

/// `{command, key, when?}`; `default_command` fills a `replaces` that names
/// only keys (the binding's own command).
fn binding(
    fields: &Map<String, Value>,
    default_command: Option<&str>,
) -> Result<KeybindingTarget, ResourceError> {
    let text = |name: &str| fields.get(name).and_then(Value::as_str).map(str::to_owned);
    let command = text("command")
        .or_else(|| default_command.map(str::to_owned))
        .ok_or_else(|| validation_error("a binding needs command", json!({"field":"command"})))?;
    let key = text("key")
        .ok_or_else(|| validation_error("a binding needs key", json!({"field":"key"})))?;
    Ok(KeybindingTarget { command, key, when: text("when") })
}

fn keybindings_op(
    operation: ResourceOperation,
    fields: &Map<String, Value>,
) -> Result<KeybindingsOp, ResourceError> {
    Ok(match operation {
        ResourceOperation::KeybindingsSet => {
            let target = binding(fields, None)?;
            let replaces = match fields.get("replaces") {
                None | Some(Value::Null) => None,
                Some(Value::Object(old)) => Some(binding(old, Some(&target.command))?),
                Some(_) => {
                    return Err(validation_error(
                        "replaces is {key, when?, command?}",
                        json!({"field":"replaces"}),
                    ));
                }
            };
            let args = match fields.get("args") {
                None | Some(Value::Null) => None,
                Some(args @ Value::Object(members)) if !members.is_empty() => Some(args.clone()),
                Some(Value::Object(_)) => None,
                Some(_) => {
                    return Err(validation_error("args is an object", json!({"field":"args"})));
                }
            };
            KeybindingsOp::Set { binding: target, args, replaces }
        }
        ResourceOperation::KeybindingsRemove => {
            KeybindingsOp::Remove { target: binding(fields, None)? }
        }
        _ => KeybindingsOp::Reset {
            command: fields.get("command").and_then(Value::as_str).map(str::to_owned).ok_or_else(
                || validation_error("reset needs command", json!({"field":"command"})),
            )?,
        },
    })
}

fn keybindings_error(operation: ResourceOperation, refusal: &KeybindingsRefusal) -> ResourceError {
    match refusal {
        KeybindingsRefusal::Invalid(message) | KeybindingsRefusal::Unreadable(message) => {
            ResourceError::new(refusal.code(), message, json!({}), false)
        }
        KeybindingsRefusal::IdempotencyConflict { key, committed } => {
            ResourceError::idempotency_conflict(key, committed)
        }
        KeybindingsRefusal::Io(message) => ResourceError::operation_failed(
            operation.wire_name().to_owned(),
            message,
            json!({"code": refusal.code()}),
        ),
    }
}

/// The catalog error for an owner refusal.
fn refusal_error(operation: ResourceOperation, refusal: &Refusal) -> ResourceError {
    let message = refusal.to_string();
    let data = refusal.data();
    match refusal {
        Refusal::Managed { .. } => settings_error("settings.managed", &message, data),
        Refusal::InvalidValue { .. } => settings_error("settings.invalid", &message, data),
        Refusal::AgentRefused { .. } => settings_error("settings.agent_refused", &message, data),
        Refusal::Removed { .. } => settings_error("settings.removed", &message, data),
        Refusal::InvalidParams { .. } => ResourceError::validation_invalid(None, message),
        Refusal::IdempotencyConflict { .. } => {
            ResourceError::new("idempotency.conflict", message, data, false)
        }
        Refusal::RevisionConflict { expected, actual } => {
            ResourceError::revision_conflict(*expected, *actual)
        }
        Refusal::FileUnreadable { .. } | Refusal::Io { .. } => ResourceError::operation_failed(
            operation.wire_name().to_owned(),
            message,
            json!({"code": refusal.code()}),
        ),
    }
}

/// Drops null members (the catalog marks optional fields absent, not null).
fn settings_error(code: &str, message: &str, data: Value) -> ResourceError {
    let details = match data {
        Value::Object(members) => {
            Value::Object(members.into_iter().filter(|(_, value)| !value.is_null()).collect())
        }
        other => other,
    };
    ResourceError::new(code, message, details, false)
}

#[cfg(test)]
#[path = "config_tests.rs"]
mod tests;
