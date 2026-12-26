//! A patch of a window record: the write that states what changed
//! (`window_record.put` with `patch`, capability `window-record-patch-v1`).
//!
//! ```json
//! {"set": {"focused_pane": "pane_…", "order": 0},
//!  "unset": ["page"],
//!  "selected_tabs": {"set": {"pane_…": "tab_…"}, "remove": ["pane_…"]},
//!  "workspace_keys": {"remove": ["key"], "insert": [{"key": "key", "before": "key or null"}]}}
//! ```
//!
//! `set` and `unset` change the record's small fields (the head). Each list
//! of the record is a part ([`parts::PARTS`]): a map part takes `set` and
//! `remove`, the ordered part `workspace_keys` takes `remove` and `insert`
//! (an entry it holds moves; `before: null` is last). Removes apply first.
//! The patch is one transaction and one revision of the record, under the
//! same compare-and-swap as a put, and it writes the head row and one row
//! for each entry it names: what it writes does not grow with the lists.
//!
//! The first patch of a record that was put whole moves its lists to parts
//! ([`parts::split_record`]): a whole record is at most 1 MiB, so that is
//! a bounded write, once for each window, and a registry that opens has
//! done it already for the records it found whole. A patch of a window whose record
//! is a placeholder adopts it, as a put does. A patch that changes nothing
//! writes nothing.
//!
//! The journal record of a patch holds the patch and the record's head,
//! and names as subjects the ids the patch states and the ids it replaced
//! or removed, with their ancestors (`window_records.rs` "What a put
//! names").

use std::collections::BTreeSet;

use serde_json::{Map, json};
use sha2::{Digest, Sha256};

use crate::mux::*;
use crate::state::closed_history_store as closed;
use crate::state::commit::StateEffects;
use crate::state::prelude::*;
use crate::state::store::{StateChanges, StateCommit, state_delete, state_upsert};
use crate::state::window_record_parts::{self as parts, PartKind};
use crate::state::window_record_store::{
    self as store, PLACEHOLDER_INSTALL_ID, RESOURCE, record_id,
};
use crate::state::window_records::{is_open, journaled_put, record_conflict};
use crate::workspace_registry::canonical_json;
use crate::workspace_registry::session_journal::subjects::{DocumentSubjects, changed_public_ids};

/// The largest head of a record in parts, in JSON bytes: its lists are parts.
pub(crate) const MAX_HEAD_BYTES: usize = 16 * 1024;
/// The largest patch, in canonical JSON bytes: what one write holds the
/// registry for. A longer change is sent as several patches.
pub(crate) const MAX_PATCH_BYTES: usize = 64 * 1024;

fn strings<'a>(value: Option<&'a Value>, what: &str) -> anyhow::Result<Vec<&'a str>> {
    let Some(value) = value else { return Ok(Vec::new()) };
    let items =
        value.as_array().ok_or_else(|| anyhow::anyhow!("bad request: {what} must be an array"))?;
    items
        .iter()
        .map(|item| {
            item.as_str().ok_or_else(|| anyhow::anyhow!("bad request: {what} holds a non-string"))
        })
        .collect()
}

fn object<'a>(
    value: Option<&'a Value>,
    what: &str,
) -> anyhow::Result<Option<&'a Map<String, Value>>> {
    match value {
        None => Ok(None),
        Some(value) => value
            .as_object()
            .map(Some)
            .ok_or_else(|| anyhow::anyhow!("bad request: {what} must be an object")),
    }
}

/// Refuse a patch that is not one: unknown members, a head field that is a
/// part, too many list operations.
fn validate_patch(patch: &Value) -> anyhow::Result<()> {
    let fields =
        patch.as_object().ok_or_else(|| anyhow::anyhow!("bad request: patch must be an object"))?;
    let mut operations = 0_usize;
    for (name, value) in fields {
        match name.as_str() {
            "set" => {
                for field in object(Some(value), "patch.set")?.into_iter().flatten().map(|(k, _)| k)
                {
                    anyhow::ensure!(
                        parts::part_kind(field).is_none() && field != parts::PARTS_FIELD,
                        "bad request: patch.set cannot name {field}"
                    );
                }
            }
            "unset" => {
                strings(Some(value), "patch.unset")?;
            }
            part => {
                let kind = parts::part_kind(part)
                    .ok_or_else(|| anyhow::anyhow!("bad request: unknown patch member {part}"))?;
                let part_fields = object(Some(value), part)?.cloned().unwrap_or_default();
                operations =
                    operations.saturating_add(strings(part_fields.get("remove"), "remove")?.len());
                let (list, count) = match kind {
                    PartKind::Map => {
                        ("set", object(part_fields.get("set"), "set")?.map_or(0, Map::len))
                    }
                    PartKind::Ordered => (
                        "insert",
                        part_fields.get("insert").and_then(Value::as_array).map_or(0, Vec::len),
                    ),
                };
                operations = operations.saturating_add(count);
                for member in part_fields.keys() {
                    anyhow::ensure!(
                        member == "remove" || member == list,
                        "bad request: {part} takes remove and {list}, not {member}"
                    );
                }
            }
        }
    }
    anyhow::ensure!(
        operations <= parts::MAX_PATCH_OPERATIONS,
        "bad request: a patch holds at most {} list operations, this one {operations}: send it \
         in several",
        parts::MAX_PATCH_OPERATIONS
    );
    Ok(())
}

