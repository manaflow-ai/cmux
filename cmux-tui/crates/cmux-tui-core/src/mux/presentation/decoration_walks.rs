//! The walks that collect tree decorations from the live state: the unread marker and the
//! directory of each surface.
//!
//! Two forms: over every surface of the session (the whole tree), and over the surfaces of one
//! workspace (a close serializes only the workspace it closes, so its cost does not follow the
//! size of the session). The session forms count what they visit in test builds
//! (`crate::walk_counters`), so a test can say that a request ran none of them.

use super::*;

/// The directory of every placed surface of the session.
pub(super) fn surface_directories_in_state(state: &State) -> Vec<(SurfaceId, String)> {
    #[cfg(test)]
    crate::walk_counters::decoration_walk_visited(state.surfaces.len());
    state
        .surfaces
        .iter()
        .filter(|(surface, _)| state.pane_of(**surface).is_some())
        .filter_map(|(surface, runtime)| {
            runtime.presented_directory().map(|directory| (*surface, directory))
        })
        .collect()
}

impl Mux {
    /// Each placed PTY tab's git branch, from the HEAD cache only (no
    /// filesystem read), for an in-process frontend's tree snapshot. The
    /// caller holds the state lock, as [`Self::tree_decorations_in_state`].
    pub fn tab_git_branches_in_state(&self, state: &State) -> HashMap<SurfaceId, String> {
        self.resolve_tab_directories(surface_directories_in_state(state), false)
            .into_iter()
            .filter_map(|(surface, directory)| Some((surface, directory.git_branch?)))
            .collect()
    }

    /// The unread marker of every surface of the session.
    pub(in crate::mux) fn surface_notifications_in_state(
        &self,
        state: &State,
    ) -> HashMap<SurfaceId, SurfaceNotification> {
        let placement_notifications =
            self.placement_notifications.lock().unwrap_or_else(PoisonError::into_inner);
        let terminal_notifications =
            self.terminal_notifications.lock().unwrap_or_else(PoisonError::into_inner);
        #[cfg(test)]
        crate::walk_counters::decoration_walk_visited(
            state.surfaces.len() + state.resource_indexes.content_ids.len(),
        );
        let mut result = HashMap::new();
        for (surface_id, surface) in &state.surfaces {
            let notification = match surface.terminal_public_id() {
                Some(terminal_id) => terminal_notifications.get(terminal_id),
                None => placement_notifications.get(surface_id),
            };
            if let Some(notification) = notification {
                result.insert(*surface_id, *notification);
            }
        }
        // A terminal tab with no runtime surface yet (its host still adopts
        // after a restart, 81577dcd4b3) keeps its terminal's marker through
        // the tab's content binding, which exists before the adoption: the
        // ring and the workspace's unread count never blink out.
        for (surface_id, content) in &state.resource_indexes.content_ids {
            if state.surfaces.contains_key(surface_id) {
                continue;
            }
            if let ContentPublicId::Terminal(terminal_id) = content
                && let Some(notification) = terminal_notifications.get(terminal_id)
            {
                result.insert(*surface_id, *notification);
            }
        }
        result
    }

    /// [`Self::surface_notifications_in_state`] for `surfaces` only: the same marker each of them
    /// gets there, with no walk of the other surfaces.
    fn surface_notifications_of(
        &self,
        state: &State,
        surfaces: &[SurfaceId],
    ) -> HashMap<SurfaceId, SurfaceNotification> {
        let placement_notifications =
            self.placement_notifications.lock().unwrap_or_else(PoisonError::into_inner);
        let terminal_notifications =
            self.terminal_notifications.lock().unwrap_or_else(PoisonError::into_inner);
        let mut result = HashMap::new();
        for surface_id in surfaces {
            let notification = match state.surfaces.get(surface_id) {
                Some(surface) => match surface.terminal_public_id() {
                    Some(terminal_id) => terminal_notifications.get(terminal_id),
                    None => placement_notifications.get(surface_id),
                },
                // A terminal tab with no runtime surface yet keeps its terminal's marker.
                None => match state.resource_indexes.content_ids.get(surface_id) {
                    Some(ContentPublicId::Terminal(terminal_id)) => {
                        terminal_notifications.get(terminal_id)
                    }
                    _ => None,
                },
            };
            if let Some(notification) = notification {
                result.insert(*surface_id, *notification);
            }
        }
        result
    }

