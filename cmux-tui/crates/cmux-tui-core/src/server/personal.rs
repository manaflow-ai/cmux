//! Raw protocol handlers for the home session's personal state
//! (`profiles-v1`, plans/cmux-next/data-model.md section 3). Rooms are
//! `profile` on the wire. Every change emits `personal-changed`.

use crate::panic_free::JsonFields;
use anyhow::Context as _;
use serde::Deserialize;
use serde_json::{Value, json};

use super::Mux;
use crate::workspace_registry::{PersonalWorkspaceUpdate, ProfileInput, ProfileUpdate};

/// A machine's icon on the session registry: `set-session-icon` and the
/// `icon` of each `list-personal` session record.
pub(super) const SESSION_ICON_CAPABILITY: &str = "session-icon-v1";

/// `set-session-icon`: `icon` is required; a string sets it, JSON null
/// clears it.
#[derive(Debug, Deserialize)]
pub(super) struct SetSessionIconParams {
    session_id: String,
    #[serde(deserialize_with = "required_nullable")]
    icon: Option<String>,
}

/// A field that must be present and may be null (serde treats a missing
/// `Option` field as null unless the field has its own deserializer).
fn required_nullable<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<String>, D::Error> {
    Option::deserialize(deserializer)
}

/// One group of `import-session-organization`.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct ImportedGroup {
    id: String,
    name: String,
    #[serde(default)]
    color: Option<String>,
    #[serde(default)]
    collapsed: bool,
}

/// One workspace of `import-session-organization`, in sidebar order.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct ImportedWorkspace {
    workspace_key: String,
    #[serde(default)]
    group: Option<String>,
}

fn pairs(values: &[(String, String)]) -> Value {
    json!(
        values
            .iter()
            .map(|(session_id, workspace_key)| json!({"session_id": session_id, "workspace_key": workspace_key}))
            .collect::<Vec<_>>()
    )
}

/// `list-personal` answers `{"unchanged": true, ...}` for the personal state a client says it
/// holds (`known`), as `list-workspaces` does for a tree (`list-workspaces-known-v1`).
pub(super) const LIST_PERSONAL_KNOWN_CAPABILITY: &str = "list-personal-known-v1";

/// The params of `list-personal`.
#[derive(Debug, Default, Deserialize)]
pub(super) struct ListPersonalParams {
    /// What the client holds; with it the reply names its registry (`list-personal-known-v1`).
    #[serde(default)]
    pub(super) known: Option<KnownPersonal>,
}

/// What a client holds of the personal state (`list-personal` `known`): the registry it read it
/// from (`identify` `registry_id`) and the reply's `personal_revision`. A field missing or
/// different gets the whole reply.
#[derive(Debug, Default, PartialEq, Eq, Deserialize)]
pub(super) struct KnownPersonal {
    #[serde(default)]
    registry_id: Option<String>,
    #[serde(default)]
    personal_revision: Option<u64>,
}

/// Every personal record. With `known`, the reply also names its registry (`registry_id`, what
/// the client sends back next time), and is `{"unchanged": true, "registry_id",
/// "personal_revision"}` when `known` names this registry at its `personal_revision` now.
///
/// Before, a phone read the whole reply after every change of the tree and on every reconnect: 65
/// to 73 KB on the wire each on a Mac with 1,200 to 1,400 workspaces (2026-12-11), also when no
/// personal record had changed.
pub(super) fn list(mux: &Mux, known: Option<&KnownPersonal>) -> anyhow::Result<Value> {
    // Not taken yet: the next commit answers `known`.
    let Some(known) = known.filter(|_| false) else {
        return Ok(serde_json::to_value(mux.personal_snapshot()?)?);
    };
    let registry = mux.registry_identity().0;
    if known.registry_id.as_deref() == Some(registry.as_str())
        && let Some(held) = known.personal_revision
    {
        // One `meta` read under the registry lock, not the snapshot's eight tables.
        let revision =
            mux.read_registry_state(crate::workspace_registry::personal_store::personal_revision)?;
        if revision == held {
            return Ok(json!({
                "unchanged": true,
                "registry_id": registry,
                "personal_revision": revision,
            }));
        }
    }
    let mut reply = serde_json::to_value(mux.personal_snapshot()?)?;
    if let Some(reply) = reply.as_object_mut() {
        reply.insert("registry_id".into(), json!(registry));
    }
    Ok(reply)
}

pub(super) fn create_profile(mux: &Mux, input: ProfileInput) -> anyhow::Result<Value> {
    let (profile, changed) = mux.personal_mutation(|registry| registry.create_profile(input))?;
    Ok(json!({"profile": profile, "changed": changed}))
}