/// Apply the list members of `patch` to the parts. Returns whether a part
/// changed; the ids the patch replaced or removed go to `replaced`.
fn apply_parts(
    transaction: &rusqlite::Transaction<'_>,
    install_id: &str,
    window_id: &str,
    patch: &Map<String, Value>,
    replaced: &mut BTreeSet<String>,
) -> anyhow::Result<bool> {
    let mut changed = false;
    for (part, kind) in parts::PARTS {
        let Some(fields) = object(patch.get(part), part)? else { continue };
        for key in strings(fields.get("remove"), "remove")? {
            if let Some(old) = parts::remove_entry(transaction, install_id, window_id, part, key)? {
                changed = true;
                replaced.insert(old);
            }
        }
        match kind {
            PartKind::Map => {
                for (key, value) in object(fields.get("set"), "set")?.into_iter().flatten() {
                    let value = value.as_str().ok_or_else(|| {
                        anyhow::anyhow!("bad request: {part}.set.{key} must be a string")
                    })?;
                    let old =
                        parts::set_entry(transaction, install_id, window_id, part, key, value)?;
                    if old.as_deref() != Some(value) {
                        changed = true;
                        replaced.extend(old);
                    }
                }
            }
            PartKind::Ordered => {
                for insert in fields.get("insert").and_then(Value::as_array).into_iter().flatten() {
                    let key = insert.get("key").and_then(Value::as_str).ok_or_else(|| {
                        anyhow::anyhow!("bad request: {part}.insert needs a string key")
                    })?;
                    let before = match insert.get("before") {
                        None | Some(Value::Null) => None,
                        Some(Value::String(before)) => Some(before.as_str()),
                        Some(_) => anyhow::bail!(
                            "bad request: {part}.insert.before must be a string or null"
                        ),
                    };
                    changed |=
                        parts::place_entry(transaction, install_id, window_id, part, key, before)?;
                }
            }
        }
    }
    Ok(changed)
}

/// The head after `set` and `unset`.
fn patched_head(head: &Value, patch: &Map<String, Value>) -> anyhow::Result<Value> {
    let mut fields = head.as_object().cloned().unwrap_or_default();
    for field in strings(patch.get("unset"), "patch.unset")? {
        anyhow::ensure!(field != parts::PARTS_FIELD, "bad request: patch.unset cannot name parts");
        fields.remove(field);
    }
    for (field, value) in object(patch.get("set"), "patch.set")?.into_iter().flatten() {
        fields.insert(field.clone(), value.clone());
    }
    Ok(parts::head_of(&Value::Object(fields)))
}

/// Closed history of a patch (reopen-closed.md 4), as of a put: a window
/// that closes becomes a `window` group of the workspaces it lists; an open
/// window has none.
fn close_changes(
    transaction: &rusqlite::Transaction<'_>,
    install_id: &str,
    window_id: &str,
    was_open: bool,
    head: &Value,
) -> anyhow::Result<Vec<Value>> {
    let id = record_id(install_id, window_id);
    if is_open(head) {
        return closed::remove_window_groups(transaction, &id);
    }
    if !was_open {
        return Ok(Vec::new());
    }
    let shown = head.get("workspace_key").and_then(Value::as_str);
    let name = match shown {
        Some(key) => closed::workspace_name(transaction, key)?,
        None => None,
    };
    let keys = shown
        .map(str::to_string)
        .into_iter()
        .chain(parts::ordered_keys(transaction, install_id, window_id, "workspace_keys")?)
        .collect::<Vec<_>>();
    Ok(closed::insert_window_group(transaction, &id, name, &keys)?.into_iter().collect())
}

