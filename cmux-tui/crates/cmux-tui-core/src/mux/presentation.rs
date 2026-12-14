//! Shared presentation metadata for frontends: workspace groups and the
//! per-workspace group membership.
//!
//! The durable rows live in the workspace registry
//! (`workspace_registry/presentation_store.rs`). The mux keeps one immutable
//! snapshot of them, replaced after every commit while the registry lock is
//! held, so tree serialization never reads SQLite.

use super::*;
use crate::Actor;
use crate::resource::BrowserPublicId;
use crate::workspace_registry::{
    FrontendBrowserRecord, PresentationSnapshot, WorkspaceGroupRecord, WorkspacePresentationUpdate,
    new_workspace_group_id, validate_workspace_group_id,
};
use cmux_json::JsonSet as _;
use std::ops::Deref;

mod decoration_walks;
mod frontend_browser_history;
#[cfg(test)]
mod git_head_probe;
mod git_heads;
use decoration_walks::surface_directories_in_state;
pub(super) use git_heads::GitHeadCache;

/// Per-snapshot data the tree serializer adds to the live [`State`]:
/// unread notification markers and the shared presentation metadata.
///
/// It dereferences to the notification map, so code that only reads
/// notifications keeps working unchanged.
#[derive(Debug, Clone, Default)]
pub struct TreeDecorations {
    pub notifications: HashMap<SurfaceId, SurfaceNotification>,
    pub presentation: Arc<PresentationSnapshot>,
    /// Working directory and git HEAD of each PTY placement.
    pub directories: HashMap<SurfaceId, TabDirectory>,
    /// Terminals whose host may still run but which have no runtime surface
    /// in this daemon, keyed by public terminal id. Their tabs are not dead
    /// (R41).
    pub pending_terminals: HashMap<String, PendingTerminal>,
    /// Typed ends of ended terminals without a runtime surface, keyed by
    /// public terminal id (tab JSON `end`).
    pub terminal_ends: HashMap<String, Value>,
    /// Cause text of each terminal's last host loss, keyed by public
    /// terminal id (tab JSON `end.cause` for a `host_lost` end).
    pub terminal_loss_causes: HashMap<String, Value>,
    /// The restored name of each tab whose runtime has not arrived yet (a
    /// respawn or an adoption after the start), keyed by tab slot: the tab
    /// JSON shows it until the runtime takes it, so a client that lists the
    /// tabs right after a restore sees every tab named as before.
    pub restored_tab_names: HashMap<SurfaceId, String>,
}

/// Why a terminal has no runtime surface while its host may still run its
/// shell (plans/cmux-next/durable-sessions.md section 7).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PendingTerminal {
    /// A restarted daemon is still adopting the host.
    Adopting,
    /// The host's discovery record is one this build cannot adopt (a newer
    /// `record_version`, or a record that does not decode).
    Unadoptable { record_version: Option<u64> },
    /// The shell was lost with its host and a new one is starting under the
    /// same terminal id (cx-6so.49 L2). Presented as `adopting`.
    Respawning,
}

impl PendingTerminal {
    pub fn state(&self) -> &'static str {
        match self {
            Self::Adopting | Self::Respawning => "adopting",
            Self::Unadoptable { .. } => "unadoptable",
        }
    }
}

/// The directory a PTY tab presents (the shell's OSC 7 report, or its launch
/// directory) and the git HEAD of the repository containing it, resolved on
/// the machine that hosts the PTY.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct TabDirectory {
    pub cwd: Option<String>,
    /// Branch name, or the abbreviated commit when HEAD is detached.
    pub git_branch: Option<String>,
    pub git_detached: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct GitHead {
    name: String,
    detached: bool,
}

const GIT_METADATA_MAX_BYTES: u64 = 4096;

fn read_small_file(path: &Path) -> Option<String> {
    let metadata = std::fs::metadata(path).ok()?;
    if !metadata.is_file() || metadata.len() > GIT_METADATA_MAX_BYTES {
        return None;
    }
    std::fs::read_to_string(path).ok()
}

fn read_git_head_file(git_dir: &Path) -> Option<GitHead> {
    let head = read_small_file(&git_dir.join("HEAD"))?;
    let head = head.trim();
    if let Some(reference) = head.strip_prefix("ref:") {
        let reference = reference.trim();
        let name = reference.strip_prefix("refs/heads/").unwrap_or(reference);
        return (!name.is_empty()).then(|| GitHead { name: name.to_string(), detached: false });
    }
    (head.len() >= 7 && head.bytes().all(|byte| byte.is_ascii_hexdigit()))
        .then(|| GitHead { name: head[..7].to_string(), detached: true })
}

/// Find the repository containing `directory` and read its HEAD without
/// running git. A `.git` file (worktrees, submodules) names the git dir.
#[cfg(test)]
pub(crate) fn read_git_head(directory: &Path) -> Option<GitHead> {
    read_git_head_at(directory).0
}

/// [`read_git_head`], with the directory whose change can change the answer: the git dir that
/// holds the HEAD file, else the directory where a new `.git` would make a repository (the one
/// whose `.git` could not be read, else `directory` itself). The HEAD cache watches it
/// (git_heads.rs). The directory is its real path: a file watch names a changed file below the
/// real path (FSEvents resolves `/var` to `/private/var` and each link), and the cache finds the
/// directory by it.
pub(crate) fn read_git_head_at(directory: &Path) -> (Option<GitHead>, std::path::PathBuf) {
    #[cfg(test)]
    git_head_probe::on_read(directory);
    let (head, at) = find_and_read_git_head(directory);
    let at = std::fs::canonicalize(&at).unwrap_or(at);
    (head, at)
}

