//! The state resources the mirror keeps: the personal workspace groups and
//! workspace placements (the personal sidebar order), and the session's
//! shared tab groups.
//!
//! The daemon sends them in `ResourceSnapshot.extra.state` (arrays
//! `workspace_groups`, `workspace_placements`, and `tab_groups`) and on
//! `session.events` as `state_upsert` / `state_delete` changes. The SDK
//! decodes those changes as `ResourceChange::Unknown`, keeping the raw
//! object; this module decodes that object into the SDK's typed snapshots.
//! Other state resources (saved tab groups, rooms, closed items, window
//! records, ...) are named but not kept.

use cmux::{Document, TabGroupSnapshot, WorkspaceGroupSnapshot, WorkspacePlacementSnapshot};
use serde_json::Value;
use std::collections::BTreeMap;

use crate::mirror::MirrorError;

/// The `resource` of a workspace group state change.
pub(crate) const WORKSPACE_GROUP: &str = "workspace_group";
/// The `resource` of a workspace placement state change.
pub(crate) const WORKSPACE_PLACEMENT: &str = "workspace_placement";
/// The `resource` of a tab group state change.
pub(crate) const TAB_GROUP: &str = "tab_group";

/// One decoded state change.
#[derive(Debug)]
pub(crate) enum StateChange {
    GroupUpsert(String, WorkspaceGroupSnapshot),
    GroupDelete(String),
    PlacementUpsert(String, WorkspacePlacementSnapshot),
    PlacementDelete(String),
    TabGroupUpsert(String, TabGroupSnapshot),
    TabGroupDelete(String),
    /// A state resource the mirror does not keep.
    Other(String),
}

fn invalid(resource: &str, reason: impl Into<String>) -> MirrorError {
    MirrorError::InvalidState { resource: resource.to_string(), reason: reason.into() }
}

/// Decodes an unknown change of kind `kind`. `Ok(None)`: not a state change.
pub(crate) fn decode(kind: &str, raw: &Document) -> Result<Option<StateChange>, MirrorError> {
    let upsert = match kind {
        "state_upsert" => true,
        "state_delete" => false,
        _ => return Ok(None),
    };
    let mut raw: Value = raw.deserialize().map_err(|e| invalid(kind, e.to_string()))?;
    let Some(obj) = raw.as_object_mut() else {
        return Err(invalid(kind, "no resource"));
    };
    let resource = match obj.remove("resource") {
        Some(Value::String(s)) => s,
        _ => return Err(invalid(kind, "no resource")),
    };
    let id = match obj.remove("id") {
        Some(Value::String(s)) if !s.is_empty() => s,
        _ => return Err(invalid(&resource, "no id")),
    };
    let take_value = |obj: &mut serde_json::Map<String, Value>| {
        obj.remove("value").ok_or_else(|| invalid(&resource, "no value"))
    };
    Ok(Some(match (resource.as_str(), upsert) {
        (WORKSPACE_GROUP, true) => {
            let group: WorkspaceGroupSnapshot = serde_json::from_value(take_value(obj)?)
                .map_err(|e| invalid(&resource, e.to_string()))?;
            if group.id != id {
                return Err(invalid(&resource, format!("value id {} is not {id}", group.id)));
            }
            StateChange::GroupUpsert(id, group)
        }
        (WORKSPACE_GROUP, false) => StateChange::GroupDelete(id),
        (WORKSPACE_PLACEMENT, true) => {
            let placement: WorkspacePlacementSnapshot = serde_json::from_value(take_value(obj)?)
                .map_err(|e| invalid(&resource, e.to_string()))?;
            let expected = placement.workspace.placement_id();
            if expected != id {
                return Err(invalid(&resource, format!("value names {expected}, change {id}")));
            }
            StateChange::PlacementUpsert(id, placement)
        }
        (WORKSPACE_PLACEMENT, false) => StateChange::PlacementDelete(id),
        (TAB_GROUP, true) => {
            let group: TabGroupSnapshot = serde_json::from_value(take_value(obj)?)
                .map_err(|e| invalid(&resource, e.to_string()))?;
            if group.id != id {
                return Err(invalid(&resource, format!("value id {} is not {id}", group.id)));
            }
            StateChange::TabGroupUpsert(id, group)
        }
        (TAB_GROUP, false) => StateChange::TabGroupDelete(id),
        _ => StateChange::Other(resource),
    }))
}

/// The kept state resources of a snapshot's `extra.state`.
#[derive(Default)]
pub(crate) struct ExtraState {
    pub(crate) workspace_groups: BTreeMap<String, WorkspaceGroupSnapshot>,
    pub(crate) workspace_placements: BTreeMap<String, WorkspacePlacementSnapshot>,
    pub(crate) tab_groups: BTreeMap<String, TabGroupSnapshot>,
}

/// The kept state resources of a snapshot's `extra.state`. A missing or
/// malformed array (an older daemon) leaves that map empty; a malformed item
/// is skipped and logged.
pub(crate) fn take_from_extra(extra: &mut BTreeMap<String, Value>) -> ExtraState {
    let Some(mut state) = extra.remove("state") else {
        return ExtraState::default();
    };
    let Some(obj) = state.as_object_mut() else {
        return ExtraState::default();
    };
    let mut take_items = |key: &str| match obj.remove(key) {
        Some(Value::Array(items)) => items,
        _ => Vec::new(),
    };
    let mut out = ExtraState::default();
    for item in take_items("workspace_groups") {
        match serde_json::from_value::<WorkspaceGroupSnapshot>(item) {
            Ok(group) => {
                out.workspace_groups.insert(group.id.clone(), group);
            }
            Err(error) => log::warn!("snapshot workspace group skipped: {error}"),
        }
    }
    for item in take_items("workspace_placements") {
        match serde_json::from_value::<WorkspacePlacementSnapshot>(item) {
            Ok(placement) => {
                out.workspace_placements.insert(placement.workspace.placement_id(), placement);
            }
            Err(error) => log::warn!("snapshot workspace placement skipped: {error}"),
        }
    }
    for item in take_items("tab_groups") {
        match serde_json::from_value::<TabGroupSnapshot>(item) {
            Ok(group) => {
                out.tab_groups.insert(group.id.clone(), group);
            }
            Err(error) => log::warn!("snapshot tab group skipped: {error}"),
        }
    }
    out
}
