//! What a tab lists while its terminal has no runtime in this daemon but is on its way: the
//! title the terminal showed last and the directory its shell is in.
//!
//! After a daemon restart a terminal is adopted from its host again, or, lost with its host,
//! started again under the same tab (`terminal_adoption.rs`, `terminal_respawn.rs`). Until then
//! the tab has no surface, and its row had an empty `title` and no `cwd`; the terminal then
//! gave both. So a client that listed the tree right after a daemon restart was told an empty
//! title for seconds, and every such row changed twice: at 1,004 workspaces 226 rows, for 3.8 to
//! 6.0 s, 77 to 125 KB of catch-up on a 1.5 Mbit/s link (pair, 2026-12-14).
//!
//! The row reads as the tab it becomes: the directory of the terminal's relaunch record (the
//! last one its shell reported, which a new shell starts in; else home, as `launch.rs` chooses),
//! and the title the terminal showed last. A started-again terminal keeps that title until its
//! new shell sets one.
//! An adopted terminal keeps both as a fallback: its own title and directory win as soon as it
//! has them. A lost plain shell that is parked instead of started (`lazy.rs`) lists them the
//! same way, parked and while it starts.
//!
//! The two are forgotten apart. A title the terminal sets ends the kept title only; the
//! directory stays listed until the terminal publishes one of its own (`terminal_directory.rs`)
//! or ends. A shell that never reports a directory (no shell integration) set a title and its
//! row lost the directory too: the folder line of 3 of 69 started parked shells went from "~"
//! to nothing, 2 of them for good (pair, 2026-12-15).
//!
//! A daemon that starts after a kill has no runtime of the terminal to read a title from, so
//! the text each tab shows is kept in its relaunch record (`relaunch_store/shown_title.rs`): one
//! row update when that text changes (a spinner's glyphs are not part of it), never for the
//! same text twice in a row.

use std::sync::MutexGuard;

use super::*;

/// What the tabs of terminals on their way list, by public terminal id.
#[derive(Debug, Default)]
pub(crate) struct RespawnShown {
    rows: Mutex<HashMap<String, Shown>>,
    /// The title last kept for each host terminal id, so the same text is written once.
    kept: Mutex<HashMap<String, String>>,
}

/// Terminals whose last kept title is remembered; past it the memory starts over (a title is
/// then written once more, nothing else).
const KEPT_TITLES: usize = 20_000;

#[derive(Debug, Clone)]
struct Shown {
    cwd: Option<String>,
    title: Option<String>,
}

/// What one tab lists until its terminal has a runtime and a title of its own (tab JSON).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PendingShown {
    pub directory: TabDirectory,
    pub title: Option<String>,
}

impl RespawnShown {
    fn rows(&self) -> MutexGuard<'_, HashMap<String, Shown>> {
        self.rows.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

impl Mux {
    /// Terminal `terminal_id` (public id `public_id`) is on its way: its tabs list the
    /// directory of its relaunch record and `title`, else the title kept for it. One registry
    /// read; no file system.
    pub(in crate::mux) fn note_pending_shown_in(
        &self,
        registry: &WorkspaceRegistry,
        public_id: &str,
        terminal_id: &str,
        title: Option<String>,
    ) {
        let title = title
            .filter(|title| !title.is_empty())
            .or_else(|| registry.terminal_shown_title(terminal_id).ok().flatten())
            .filter(|title| !title.is_empty());
        let cwd = registry
            .terminal_relaunch_record(terminal_id)
            .ok()
            .flatten()
            .and_then(|record| record.cwd)
            .or_else(|| {
                crate::platform::home_dir().map(|home| home.to_string_lossy().into_owned())
            });
        self.terminal_respawns.shown.rows().insert(public_id.to_string(), Shown { cwd, title });
    }

    /// [`Self::note_pending_shown_in`] for a caller that holds no lock.
    pub(in crate::mux) fn note_pending_shown(&self, public_id: &str, terminal_id: &str) {
        let registry = self.workspace_registry.lock().unwrap_or_else(PoisonError::into_inner);
        self.note_pending_shown_in(&registry, public_id, terminal_id, None);
    }