fn find_and_read_git_head(directory: &Path) -> (Option<GitHead>, std::path::PathBuf) {
    let mut current = Some(directory);
    while let Some(candidate) = current {
        let dot_git = candidate.join(".git");
        match std::fs::metadata(&dot_git) {
            Ok(metadata) if metadata.is_dir() => {
                let head = read_git_head_file(&dot_git);
                return (head, dot_git);
            }
            Ok(metadata) if metadata.is_file() => {
                let git_dir = read_small_file(&dot_git).and_then(|pointer| {
                    let git_dir = pointer.lines().find_map(|line| line.strip_prefix("gitdir:"))?;
                    let git_dir = Path::new(git_dir.trim());
                    Some(if git_dir.is_absolute() {
                        git_dir.to_path_buf()
                    } else {
                        candidate.join(git_dir)
                    })
                });
                return match git_dir {
                    Some(git_dir) => (read_git_head_file(&git_dir), git_dir),
                    None => (None, candidate.to_path_buf()),
                };
            }
            _ => current = candidate.parent(),
        }
    }
    (None, directory.to_path_buf())
}

impl Deref for TreeDecorations {
    type Target = HashMap<SurfaceId, SurfaceNotification>;

    fn deref(&self) -> &Self::Target {
        &self.notifications
    }
}

impl TreeDecorations {
    /// A decoration set with notifications only, for tests and callers that
    /// build a tree snapshot without a mux.
    pub fn from_notifications(notifications: HashMap<SurfaceId, SurfaceNotification>) -> Self {
        Self { notifications, ..Self::default() }
    }

    /// A tab's `end` with the recorded cause of a host loss (`cause`, cx-0tgl
    /// LA): the first recorded signal and its sender, and whether the host had
    /// panicked. Other ends are unchanged.
    pub(crate) fn with_loss_cause(&self, terminal: Option<&str>, mut end: Value) -> Value {
        let cause = terminal.and_then(|id| self.terminal_loss_causes.get(id));
        if let (Some(cause), Some(fields)) = (cause, end.as_object_mut())
            && fields.get("kind").and_then(Value::as_str) == Some("host_lost")
        {
            fields.insert("cause".to_string(), cause.clone());
        }
        end
    }
}

/// Result of `set-tab-pinned`: whether the flag changed and the tab's final
/// index in its pane.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TabPinChange {
    pub changed: bool,
    pub index: usize,
}

fn tab_is_pinned(state: &State, presentation: &PresentationSnapshot, surface: SurfaceId) -> bool {
    state
        .resource_indexes
        .tab_ids
        .get(&surface)
        .is_some_and(|tab| presentation.pinned_tabs.contains(tab.as_str()))
}

pub(crate) fn tab_changed_delta(
    state: &State,
    decorations: &TreeDecorations,
    surface: SurfaceId,
) -> Option<TreeDelta> {
    tab_delta(state, decorations, TreeDeltaKind::TabChanged, surface)
}

/// The `kind` tab delta (tab-added, tab-changed) of a placed `surface`.
pub(crate) fn tab_delta(
    state: &State,
    decorations: &TreeDecorations,
    kind: TreeDeltaKind,
    surface: SurfaceId,
) -> Option<TreeDelta> {
    let pane = state.pane_of(surface)?;
    let (workspace, screen) = state.screen_of(pane)?;
    let entity = crate::tree_wire::tree_entity_json(state, decorations, kind, surface)?;
    let index = state.panes.get(&pane)?.tabs.iter().position(|candidate| *candidate == surface);
    Some(TreeDelta {
        kind,
        workspace: state.workspaces[workspace].id,
        screen: Some(state.workspaces[workspace].screens[screen].id),
        pane: Some(pane),
        surface: Some(surface),
        index,
        entity,
        workspace_revision: None,
        transaction: None,
        mutation: None,
    })
}

/// Result of one group mutation: the group, its final index, and whether the
/// call changed durable state (a retried create returns `false`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WorkspaceGroupChange {
    pub group: WorkspaceGroupRecord,
    pub index: usize,
    pub changed: bool,
}

impl Mux {
    pub fn presentation_snapshot(&self) -> Arc<PresentationSnapshot> {
        self.presentation.lock().unwrap().clone()
    }

    /// Reload the presentation snapshot from the registry. The caller holds
    /// the registry lock, so no other commit can interleave.
    pub(crate) fn reload_presentation(&self, registry: &WorkspaceRegistry) -> anyhow::Result<()> {
        let snapshot = registry.presentation_snapshot()?;
        *self.presentation.lock().unwrap() = Arc::new(snapshot);
        Ok(())
    }

    /// Bring the presentation cache up to date by the rows one commit wrote, in place of
    /// [`Self::reload_presentation`], which reads every row of every presentation table and so
    /// costs each such commit the size of the session (a new browser or agent tab re-read about
    /// 70,000 rows in a session of 15,000 workspaces). `patch` must leave the cache as a whole
    /// reload would. The caller holds the registry lock, as for a reload, so no other commit
    /// can interleave.
    pub(crate) fn patch_presentation(&self, patch: impl FnOnce(&mut PresentationSnapshot)) {
        let mut presentation = self.presentation.lock().unwrap_or_else(PoisonError::into_inner);
        // In place unless a reader holds the snapshot now; then it copies.
        patch(Arc::make_mut(&mut *presentation));
    }

    /// [`Self::patch_presentation`] after `put_frontend_browser` wrote the row of a browser that
    /// no tab holds yet, with the conversation tab record its transaction wrote, if any.
    pub(crate) fn patch_frontend_browser_registered(
        &self,
        browser_id: &str,
        record: &FrontendBrowserRecord,
        conversation: Option<&crate::state::conversation_tabs_store::ConversationTabRecord>,
    ) {
        self.patch_presentation(|snapshot| {
            snapshot.frontend_browsers.insert(browser_id.to_string(), record.clone());
            if let Some(conversation) = conversation {
                snapshot.conversation_tabs.insert(browser_id.to_string(), conversation.clone());
            }
        });
    }

    /// [`Self::patch_presentation`] after `delete_frontend_browser` removed the rows of a
    /// browser whose creation failed: every cached record that those tables feed.
    pub(crate) fn patch_frontend_browser_deleted(&self, browser_id: &str) {
        self.patch_presentation(|snapshot| {
            snapshot.frontend_browsers.remove(browser_id);
            snapshot.conversation_tabs.remove(browser_id);
            snapshot.app_tabs.remove(browser_id);
            snapshot.remote_terminals.remove(browser_id);
        });
    }

