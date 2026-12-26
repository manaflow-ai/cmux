//! The name a workspace's sidebar row shows (`workspace-label-v1`): what the
//! frontend drawing the row resolved (its explicit title, else its own name,
//! else, while it keeps the daemon's default name, its front tab's chat,
//! page or terminal title), published so every other client names the
//! workspace the same way. The iPhone app read only the daemon's
//! `workspace-N` for a workspace named by its terminal before this.
//!
//! In memory, never in the registry: a label follows live titles (one per
//! command a shell runs), so a durable revision per change would churn every
//! client's ordered mutation stream for a value nothing restores. A change
//! sends `workspace-presentation-changed` (the workspace's entity, no
//! revision; `tree-changed` to a subscriber without `tree-selection-deltas-v1`),
//! as a `workspace.update` of its title does. The frontend publishes again
//! after a daemon restart.
//!
//! One publisher per workspace: the connection whose label the daemon holds
//! owns it until it clears it or disconnects ([`Mux::release_workspace_labels`]),
//! and another frontend's label for that workspace is refused. Two Macs on one
//! daemon can resolve a row differently (their own tab selection, live pages);
//! without an owner each would replace the other's label on every change. A
//! label leaves with its publisher, so a closed Mac never leaves a name frozen
//! on the phone, and a Mac still attached publishes its own.

use super::*;

/// A label as published, with the workspace's name and title it was
/// published against. A rename or a title change (from the phone, the CLI or
/// another frontend, while the one that drew the row may be closed) makes it
/// stale: the tree then leaves it out ([`Self::current`]) until a frontend
/// publishes again, so a stale label never hides a new name.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PublishedWorkspaceLabel {
    pub label: String,
    name: String,
    title: Option<String>,
    /// The connection that published it.
    publisher: u64,
}

impl PublishedWorkspaceLabel {
    /// The label, while the workspace still has the name `name` and title `title`.
    pub fn current(&self, name: &str, title: Option<&str>) -> Option<&str> {
        (self.name == name && self.title.as_deref() == title).then_some(self.label.as_str())
    }
}

/// The longest label kept, in characters; the rest is cut. A sidebar row
/// shows one line, so this is far past anything drawn.
pub(crate) const MAX_WORKSPACE_LABEL_CHARS: usize = 512;

/// `label` as stored: trimmed, one line, at most [`MAX_WORKSPACE_LABEL_CHARS`]
/// characters; none when that leaves nothing.
pub(crate) fn clean_workspace_label(label: Option<&str>) -> Option<String> {
    let line = label?.lines().map(str::trim).find(|line| !line.is_empty())?;
    Some(line.chars().take(MAX_WORKSPACE_LABEL_CHARS).collect())
}

impl Mux {
    /// Every published label, by workspace key (a clone of an `Arc`).
    pub(crate) fn workspace_labels_snapshot(
        &self,
    ) -> Arc<HashMap<String, PublishedWorkspaceLabel>> {
        self.workspace_labels.lock().unwrap_or_else(PoisonError::into_inner).clone()
    }

    /// The label published for the workspace `key`, if any and still current.
    pub fn workspace_label(&self, key: &str) -> Option<String> {
        let title =
            self.presentation_snapshot().workspace(key).and_then(|record| record.title.clone());
        let state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        let name = &state.workspaces.get(state.workspace_index_by_key(key)?)?.name;
        let labels = self.workspace_labels.lock().unwrap_or_else(PoisonError::into_inner);
        labels.get(key)?.current(name, title.as_deref()).map(str::to_owned)
    }

    /// Set (or clear, with `None` or blank text) the label of the workspace
    /// `workspace` or `key`, as the connection `client`. Returns the
    /// workspace's key and whether the label changed; a change sends
    /// `workspace-presentation-changed`, an unchanged label sends nothing,
    /// and so does a label for a workspace another connection holds the
    /// label of (the module's "one publisher"). Labels of workspaces that no
    /// longer exist are dropped on the way.
    pub fn set_workspace_label(
        &self,
        client: u64,
        workspace: Option<WorkspaceId>,
        key: Option<&str>,
        label: Option<&str>,
    ) -> anyhow::Result<(String, bool)> {
        let label = clean_workspace_label(label);
        let presentation = self.presentation_snapshot();
        let state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        let target = &state.workspaces[resolve_workspace_index(&state, workspace, key)?];
        let (workspace_id, key) = (target.id, target.key.clone());
        let label = label.map(|label| PublishedWorkspaceLabel {
            label,
            name: target.name.clone(),
            title: presentation.workspace(&key).and_then(|record| record.title.clone()),
            publisher: client,
        });
        {
            let mut labels = self.workspace_labels.lock().unwrap_or_else(PoisonError::into_inner);
            let held = labels.get(&key);
            if held == label.as_ref() || held.is_some_and(|held| held.publisher != client) {
                return Ok((key, false));
            }
            let labels = Arc::make_mut(&mut labels);
            labels.retain(|known, _| state.workspace_index_by_key(known).is_some());
            match label {
                Some(label) => labels.insert(key.clone(), label),
                None => labels.remove(&key),
            };
        }
        drop(state);
        self.emit(MuxEvent::WorkspacePresentationChanged(workspace_id));
        Ok((key, true))
    }

    /// Drop every label the connection `client` published: it disconnected.
    /// Each workspace that had one sends `workspace-presentation-changed`, so
    /// clients fall back to their own naming and another frontend may publish.
    pub fn release_workspace_labels(&self, client: u64) {
        let released: Vec<String> = {
            let mut labels = self.workspace_labels.lock().unwrap_or_else(PoisonError::into_inner);
            if !labels.values().any(|label| label.publisher == client) {
                return;
            }
            let labels = Arc::make_mut(&mut labels);
            let released = labels
                .iter()
                .filter(|(_, label)| label.publisher == client)
                .map(|(key, _)| key.clone())
                .collect();
            labels.retain(|_, label| label.publisher != client);
            released
        };
        let ids: Vec<WorkspaceId> = self.with_state(|state| {
            released
                .iter()
                .filter_map(|key| {
                    Some(state.workspaces.get(state.workspace_index_by_key(key)?)?.id)
                })
                .collect()
        });
        for id in ids {
            self.emit(MuxEvent::WorkspacePresentationChanged(id));
        }
    }
}
