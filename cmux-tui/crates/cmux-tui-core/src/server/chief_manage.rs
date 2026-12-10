//! A Chief that makes and edits other Chiefs (Lawrence
//! 2026-10-14: "ensure that chiefs ... have tools (via cli/mcp) to make and
//! edit other chiefs"). hq .cmux-scratch/hqec-slack/CHIEF-TOOLS.md.
//!
//! The caller is a Chief only by the daemon's own proof: a Unix connection
//! bound to a live record with that Chief's minted participant token
//! (chief_registry_resource.rs `caller`); no env and no client claim counts.
//! With the `chiefs` tool in its record a Chief may create a Chief and change
//! another Chief's profile and picture, never beyond its own grant:
//!
//! - a new or edited record's grant is within the caller's: `tools` and
//!   `self_edit` are subsets; `harnesses` is any when the caller's is empty
//!   (every harness), else a non-empty subset; the engine harness is one the
//!   caller may use (any when its `harnesses` is empty); model and effort
//!   are free (Lawrence 2026-10-19, u2586: "chiefs can edit ... the
//!   configuration of all chiefs");
//! - every profile field of another Chief may change (name, role, picture,
//!   personality, instructions, engine), whoever made it; an edit needs the
//!   target's CURRENT grant within the caller's too, so no Chief rewrites a
//!   Chief that holds more than it does;
//! - a locked Chief (`locked`, the person's switch) refuses every Chief's
//!   write (`chief_locked`), and `locked` itself is never a Chief's to set;
//! - every write is a kept revision the person (or a Chief within these
//!   rules) can undo (`chief.profile.undo`);
//! - a Chief never edits itself here (the self_edit path takes `chief == me`);
//! - the default Chief's tools, harnesses and self_edit are never a Chief's
//!   to change;
//! - no Chief deletes a Chief;
//! - a create fills the grant fields it omits from the caller (the default
//!   tools the caller holds, its harnesses and engine fields, the default
//!   self_edit it holds), so a plain create succeeds inside the ceiling;
//!
//! A Chief changing itself keeps the person's `self_edit` rule
//! (chief_registry_resource.rs); `chiefs` does not widen it.

use serde_json::{Map, Value, json};

use super::{ResourceError, ResourceOperation};
use crate::chief_registry::{
    self, ChiefRecord, ChiefStore, DEFAULT_CHIEF, DEFAULT_NEW_TOOLS, ENGINE_FIELDS, GRANT_FIELDS,
    Refusal,
};

use ResourceOperation as Op;

/// The tool name in a record's `tools` that carries the right.
const GRANT: &str = "chiefs";

/// Checks a write the Chief `me` makes on another Chief (or a create), and
/// for a create fills the omitted grant fields of `profile` from the caller.
/// `Err` is the typed refusal; nothing is written then.
pub(super) fn check(
    store: &ChiefStore,
    operation: Op,
    me: &str,
    chief: &str,
    profile: &mut Map<String, Value>,
) -> Result<(), ResourceError> {
    if !crate::chief_policy::multiple_chiefs_enabled() {
        return Err(crate::chief_policy::disabled_error(operation));
    }
    let caller = load(store, operation, me)?;
    if !matches!(
        operation,
        Op::ChiefProfileCreate
            | Op::ChiefProfileClone
            | Op::ChiefProfileUpdate
            | Op::ChiefProfileAvatarSet
    ) {
        return Err(deny(operation, "chief_delete_denied", "only the person deletes a Chief", &[]));
    }
    if !caller.tools.iter().any(|t| t == GRANT) {
        return Err(deny(
            operation,
            "chief_manage_denied",
            "this Chief has no chiefs tool; the person grants it",
            &[],
        ));
    }
    if profile.contains_key("locked") {
        return Err(deny(
            operation,
            "chief_lock_person_only",
            "only the person locks or unlocks a Chief",
            &["locked"],
        ));
    }
    if operation == Op::ChiefProfileCreate {
        fill_create_defaults(&caller, profile);
        let draft = ChiefRecord {
            id: String::new(),
            display_name: String::new(),
            role: String::new(),
            personality: String::new(),
            instructions: String::new(),
            avatar: None,
            tools: Vec::new(),
            harnesses: Vec::new(),
            engine: chief_registry::Engine::default(),
            self_edit: Vec::new(),
            locked: false,
            is_default: false,
            rev: 0,
            created_at: String::new(),
            updated_at: String::new(),
            created_by: None,
        };
        let wanted = chief_registry::preview(&draft, profile);
        return within(operation, "grant_exceeds_caller", &caller, &wanted);
    }
    if operation == Op::ChiefProfileClone {
        let source = match store.get_selector(chief) {
            Ok(Some(source)) => source,
            Ok(None) => {
                return Err(ResourceError::operation_failed(
                    operation.wire_name(),
                    Refusal::NotFound.reason(),
                    json!({}),
                ));
            }
            Err(e) => {
                return Err(ResourceError::operation_failed(
                    operation.wire_name(),
                    "internal",
                    json!({"message": format!("{e:#}")}),
                ));
            }
        };
        if source.locked {
            return Err(deny(
                operation,
                "chief_locked",
                "the person locked this Chief; only they change it",
                &[],
            ));
        }
        copy_profile_fields(&source, profile);
        return within(operation, "grant_exceeds_caller", &caller, &source).and_then(|_| {
            let draft = chief_registry::preview(&source, profile);
            within(operation, "grant_exceeds_caller", &caller, &draft)
        });
    }
    let target = load(store, operation, chief)?;
    if target.locked {
        return Err(deny(
            operation,
            "chief_locked",
            "the person locked this Chief; only they change it",
            &[],
        ));
    }
    if target.id == DEFAULT_CHIEF {
        let named: Vec<&str> = GRANT_FIELDS
            .iter()
            .copied()
            .filter(|f| !ENGINE_FIELDS.contains(f) && profile.contains_key(*f))
            .collect();
        if !named.is_empty() {
            return Err(deny(
                operation,
                "chief_default_grant",
                "the default Chief's grant is the person's",
                &named,
            ));
        }
    }
    within(operation, "target_exceeds_caller", &caller, &target)?;
    let next = chief_registry::preview(&target, profile);
    within(operation, "grant_exceeds_caller", &caller, &next)
}