    /// Notifications, presentation, and tab directories for serializing the
    /// whole tree. Git HEADs come from the cache (git_heads.rs); a directory
    /// with no cached value is read after the state lock is released.
    #[track_caller]
    pub fn tree_decorations(&self) -> TreeDecorations {
        let presentation = self.presentation_snapshot();
        let (notifications, directories) = {
            let state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
            (self.surface_notifications_in_state(&state), surface_directories_in_state(&state))
        };
        let directories = self.resolve_tab_directories(directories, true);
        let pending_terminals = self.pending_terminals_snapshot();
        let terminal_ends = self.terminal_ends_snapshot();
        TreeDecorations {
            notifications,
            presentation,
            directories,
            pending_terminals,
            terminal_ends,
            terminal_loss_causes: self.terminal_loss_causes_snapshot(),
            restored_tab_names: self.restored_tab_names_snapshot(),
        }
    }

    /// [`Self::tree_decorations`] holding only what the tab entities of
    /// `surfaces` read: their notification markers and directories, and the
    /// pending state, end and loss cause of the terminals they show. A tab
    /// delta (one per lost terminal at a restart) built the whole session's
    /// maps and copied every ended terminal's end: O(session) per delta, so
    /// a restart that ended n terminals cost O(n^2).
    #[track_caller]
    pub(crate) fn tab_tree_decorations(&self, surfaces: &[SurfaceId]) -> TreeDecorations {
        let (mut decorations, directories) = {
            let state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
            self.tab_tree_decorations_parts(&state, surfaces)
        };
        decorations.directories = self.resolve_tab_directories(directories, true);
        decorations
    }

    /// [`Self::tab_tree_decorations`] for a caller that already holds the
    /// state lock: git HEADs come from the cache only, as
    /// [`Self::tree_decorations_in_state`].
    pub(crate) fn tab_tree_decorations_in_state(
        &self,
        state: &State,
        surfaces: &[SurfaceId],
    ) -> TreeDecorations {
        let (mut decorations, directories) = self.tab_tree_decorations_parts(state, surfaces);
        decorations.directories = self.resolve_tab_directories(directories, false);
        decorations
    }

    /// The decorations of `surfaces` but their directories, which come back
    /// unresolved (the caller resolves their git HEADs).
    fn tab_tree_decorations_parts(
        &self,
        state: &State,
        surfaces: &[SurfaceId],
    ) -> (TreeDecorations, Vec<(SurfaceId, String)>) {
        let mut notifications = HashMap::new();
        let mut directories = Vec::new();
        let mut terminals = Vec::new();
        {
            let placement_notifications =
                self.placement_notifications.lock().unwrap_or_else(PoisonError::into_inner);
            let terminal_notifications =
                self.terminal_notifications.lock().unwrap_or_else(PoisonError::into_inner);
            for surface_id in surfaces {
                let content_terminal = match state.resource_indexes.content_ids.get(surface_id) {
                    Some(ContentPublicId::Terminal(terminal)) => Some(terminal),
                    _ => None,
                };
                // As surface_notifications_in_state and surface_directories_in_state.
                let notification = match state.surfaces.get(surface_id) {
                    Some(surface) => {
                        if state.pane_of(*surface_id).is_some()
                            && let Some(directory) = surface.presented_directory()
                        {
                            directories.push((*surface_id, directory));
                        }
                        match surface.terminal_public_id() {
                            Some(terminal) => terminal_notifications.get(terminal),
                            None => placement_notifications.get(surface_id),
                        }
                    }
                    None => {
                        content_terminal.and_then(|terminal| terminal_notifications.get(terminal))
                    }
                };
                if let Some(notification) = notification {
                    notifications.insert(*surface_id, *notification);
                }
                if let Some(terminal) = content_terminal {
                    terminals.push(terminal.as_str().to_string());
                }
            }
        }
        let pending_terminals = {
            let pending = self.pending_terminals.lock().unwrap_or_else(PoisonError::into_inner);
            terminals
                .iter()
                .filter_map(|id| Some((id.clone(), pending.get(id)?.1.clone())))
                .collect()
        };
        let terminal_ends = {
            let ends = self.terminal_ends.lock().unwrap_or_else(PoisonError::into_inner);
            terminals.iter().filter_map(|id| Some((id.clone(), ends.get(id)?.clone()))).collect()
        };
        let terminal_loss_causes = {
            let causes = self.terminal_loss_causes.lock().unwrap_or_else(PoisonError::into_inner);
            terminals.iter().filter_map(|id| Some((id.clone(), causes.get(id)?.clone()))).collect()
        };
        let restored_tab_names = {
            let names = self.restored_tab_names.lock().unwrap_or_else(PoisonError::into_inner);
            surfaces.iter().filter_map(|slot| Some((*slot, names.get(slot)?.clone()))).collect()
        };
        let decorations = TreeDecorations {
            notifications,
            presentation: self.presentation_snapshot(),
            directories: HashMap::new(),
            pending_terminals,
            terminal_ends,
            terminal_loss_causes,
            restored_tab_names,
        };
        (decorations, directories)
    }

    /// [`Self::tree_decorations`] for a create that places `placing` in the
    /// delta it emits (`pane-added`, `tab-added`). The new terminal has no
    /// pane yet when the decorations are read, and the directory scan keeps
    /// only placed surfaces, so its first record would have no `cwd`: the
    /// client's tab title would fall back to its placeholder and change again
    /// at the next `tab-changed` (RESIZE VIDEOS T1). Its own directory is
    /// added here, read like every other tab's.
    #[track_caller]
    pub(crate) fn tree_decorations_placing(&self, placing: &Surface) -> TreeDecorations {
        let mut decorations = self.tree_decorations();
        if let Some(directory) = placing.presented_directory() {
            decorations
                .directories
                .extend(self.resolve_tab_directories(vec![(placing.id, directory)], true));
        }
        decorations
    }