impl Mux {
    /// Patch the record `(install_id, window_id)` (module docs). `expected`
    /// is the record's own revision (0 = the record must not exist). Answers
    /// the record's snapshot with its head as `record`.
    pub(crate) fn state_window_record_patch(
        &self,
        mutation: &WorkspaceMutation,
        operation: &str,
        install_id: &str,
        window_id: &str,
        expected: Option<u64>,
        patch: &Value,
    ) -> anyhow::Result<StateCommit> {
        store::validate_key("install_id", install_id)?;
        store::validate_key("window_id", window_id)?;
        anyhow::ensure!(
            install_id != PLACEHOLDER_INSTALL_ID,
            "bad request: install_id {PLACEHOLDER_INSTALL_ID} is reserved for unadopted records"
        );
        validate_patch(patch)?;
        let patch_json = canonical_json(patch)?;
        anyhow::ensure!(
            patch_json.len() <= MAX_PATCH_BYTES,
            "bad request: patch exceeds {MAX_PATCH_BYTES} bytes: send it in several"
        );
        let patch_fields = patch.as_object().cloned().unwrap_or_default();
        let fingerprint = json!({
            "operation": operation,
            "install_id": install_id,
            "window_id": window_id,
            "expected_revision": expected,
            "patch_sha256": format!("{:x}", Sha256::digest(patch_json.as_bytes())),
        });
        let id = record_id(install_id, window_id);
        let written = std::cell::Cell::new(None::<Value>);
        // `workspace-kind-dock-v1`: the Dock panels the head names (dock_kind.rs).
        let known_docks = self.presentation_snapshot().dock_workspaces.clone();
        let docks_marked = std::cell::Cell::new(Vec::new());
        let mut commit = self.commit_state(
            mutation,
            operation,
            &fingerprint,
            None,
            StateEffects::EVENTS_ONLY,
            |transaction, _| {
                let current = store::record(transaction, install_id, window_id)?;
                let adopted = match current {
                    Some(_) => None,
                    None => store::record(transaction, PLACEHOLDER_INSTALL_ID, window_id)?,
                };
                let stored = current.as_ref().or(adopted.as_ref());
                let revision = stored.map_or(0, |record| record.revision);
                if let Some(expected) = expected
                    && expected != revision
                {
                    return Err(record_conflict(&id, expected, revision));
                }
                let before = stored
                    .and_then(|record| record.snapshot.get("record"))
                    .cloned()
                    .unwrap_or_else(|| json!({}));
                let mut changes = Vec::new();
                // A whole record's lists become parts; a placeholder moves
                // to this install first.
                let mut converted = false;
                if adopted.is_some() {
                    store::delete_record(transaction, PLACEHOLDER_INSTALL_ID, window_id)?;
                    parts::move_parts(transaction, PLACEHOLDER_INSTALL_ID, install_id, window_id)?;
                    changes.push(state_delete(
                        RESOURCE,
                        &record_id(PLACEHOLDER_INSTALL_ID, window_id),
                    ));
                }
                if stored.is_none() || !parts::in_parts(&before) {
                    parts::split_record(transaction, install_id, window_id, &before)?;
                    converted = true;
                }
                let old_head = parts::head_of(&before);
                // A head that holds the lists (the copy for an older daemon)
                // is written again without them.
                converted |= old_head != before;
                let head = patched_head(&old_head, &patch_fields)?;
                let head_json = serde_json::to_string(&head)?;
                anyhow::ensure!(
                    head_json.len() <= MAX_HEAD_BYTES,
                    "bad request: the record's fields exceed {MAX_HEAD_BYTES} bytes"
                );
                let mut replaced = changed_public_ids(Some(&old_head), &head);
                // A record this install first writes names each id it holds.
                if current.is_none() {
                    replaced.extend(changed_public_ids(None, &before));
                }
                let parts_changed =
                    apply_parts(transaction, install_id, window_id, &patch_fields, &mut replaced)?;
                if let Some(current) = &current
                    && !converted
                    && !parts_changed
                    && head == old_head
                {
                    return Ok(StateChanges::unchanged(current.snapshot.clone()));
                }
                let snapshot = store::write_record(
                    transaction,
                    install_id,
                    window_id,
                    revision + 1,
                    &head_json,
                    now_ms(),
                )?;
                let mut upsert = state_upsert(RESOURCE, &id, snapshot.clone());
                store::set_field(&mut upsert, "patch", patch.clone())?;
                changes.push(upsert);
                changes.extend(close_changes(
                    transaction,
                    install_id,
                    window_id,
                    current.is_some() && is_open(&before),
                    &head,
                )?);
                docks_marked.set(crate::state::dock_kind::mark_panels(
                    transaction,
                    &head,
                    &known_docks,
                )?);
                let result = json!({"id": id, "revision": snapshot.get("revision")});
                written.set(Some(snapshot));
                Ok(StateChanges::new(result, changes)
                    .naming(DocumentSubjects { resource: RESOURCE, changed: replaced }))
            },
        )?;
        if let Some(snapshot) = written.take() {
            commit.result = snapshot;
            self.publish_dock_panels(docks_marked.take());
            self.emit(MuxEvent::WindowRecordsChanged);
        } else if commit.replayed && commit.result.get("record").is_none() {
            commit.result = self.read_registry_state(|connection| {
                journaled_put(connection, commit.revision, &id)
            })?;
        }
        Ok(commit)
    }
}