/// The ledger actor of a Chief's write on another Chief or a create.
pub(super) fn actor(me: &str) -> String {
    format!("{me} via chief")
}

/// Omitted grant fields of a Chief's create, from the caller's grant.
fn fill_create_defaults(caller: &ChiefRecord, profile: &mut Map<String, Value>) {
    let holds = |set: &[String], item: &str| set.iter().any(|s| s == item);
    if !profile.contains_key("tools") {
        let tools: Vec<&str> =
            DEFAULT_NEW_TOOLS.iter().copied().filter(|t| holds(&caller.tools, t)).collect();
        profile.insert("tools".into(), json!(tools));
    }
    if !profile.contains_key("harnesses") {
        profile.insert("harnesses".into(), json!(caller.harnesses));
    }
    if !profile.contains_key("self_edit") {
        let mine: Vec<String> = chief_registry::full_self_edit()
            .into_iter()
            .filter(|f| holds(&caller.self_edit, f))
            .collect();
        profile.insert("self_edit".into(), json!(mine));
    }
    for (field, value) in [
        ("harness", &caller.engine.harness),
        ("model", &caller.engine.model),
        ("effort", &caller.engine.effort),
    ] {
        if let Some(value) = value
            && !profile.contains_key(field)
        {
            profile.insert(field.into(), json!(value));
        }
    }
}

/// Clone starts with the source's profile and grant, then applies the fields
/// the caller supplied as overrides. The source's avatar bytes are copied by
/// the registry transaction itself.
fn copy_profile_fields(source: &ChiefRecord, profile: &mut Map<String, Value>) {
    let source_value = serde_json::to_value(source).unwrap_or_else(|_| json!({}));
    let Some(source) = source_value.as_object() else { return };
    for field in
        ["display_name", "role", "personality", "instructions", "tools", "harnesses", "self_edit"]
    {
        if let Some(value) = source.get(field) {
            profile.entry(field.to_owned()).or_insert_with(|| value.clone());
        }
    }
    if let Some(engine) = source.get("engine").and_then(Value::as_object) {
        for field in ["harness", "model", "effort"] {
            if !profile.contains_key(field) {
                if let Some(value) = engine.get(field) {
                    profile.insert(field.to_owned(), value.clone());
                }
            }
        }
    }
}

/// `Ok` when `record`'s grant is within `caller`'s, else the fields that are
/// not, under `reason`.
fn within(
    operation: Op,
    reason: &str,
    caller: &ChiefRecord,
    record: &ChiefRecord,
) -> Result<(), ResourceError> {
    let subset = |of: &[String], items: &[String]| items.iter().all(|i| of.contains(i));
    let mut over = Vec::new();
    if !subset(&caller.tools, &record.tools) {
        over.push("tools");
    }
    if !caller.harnesses.is_empty()
        && (record.harnesses.is_empty() || !subset(&caller.harnesses, &record.harnesses))
    {
        over.push("harnesses");
    }
    // The engine harness is one the caller may use (any when its harness
    // list is empty); model and effort are free.
    if let Some(harness) = &record.engine.harness
        && !caller.harnesses.is_empty()
        && !caller.harnesses.contains(harness)
    {
        over.push("harness");
    }
    if !subset(&caller.self_edit, &record.self_edit) {
        over.push("self_edit");
    }
    if over.is_empty() {
        return Ok(());
    }
    let why = if reason == "target_exceeds_caller" {
        "that Chief holds more than this Chief; only the person changes it"
    } else {
        "a Chief gives another Chief only what it holds itself"
    };
    Err(deny(operation, reason, why, &over))
}

fn load(store: &ChiefStore, operation: Op, id: &str) -> Result<ChiefRecord, ResourceError> {
    match store.get(id) {
        Ok(Some(record)) => Ok(record),
        Ok(None) => Err(ResourceError::operation_failed(
            operation.wire_name(),
            Refusal::NotFound.reason(),
            json!({}),
        )),
        Err(e) => Err(ResourceError::operation_failed(
            operation.wire_name(),
            "internal",
            json!({"message": format!("{e:#}")}),
        )),
    }
}

fn deny(operation: Op, reason: &str, why: &str, fields: &[&str]) -> ResourceError {
    ResourceError::operation_failed(
        operation.wire_name(),
        reason,
        json!({"message": why, "fields": fields}),
    )
}