    /// [`Self::tree_decorations_placing`] for a delta that serializes the one tab `placing` (a
    /// `pane-added` or `tab-added` entity holds that tab only): its marker, its directory and
    /// its terminal's state, with no walk of the session's other surfaces.
    #[track_caller]
    pub(crate) fn tab_decorations_placing(&self, placing: &Surface) -> TreeDecorations {
        let (mut decorations, mut directories) = {
            let state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
            self.tab_tree_decorations_parts(&state, &[placing.id])
        };
        if let Some(directory) = placing.presented_directory()
            && !directories.iter().any(|(surface, _)| *surface == placing.id)
        {
            directories.push((placing.id, directory));
        }
        decorations.directories = self.resolve_tab_directories(directories, true);
        decorations
    }

    /// The same as [`Self::tree_decorations`] for a caller that already
    /// holds the state lock. It never touches the filesystem, so git HEADs
    /// come from the cache only.
    pub(crate) fn tree_decorations_in_state(&self, state: &State) -> TreeDecorations {
        let presentation = self.presentation_snapshot();
        let notifications = self.surface_notifications_in_state(state);
        let directories = self.resolve_tab_directories(surface_directories_in_state(state), false);
        let pending_terminals = self.pending_terminals_snapshot();
        let terminal_ends = self.terminal_ends_snapshot();
        TreeDecorations {
            notifications,
            presentation,
            directories,
            pending_terminals,
            terminal_ends,
            terminal_loss_causes: self.terminal_loss_causes_snapshot(),
            restored_tab_names: self.restored_tab_names_snapshot(),
        }
    }

    /// [`Self::tree_decorations_in_state`] for a delta that serializes the one workspace at
    /// `workspace_index` (a rename, a move): the decorations of its tabs only.
    pub(crate) fn workspace_tree_decorations_in_state(
        &self,
        state: &State,
        workspace_index: usize,
    ) -> TreeDecorations {
        let surfaces = state
            .workspaces
            .get(workspace_index)
            .into_iter()
            .flat_map(|workspace| &workspace.screens)
            .flat_map(|screen| screen_tabs(state, screen))
            .collect::<Vec<_>>();
        self.tab_tree_decorations_in_state(state, &surfaces)
    }

    /// Each placed PTY tab's git branch, from the HEAD cache only (no
    /// filesystem read), for an in-process frontend's tree snapshot. The
    /// caller holds the state lock, as [`Self::tree_decorations_in_state`].
    pub fn tab_git_branches_in_state(&self, state: &State) -> HashMap<SurfaceId, String> {
        self.resolve_tab_directories(surface_directories_in_state(state), false)
            .into_iter()
            .filter_map(|(surface, directory)| Some((surface, directory.git_branch?)))
            .collect()
    }

    fn resolve_tab_directories(
        &self,
        directories: Vec<(SurfaceId, String)>,
        refresh: bool,
    ) -> HashMap<SurfaceId, TabDirectory> {
        let now = Instant::now();
        let mut heads: HashMap<String, Option<GitHead>> = HashMap::new();
        let mut result = HashMap::with_capacity(directories.len());
        for (surface, cwd) in directories {
            let head = match heads.get(&cwd) {
                Some(head) => head.clone(),
                None => {
                    let head = self.git_head(&cwd, now, refresh);
                    heads.insert(cwd.clone(), head.clone());
                    head
                }
            };
            result.insert(
                surface,
                TabDirectory {
                    git_branch: head.as_ref().map(|head| head.name.clone()),
                    git_detached: head.as_ref().is_some_and(|head| head.detached),
                    cwd: Some(cwd),
                },
            );
        }
        if refresh {
            self.start_git_head_refresh();
        }
        result
    }

    /// Tell subscribers that one tab's metadata (pin, directory, git HEAD,
    /// unread marker) changed, with the refreshed tab entity.
    pub(crate) fn emit_tab_changed(&self, surface: SurfaceId) {
        self.emit_tab_changed_for_transaction(surface, None);
    }

    /// A `tab-added` delta carrying the client's `transaction`, for a tab
    /// that arrived inside its new workspace's or screen's delta (which
    /// carries no transaction), so the client settles its provisional tab. A
    /// tab added to an existing pane carries the transaction on its own
    /// `tab-added` instead and never gets this second one.
    pub(crate) fn emit_tab_added_for_transaction(&self, surface: SurfaceId, transaction: Arc<str>) {
        let decorations = self.tab_tree_decorations(&[surface]);
        let delta = {
            let state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
            tab_delta(&state, &decorations, TreeDeltaKind::TabAdded, surface)
        };
        if let Some(mut delta) = delta {
            delta.transaction = Some(transaction);
            self.emit(MuxEvent::TreeDelta(delta));
        }
    }

    /// Refresh the git HEAD for a terminal whose directory changed and emit
    /// `tab-changed` for each of its placements.
    pub(crate) fn emit_terminal_tabs_changed(&self, terminal: &TerminalPublicId) {
        let placements = self.with_state(|state| {
            state.placements_of_content(&ContentPublicId::Terminal(terminal.clone())).to_vec()
        });
        if placements.is_empty() {
            return;
        }
        let decorations = self.tab_tree_decorations(&placements);
        let deltas = {
            let state = self.state.lock().unwrap();
            placements
                .iter()
                .filter_map(|surface| tab_changed_delta(&state, &decorations, *surface))
                .collect::<Vec<_>>()
        };
        for delta in deltas {
            self.emit(MuxEvent::TreeDelta(delta));
        }
    }

