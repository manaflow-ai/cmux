//! Browser tab creation under a reserved identity (the resource effect of
//! `tab.create_browser`), moved out of mux.rs. `activate` false adds the tab
//! to an existing pane without making it the active tab
//! (`frontend-browser-activate-v1`); `after` puts it right after another tab
//! of that pane, as Chrome places a link's tab next to its opener
//! (`frontend-browser-insert-after-v1`). A tab put after a grouped tab
//! joins that tab group in its slot, as Chrome groups a link's tab with its
//! opener (cx-d0d.55). `place` of the create request wins over `after`
//! (`tab-create-place-v1`, [`tab_strip::tab_place`]).

use super::*;
use crate::resource::BrowserPublicId;

/// Advertised by `identify` once `new-frontend-browser-tab` takes `activate`.
pub(crate) const FRONTEND_BROWSER_ACTIVATE_CAPABILITY: &str = "frontend-browser-activate-v1";

/// Advertised by `identify` once `new-frontend-browser-tab` takes `after`.
pub(crate) const FRONTEND_BROWSER_INSERT_AFTER_CAPABILITY: &str =
    "frontend-browser-insert-after-v1";

/// Internal `tab.create_browser` field (never accepted from a v2 client):
/// `false` when the tab must not become its pane's active tab.
pub(crate) const ACTIVATE_FIELD: &str = "frontend_browser_activate";

/// Internal `tab.create_browser` field (never accepted from a v2 client):
/// the surface the new tab goes right after (`frontend-browser-insert-after-v1`).
pub(crate) const AFTER_FIELD: &str = "frontend_browser_after";

/// Internal `tab.create_browser` field (never accepted from a v2 client):
/// the client transaction the created tab's own `tab-added` carries
/// (`conversation-tab-transaction-v1`), so a client sees one `tab-added` per
/// tab and settles its provisional tab on it.
pub(crate) const TRANSACTION_FIELD: &str = "frontend_browser_transaction";

/// Public `tab.create_browser` field (`tab-create-browser-after-v1`): the id of a tab of
/// the target pane the new tab goes right after, instead of the strip's end. An agent's
/// `cmux browser open` names its own latest tab there, else the pane's selected tab, so
/// the tab opens right after the agent's existing tab (Leo, ask-9a479b69cf: "it'd be nice
/// if you could literally open the tab right after your existing tab").
pub(crate) const PUBLIC_AFTER_FIELD: &str = "after";

/// The surface of the public tab id `tab`, which must be a tab of `pane`.
pub(crate) fn public_after_in_pane(
    state: &State,
    pane: PaneId,
    tab: &str,
) -> anyhow::Result<SurfaceId> {
    let surface =
        crate::state::tabs::resolve_tabs(state, &[tab.to_string()])?.first().copied().ok_or_else(
            || anyhow::anyhow!("bad request: after names tab {tab}, which resolves to no tab"),
        )?;
    let in_pane = state.panes.get(&pane).is_some_and(|pane| pane.tabs.contains(&surface));
    anyhow::ensure!(
        in_pane,
        "bad request: after names tab {tab}, which is not a tab of the target pane"
    );
    Ok(surface)
}

/// The client transaction of a `tab.create_browser` ([`TRANSACTION_FIELD`]).
pub(crate) fn effect_transaction(fields: &Map<String, Value>) -> Option<Arc<str>> {
    fields.get(TRANSACTION_FIELD).and_then(Value::as_str).map(Arc::from)
}

/// Where a new frontend browser tab lands in its pane.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct FrontendTabPlacement {
    /// False keeps the pane's active tab (`frontend-browser-activate-v1`).
    pub(crate) activate: bool,
    /// The tab goes right after this tab of the pane, else at the end.
    pub(crate) after: Option<SurfaceId>,
    /// The tab goes at this index of the pane's strip (clamped), before
    /// `after` ([`super::tab_strip::tab_slot`]: Reopen Closed puts a tab back in place).
    pub(crate) index: Option<usize>,
}

impl Default for FrontendTabPlacement {
    fn default() -> Self {
        Self { activate: true, after: None, index: None }
    }
}

/// The internal fields of a frontend browser tab's `tab.create_browser`:
/// its registered browser id, [`ACTIVATE_FIELD`] when it stays in the
/// background, and [`AFTER_FIELD`] when it has a slot after another tab.
pub(crate) fn frontend_fields(
    browser_id: &BrowserPublicId,
    placement: FrontendTabPlacement,
) -> Map<String, Value> {
    let mut fields = Map::from_iter([(
        "frontend_browser_id".to_string(),
        Value::String(browser_id.as_str().to_string()),
    )]);
    if !placement.activate {
        fields.insert(ACTIVATE_FIELD.to_string(), Value::Bool(false));
    }
    if let Some(after) = placement.after {
        fields.insert(AFTER_FIELD.to_string(), Value::from(after));
    }
    fields
}

