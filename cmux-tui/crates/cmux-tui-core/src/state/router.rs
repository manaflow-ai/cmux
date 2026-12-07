//! The state resources of plans/cmux-next/state-ownership.md (steps A and
//! B): workspace identity, tab pins and tab state, tab groups, personal
//! workspace groups, placements and rooms, saved tab groups, screen
//! metadata and screen groups, closed history, and workspace status.

use std::sync::Arc;

use serde_json::{Map, Value, json};

use crate::mux::{PersonalChange, ScreenChange, StripRequest, WorkspaceStatusChange};
use crate::resource::{ResourceError, ResourceOperation};
use crate::resource_router::{
    ParsedResourceRequest, expected_revision, mutation_result, operation_name,
    resource_operation_error, validation_error,
};
use crate::state::closed_history::ReopenRequest;
use crate::state::closed_history_delete::DeleteRequest;
use crate::state::store::StateCommit;
use crate::state::tab_state_store::TabStateUpdate;
use crate::state::window_records::WindowRecordChange;
use crate::state::{
    closed_history_query, palette_usage_store, personal_state_store, projects_store,
    screen_state_store, sidebar_doc_store, sidebar_layout_store, tab_state_store,
    window_record_store,
};
use crate::workspace_registry::{ResourcePatchCommit, WorkspacePresentationUpdate};
use crate::{Mux, ResourceSelectors, WorkspaceMutation};

mod agent_message_router;
mod checklist_router;

pub(crate) fn handles(operation: ResourceOperation) -> bool {
    use ResourceOperation as Op;
    matches!(
        operation,
        Op::WorkspaceUpdate
            | Op::WorkspaceAgentFolderSet
            | Op::WorkspaceAgentStartGet
            | Op::TabPin
            | Op::TabUnpin
            | Op::TabUpdate
            | Op::BrowserDevicesList
            | Op::BrowserDevicesAddCustom
            | Op::BrowserDevicesRemoveCustom
            | Op::BrowserTabEmulate
            | Op::BrowserTabEmulateClear
            | Op::TabGroupList
            | Op::TabGroupGet
            | Op::TabGroupCreate
            | Op::TabGroupUpdate
            | Op::TabGroupAddTabs
            | Op::TabGroupRemoveTabs
            | Op::TabGroupMove
            | Op::TabGroupUngroup
            | Op::TabGroupClose
            | Op::LayoutBulk
            | Op::WorkspaceGroupList
            | Op::WorkspaceGroupCreate
            | Op::WorkspaceGroupUpdate
            | Op::WorkspaceGroupDelete
            | Op::WorkspaceGroupMove
            | Op::WorkspacePlacementList
            | Op::WorkspacePlace
            | Op::RoomList
            | Op::RoomCreate
            | Op::RoomUpdate
            | Op::RoomDelete
            | Op::RoomMove
            | Op::RoomFollow
            | Op::RoomPin
            | Op::RoomUnpin
            | Op::SavedTabGroupList
            | Op::SavedTabGroupSave
            | Op::SavedTabGroupReopen
            | Op::SavedTabGroupDelete
            | Op::ScreenUpdate
            | Op::ScreenMove
            | Op::ScreenGroupList
            | Op::ScreenGroupGet
            | Op::ScreenGroupCreate
            | Op::ScreenGroupUpdate
            | Op::ScreenGroupAddScreens
            | Op::ScreenGroupRemoveScreens
            | Op::ScreenGroupUngroup
            | Op::ClosedList
            | Op::ClosedReopen
            | Op::ClosedDelete
            | Op::WindowRecordList
            | Op::WindowRecordPut
            | Op::WindowRecordDelete
            | Op::SidebarLayoutGet
            | Op::SidebarLayoutUpdate
            | Op::SidebarGet
            | Op::SidebarMove
            | Op::SidebarPin
            | Op::SidebarUnpin
            | Op::SidebarItemAdd
            | Op::SidebarItemRemove
            | Op::SidebarItemUpdate
            | Op::SidebarItemRemoveRef
            | Op::SidebarSectionAdd
            | Op::SidebarSectionUpdate
            | Op::SidebarSectionMove
            | Op::SidebarSectionRemove
            | Op::SidebarGroupCreate
            | Op::SidebarGroupUpdate
            | Op::SidebarGroupUngroup
            | Op::SidebarAdopt
            | Op::SidebarApply
            | Op::SidebarReset
            | Op::ProjectList
            | Op::ProjectObserve
            | Op::ProjectAdd
            | Op::ProjectUpdate
            | Op::ProjectRemove
            | Op::ProjectSync
            | Op::ProjectSourceUpdate
            | Op::PaletteUsageGet
            | Op::PaletteUsageRecord
            | Op::PaletteUsageImport
            | Op::PaletteUsageHide
            | Op::PaletteUsageForget
            | Op::WorkspaceEnsureHome
            | Op::WorkspaceEnsureApp
            | Op::WorkspaceStatusList
            | Op::WorkspaceStatusSet
            | Op::WorkspaceStatusClear
            | Op::WorkspaceProgressSet
            | Op::WorkspaceProgressClear
            | Op::WorkspaceLogAppend
            | Op::WorkspaceLogList
            | Op::WorkspaceLogClear
    ) || agent_message_router::handles(operation)
        || checklist_router::handles(operation)
}