    /// Pin or unpin a tab placement. Pinned tabs sort first in their pane:
    /// pinning moves the tab to the end of the pinned run, unpinning moves
    /// it to the start of the unpinned run. The flag is durable and keyed by
    /// the public tab id, so it survives restarts and cross-pane moves. The
    /// raw command and v2 `tab.pin` share one commit path.
    pub fn set_tab_pinned_as(
        self: &Arc<Self>,
        actor: &Actor,
        surface: SurfaceId,
        pinned: bool,
    ) -> anyhow::Result<TabPinChange> {
        let tab_id = self
            .with_state(|state| state.resource_indexes.tab_ids.get(&surface).cloned())
            .ok_or_else(|| anyhow::anyhow!("unknown surface {surface}"))?;
        let changed = self.presentation_snapshot().pinned_tabs.contains(tab_id.as_str()) != pinned;
        let selectors = crate::ResourceSelectors {
            tab: Some(tab_id.to_string()),
            ..Self::ordinary_resource_selectors()
        };
        self.state_pin_tab(
            StripRequest::local(actor, if pinned { "tab.pin" } else { "tab.unpin" }),
            selectors,
            pinned,
        )?;
        let index = self
            .with_state(|state| {
                let pane = state.pane_of(surface)?;
                state.panes.get(&pane)?.tabs.iter().position(|candidate| *candidate == surface)
            })
            .ok_or_else(|| anyhow::anyhow!("surface {surface} has no pane"))?;
        if changed {
            self.emit_tab_changed(surface);
        }
        Ok(TabPinChange { changed, index })
    }

    /// Clamp a `move-tab` insertion index so pinned tabs stay ahead of
    /// unpinned ones in the destination pane.
    pub fn pinned_tab_move_index(&self, surface: SurfaceId, pane: PaneId, index: usize) -> usize {
        let presentation = self.presentation_snapshot();
        self.with_state(|state| {
            let Some(target) = state.panes.get(&pane) else { return index };
            let pinned = tab_is_pinned(state, &presentation, surface);
            let others = target.tabs.iter().filter(|candidate| **candidate != surface);
            let other_pinned = others
                .clone()
                .filter(|candidate| tab_is_pinned(state, &presentation, **candidate))
                .count();
            let other_count = others.count();
            let old_index = (state.pane_of(surface) == Some(pane))
                .then(|| target.tabs.iter().position(|candidate| *candidate == surface))
                .flatten();
            let final_index = match old_index {
                Some(old) if index > old => index - 1,
                _ => index,
            }
            .min(other_count);
            let clamped =
                if pinned { final_index.min(other_pinned) } else { final_index.max(other_pinned) };
            match old_index {
                Some(old) if clamped > old => clamped + 1,
                _ => clamped,
            }
        })
    }

    pub fn workspace_groups(&self) -> Vec<WorkspaceGroupRecord> {
        self.presentation_snapshot().groups.clone()
    }

    /// Create a sidebar group. A caller-chosen `id` makes retries
    /// idempotent: the same id and name return the stored group unchanged.
    pub fn create_workspace_group(
        &self,
        id: Option<String>,
        name: String,
        color: Option<String>,
        collapsed: bool,
        index: Option<usize>,
    ) -> anyhow::Result<WorkspaceGroupChange> {
        let id = id.unwrap_or_else(new_workspace_group_id);
        let mut registry = self.workspace_registry.lock().unwrap();
        let (group, changed) =
            registry.create_workspace_group(&id, &name, color.as_deref(), collapsed, index)?;
        self.reload_presentation(&registry)?;
        drop(registry);
        self.finish_group_change(group, changed)
    }

    /// Rename, recolor (`Some(None)` clears), or collapse a group.
    pub fn update_workspace_group(
        &self,
        id: &str,
        name: Option<String>,
        color: Option<Option<String>>,
        collapsed: Option<bool>,
    ) -> anyhow::Result<WorkspaceGroupChange> {
        let mut registry = self.workspace_registry.lock().unwrap();
        let before = self.presentation_snapshot().group(id).cloned();
        let group = registry.update_workspace_group(
            id,
            name.as_deref(),
            color.as_ref().map(Option::as_deref),
            collapsed,
        )?;
        self.reload_presentation(&registry)?;
        drop(registry);
        let changed = before.as_ref() != Some(&group);
        self.finish_group_change(group, changed)
    }

    /// Delete a group. Its workspaces keep their registry order and become
    /// ungrouped. Returns the keys of the ungrouped workspaces.
    pub fn delete_workspace_group(&self, id: &str) -> anyhow::Result<Vec<String>> {
        let mut registry = self.workspace_registry.lock().unwrap();
        let ungrouped = registry.delete_workspace_group(id)?;
        self.reload_presentation(&registry)?;
        drop(registry);
        self.publish_journal_event();
        self.emit(MuxEvent::TreeChanged);
        Ok(ungrouped)
    }

    /// Move a group to an insertion index among groups (the same
    /// insertion-point rule as `move-workspace`).
    pub fn move_workspace_group(
        &self,
        id: &str,
        index: usize,
    ) -> anyhow::Result<WorkspaceGroupChange> {
        let mut registry = self.workspace_registry.lock().unwrap();
        let before = self.presentation_snapshot().group_index(id);
        registry.move_workspace_group(id, index)?;
        self.reload_presentation(&registry)?;
        drop(registry);
        let snapshot = self.presentation_snapshot();
        let group = snapshot
            .group(id)
            .cloned()
            .ok_or_else(|| anyhow::anyhow!("unknown workspace group {id}"))?;
        let changed = before != snapshot.group_index(id);
        self.finish_group_change(group, changed)
    }

    fn finish_group_change(
        &self,
        group: WorkspaceGroupRecord,
        changed: bool,
    ) -> anyhow::Result<WorkspaceGroupChange> {
        let index = self
            .presentation_snapshot()
            .group_index(&group.id)
            .ok_or_else(|| anyhow::anyhow!("unknown workspace group {}", group.id))?;
        if changed {
            self.publish_journal_event();
            // Groups are session-level, not tree entities; frontends refetch
            // `list-workspaces`, which carries the ordered `groups` array.
            self.emit(MuxEvent::TreeChanged);
        }
        Ok(WorkspaceGroupChange { group, index, changed })
    }