pub(super) fn update_profile(mux: &Mux, id: &str, update: ProfileUpdate) -> anyhow::Result<Value> {
    let (profile, changed) =
        mux.personal_mutation(|registry| registry.update_profile(id, update))?;
    Ok(json!({"profile": profile, "changed": changed}))
}

pub(super) fn move_profile(mux: &Mux, id: &str, index: usize) -> anyhow::Result<Value> {
    let (profile, changed) = mux.personal_mutation(|registry| registry.move_profile(id, index))?;
    Ok(json!({"profile": profile, "changed": changed}))
}

/// Delete a room. Without `move_to` this is Delete Space: the shared path
/// closes its workspaces as one reopenable group (`closed_id`,
/// SPACE-DELETE-CLOSES-ITS-WORKSPACES); with `move_to` its pins and groups
/// move there.
pub(super) fn delete_profile(
    mux: &Mux,
    client: u64,
    id: &str,
    move_to: Option<&str>,
) -> anyhow::Result<Value> {
    if move_to.is_none() {
        let closed_id = crate::state::closed_history_store::new_closed_id();
        let actor = super::origin_gate::connection_actor(mux, client);
        let mutation = crate::WorkspaceMutation::local("delete-profile", actor);
        let fingerprint = json!({"operation": "delete-profile", "profile": id});
        let deleted =
            mux.state_room_delete(&mutation, "room.delete", &fingerprint, None, id, &closed_id)?;
        return Ok(json!({
            "profile": id,
            "moved_to": null,
            "unpinned": pairs(&deleted.unpinned),
            "closed_id": closed_id,
        }));
    }
    let (deletion, _) =
        mux.personal_mutation(|registry| Ok((registry.delete_profile(id, move_to)?, true)))?;
    Ok(json!({"profile": id, "moved_to": deletion.moved_to, "unpinned": pairs(&deletion.unpinned)}))
}

pub(super) fn set_profile_follows(
    mux: &Mux,
    id: &str,
    sessions: &[String],
) -> anyhow::Result<Value> {
    let (profile, changed) =
        mux.personal_mutation(|registry| registry.set_profile_follows(id, sessions))?;
    Ok(json!({"profile": profile, "changed": changed}))
}

pub(super) fn pin_workspace(
    mux: &Mux,
    session: &str,
    key: &str,
    profile: &str,
) -> anyhow::Result<Value> {
    let ((), changed) = mux.personal_mutation(|registry| {
        let changed = registry.pin_workspace(session, key, profile)?;
        Ok(((), changed))
    })?;
    Ok(json!({"changed": changed}))
}

pub(super) fn unpin_workspace(mux: &Mux, session: &str, key: &str) -> anyhow::Result<Value> {
    let ((), changed) =
        mux.personal_mutation(|registry| Ok(((), registry.unpin_workspace(session, key)?)))?;
    Ok(json!({"changed": changed}))
}

#[allow(clippy::too_many_arguments)]
pub(super) fn put_session(
    mux: &Mux,
    session: &str,
    machine_name: Option<&str>,
    session_name: Option<&str>,
    transport: &Value,
    capabilities: Option<&Value>,
    follow_with: Option<&str>,
) -> anyhow::Result<Value> {
    let ((record, created), _) = mux.personal_mutation(|registry| {
        // put_session's bool means "created", not "changed": an update
        // emits a change, but an identical registration must not refetch
        // every subscriber's personal snapshot or wake journal maintenance.
        let before = registry.personal_revision()?;
        let result = registry.put_session(
            session,
            machine_name,
            session_name,
            transport,
            capabilities,
            follow_with,
        )?;
        Ok((result, registry.personal_revision()? != before))
    })?;
    Ok(json!({"session": record, "created": created}))
}

/// Set or clear the icon of a known session (`session-icon-v1`).
pub(super) fn set_session_icon(mux: &Mux, params: SetSessionIconParams) -> anyhow::Result<Value> {
    let (session, changed) = mux.personal_mutation(|registry| {
        registry.set_session_icon(&params.session_id, params.icon.as_deref())
    })?;
    Ok(json!({"session": session, "changed": changed}))
}

pub(super) fn forget_session(mux: &Mux, session: &str, force: bool) -> anyhow::Result<Value> {
    // The machine's sidebar section and placements go with its record, also
    // when the record was already gone (a section outlived it before). A
    // forced forget drops the sidebar rows first, so a failure there keeps the
    // record and the caller's next pass over records tries both again; an
    // unforced one may be refused (pinned workspaces), so the record goes
    // first. A sidebar failure fails the call either way.
    let forget_record = || -> anyhow::Result<bool> {
        let ((), changed) =
            mux.personal_mutation(|registry| Ok(((), registry.forget_session(session, force)?)))?;
        Ok(changed)
    };
    let forget_sidebar = || -> anyhow::Result<bool> {
        let commit = mux.state_sidebar_forget_machine(session);
        let commit = commit.with_context(|| format!("forget-session {session}: sidebar rows"))?;
        let inverse = commit.as_ref().and_then(|commit| commit.result.get("inverse"));
        Ok(inverse.and_then(Value::as_array).is_some_and(|ops| !ops.is_empty()))
    };
    let (changed, sidebar_changed) = if force {
        let sidebar_changed = forget_sidebar()?;
        (forget_record()?, sidebar_changed)
    } else {
        let changed = forget_record()?;
        (changed, forget_sidebar()?)
    };
    Ok(json!({"changed": changed || sidebar_changed}))
}