/// Map a state failure to its typed protocol error. Registry validation
/// failures are `bad request: ...`.
fn state_error(error: anyhow::Error) -> ResourceError {
    if error.downcast_ref::<ResourceError>().is_none()
        && let Some(reason) = error.to_string().strip_prefix("bad request: ")
    {
        return ResourceError::validation_invalid(None, reason);
    }
    resource_operation_error(error)
}

/// The loading-indicator fields of `workspace_status.set`. A process owner
/// is accepted only from a local caller (the user's own CLI or the verified
/// app): an app's or a remote peer's process id names nothing it owns on
/// this machine. Whether the process runs is checked inside the commit,
/// after the replay check.
fn status_set_meta(
    request: &ParsedResourceRequest,
) -> Result<crate::state::status_meta::StatusMeta, ResourceError> {
    use crate::workspace_registry::Actor;
    let meta =
        crate::state::status_meta::StatusMeta::from_fields(&request.fields).map_err(state_error)?;
    let local =
        matches!(request.actor, Actor::User { .. } | Actor::Frontend { .. } | Actor::Daemon);
    if meta.owner_pid.is_some() && !local {
        return Err(ResourceError::operation_failed(
            "workspace_status.set",
            "owner.pid requires a trusted local connection",
            json!({"required_authority": "trusted_local"}),
        ));
    }
    Ok(meta)
}

fn mutation(request: &ParsedResourceRequest) -> Result<WorkspaceMutation, ResourceError> {
    request.mutation().map_err(resource_operation_error)
}

fn ensure_session(mux: &Mux, selectors: &ResourceSelectors) -> Result<(), ResourceError> {
    mux.resolve_resource_path(crate::ResourceTarget::Session, selectors).map(|_| ())
}

fn state_result(mux: &Mux, commit: StateCommit) -> Result<Value, ResourceError> {
    mutation_result(mux, commit.result, commit.revision, commit.replayed)
}

fn patch_result(mux: &Mux, commit: ResourcePatchCommit) -> Result<Value, ResourceError> {
    mutation_result(mux, commit.result, commit.revision, commit.replayed)
}

fn string(fields: &Map<String, Value>, name: &str) -> Option<String> {
    fields.get(name).and_then(Value::as_str).map(str::to_string)
}

/// `None` when absent, `Some(None)` for JSON null, `Some(Some(value))`.
fn nullable_string(fields: &Map<String, Value>, name: &str) -> Option<Option<String>> {
    fields.get(name).map(|value| value.as_str().map(str::to_string))
}

/// `None` when absent; a present field must be a boolean.
fn optional_bool(fields: &Map<String, Value>, name: &str) -> Result<Option<bool>, ResourceError> {
    match fields.get(name) {
        None => Ok(None),
        Some(Value::Bool(value)) => Ok(Some(*value)),
        Some(_) => {
            Err(validation_error(&format!("{name} must be a boolean"), json!({"field": name})))
        }
    }
}

/// `None` when absent, `Some(None)` for null; a present value must be a string.
fn nullable_reason(
    fields: &Map<String, Value>,
    name: &str,
) -> Result<Option<Option<String>>, ResourceError> {
    match fields.get(name) {
        None => Ok(None),
        Some(Value::Null) => Ok(Some(None)),
        Some(Value::String(value)) => Ok(Some(Some(value.clone()))),
        Some(_) => Err(validation_error(
            &format!("{name} must be a string or null"),
            json!({"field": name}),
        )),
    }
}

fn index(fields: &Map<String, Value>, name: &str) -> Option<usize> {
    fields.get(name).and_then(Value::as_u64).and_then(|value| usize::try_from(value).ok())
}

fn strings(fields: &Map<String, Value>, name: &str) -> Vec<String> {
    fields
        .get(name)
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|value| value.as_str().map(str::to_string))
        .collect()
}

fn require_any(fields: &Map<String, Value>, names: &[&str]) -> Result<(), ResourceError> {
    if names.iter().any(|name| fields.contains_key(*name)) {
        Ok(())
    } else {
        Err(validation_error(
            &format!("at least one of {} is required", names.join(", ")),
            json!({"field": names[0]}),
        ))
    }
}

/// A strip request whose fingerprint is the operation and its parameters.
fn strip_request(request: &ParsedResourceRequest) -> Result<StripRequest, ResourceError> {
    let mut fields = request.fields.clone();
    fields.remove("expected_revision");
    Ok(Mux::strip_request(
        mutation(request)?,
        operation_name(request.envelope.operation).as_str(),
        json!({
            "operation": operation_name(request.envelope.operation),
            "selectors": request.selectors,
            "fields": fields,
        }),
        expected_revision(&request.fields)?,
    ))
}

fn read<T>(
    mux: &Mux,
    read: impl FnOnce(&rusqlite::Connection) -> anyhow::Result<T>,
) -> Result<T, ResourceError> {
    mux.personal_state_read(read)
}

fn found(value: Option<Value>, scope: &str, id: &str) -> Result<Value, ResourceError> {
    value.ok_or_else(|| {
        ResourceError::new(
            "resource.not_found",
            format!("no {scope} {id:?}"),
            json!({"scope": scope, "id": id}),
            false,
        )
    })
}