    /// Put a workspace in a group (`None` = ungrouped) and optionally
    /// reorder it among that section's members.
    ///
    /// Group membership is a partition over the one durable workspace
    /// order, so the in-group order is the registry order filtered by group.
    /// `index` is the workspace's final zero-based position among the
    /// destination members; `None` keeps its registry position. A group move
    /// commits one workspace-registry revision, so `origin`/`mutation_id`
    /// retries and `expected_revision` guards work as for `move-workspace`.
    #[allow(clippy::too_many_arguments)]
    pub fn move_workspace_to_group(
        &self,
        workspace: Option<WorkspaceId>,
        requested_key: Option<&str>,
        group: Option<String>,
        index: Option<usize>,
        expected_generation: Option<&str>,
        expected_revision: Option<u64>,
        mutation: &WorkspaceMutation,
    ) -> anyhow::Result<WorkspaceMutationResult> {
        if let Some(group) = &group {
            validate_workspace_group_id(group)?;
        }
        let fingerprint = serde_json::json!({
            "op": "move-workspace-to-group",
            "workspace": workspace,
            "key": requested_key,
            "group": group,
            "index": index,
        });
        let mut registry = self.workspace_registry.lock().unwrap();
        if let Some(commit) = registry.replay(mutation, &fingerprint)? {
            return workspace_mutation_result(&commit);
        }
        let (delta, result) = {
            let mut state = self.lock_state_pinned(&registry).unwrap();
            Self::require_workspace_revision(&state, expected_revision)?;
            let old_idx = resolve_workspace_index(&state, workspace, requested_key)?;
            let workspace_id = state.workspaces[old_idx].id;
            let key = state.workspaces[old_idx].key.clone();
            let presentation = self.presentation_snapshot();
            if let Some(group) = &group {
                anyhow::ensure!(
                    presentation.group(group).is_some(),
                    "unknown workspace group {group}"
                );
            }
            let group_of = |index: usize| {
                presentation
                    .workspace(&state.workspaces[index].key)
                    .and_then(|record| record.group.as_deref())
            };
            let remaining =
                (0..state.workspaces.len()).filter(|index| *index != old_idx).collect::<Vec<_>>();
            let members = remaining
                .iter()
                .copied()
                .filter(|index| group_of(*index) == group.as_deref())
                .collect::<Vec<_>>();
            let position_in_remaining = |target: usize| {
                remaining.iter().position(|candidate| *candidate == target).unwrap_or(old_idx)
            };
            let new_idx = match (index, members.first(), members.last()) {
                (Some(index), Some(_), Some(_)) if index < members.len() => {
                    position_in_remaining(members[index])
                }
                (Some(_), Some(_), Some(last)) => position_in_remaining(*last) + 1,
                _ => old_idx,
            }
            .min(state.workspaces.len().saturating_sub(1));
            let previous_group = group_of(old_idx).map(str::to_string);
            let changed = new_idx != old_idx || previous_group != group;
            let mut desired = self.registry_projection(&state);
            let moved = desired.remove(old_idx);
            desired.insert(new_idx, moved);
            let update = WorkspacePresentationUpdate {
                group: Some(group.clone()),
                ..WorkspacePresentationUpdate::default()
            };
            let commit = {
                let desired_active_workspace = state
                    .workspaces
                    .get(state.active_workspace)
                    .map(|workspace| &workspace.public_id);
                registry.commit_workspace_presentation(
                    mutation,
                    &fingerprint,
                    expected_generation,
                    expected_revision,
                    "workspace-moved",
                    &key,
                    &desired,
                    desired_active_workspace,
                    &update,
                    &serde_json::json!({
                        "workspace": workspace_id,
                        "key": key.clone(),
                        "index": new_idx,
                        "group": group,
                        "changed": changed,
                    }),
                )?
            };
            let resource_revision = registry.resource_revision()?;
            self.reload_presentation(&registry)?;
            let active_id = state.workspaces.get(state.active_workspace).map(|ws| ws.id);
            state.move_workspace(old_idx, new_idx);
            state.active_workspace = active_id
                .and_then(|id| state.workspace_index(id))
                .unwrap_or_else(|| state.workspaces.len().saturating_sub(1));
            Self::rebuild_split_screen_index(&mut state);
            state.workspace_revision = commit.revision;
            state.resource_revision = resource_revision;
            let decorations = self.tree_decorations_in_state(&state);
            let entity = crate::tree_wire::tree_entity_json(
                &state,
                &decorations,
                TreeDeltaKind::WorkspaceMoved,
                workspace_id,
            )
            .expect("grouped workspace is present in tree snapshot");
            (
                TreeDelta {
                    kind: TreeDeltaKind::WorkspaceMoved,
                    workspace: workspace_id,
                    screen: None,
                    pane: None,
                    surface: None,
                    index: Some(new_idx),
                    entity,
                    workspace_revision: Some(commit.revision),
                    transaction: None,
                    mutation: None,
                },
                workspace_mutation_result(&commit)?,
            )
        };
        self.emit_committed_workspace_delta(&registry, delta, false);
        drop(registry);
        self.publish_resource_event();
        Ok(result)
    }
}