/// The tab group `after` belongs to in `pane`, and the index inside the
/// group right after it: where a tab put after it joins.
fn joined_group(
    state: &State,
    presentation: &crate::workspace_registry::PresentationSnapshot,
    pane: PaneId,
    after: Option<SurfaceId>,
) -> Option<(String, usize)> {
    let after = after?;
    pane_tab_groups(state, presentation, pane).into_iter().find_map(|run| {
        let index = run.members.iter().position(|member| *member == after)?;
        Some((run.group.id, index + 1))
    })
}

/// The index of `pane`'s strip a new tab takes: right after `after` when it
/// is a tab of the pane, else the end. A slot inside a tab group's run moves
/// to the end of that run, so the still ungrouped tab never splits a group;
/// one that joins the group then moves into its slot.
fn insertion_index(
    state: &State,
    presentation: &crate::workspace_registry::PresentationSnapshot,
    pane: PaneId,
    after: Option<SurfaceId>,
) -> Option<usize> {
    let tabs = &state.panes.get(&pane)?.tabs;
    let slot = tabs.iter().position(|tab| Some(*tab) == after)? + 1;
    let inside_group = pane_tab_groups(state, presentation, pane)
        .into_iter()
        .find(|run| run.start < slot && slot < run.start + run.members.len());
    Some(inside_group.map_or(slot, |run| run.start + run.members.len()))
}

impl Mux {
    /// The `tab.create_browser` effect in an existing pane: the URL and
    /// [`ACTIVATE_FIELD`] come from the operation's fields.
    pub(super) fn new_browser_tab_for_effect(
        self: &Arc<Self>,
        fields: &Map<String, Value>,
        pane: PaneId,
        size: Option<(u16, u16)>,
        identity: TabResourceIdentity,
    ) -> anyhow::Result<Arc<Surface>> {
        let url = fields
            .get("url")
            .and_then(Value::as_str)
            .context("bad request: tab.create_browser needs a url")?
            .to_string();
        // `after` (public): the tab of this pane the new tab goes right after, as an
        // agent's tab goes right after its own last tab there (Leo, ask-9a479b69cf).
        let public_after = match fields.get(PUBLIC_AFTER_FIELD).and_then(Value::as_str) {
            Some(tab) => Some(self.with_state(|state| public_after_in_pane(state, pane, tab))?),
            None => None,
        };
        let placement = FrontendTabPlacement {
            activate: fields.get(ACTIVATE_FIELD).and_then(Value::as_bool).unwrap_or(true),
            after: public_after.or_else(|| fields.get(AFTER_FIELD).and_then(Value::as_u64)),
            index: tab_strip::tab_slot::effect_index(fields),
        };
        let placed = tab_strip::tab_place::Placed::of(fields);
        // `pinned-dock-v1`: a pinned column that takes no tabs refuses
        // before the page starts, and again when the tab attaches.
        let operation = ResourceOperation::TabCreateBrowser.wire_name();
        self.with_state(|state| ensure_pane_takes_tabs(operation, state, pane))?;
        self.new_browser_tab_reserved(url, Some(pane), size, identity, None, placement, placed)
    }