pub(crate) fn dispatch(
    mux: &Arc<Mux>,
    request: ParsedResourceRequest,
) -> Result<Value, ResourceError> {
    use ResourceOperation as Op;
    debug_assert!(handles(request.envelope.operation));
    let operation = request.envelope.operation;
    let fields = &request.fields;
    let selectors = &request.selectors;
    match operation {
        // A1: workspace identity, pins, tab state
        Op::WorkspaceUpdate => {
            require_any(
                fields,
                &["title", "color", "icon", "description", "task_status", "pinned"],
            )?;
            let update = WorkspacePresentationUpdate {
                group: None,
                color: nullable_string(fields, "color"),
                icon: nullable_string(fields, "icon"),
                title: nullable_string(fields, "title"),
                // workspace-description-v1 and workspace-status-v1.
                description: nullable_string(fields, "description"),
                task_status: nullable_string(fields, "task_status"),
                pinned: fields.get("pinned").and_then(Value::as_bool),
                ..WorkspacePresentationUpdate::default()
            };
            let commit = mux
                .state_update_workspace(
                    &mutation(&request)?,
                    expected_revision(fields)?,
                    selectors,
                    update,
                )
                .map_err(state_error)?;
            state_result(mux, commit)
        }
        // AGENT-CWD-FOR-FOLDERLESS-WORKSPACE: gate A2 admitted only the user.
        Op::WorkspaceAgentFolderSet => {
            let commit = mux
                .state_set_agent_folder(
                    &mutation(&request)?,
                    expected_revision(fields)?,
                    selectors,
                    nullable_string(fields, "path").flatten(),
                )
                .map_err(state_error)?;
            state_result(mux, commit)
        }
        // cx-9aps: the one answer for where a new agent chat starts.
        Op::WorkspaceAgentStartGet => mux.agent_start(selectors, string(fields, "cwd").as_deref()),
        Op::TabPin | Op::TabUnpin => {
            let commit = mux
                .state_pin_tab(strip_request(&request)?, selectors.clone(), operation == Op::TabPin)
                .map_err(state_error)?;
            patch_result(mux, commit)
        }
        Op::TabUpdate => {
            require_any(
                fields,
                &["zoom", "back", "forward", "owner", "icon", "marked_unread", "attention"],
            )?;
            let update = TabStateUpdate {
                zoom: fields.get("zoom").map(Value::as_f64),
                back: fields.contains_key("back").then(|| strings(fields, "back")),
                forward: fields.contains_key("forward").then(|| strings(fields, "forward")),
                owner: string(fields, "owner"),
                icon: nullable_string(fields, "icon"),
                emulation: None,
                marked_unread: optional_bool(fields, "marked_unread")?,
                attention: nullable_reason(fields, "attention")?,
                attention_page: None,
                attention_request_id: match fields.get("attention_request_id") {
                    None => None,
                    Some(Value::String(id)) => Some(id.clone()),
                    Some(_) => {
                        return Err(validation_error(
                            "attention_request_id must be a string",
                            json!({"field": "attention_request_id"}),
                        ));
                    }
                },
            };
            let commit = mux
                .state_update_tab(strip_request(&request)?, selectors.clone(), update)
                .map_err(state_error)?;
            patch_result(mux, commit)
        }
        // browser-devices-v1 (cx-ocbf3): the device list and per-tab emulation.
        Op::BrowserDevicesList => {
            ensure_session(mux, selectors)?;
            read(mux, crate::state::browser_devices::list)
        }
        Op::BrowserDevicesAddCustom => {
            ensure_session(mux, selectors)?;
            let device = fields.get("device").cloned().unwrap_or(Value::Null);
            let commit =
                mux.state_browser_device_add(&mutation(&request)?, &device).map_err(state_error)?;
            state_result(mux, commit)
        }
        Op::BrowserDevicesRemoveCustom => {
            ensure_session(mux, selectors)?;
            let title = string(fields, "title").unwrap_or_default();
            let commit = mux
                .state_browser_device_remove(&mutation(&request)?, &title)
                .map_err(state_error)?;
            state_result(mux, commit)
        }
        Op::BrowserTabEmulate | Op::BrowserTabEmulateClear => {
            use crate::state::browser_devices::EmulationChange;
            let fit = string(fields, "fit");
            let change = if operation == Op::BrowserTabEmulateClear {
                EmulationChange::Clear
            } else if let Some(fit) = fit {
                let other = ["device", "custom", "orientation"]
                    .iter()
                    .any(|key| fields.get(*key).is_some_and(|value| !value.is_null()));
                if other {
                    return Err(state_error(anyhow::anyhow!(
                        "bad request: give fit alone, without device, custom or orientation"
                    )));
                }
                // `fit: "off"` ends the fit (as browser.tab.emulate.clear).
                if fit.trim().eq_ignore_ascii_case("off") {
                    EmulationChange::Clear
                } else {
                    EmulationChange::Fit(fit)
                }
            } else {
                EmulationChange::Set {
                    device: string(fields, "device"),
                    custom: fields.get("custom").filter(|value| !value.is_null()).cloned(),
                    orientation: string(fields, "orientation"),
                }
            };
            let update = TabStateUpdate { emulation: Some(change), ..Default::default() };
            let commit = mux
                .state_update_tab(strip_request(&request)?, selectors.clone(), update)
                .map_err(state_error)?;
            patch_result(mux, commit)
        }
        // A2: tab groups
        Op::TabGroupList => {
            ensure_session(mux, selectors)?;
            let pane = string(fields, "pane_id");
            read(mux, |connection| {
                tab_state_store::tab_group_snapshots(connection, pane.as_deref())
            })
            .map(Value::Array)
        }
        Op::TabGroupGet => {
            ensure_session(mux, selectors)?;
            let id = string(fields, "tab_group").unwrap_or_default();
            found(
                read(mux, |connection| tab_state_store::tab_group_snapshot(connection, &id))?,
                "tab_group",
                &id,
            )
        }
        Op::TabGroupCreate => {
            let commit = mux
                .state_create_tab_group(
                    strip_request(&request)?,
                    strings(fields, "tabs"),
                    string(fields, "name"),
                    string(fields, "color"),
                )
                .map_err(state_error)?;
            patch_result(mux, commit)
        }
        Op::TabGroupUpdate => {
            require_any(fields, &["name", "color", "collapsed", "icon"])?;
            let group = string(fields, "tab_group").unwrap_or_default();
            let commit = mux
                .tab_group_update(
                    strip_request(&request)?,
                    &group,
                    string(fields, "name"),
                    string(fields, "color"),
                    fields.get("collapsed").and_then(Value::as_bool),
                    nullable_string(fields, "icon"),
                )
                .map_err(state_error)?;
            patch_result(mux, commit)
        }
        Op::TabGroupAddTabs => {
            let group = string(fields, "tab_group").unwrap_or_default();
            let commit = mux
                .state_add_tabs_to_group(
                    strip_request(&request)?,
                    &group,
                    strings(fields, "tabs"),
                    index(fields, "index"),
                )
                .map_err(state_error)?;
            patch_result(mux, commit)
        }
        Op::TabGroupRemoveTabs => {
            let commit = mux
                .state_remove_tabs_from_groups(strip_request(&request)?, strings(fields, "tabs"))
                .map_err(state_error)?;
            patch_result(mux, commit)
        }
        Op::TabGroupMove => {
            let group = string(fields, "tab_group").unwrap_or_default();
            let commit = mux
                .state_move_tab_group(
                    strip_request(&request)?,
                    &group,
                    string(fields, "pane_id"),
                    index(fields, "index"),
                )
                .map_err(state_error)?;
            patch_result(mux, commit)
        }
        Op::TabGroupUngroup => {
            let group = string(fields, "tab_group").unwrap_or_default();
            let commit =
                mux.tab_group_ungroup(strip_request(&request)?, &group).map_err(state_error)?;
            patch_result(mux, commit)
        }
        Op::TabGroupClose => {
            let (_, commit) = mux
                .tab_group_close_from_fields(strip_request(&request)?, fields)
                .map_err(state_error)?;
            patch_result(mux, commit)
        }
        // One bulk preset: one commit, one closed group (cx-gzh.5).
        Op::LayoutBulk => {
            // The level's selectors may name the anchor; the session check
            // takes only machine and session.
            let session = ResourceSelectors {
                machine: selectors.machine.clone(),
                session: selectors.session.clone(),
                ..ResourceSelectors::default()
            };
            ensure_session(mux, &session)?;
            let bulk =
                crate::state::layout_bulk::BulkRequest::from_fields(fields).map_err(state_error)?;
            let commit = mux
                .state_layout_bulk(&mutation(&request)?, selectors, &bulk)
                .map_err(state_error)?;
            state_result(mux, commit)
        }
        // A3: personal workspace groups, placements, rooms
        Op::WorkspaceGroupList => {
            ensure_session(mux, selectors)?;
            let room = string(fields, "room");
            read(mux, |connection| {
                personal_state_store::workspace_group_snapshots(connection, room.as_deref())
            })
            .map(Value::Array)
        }
        Op::WorkspacePlacementList => {
            ensure_session(mux, selectors)?;
            read(mux, personal_state_store::placement_snapshots).map(Value::Array)
        }
        Op::RoomList => {
            ensure_session(mux, selectors)?;
            read(mux, personal_state_store::room_snapshots).map(Value::Array)
        }
        Op::WorkspaceGroupCreate
        | Op::WorkspaceGroupUpdate
        | Op::WorkspaceGroupDelete
        | Op::WorkspaceGroupMove
        | Op::WorkspacePlace
        | Op::RoomCreate
        | Op::RoomUpdate
        | Op::RoomDelete
        | Op::RoomMove
        | Op::RoomFollow
        | Op::RoomPin
        | Op::RoomUnpin => {
            let change = personal_change(operation, fields)?;
            // Workspace-addressed changes resolve their selector in the commit.
            if selectors.workspace.is_none() {
                ensure_session(mux, selectors)?;
            }
            let name = operation.wire_name();
            let commit = mux
                .state_personal(
                    &mutation(&request)?,
                    name,
                    expected_revision(fields)?,
                    selectors,
                    change,
                )
                .map_err(state_error)?;
            state_result(mux, commit)
        }
        // A4: saved tab groups
        Op::SavedTabGroupList => {
            ensure_session(mux, selectors)?;
            let room = string(fields, "room");
            read(mux, |connection| {
                tab_state_store::saved_tab_group_snapshots(connection, room.as_deref())
            })
            .map(Value::Array)
        }
        Op::SavedTabGroupSave => {
            let group = string(fields, "tab_group").unwrap_or_default();
            let room = string(fields, "room");
            if let Some(room) = &room {
                let exists =
                    read(mux, |connection| personal_state_store::room_snapshot(connection, room))?;
                found(exists, "room", room)?;
            }
            let commit =
                mux.tab_group_save(strip_request(&request)?, &group, room).map_err(state_error)?;
            patch_result(mux, commit)
        }
        Op::SavedTabGroupReopen => {
            ensure_session(mux, selectors)?;
            let saved = string(fields, "saved_tab_group").unwrap_or_default();
            let commit = mux
                .state_reopen_saved_tab_group(
                    &mutation(&request)?,
                    expected_revision(fields)?,
                    &saved,
                    string(fields, "pane_id"),
                )
                .map_err(state_error)?;
            state_result(mux, commit)
        }
        Op::SavedTabGroupDelete => {
            ensure_session(mux, selectors)?;
            let saved = string(fields, "saved_tab_group").unwrap_or_default();
            let commit = mux
                .saved_tab_group_delete(
                    &mutation(&request)?,
                    expected_revision(fields)?,
                    &saved,
                    false,
                )
                .map_err(state_error)?;
            state_result(mux, commit)
        }
        // B1: screens
        Op::ScreenUpdate
        | Op::ScreenMove
        | Op::ScreenGroupCreate
        | Op::ScreenGroupAddScreens
        | Op::ScreenGroupRemoveScreens
        | Op::ScreenGroupUpdate
        | Op::ScreenGroupUngroup => {
            if matches!(operation, Op::ScreenGroupUpdate | Op::ScreenGroupUngroup) {
                ensure_session(mux, selectors)?;
            }
            let change = screen_change(operation, selectors, fields)?;
            let commit =
                mux.state_screen_change(strip_request(&request)?, change).map_err(state_error)?;
            state_result(mux, commit)
        }
        Op::ScreenGroupList => {
            let workspace = if selectors.workspace.is_some() {
                mux.resolve_resource_path(crate::ResourceTarget::Workspace, selectors)?
                    .workspace
                    .map(|id| id.to_string())
            } else {
                ensure_session(mux, selectors)?;
                None
            };
            read(mux, |connection| {
                screen_state_store::screen_group_snapshots(connection, workspace.as_deref())
            })
            .map(Value::Array)
        }
        Op::ScreenGroupGet => {
            ensure_session(mux, selectors)?;
            let id = string(fields, "screen_group").unwrap_or_default();
            found(
                read(mux, |connection| screen_state_store::screen_group_snapshot(connection, &id))?,
                "screen_group",
                &id,
            )
        }
        // B2: closed history
        Op::ClosedList => {
            ensure_session(mux, selectors)?;
            let window = string(fields, "window");
            let limit = index(fields, "limit").unwrap_or(closed_history_query::DEFAULT_LIST_LIMIT);
            read(mux, |connection| {
                closed_history_query::closed_items_in(connection, window.as_deref(), limit)
            })
            .map(Value::Array)
        }
        Op::ClosedReopen => {
            ensure_session(mux, selectors)?;
            let reopen = ReopenRequest {
                closed: string(fields, "closed"),
                window: string(fields, "window"),
                members: fields.get("members").and_then(Value::as_array).map(|members| {
                    members
                        .iter()
                        .filter_map(|member| member.as_u64().and_then(|m| usize::try_from(m).ok()))
                        .collect()
                }),
                tab: string(fields, "tab"),
                workspace: string(fields, "workspace"),
                fallback_pane: string(fields, "fallback_pane"),
            };
            let commit = mux
                .state_reopen_closed(&mutation(&request)?, expected_revision(fields)?, &reopen)
                .map_err(state_error)?;
            state_result(mux, commit)
        }
        Op::ClosedDelete => {
            ensure_session(mux, selectors)?;
            let delete = DeleteRequest::from_fields(fields)?;
            let commit = mux
                .state_delete_closed(&mutation(&request)?, expected_revision(fields)?, &delete)
                .map_err(state_error)?;
            state_result(mux, commit)
        }
        // Window records (personal, one writer per record)
        Op::WindowRecordList => {
            ensure_session(mux, selectors)?;
            // With `part`: one page of that list of one record.
            if let Some(part) = string(fields, "part") {
                let install_id = string(fields, "install_id").unwrap_or_default();
                let window_id = string(fields, "window_id").unwrap_or_default();
                let after = string(fields, "after");
                let limit = fields
                    .get("limit")
                    .and_then(Value::as_u64)
                    .and_then(|limit| usize::try_from(limit).ok())
                    .unwrap_or(crate::state::window_record_parts::MAX_PAGE_ENTRIES);
                return read(mux, |connection| {
                    let Some(stored) =
                        window_record_store::record(connection, &install_id, &window_id)?
                    else {
                        return Ok(Value::Array(Vec::new()));
                    };
                    let mut snapshot = stored.snapshot;
                    snapshot["record"] = crate::state::window_record_parts::record_page(
                        connection,
                        &install_id,
                        &window_id,
                        &snapshot["record"],
                        &part,
                        after.as_deref(),
                        limit,
                    )?;
                    Ok(Value::Array(vec![snapshot]))
                });
            }
            read(mux, window_record_store::record_snapshots).map(Value::Array)
        }
        Op::WindowRecordPut if fields.get("patch").is_some() => {
            ensure_session(mux, selectors)?;
            if fields.get("record").is_some() {
                return Err(ResourceError::validation_invalid(
                    None,
                    "a put takes record or patch, not both",
                ));
            }
            let commit = mux
                .state_window_record_patch(
                    &mutation(&request)?,
                    &operation_name(operation),
                    &string(fields, "install_id").unwrap_or_default(),
                    &string(fields, "window_id").unwrap_or_default(),
                    expected_revision(fields)?,
                    &fields["patch"],
                )
                .map_err(state_error)?;
            state_result(mux, commit)
        }
        Op::WindowRecordPut | Op::WindowRecordDelete => {
            ensure_session(mux, selectors)?;
            let change = if operation == Op::WindowRecordPut {
                WindowRecordChange::Put {
                    record: fields.get("record").cloned().unwrap_or_default(),
                }
            } else {
                WindowRecordChange::Delete
            };
            let commit = mux
                .state_window_record(
                    &mutation(&request)?,
                    &operation_name(operation),
                    &string(fields, "install_id").unwrap_or_default(),
                    &string(fields, "window_id").unwrap_or_default(),
                    expected_revision(fields)?,
                    change,
                )
                .map_err(state_error)?;
            state_result(mux, commit)
        }
        // Sidebar section layout (personal, sidebar-layout-v1)
        Op::SidebarLayoutGet => {
            ensure_session(mux, selectors)?;
            read(mux, sidebar_layout_store::snapshot)
        }
        Op::SidebarLayoutUpdate => {
            ensure_session(mux, selectors)?;
            let op = fields.get("op").cloned().unwrap_or_default();
            let commit =
                mux.state_sidebar_layout_update(&mutation(&request)?, &op).map_err(state_error)?;
            state_result(mux, commit)
        }
        // The sidebar document (sidebar-doc-v1)
        Op::SidebarGet => {
            ensure_session(mux, selectors)?;
            read(mux, sidebar_doc_store::snapshot)
        }
        Op::SidebarMove
        | Op::SidebarPin
        | Op::SidebarUnpin
        | Op::SidebarItemAdd
        | Op::SidebarItemRemove
        | Op::SidebarItemUpdate
        | Op::SidebarItemRemoveRef
        | Op::SidebarSectionAdd
        | Op::SidebarSectionUpdate
        | Op::SidebarSectionMove
        | Op::SidebarSectionRemove
        | Op::SidebarGroupCreate
        | Op::SidebarGroupUpdate
        | Op::SidebarGroupUngroup
        | Op::SidebarAdopt
        | Op::SidebarApply
        | Op::SidebarReset => {
            ensure_session(mux, selectors)?;
            let commit = mux
                .state_sidebar_apply(&mutation(&request)?, operation.wire_name(), fields)
                .map_err(state_error)?;
            state_result(mux, commit)
        }
        // The project list (project-list-v1, plans/cmux-next/projects.md)
        Op::ProjectList => {
            ensure_session(mux, selectors)?;
            let include_hidden =
                fields.get("include_hidden").and_then(Value::as_bool).unwrap_or(false);
            let query = string(fields, "query");
            let limit = index(fields, "limit");
            read(mux, |connection| {
                projects_store::list_value(connection, include_hidden, query.as_deref(), limit)
            })
        }
        Op::ProjectObserve => {
            ensure_session(mux, selectors)?;
            let source = string(fields, "source").unwrap_or_default();
            let entries = fields.get("entries").cloned().unwrap_or_else(|| json!([]));
            let complete = fields.get("complete").and_then(Value::as_bool).unwrap_or(false);
            let commit = mux
                .state_project_observe(&mutation(&request)?, &source, &entries, complete)
                .map_err(state_error)?;
            state_result(mux, commit)
        }
        Op::ProjectAdd => {
            ensure_session(mux, selectors)?;
            let path = string(fields, "path").unwrap_or_default();
            let commit = mux.state_project_add(&mutation(&request)?, &path).map_err(state_error)?;
            state_result(mux, commit)
        }
        Op::ProjectUpdate => {
            ensure_session(mux, selectors)?;
            let path = string(fields, "path").unwrap_or_default();
            let mut edit = fields.clone();
            edit.remove("path");
            let commit = mux
                .state_project_update(&mutation(&request)?, &path, &Value::Object(edit))
                .map_err(state_error)?;
            state_result(mux, commit)
        }
        Op::ProjectRemove => {
            ensure_session(mux, selectors)?;
            let path = string(fields, "path").unwrap_or_default();
            let commit =
                mux.state_project_remove(&mutation(&request)?, &path).map_err(state_error)?;
            state_result(mux, commit)
        }
        Op::ProjectSync => {
            ensure_session(mux, selectors)?;
            let commit = mux
                .state_project_sync(
                    &mutation(&request)?,
                    &strings(fields, "existing"),
                    &strings(fields, "gone"),
                )
                .map_err(state_error)?;
            state_result(mux, commit)
        }
        Op::ProjectSourceUpdate => {
            ensure_session(mux, selectors)?;
            let source = string(fields, "source").unwrap_or_default();
            // The spec requires a boolean `enabled`; validation rejects anything else first.
            let enabled = fields.get("enabled").and_then(Value::as_bool).unwrap_or(true);
            let commit = mux
                .state_project_source_update(&mutation(&request)?, &source, enabled)
                .map_err(state_error)?;
            state_result(mux, commit)
        }
        // Palette usage history (personal, palette-usage-v1): the daemon is
        // its one writer; uses are stamped with the daemon's clock.
        Op::PaletteUsageGet => {
            ensure_session(mux, selectors)?;
            read(mux, palette_usage_store::snapshot)
        }
        Op::PaletteUsageRecord => {
            ensure_session(mux, selectors)?;
            let key = string(fields, "key").unwrap_or_default();
            let query = string(fields, "query").unwrap_or_default();
            let commit = mux
                .state_palette_usage_record(&mutation(&request)?, &key, &query)
                .map_err(state_error)?;
            state_result(mux, commit)
        }
        Op::PaletteUsageImport => {
            ensure_session(mux, selectors)?;
            let source = string(fields, "source").unwrap_or_default();
            let entries = fields
                .get("entries")
                .and_then(Value::as_array)
                .map(|rows| {
                    rows.iter()
                        .filter_map(|row| {
                            Some((
                                row.get("key")?.as_str()?.to_string(),
                                crate::state::palette_usage::Entry {
                                    score: row.get("score")?.as_f64()?,
                                    // A decimal string (catalog `decimal`).
                                    last_used_ms: row
                                        .get("last_used_ms")?
                                        .as_str()?
                                        .parse()
                                        .ok()?,
                                },
                            ))
                        })
                        .collect::<Vec<_>>()
                })
                .unwrap_or_default();
            let commit = mux
                .state_palette_usage_import(&mutation(&request)?, &source, &entries)
                .map_err(state_error)?;
            state_result(mux, commit)
        }
        Op::PaletteUsageHide => {
            ensure_session(mux, selectors)?;
            let key = string(fields, "key").unwrap_or_default();
            let hidden = fields.get("hidden").and_then(Value::as_bool).unwrap_or(true);
            let commit = mux
                .state_palette_usage_hide(&mutation(&request)?, &key, hidden)
                .map_err(state_error)?;
            state_result(mux, commit)
        }
        Op::PaletteUsageForget => {
            ensure_session(mux, selectors)?;
            let key = string(fields, "key").unwrap_or_default();
            let commit =
                mux.state_palette_usage_forget(&mutation(&request)?, &key).map_err(state_error)?;
            state_result(mux, commit)
        }
        // workspace-kind-v1: the one home workspace, created by the store.
        Op::WorkspaceEnsureHome => {
            ensure_session(mux, selectors)?;
            let home = mux.state_ensure_home().map_err(state_error)?;
            mutation_result(
                mux,
                json!({"kind": "workspace", "workspace_id": home.workspace_id}),
                home.revision,
                home.replayed,
            )
        }
        // app-screens-v1: the one workspace of an installed app.
        Op::WorkspaceEnsureApp => {
            ensure_session(mux, selectors)?;
            let app = string(fields, "app").unwrap_or_default();
            let route = string(fields, "route");
            let name = string(fields, "name");
            let ensured = mux.state_ensure_app(&app, route, name, &mutation(&request)?)?;
            mutation_result(mux, ensured.result, ensured.revision, ensured.replayed)
        }
        // B4: workspace status
        Op::WorkspaceStatusList => mux.workspace_status_snapshots(selectors).map(Value::Array),
        Op::WorkspaceLogList => {
            let limit = index(fields, "limit").unwrap_or(200);
            mux.workspace_log_lines(selectors, limit).map(Value::Array)
        }
        Op::WorkspaceStatusSet
        | Op::WorkspaceStatusClear
        | Op::WorkspaceProgressSet
        | Op::WorkspaceProgressClear
        | Op::WorkspaceLogAppend
        | Op::WorkspaceLogClear => {
            let meta = match operation {
                Op::WorkspaceStatusSet => Some(status_set_meta(&request)?),
                _ => None,
            };
            let change = match operation {
                Op::WorkspaceStatusSet => WorkspaceStatusChange::Set {
                    key: string(fields, "key").unwrap_or_default(),
                    text: string(fields, "text").unwrap_or_default(),
                    icon: string(fields, "icon"),
                    color: string(fields, "color"),
                    meta: Box::new(meta.clone().unwrap_or_default()),
                },
                Op::WorkspaceStatusClear => {
                    WorkspaceStatusChange::Clear { key: string(fields, "key") }
                }
                Op::WorkspaceProgressSet => WorkspaceStatusChange::Progress {
                    value: fields.get("value").and_then(Value::as_f64),
                    label: string(fields, "label"),
                },
                Op::WorkspaceProgressClear => WorkspaceStatusChange::ProgressClear,
                Op::WorkspaceLogAppend => WorkspaceStatusChange::Log {
                    level: string(fields, "level").unwrap_or_else(|| "info".into()),
                    source: string(fields, "source"),
                    text: string(fields, "text").unwrap_or_default(),
                },
                _ => WorkspaceStatusChange::LogClear,
            };
            let commit = mux
                .state_workspace_status(
                    &mutation(&request)?,
                    operation.wire_name(),
                    expected_revision(fields)?,
                    selectors,
                    change,
                )
                .map_err(state_error)?;
            if let Some(meta) = meta {
                crate::state::status_owners::watch_owners(
                    mux,
                    meta.owner_terminal.as_deref(),
                    meta.owner_pid,
                    meta.ttl_ms.is_some(),
                );
            }
            state_result(mux, commit)
        }
        // Agent messages (plans/feat-agent-rooms/DESIGN.md)
        operation if agent_message_router::handles(operation) => {
            agent_message_router::dispatch(mux, &request)
        }
        // workspace-checklist-v1
        operation if checklist_router::handles(operation) => {
            checklist_router::dispatch(mux, &request)
        }
        operation => Err(ResourceError::operation_failed(
            operation_name(operation),
            "state router received an operation it does not own",
            json!({}),
        )),
    }
}