impl Mux {
    /// Set, clear, or keep a workspace's shared color, icon, custom title,
    /// sidebar pin, and manual unread mark. The write commits one
    /// workspace-registry revision (the registry order is unchanged), so it
    /// takes the durable mutation envelope and emits `workspace-changed`
    /// with the full entity.
    pub fn set_workspace_metadata(
        &self,
        workspace: Option<WorkspaceId>,
        requested_key: Option<&str>,
        update: WorkspacePresentationUpdate,
        expected_generation: Option<&str>,
        expected_revision: Option<u64>,
        mutation: &WorkspaceMutation,
    ) -> anyhow::Result<WorkspaceMutationResult> {
        anyhow::ensure!(update.group.is_none(), "use move-workspace-to-group to change a group");
        update.validate()?;
        let mut fingerprint = serde_json::json!({
            "op": "set-workspace-metadata",
            "workspace": workspace,
            "key": requested_key,
            "color": update.color,
            "icon": update.icon,
            "title": update.title,
        });
        // Only a pin request carries the key, so a retry first sent to a
        // daemon without workspace-pin-v1 still replays.
        if let Some(pinned) = update.pinned {
            fingerprint.set("pinned", pinned.into());
        }
        if let Some(marked_unread) = update.marked_unread {
            fingerprint.set("marked_unread", marked_unread.into());
        }
        if let Some(keep_awake) = update.keep_awake {
            fingerprint.set("keep_awake", keep_awake.into());
        }
        let mut registry = self.workspace_registry.lock().unwrap();
        if let Some(commit) = registry.replay(mutation, &fingerprint)? {
            return workspace_mutation_result(&commit);
        }
        let (delta, result) = {
            let mut state = self.lock_state_pinned(&registry).unwrap();
            Self::require_workspace_revision(&state, expected_revision)?;
            let index = resolve_workspace_index(&state, workspace, requested_key)?;
            let workspace_id = state.workspaces[index].id;
            let key = state.workspaces[index].key.clone();
            let before = self.presentation_snapshot().workspace(&key).cloned().unwrap_or_default();
            let mut after = before.clone();
            if let Some(color) = &update.color {
                after.color = color.clone();
            }
            if let Some(icon) = &update.icon {
                after.icon = icon.clone();
            }
            if let Some(title) = &update.title {
                after.title = title.clone();
            }
            if let Some(pinned) = update.pinned {
                after.pinned = pinned;
            }
            if let Some(marked_unread) = update.marked_unread {
                after.marked_unread = marked_unread;
            }
            if let Some(keep_awake) = update.keep_awake {
                after.keep_awake = keep_awake;
            }
            let changed = before != after;
            let desired = self.registry_projection(&state);
            let commit = {
                let desired_active_workspace = state
                    .workspaces
                    .get(state.active_workspace)
                    .map(|workspace| &workspace.public_id);
                registry.commit_workspace_presentation(
                    mutation,
                    &fingerprint,
                    expected_generation,
                    expected_revision,
                    "workspace-changed",
                    &key,
                    &desired,
                    desired_active_workspace,
                    &update,
                    &serde_json::json!({
                        "workspace": workspace_id,
                        "key": key.clone(),
                        "index": index,
                        "changed": changed,
                    }),
                )?
            };
            let resource_revision = registry.resource_revision()?;
            self.reload_presentation(&registry)?;
            state.workspace_revision = commit.revision;
            state.resource_revision = resource_revision;
            let decorations = self.tree_decorations_in_state(&state);
            let entity = crate::tree_wire::tree_entity_json(
                &state,
                &decorations,
                TreeDeltaKind::WorkspaceChanged,
                workspace_id,
            )
            .expect("changed workspace is present in tree snapshot");
            (
                TreeDelta {
                    kind: TreeDeltaKind::WorkspaceChanged,
                    workspace: workspace_id,
                    screen: None,
                    pane: None,
                    surface: None,
                    index: Some(index),
                    entity,
                    workspace_revision: Some(commit.revision),
                    transaction: None,
                    mutation: None,
                },
                workspace_mutation_result(&commit)?,
            )
        };
        self.emit_committed_workspace_delta(&registry, delta, false);
        drop(registry);
        self.publish_resource_event();
        Ok(result)
    }
}

impl Mux {
    /// Whether this browser surface's page is rendered by a frontend
    /// (WebKit or CEF) instead of a daemon-attached CDP target.
    pub(crate) fn is_frontend_browser_surface(&self, surface: &Surface) -> bool {
        self.frontend_browser_id(surface).is_some()
    }

    pub(crate) fn frontend_browser_id(&self, surface: &Surface) -> Option<BrowserPublicId> {
        let identity = surface.resource_identity()?;
        let ContentPublicId::Browser(id) = &identity.content_id else { return None };
        self.presentation_snapshot().frontend_browsers.contains_key(id.as_str()).then(|| id.clone())
    }

    /// The frontend record of a browser surface, if it is frontend-rendered.
    pub fn frontend_browser(&self, surface: &Surface) -> Option<FrontendBrowserRecord> {
        let id = self.frontend_browser_id(surface)?;
        self.presentation_snapshot().frontend_browsers.get(id.as_str()).cloned()
    }

    /// Create a browser tab whose page the frontend renders. The record is
    /// registered durably before the tab commits, under the browser id the
    /// creation then uses, so neither a live daemon nor a restarted one ever
    /// bootstraps a CDP target for it. A failed creation removes the record.
    pub fn new_frontend_browser_tab_as(
        self: &Arc<Self>,
        actor: &Actor,
        pane: Option<PaneId>,
        record: FrontendBrowserRecord,
        size: Option<(u16, u16)>,
    ) -> anyhow::Result<Arc<Surface>> {
        self.new_frontend_browser_tab_placed_as(
            actor,
            pane,
            record,
            size,
            FrontendTabPlacement::default(),
        )
    }

    /// [`Mux::new_frontend_browser_tab_as`] with a [`FrontendTabPlacement`]: a
    /// background tab (`frontend-browser-activate-v1`) and a slot right
    /// after another tab of the pane (`frontend-browser-insert-after-v1`).
    pub(crate) fn new_frontend_browser_tab_placed_as(
        self: &Arc<Self>,
        actor: &Actor,
        pane: Option<PaneId>,
        record: FrontendBrowserRecord,
        size: Option<(u16, u16)>,
        placement: FrontendTabPlacement,
    ) -> anyhow::Result<Arc<Surface>> {
        self.new_frontend_browser_tab_with(record, |browser_id, url| {
            let fields = frontend_browser_fields(browser_id, placement);
            self.new_browser_tab_with_fields_as(actor, url, pane, size, fields)
        })
    }

    /// `new-frontend-browser-tab {pane, split}` (`frontend-browser-tab-split-v1`):
    /// the tab is created directly in a new pane split from `split.pane`, in
    /// one `pane.split` commit whose one `pane-added` delta holds the pane
    /// with the tab; the source pane never lists it.
    pub(crate) fn new_frontend_browser_tab_split_as(
        self: &Arc<Self>,
        actor: &Actor,
        split: TabSplit,
        record: FrontendBrowserRecord,
        size: Option<(u16, u16)>,
    ) -> anyhow::Result<Arc<Surface>> {
        self.new_frontend_browser_tab_with(record, |browser_id, url| {
            let fields = frontend_browser_fields(browser_id, FrontendTabPlacement::default());
            self.split_tab_pane_with_fields_as(actor, split, url, fields, size)
        })
    }