pub(super) fn import_session_organization(
    mux: &Mux,
    session: &str,
    groups: Vec<Value>,
    workspaces: Vec<Value>,
) -> anyhow::Result<Value> {
    let groups = groups
        .into_iter()
        .map(serde_json::from_value::<ImportedGroup>)
        .collect::<Result<Vec<_>, _>>()
        .map_err(|error| anyhow::anyhow!("bad request: invalid group: {error}"))?
        .into_iter()
        .map(|group| (group.id, group.name, group.color, group.collapsed))
        .collect::<Vec<_>>();
    let workspaces = workspaces
        .into_iter()
        .map(serde_json::from_value::<ImportedWorkspace>)
        .collect::<Result<Vec<_>, _>>()
        .map_err(|error| anyhow::anyhow!("bad request: invalid workspace: {error}"))?;
    let workspaces = workspaces
        .into_iter()
        .map(|workspace| (workspace.workspace_key, workspace.group))
        .collect::<Vec<_>>();
    let ((), imported) = mux.personal_mutation(|registry| {
        Ok(((), registry.import_session_organization(session, &groups, &workspaces)?))
    })?;
    Ok(json!({"imported": imported}))
}

pub(super) fn create_group(
    mux: &Mux,
    id: Option<String>,
    profile: Option<&str>,
    name: &str,
    color: Option<&str>,
    collapsed: bool,
    index: Option<usize>,
) -> anyhow::Result<Value> {
    let (group, changed) = mux.personal_mutation(|registry| {
        registry.create_personal_group(id, profile, name, color, collapsed, index)
    })?;
    Ok(json!({"group": group, "changed": changed}))
}

pub(super) fn update_group(
    mux: &Mux,
    id: &str,
    name: Option<&str>,
    color: Option<Option<String>>,
    collapsed: Option<bool>,
    profile: Option<&str>,
) -> anyhow::Result<Value> {
    let (group, changed) = mux.personal_mutation(|registry| {
        registry.update_personal_group(
            id,
            name,
            color.as_ref().map(Option::as_deref),
            collapsed,
            profile,
        )
    })?;
    Ok(json!({"group": group, "changed": changed}))
}

/// The same delete as `workspace_group.delete` (one closed-history record,
/// so Reopen Closed forms the group again); the raw result shape stays.
pub(super) fn delete_group(mux: &Mux, client: u64, id: &str) -> anyhow::Result<Value> {
    let commit = mux.state_personal(
        &crate::WorkspaceMutation::local(
            "delete-personal-group",
            super::origin_gate::connection_actor(mux, client),
        ),
        "workspace_group.delete",
        None,
        &Mux::ordinary_resource_selectors(),
        crate::state::personal::PersonalChange::GroupDelete { group: id.to_string() },
    )?;
    let ungrouped = commit
        .result
        .field("ungrouped")
        .as_array()
        .into_iter()
        .flatten()
        .map(|workspace| {
            json!({
                "session_id": workspace.field("session_id"),
                "workspace_key": workspace.field("workspace_ref"),
            })
        })
        .collect::<Vec<_>>();
    Ok(json!({"group": id, "ungrouped": ungrouped}))
}

pub(super) fn move_group(mux: &Mux, id: &str, index: usize) -> anyhow::Result<Value> {
    let (group, changed) =
        mux.personal_mutation(|registry| registry.move_personal_group(id, index))?;
    Ok(json!({"group": group, "changed": changed}))
}

pub(super) fn set_workspace(
    mux: &Mux,
    session: &str,
    key: &str,
    update: PersonalWorkspaceUpdate,
) -> anyhow::Result<Value> {
    let (workspace, changed) =
        mux.personal_mutation(|registry| registry.set_personal_workspace(session, key, update))?;
    Ok(json!({"workspace": workspace, "changed": changed}))
}

pub(super) fn set_terminal(
    mux: &Mux,
    session: &str,
    key: &str,
    theme: Option<&str>,
) -> anyhow::Result<Value> {
    let (terminal, changed) =
        mux.personal_mutation(|registry| registry.set_personal_terminal(session, key, theme))?;
    Ok(json!({"terminal": terminal, "changed": changed}))
}

#[cfg(test)]
#[path = "session_icon_tests.rs"]
mod session_icon_tests;