fn personal_change(
    operation: ResourceOperation,
    fields: &Map<String, Value>,
) -> Result<PersonalChange, ResourceError> {
    use ResourceOperation as Op;
    let group = || string(fields, "workspace_group").unwrap_or_default();
    let room = || string(fields, "room").unwrap_or_default();
    Ok(match operation {
        Op::WorkspaceGroupCreate => PersonalChange::GroupCreate {
            name: string(fields, "name").unwrap_or_default(),
            color: string(fields, "color"),
            collapsed: fields.get("collapsed").and_then(Value::as_bool).unwrap_or(false),
            room: string(fields, "room"),
            index: index(fields, "index"),
            reuse: fields.get("reuse").and_then(Value::as_bool).unwrap_or(false),
        },
        Op::WorkspaceGroupUpdate => {
            require_any(
                fields,
                &["name", "color", "collapsed", "room", "top_index", "icon", "pinned"],
            )?;
            PersonalChange::GroupUpdate {
                group: group(),
                name: string(fields, "name"),
                color: nullable_string(fields, "color"),
                collapsed: fields.get("collapsed").and_then(Value::as_bool),
                room: string(fields, "room"),
                top_index: fields
                    .get("top_index")
                    .map(|value| value.as_u64().and_then(|index| usize::try_from(index).ok())),
                icon: nullable_string(fields, "icon"),
                pinned: fields.get("pinned").and_then(Value::as_bool),
            }
        }
        Op::WorkspaceGroupDelete => PersonalChange::GroupDelete { group: group() },
        Op::WorkspaceGroupMove => {
            PersonalChange::GroupMove { group: group(), index: index(fields, "index").unwrap_or(0) }
        }
        Op::WorkspacePlace => {
            require_any(fields, &["group", "index"])?;
            PersonalChange::Place {
                group: nullable_string(fields, "group"),
                index: index(fields, "index"),
            }
        }
        Op::RoomCreate => PersonalChange::RoomCreate {
            name: string(fields, "name").unwrap_or_default(),
            color: string(fields, "color"),
            icon: string(fields, "icon"),
            theme: string(fields, "theme"),
            index: index(fields, "index"),
            created_by: fields.get("created_by").cloned(),
        },
        Op::RoomUpdate => {
            require_any(
                fields,
                &["name", "color", "icon", "theme", "browser_profile_id", "default_session_id"],
            )?;
            PersonalChange::RoomUpdate {
                room: room(),
                name: string(fields, "name"),
                color: nullable_string(fields, "color"),
                icon: nullable_string(fields, "icon"),
                theme: nullable_string(fields, "theme"),
                browser_profile_id: nullable_string(fields, "browser_profile_id"),
                default_session_id: nullable_string(fields, "default_session_id"),
            }
        }
        Op::RoomDelete => {
            PersonalChange::RoomDelete { room: room(), move_to: string(fields, "move_to") }
        }
        Op::RoomMove => {
            PersonalChange::RoomMove { room: room(), index: index(fields, "index").unwrap_or(0) }
        }
        Op::RoomFollow => {
            PersonalChange::RoomFollow { room: room(), sessions: strings(fields, "sessions") }
        }
        Op::RoomPin => PersonalChange::RoomPin { room: room() },
        _ => PersonalChange::RoomUnpin,
    })
}