    /// The terminal `public_id` ended: nothing is kept for its tabs.
    pub(in crate::mux) fn forget_pending_shown(&self, public_id: &str) {
        self.terminal_respawns.shown.rows().remove(public_id);
    }

    /// The terminal `public_id` published a directory of its own (or cleared it): the kept one
    /// is no longer listed. A kept title stays until the terminal sets one.
    pub(in crate::mux) fn forget_pending_shown_directory(&self, public_id: &str) {
        let mut rows = self.terminal_respawns.shown.rows();
        let Some(row) = rows.get_mut(public_id) else { return };
        row.cwd = None;
        if row.title.is_none() {
            rows.remove(public_id);
        }
    }

    /// What the tabs of the terminals on their way list, each directory with its git HEAD
    /// (`refresh`: as [`Self::resolve_tab_directories`]). `only`: of these public terminal ids
    /// alone, for a delta of a few tabs (one per terminal at a restart: the whole map for each
    /// would cost the session's size squared).
    pub(in crate::mux) fn pending_shown_snapshot(
        &self,
        only: Option<&[String]>,
        refresh: bool,
    ) -> HashMap<String, PendingShown> {
        let rows = {
            let rows = self.terminal_respawns.shown.rows();
            if rows.is_empty() {
                return HashMap::new();
            }
            match only {
                Some(only) => only
                    .iter()
                    .filter_map(|id| Some((id.clone(), rows.get(id)?.clone())))
                    .collect::<Vec<_>>(),
                None => rows.iter().map(|(id, row)| (id.clone(), row.clone())).collect(),
            }
        };
        let directories = rows
            .iter()
            .enumerate()
            .filter_map(|(index, (_, row))| Some((index as SurfaceId, row.cwd.clone()?)))
            .collect();
        let mut resolved = self.resolve_tab_directories(directories, refresh);
        rows.into_iter()
            .enumerate()
            .map(|(index, (public_id, row))| {
                let directory = resolved.remove(&(index as SurfaceId)).unwrap_or_default();
                (public_id, PendingShown { directory, title: row.title })
            })
            .collect()
    }

    /// The terminal behind `surface` shows `title` now: kept for the daemon that starts it
    /// again. The text a tab shows (no status glyphs), written when it differs from the last
    /// one kept. Called with no lock held.
    pub(in crate::mux) fn keep_shown_title(&self, surface: SurfaceId, title: &str) {
        let terminal_id = {
            let state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
            state
                .surfaces
                .get(&surface)
                .or_else(|| state.terminal_runtime_by_id(surface))
                .and_then(|runtime| runtime.terminal_host_identity())
                .map(|identity| identity.terminal_id)
        };
        let Some(terminal_id) = terminal_id else { return };
        let shown = crate::TabTitle::terminal(title);
        let text: &str = shown.text.as_ref();
        {
            let mut kept =
                self.terminal_respawns.shown.kept.lock().unwrap_or_else(PoisonError::into_inner);
            if kept.get(&terminal_id).is_some_and(|kept| kept == text) {
                return;
            }
            if kept.len() >= KEPT_TITLES {
                kept.clear();
            }
            kept.insert(terminal_id.clone(), text.to_string());
        }
        let mut registry = self.workspace_registry.lock().unwrap_or_else(PoisonError::into_inner);
        if let Err(error) = registry.record_terminal_shown_title(&terminal_id, text) {
            eprintln!("cmux-tui: terminal {terminal_id} title was not kept: {error:#}");
        }
    }

    /// The terminal behind `surface` set a title: the kept one is no longer listed. The kept
    /// directory still is, until the terminal publishes its own.
    pub(in crate::mux) fn forget_pending_shown_of(&self, surface: SurfaceId) {
        if self.terminal_respawns.shown.rows().is_empty() {
            return;
        }
        let public_id = {
            let state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
            state
                .surfaces
                .get(&surface)
                .or_else(|| state.terminal_runtime_by_id(surface))
                .and_then(|runtime| runtime.terminal_public_id().cloned())
        };
        let Some(public_id) = public_id else { return };
        let mut rows = self.terminal_respawns.shown.rows();
        let Some(row) = rows.get_mut(public_id.as_str()) else { return };
        row.title = None;
        if row.cwd.is_none() {
            rows.remove(public_id.as_str());
        }
    }
}

#[cfg(test)]
mod tests;
