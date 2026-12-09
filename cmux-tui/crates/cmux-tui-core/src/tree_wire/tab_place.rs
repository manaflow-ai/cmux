//! Where one tab is, as the tree says it (`list-workspaces`), with none of the tree built:
//! the tab's `kind`, and its workspace's `id`, `key`, `name` and `title`.
//!
//! A reader that names one tab read the whole tree for these values: the phone bridge's push
//! watch did after every tree event, 6.7 MB each time in a session of 1,488 workspaces. This
//! answers from the indexes of the state and from the presentation, so it costs the tab's own
//! screen (its layout is walked for the pane) and builds no pane, screen or workspace row.

use serde_json::{Value, json};

use super::{REMOTE_TERMINAL_KIND, raw_tab_kind};
use crate::SurfaceId;
use crate::model::State;
use crate::resource::ContentPublicId;
use crate::workspace_registry::PresentationSnapshot;

/// The workspace whose rows of the tree list tab `surface`. `None` for a surface the tree
/// does not list: a tab that is gone, or one in a pane no screen's layout places
/// (`tree_json::pane_in_tree`).
fn workspace_of(state: &State, surface: SurfaceId) -> Option<usize> {
    let pane = state.pane_of(surface)?;
    let (workspace, screen) = state.screen_of(pane)?;
    let listed = state.workspaces.get(workspace)?.screens.get(screen)?.root.pane_ids_vec();
    let tabs = &state.panes.get(&pane)?.tabs;
    (listed.contains(&pane) && tabs.contains(&surface)).then_some(workspace)
}

/// The place of tab `surface`: `{surface, kind, workspace: {id, key, name, title}}`, each
/// value the one the tree's row holds (`pane_json`, `workspace_json`) for a connection that
/// reads every tab kind. `None` for a surface the tree does not list.
pub(crate) fn tab_place_json(
    state: &State,
    presentation: &PresentationSnapshot,
    surface: SurfaceId,
) -> Option<Value> {
    let workspace = state.workspaces.get(workspace_of(state, surface)?)?;
    let runtime = state.surfaces.get(&surface);
    // A kept tab with no runtime keeps its content id in the index, as `pane_json` reads it.
    let content = runtime.and_then(|runtime| runtime.resource_identity()).map_or_else(
        || state.resource_indexes.content_ids.get(&surface).map(ContentPublicId::as_str),
        |identity| Some(identity.content_id.as_str()),
    );
    let kind = if content.is_some_and(|id| presentation.remote_terminals.contains_key(id)) {
        REMOTE_TERMINAL_KIND
    } else {
        raw_tab_kind(
            runtime.map_or("pty", |runtime| runtime.kind().as_str()),
            content.is_some_and(|id| presentation.conversation_tabs.contains_key(id)),
        )
    };
    Some(json!({
        "surface": surface,
        "kind": kind,
        "workspace": {
            "id": workspace.id,
            "key": workspace.key,
            "name": workspace.name,
            "title": presentation
                .workspace(&workspace.key)
                .and_then(|presentation| presentation.title.as_deref()),
        },
    }))
}