fn screen_change(
    operation: ResourceOperation,
    selectors: &ResourceSelectors,
    fields: &Map<String, Value>,
) -> Result<ScreenChange, ResourceError> {
    use ResourceOperation as Op;
    Ok(match operation {
        Op::ScreenUpdate => {
            require_any(fields, &["pinned", "color", "icon"])?;
            ScreenChange::Update {
                selectors: selectors.clone(),
                update: screen_state_store::ScreenMetaUpdate {
                    pinned: fields.get("pinned").and_then(Value::as_bool),
                    color: nullable_string(fields, "color"),
                    icon: nullable_string(fields, "icon"),
                },
            }
        }
        Op::ScreenMove => ScreenChange::Move {
            selectors: selectors.clone(),
            index: index(fields, "index").unwrap_or(0),
        },
        Op::ScreenGroupCreate => ScreenChange::GroupCreate {
            screens: strings(fields, "screens"),
            name: string(fields, "name").unwrap_or_default(),
            color: string(fields, "color")
                .unwrap_or_else(|| crate::workspace_registry::TAB_GROUP_NO_COLOR.into()),
        },
        Op::ScreenGroupAddScreens => ScreenChange::GroupAdd {
            group: string(fields, "screen_group").unwrap_or_default(),
            screens: strings(fields, "screens"),
        },
        Op::ScreenGroupUpdate => {
            require_any(fields, &["name", "color", "collapsed", "icon"])?;
            ScreenChange::GroupUpdate {
                group: string(fields, "screen_group").unwrap_or_default(),
                name: string(fields, "name"),
                color: string(fields, "color"),
                collapsed: fields.get("collapsed").and_then(Value::as_bool),
                icon: nullable_string(fields, "icon"),
            }
        }
        Op::ScreenGroupUngroup => {
            ScreenChange::GroupUngroup { group: string(fields, "screen_group").unwrap_or_default() }
        }
        _ => ScreenChange::GroupRemove { screens: strings(fields, "screens") },
    })
}