    /// A browser tab under a reserved identity. With `activate` false
    /// (`frontend-browser-activate-v1`) a tab added to an existing pane does
    /// not become its active tab and does not bump the pane's focus order;
    /// with `after` it lands right after that tab of the pane. The client
    /// transaction of `placed` rides on the tab's one `tab-added`; a tab that
    /// arrives inside a new workspace or screen delta gets a `tab-added`
    /// carrying it after that delta. The `place` of `placed` is for a tab of
    /// an existing pane.
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn new_browser_tab_reserved(
        self: &Arc<Self>,
        url: String,
        pane: Option<PaneId>,
        size: Option<(u16, u16)>,
        resource_identity: TabResourceIdentity,
        workspace_key: Option<String>,
        placement: FrontendTabPlacement,
        placed: tab_strip::tab_place::Placed,
    ) -> anyhow::Result<Arc<Surface>> {
        self.new_browser_tab_with_resource_identity(
            url,
            pane,
            size,
            Some(resource_identity),
            workspace_key,
            placement,
            placed,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn new_browser_tab_with_resource_identity(
        self: &Arc<Self>,
        url: String,
        pane: Option<PaneId>,
        size: Option<(u16, u16)>,
        resource_identity: Option<TabResourceIdentity>,
        workspace_key: Option<String>,
        placement: FrontendTabPlacement,
        placed: tab_strip::tab_place::Placed,
    ) -> anyhow::Result<Arc<Surface>> {
        let FrontendTabPlacement { activate, after, index: strip_index } = placement;
        let transaction = placed.transaction.clone();
        let (target, empty_workspace) = {
            let state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            let target = match pane {
                Some(id) => {
                    if !state.panes.contains_key(&id) {
                        anyhow::bail!("unknown pane {id}");
                    }
                    Some(id)
                }
                None => state.active_pane(),
            };
            let empty_workspace = target
                .is_none()
                .then(|| state.workspaces.get(state.active_workspace))
                .flatten()
                .filter(|workspace| workspace.screens.is_empty())
                .map(|workspace| workspace.id);
            (target, empty_workspace)
        };
        let Some(target) = target else {
            if let Some(workspace) = empty_workspace {
                return self.create_browser_surface_in_workspace(
                    workspace,
                    url,
                    size,
                    resource_identity,
                    transaction,
                );
            }
            let workspace_key = match workspace_key {
                Some(workspace_key) => workspace_key,
                None => Self::new_workspace_key()?,
            };
            let surface = self.spawn_browser_surface_with_resource_identity(
                url,
                size,
                None,
                resource_identity,
            )?;
            let (pane_id, pane) = self.make_pane(surface.id)?;
            let screen_id = self.next_id();
            let ws_id = self.next_id();
            let notifications = self.tree_decorations();
            if let Some(workspace_id) = empty_workspace {
                let delta = {
                    let mut state =
                        self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                    let Some(workspace_index) =
                        state.workspaces.iter().position(|workspace| workspace.id == workspace_id)
                    else {
                        state.surfaces.remove(&surface.id);
                        surface.kill();
                        anyhow::bail!("workspace disappeared while creating browser tab");
                    };
                    state.insert_pane(pane);
                    stamp_pane_focus(self, &mut state, pane_id);
                    state.workspaces[workspace_index].screens.push(Screen::with_one_pane(
                        screen_id,
                        ScreenPublicId::random()?,
                        None,
                        pane_id,
                    ));
                    state.workspaces[workspace_index].active_screen = 0;
                    let entity = crate::tree_wire::tree_entity_json(
                        &state,
                        &notifications,
                        TreeDeltaKind::ScreenAdded,
                        screen_id,
                    )
                    .expect("first workspace screen is present in tree snapshot");
                    TreeDelta {
                        kind: TreeDeltaKind::ScreenAdded,
                        workspace: workspace_id,
                        screen: Some(screen_id),
                        pane: None,
                        surface: None,
                        index: Some(0),
                        entity,
                        workspace_revision: None,
                        transaction: None,
                        mutation: None,
                    }
                };
                self.emit(MuxEvent::TreeDelta(delta));
                if let Some(transaction) = transaction {
                    self.emit_tab_added_for_transaction(surface.id, transaction);
                }
                self.reap_if_dead(&surface);
                return Ok(surface);
            }
            let mutation = WorkspaceMutation::daemon_local("cmux-tui");
            let workspace_public_id = WorkspacePublicId::random()?;
            let mut registry =
                self.workspace_registry.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            let delta = {
                let mut state = self.lock_state_pinned(&registry).unwrap();
                let name = self.default_workspace_name(&state);
                let index = state.workspaces.len();
                let mut desired = self.registry_projection(&state);
                desired.push(RegistryWorkspace {
                    id: ws_id,
                    public_id: workspace_public_id.clone(),
                    key: workspace_key.clone(),
                    name: name.clone(),
                    name_source: crate::resource_name::NameSource::Auto,
                    name_revision: 0,
                    group_key: self.session.clone(),
                });
                let commit = match registry.commit(
                    &mutation,
                    &serde_json::json!({
                        "op": "new-browser-workspace",
                        "workspace": ws_id,
                        "key": workspace_key.clone(),
                        "name": name,
                    }),
                    None,
                    None,
                    "workspace-added",
                    &workspace_key,
                    &desired,
                    &serde_json::json!({
                        "workspace": ws_id,
                        "workspace_id": workspace_public_id.as_str(),
                        "key": workspace_key.clone(),
                        "index": index,
                    }),
                ) {
                    Ok(commit) => commit,
                    Err(error) => {
                        drop(state);
                        drop(registry);
                        self.discard_spawned(&Actor::Daemon, vec![surface]);
                        return Err(error);
                    }
                };
                state.insert_pane(pane);
                stamp_pane_focus(self, &mut state, pane_id);
                state.push_workspace(Workspace {
                    id: ws_id,
                    public_id: workspace_public_id,
                    key: workspace_key,
                    name,
                    name_source: crate::resource_name::NameSource::Auto,
                    name_revision: 0,
                    screens: vec![Screen::with_one_pane(
                        screen_id,
                        ScreenPublicId::random()?,
                        None,
                        pane_id,
                    )],
                    active_screen: 0,
                });
                state.active_workspace = state.workspaces.len() - 1;
                state.workspace_revision = commit.revision;
                let workspace_revision = commit.revision;
                let entity = crate::tree_wire::tree_entity_json(
                    &state,
                    &notifications,
                    TreeDeltaKind::WorkspaceAdded,
                    ws_id,
                )
                .expect("new workspace is present in tree snapshot");
                TreeDelta {
                    kind: TreeDeltaKind::WorkspaceAdded,
                    workspace: ws_id,
                    screen: None,
                    pane: None,
                    surface: None,
                    index: Some(index),
                    entity,
                    workspace_revision: Some(workspace_revision),
                    transaction: None,
                    mutation: None,
                }
            };
            let selection_resync = delta.index.is_some_and(|index| index > 0);
            self.emit_committed_workspace_delta(&registry, delta, selection_resync);
            drop(registry);
            if let Some(transaction) = transaction {
                self.emit_tab_added_for_transaction(surface.id, transaction);
            }
            self.reap_if_dead(&surface);
            return Ok(surface);
        };

        let surface =
            self.spawn_browser_surface_with_resource_identity(url, size, None, resource_identity)?;
        let active_at = self.next_active_at();
        let notifications = self.tree_decorations();
        let mut active_index_moved = false;
        // A tab that asks for the active tab does not take it from the tab
        // of a create request that arrived after its own (`tab_place`).
        let mut takes_active = activate;
        let joins;
        let attached = {
            let mut state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            // `pinned-dock-v1`: the column may have become pinned meanwhile.
            let operation = ResourceOperation::TabCreateBrowser.wire_name();
            if let Err(error) = ensure_pane_takes_tabs(operation, &state, target) {
                state.surfaces.remove(&surface.id);
                drop(state);
                surface.kill();
                return Err(error);
            }
            let presentation = &notifications.presentation;
            // With no `place`, the older `after` field places the tab, also
            // when its creation took a slot (a `transaction`).
            let by_after = after.is_some() && placed.place.is_none();
            let landing = match strip_index {
                None if !by_after => {
                    placed.land(&state, presentation, target, surface.id, activate)
                }
                _ => None,
            };
            let slot = match (strip_index, landing) {
                (Some(_), _) => {
                    joins = None;
                    None
                }
                (None, Some(landing)) => {
                    joins = landing.joins;
                    takes_active = landing.active;
                    Some(landing.index)
                }
                (None, None) => {
                    takes_active = placed.takes_active(&state, target, activate);
                    joins = joined_group(&state, presentation, target, after);
                    insertion_index(&state, presentation, target, after)
                }
            };
            match state.panes.get_mut(&target) {
                Some(pane) => {
                    let end = pane.tabs.len();
                    let index = match strip_index {
                        Some(index) => tab_strip::tab_slot::slot(Some(index), end),
                        None => slot.unwrap_or(end).min(end),
                    };
                    pane.tabs.insert(index, surface.id);
                    if takes_active {
                        pane.active_tab = index;
                        pane.active_at = active_at;
                    } else if end > 0 && pane.active_tab >= index {
                        // The active tab stays active one slot to the right.
                        // A pane that had no tab has no active tab to move:
                        // its index stays 0.
                        pane.active_tab += 1;
                        active_index_moved = true;
                    }
                    fence_layout_undo_for_tab_membership(&mut state, &[target]);
                    let (wi, si) = state.screen_of(target).expect("live pane belongs to a screen");
                    let workspace = state.workspaces[wi].id;
                    let screen = state.workspaces[wi].screens[si].id;
                    let entity = crate::tree_wire::tree_entity_json(
                        &state,
                        &notifications,
                        TreeDeltaKind::TabAdded,
                        surface.id,
                    )
                    .expect("new browser tab is present in tree snapshot");
                    Some(TreeDelta {
                        kind: TreeDeltaKind::TabAdded,
                        workspace,
                        screen: Some(screen),
                        pane: Some(target),
                        surface: Some(surface.id),
                        index: Some(index),
                        entity,
                        workspace_revision: None,
                        transaction,
                        mutation: None,
                    })
                }
                None => {
                    state.surfaces.remove(&surface.id);
                    None
                }
            }
        };
        let Some(delta) = attached else {
            surface.kill();
            anyhow::bail!("pane disappeared while creating browser tab");
        };
        // A background tab changes no pane's selection; one inserted before
        // the active tab moves its index, so index-based clients resync.
        self.emit_tree_delta(delta, takes_active || active_index_moved);
        self.join_new_tab(surface.id, joins);
        self.reap_if_dead(&surface);
        Ok(surface)
    }
}