    /// [`Self::tree_decorations`] for a delta that serializes `workspace` only (its close): the
    /// notifications and directories of that workspace's surfaces, and git HEADs from the cache
    /// only. The full form walked every surface of the session and read each directory's git
    /// HEAD from disk for one closed workspace, so a close cost more in a bigger session.
    #[track_caller]
    pub(crate) fn tree_decorations_of_workspace(&self, workspace: WorkspaceId) -> TreeDecorations {
        self.decorations_of_workspace(Some(workspace), false)
    }

    /// [`Self::tree_decorations`] for a delta that serializes a new EMPTY workspace (its create):
    /// it has no surface, so it needs the presentation and no surface's marker or directory. The
    /// full form walked every surface of the session for each create.
    #[track_caller]
    pub(crate) fn tree_decorations_of_new_empty_workspace(&self) -> TreeDecorations {
        self.decorations_of_workspace(None, false)
    }

    /// The decorations of `workspace`'s surfaces (none for `None`); `read_heads` reads a git HEAD
    /// the cache does not hold yet (each one of this workspace's directories at most), as the
    /// full form does.
    #[track_caller]
    fn decorations_of_workspace(
        &self,
        workspace: Option<WorkspaceId>,
        read_heads: bool,
    ) -> TreeDecorations {
        let presentation = self.presentation_snapshot();
        let (notifications, directories) = {
            let state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
            let surfaces = workspace
                .into_iter()
                .filter_map(|workspace| state.workspace_by_id(workspace))
                .flat_map(|workspace| &workspace.screens)
                .flat_map(|screen| screen_tabs(&state, screen))
                .collect::<Vec<_>>();
            let directories = surfaces
                .iter()
                .filter_map(|surface| {
                    let directory = state.surfaces.get(surface)?.presented_directory()?;
                    Some((*surface, directory))
                })
                .collect::<Vec<_>>();
            (self.surface_notifications_of(&state, &surfaces), directories)
        };
        let directories = self.resolve_tab_directories(directories, read_heads);
        let pending_terminals = self.pending_terminals_snapshot();
        let terminal_ends = self.terminal_ends_snapshot();
        TreeDecorations {
            notifications,
            presentation,
            directories,
            pending_terminals,
            terminal_ends,
            terminal_loss_causes: self.terminal_loss_causes_snapshot(),
            pending_shown: self.pending_shown_snapshot(None, true),
            workspace_labels: self.workspace_labels_snapshot(),
        }
    }

    /// [`Self::tree_decorations_of_workspace`] for the workspace that `id` or `key` names: what a
    /// delta that serializes that one workspace (a rename, a move) needs. When neither names a
    /// live workspace the request fails on the same lookup under the locks, before it builds a
    /// delta, so no surface's decoration is read. The full form walked every surface of the
    /// session for one renamed or moved workspace, so a rename cost more in a bigger session.
    #[track_caller]
    pub(crate) fn tree_decorations_of_target(
        &self,
        id: Option<WorkspaceId>,
        key: Option<&str>,
    ) -> TreeDecorations {
        let workspace = {
            let state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
            resolve_workspace_index(&state, id, key)
                .ok()
                .and_then(|index| state.workspaces.get(index).map(|workspace| workspace.id))
        };
        // A rename or move keeps the git branch of each of its tabs, as the full form read it.
        self.decorations_of_workspace(workspace, true)
    }

    /// A copy of the session state with its [`Self::tree_decorations`], for a
    /// reader that builds the whole tree: one hold of the state lock, for the
    /// copy. The walks of the decorations read the copy with no lock held, and
    /// so does the reader's build of the tree, so a request that needs the
    /// state waits for the copy only. Each durable mutation makes the same
    /// copy; the routing tables in it are shared, not copied (route_table.rs).
    #[track_caller]
    pub(crate) fn tree_state_and_decorations(&self) -> (State, TreeDecorations) {
        let presentation = self.presentation_snapshot();
        let state = State::clone(&self.state.lock().unwrap_or_else(PoisonError::into_inner));
        let notifications = self.surface_notifications_in_state(&state);
        let directories = self.resolve_tab_directories(surface_directories_in_state(&state), true);
        let pending_terminals = self.pending_terminals_snapshot();
        let terminal_ends = self.terminal_ends_snapshot();
        let decorations = TreeDecorations {
            notifications,
            presentation,
            directories,
            pending_terminals,
            terminal_ends,
            terminal_loss_causes: self.terminal_loss_causes_snapshot(),
            pending_shown: self.pending_shown_snapshot(None, true),
            workspace_labels: self.workspace_labels_snapshot(),
        };
        (state, decorations)
    }
}
