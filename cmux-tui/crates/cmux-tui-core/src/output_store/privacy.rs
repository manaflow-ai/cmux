//! Incognito / ephemeral terminal privacy tracking for the terminal output store.

use std::sync::{Arc, PoisonError};

use super::{OutputStore, TAIL_MAX_UNWRITTEN_BYTES, TerminalLog, segments, snapshot, tail};
use crate::Mux;
use crate::resource::TerminalPublicId;

impl OutputStore {
    /// Incognito terminal: memory only; deletes its files now.
    pub(crate) fn mark_private(&self, terminal_id: &TerminalPublicId) {
        self.public.lock().unwrap_or_else(PoisonError::into_inner).remove(terminal_id);
        if self.private.lock().unwrap_or_else(PoisonError::into_inner).insert(terminal_id.clone()) {
            self.remove_files(terminal_id);
        }
    }

    /// Known normal before its registry row exists; a private mark wins.
    pub(crate) fn mark_public(&self, terminal_id: &TerminalPublicId) {
        if !self.private.lock().unwrap_or_else(PoisonError::into_inner).contains(terminal_id) {
            self.public.lock().unwrap_or_else(PoisonError::into_inner).insert(terminal_id.clone());
        }
    }

    pub(super) fn remove_files(&self, terminal_id: &TerminalPublicId) {
        if let Some(directory) = self.directory.as_deref() {
            let _pass = self.lock_pass();
            snapshot::remove(directory, terminal_id);
            segments::remove(directory, terminal_id);
            self.full.forget(directory, terminal_id);
            tail::remove(directory, terminal_id);
        }
    }

    /// Marked private or incognito; unknown counts as private (fail closed).
    /// Takes the registry lock; see [`Self::is_private_in`].
    pub(crate) fn is_private(&self, mux: &Mux, terminal_id: &TerminalPublicId) -> bool {
        self.privacy(mux, terminal_id).unwrap_or(true)
    }

    /// [`Self::is_private`] for a caller that holds the workspace registry.
    pub(crate) fn is_private_in(
        &self,
        registry: &crate::workspace_registry::WorkspaceRegistry,
        terminal_id: &TerminalPublicId,
    ) -> bool {
        self.privacy_in(registry, terminal_id).unwrap_or(true)
    }

    /// `None`: the registry could not tell. Takes its lock unless cached.
    fn privacy(&self, mux: &Mux, terminal_id: &TerminalPublicId) -> Option<bool> {
        if let Some(known) = self.known_privacy(terminal_id) {
            return Some(known);
        }
        let registry = mux.workspace_registry.lock().unwrap_or_else(PoisonError::into_inner);
        self.privacy_in(&registry, terminal_id)
    }

    fn known_privacy(&self, terminal_id: &TerminalPublicId) -> Option<bool> {
        if self.private.lock().unwrap_or_else(PoisonError::into_inner).contains(terminal_id) {
            return Some(true);
        }
        self.public
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .contains(terminal_id)
            .then_some(false)
    }

    fn privacy_in(
        &self,
        registry: &crate::workspace_registry::WorkspaceRegistry,
        terminal_id: &TerminalPublicId,
    ) -> Option<bool> {
        if let Some(known) = self.known_privacy(terminal_id) {
            return Some(known);
        }
        match registry.read_state(|connection| {
            crate::state::store::public_terminal_is_ephemeral(connection, terminal_id.as_str())
        }) {
            Ok(Some(true)) => {
                self.private
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .insert(terminal_id.clone());
                Some(true)
            }
            Ok(Some(false)) => {
                self.public
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .insert(terminal_id.clone());
                Some(false)
            }
            // No row yet: treated incognito, bytes wait.
            Ok(None) => None,
            Err(error) => {
                eprintln!(
                    "cmux-tui: could not tell whether terminal {} is incognito; keeping it in memory: {error:#}",
                    terminal_id.as_str()
                );
                None
            }
        }
    }

    /// Not memory mode and not incognito: exit replays, snapshots may persist.
    pub(crate) fn keeps_screen(&self, mux: &Mux, terminal_id: &TerminalPublicId) -> bool {
        !self.memory_only() && !self.is_private(mux, terminal_id)
    }

    /// Drops private logs and their unflushed (full mode) bytes; unplaced
    /// ones wait, bytes kept. Under the pass lock.
    pub(super) fn without_private(
        &self,
        mux: &Mux,
        dirty: Vec<Arc<TerminalLog>>,
    ) -> Vec<Arc<TerminalLog>> {
        let mut unknown = false;
        let kept = dirty
            .into_iter()
            .filter(|log| match self.privacy(mux, &log.terminal_id) {
                Some(false) => true,
                Some(true) => {
                    let mut state = log.state.lock().unwrap_or_else(PoisonError::into_inner);
                    state.pending = Vec::new();
                    state.pending_start = state.next_offset();
                    false
                }
                None => {
                    let mut state = log.state.lock().unwrap_or_else(PoisonError::into_inner);
                    state.dirty = true;
                    // Unplaced: bounded (snapshot covers bytes).
                    if self.tail_enabled() {
                        state.fall_back_to_snapshot();
                    } else {
                        state.cap_pending(TAIL_MAX_UNWRITTEN_BYTES);
                    }
                    unknown = true;
                    false
                }
            })
            .collect();
        if unknown {
            self.mark_dirty();
        }
        kept
    }
}