    /// `new-frontend-browser-tab {workspace}` (`frontend-browser-tab-workspace-v1`):
    /// the tab goes in `workspace`'s active pane, or is the first tab of an
    /// empty workspace.
    pub(crate) fn new_frontend_browser_tab_in_workspace_as(
        self: &Arc<Self>,
        actor: &Actor,
        workspace: WorkspaceId,
        record: FrontendBrowserRecord,
        placement: FrontendTabPlacement,
    ) -> anyhow::Result<Arc<Surface>> {
        self.new_frontend_browser_tab_with(record, |browser_id, url| {
            let fields = frontend_browser_fields(browser_id, placement);
            self.new_browser_tab_in_workspace_with_fields_as(actor, url, workspace, fields)
        })
    }

    /// Register `record` under a fresh browser id, then run `create`, which
    /// must commit a browser tab carrying that id (`frontend_browser_id`) at
    /// the record's URL. A failed creation removes the record.
    fn new_frontend_browser_tab_with(
        self: &Arc<Self>,
        record: FrontendBrowserRecord,
        create: impl FnOnce(&BrowserPublicId, String) -> anyhow::Result<Arc<Surface>>,
    ) -> anyhow::Result<Arc<Surface>> {
        record.validate()?;
        let browser_id = BrowserPublicId::random()?;
        {
            let mut registry = self.workspace_registry.lock().unwrap();
            registry.put_frontend_browser(browser_id.as_str(), &record, None)?;
            self.patch_frontend_browser_registered(browser_id.as_str(), &record, None);
        }
        match create(&browser_id, record.url.clone()) {
            Ok(surface) => {
                if let Some(runtime) = surface.as_browser()
                    && runtime.set_frontend_location(None, record.title)
                {
                    self.emit_tab_changed(surface.id);
                }
                self.publish_journal_event();
                Ok(surface)
            }
            Err(error) => {
                let mut registry = self.workspace_registry.lock().unwrap();
                if registry.delete_frontend_browser(browser_id.as_str()).is_ok() {
                    self.patch_frontend_browser_deleted(browser_id.as_str());
                }
                Err(error)
            }
        }
    }
}

/// Result of `ack-tab-notifications`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TabNotificationAck {
    /// Whether the tab had an unread marker that this call cleared.
    pub cleared: bool,
    /// Retained notifications of the tab's content now acknowledged.
    pub acknowledged: Vec<NotificationPublicId>,
    /// Unread local feed items of the tab that another owner holds; they
    /// stay unread here (B5: `feed.moving` or `owner.unreachable`, retryable).
    pub refused: Vec<cmux_feed_core::FeedError>,
}

impl Mux {
    /// Acknowledge a tab's notifications explicitly, independent of focus
    /// or selection: clear the shared unread marker of the tab's content
    /// (every view of one terminal shares it) and durably record the
    /// acknowledgement, so a restart does not bring the marker back.
    pub fn acknowledge_tab_notifications(
        &self,
        surface: SurfaceId,
    ) -> anyhow::Result<TabNotificationAck> {
        let (terminal, placements) = {
            let state = self.state.lock().unwrap();
            let runtime = state
                .surfaces
                .get(&surface)
                .or_else(|| state.terminal_runtime_by_id(surface))
                .ok_or_else(|| anyhow::anyhow!("unknown surface {surface}"))?;
            let terminal = runtime.terminal_public_id().cloned();
            let placements = match &terminal {
                Some(terminal) => state
                    .placements_of_content(&ContentPublicId::Terminal(terminal.clone()))
                    .to_vec(),
                None => vec![surface],
            };
            (terminal, placements)
        };
        let ack = self.persist_notification_acks(terminal.as_ref(), surface)?;
        if ack.cleared {
            for placement in placements {
                self.emit_tab_changed(placement);
            }
        }
        Ok(ack)
    }

    /// Durably acknowledge the retained notifications of one terminal, or
    /// of one non-terminal placement, read the tab's local feed items in the
    /// same transaction, and clear its unread marker under the feed lock.
    pub(crate) fn persist_notification_acks(
        &self,
        terminal: Option<&TerminalPublicId>,
        surface: SurfaceId,
    ) -> anyhow::Result<TabNotificationAck> {
        let ids = self
            .notification_ledger
            .lock()
            .unwrap()
            .iter()
            .filter(|entry| match terminal {
                Some(terminal) => entry.terminal_id.as_ref() == Some(terminal),
                None => entry.terminal_id.is_none() && entry.surface == Some(surface),
            })
            .map(|entry| entry.id.clone())
            .collect::<Vec<_>>();
        let strings = ids.iter().map(|id| id.as_str().to_string()).collect::<Vec<_>>();
        let subjects = terminal
            .map(|terminal| crate::JournalSubject {
                kind: "terminal".into(),
                id: terminal.as_str().to_string(),
            })
            .into_iter()
            .collect();
        let (cleared, acked, refused) =
            self.ack_notifications_and_feed(&strings, terminal, surface, subjects)?;
        self.publish_journal_event();
        let acknowledged = if acked { ids } else { Vec::new() };
        Ok(TabNotificationAck { cleared, acknowledged, refused })
    }

    /// Retained notifications, newest first, with whether each was
    /// acknowledged.
    pub fn notification_rows(
        &self,
        limit: usize,
    ) -> anyhow::Result<Vec<(ResourceNotification, bool)>> {
        let rows = self.resource_notifications(limit);
        let acked = self.workspace_registry.lock().unwrap().acked_notification_ids()?;
        Ok(rows
            .into_iter()
            .map(|row| {
                let acknowledged = acked.contains(row.id.as_str());
                (row, acknowledged)
            })
            .collect())
    }
}

#[cfg(test)]
mod tests;
