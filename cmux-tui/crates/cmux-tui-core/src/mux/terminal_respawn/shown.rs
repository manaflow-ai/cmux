//! What a tab lists while the daemon starts its terminal again: the title its terminal had
//! and the directory its new shell starts in.
//!
//! A terminal lost with its host is started again under the same tab (`terminal_respawn.rs`).
//! From the decision to the new runtime the tab has no surface, and its row had no `cwd` and an
//! empty `title`; the new shell then reported both. So a client that listed the tree right after
//! a daemon restart was told an empty title for seconds, and every such row changed twice: at
//! 1,004 workspaces 226 rows, 77 to 125 KB of catch-up on a 1.5 Mbit/s link (pair, 2026-12-14).
//!
//! The row reads as the tab it becomes: the directory the launch chooses (the relaunch record's,
//! else home; `launch.rs` falls back to home too when the recorded one is gone), and the title
//! the lost terminal showed last, until the new shell sets its own.
//!
//! A daemon that starts after a kill has no runtime of the lost terminal to read a title from,
//! so each title a terminal shows is kept in its relaunch record
//! (`relaunch_store/shown_title.rs`): one row update when the text a tab shows changes (a
//! spinner's glyphs are not part of it), never for the same text twice in a row.

use std::collections::HashSet;
use std::sync::atomic::{AtomicBool, Ordering};

use super::*;

/// The rows of the terminals being started again, by host terminal id.
#[derive(Debug, Default)]
pub(crate) struct RespawnShown {
    rows: Mutex<HashMap<String, Shown>>,
    /// Whether `rows` holds any: the tree's read of an empty map takes no lock.
    any: AtomicBool,
    /// The title last kept for each host terminal id, so the same text is written once.
    kept: Mutex<HashMap<String, String>>,
}

/// Terminals whose last kept title is remembered; past it the memory starts over (a title is
/// then written once more, nothing else).
const KEPT_TITLES: usize = 20_000;

#[derive(Debug, Clone)]
struct Shown {
    slots: Vec<SurfaceId>,
    cwd: Option<String>,
    title: Option<String>,
}

impl RespawnShown {
    fn rows(&self) -> std::sync::MutexGuard<'_, HashMap<String, Shown>> {
        self.rows.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn changed(&self, rows: &HashMap<String, Shown>) {
        self.any.store(!rows.is_empty(), Ordering::Release);
    }
}

impl Mux {
    /// The respawn of `terminal_id` was decided: its tabs at `slots` list `title` (the lost
    /// runtime's) and the directory the new shell starts in. Under the decision's locks: one
    /// registry read, no file system.
    pub(super) fn note_respawn_shown(
        &self,
        registry: &WorkspaceRegistry,
        terminal_id: &str,
        slots: &[SurfaceId],
        title: Option<String>,
    ) {
        let title = title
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
        let shown = &self.terminal_respawns.shown;
        let mut rows = shown.rows();
        rows.insert(terminal_id.to_string(), Shown { slots: slots.to_vec(), cwd, title });
        shown.changed(&rows);
    }

    /// The respawn of `terminal_id` ended with no new terminal: its tabs list their end.
    pub(super) fn forget_respawn_shown(&self, terminal_id: &str) {
        let shown = &self.terminal_respawns.shown;
        if !shown.any.load(Ordering::Acquire) {
            return;
        }
        let mut rows = shown.rows();
        rows.remove(terminal_id);
        shown.changed(&rows);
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

    /// The terminal placed at `slots` set a title of its own: the kept one is no longer shown,
    /// also when the terminal's title is empty later.
    pub(in crate::mux) fn forget_respawn_shown_at(&self, slots: &[SurfaceId]) {
        let shown = &self.terminal_respawns.shown;
        if !shown.any.load(Ordering::Acquire) {
            return;
        }
        let mut rows = shown.rows();
        rows.retain(|_, row| !row.slots.iter().any(|slot| slots.contains(slot)));
        shown.changed(&rows);
    }

    /// [`Self::resolve_tab_directories`] of `directories` and of the tabs whose terminal is
    /// being started again, which have no runtime to report one: the directory the new shell
    /// starts in, with its git HEAD, and the title to list until the shell sets its own.
    pub(in crate::mux) fn tab_directories(
        &self,
        mut directories: Vec<(SurfaceId, String)>,
        refresh: bool,
    ) -> HashMap<SurfaceId, TabDirectory> {
        let shown = &self.terminal_respawns.shown;
        if !shown.any.load(Ordering::Acquire) {
            return self.resolve_tab_directories(directories, refresh);
        }
        let rows = shown.rows().values().cloned().collect::<Vec<_>>();
        let reported = directories.iter().map(|(slot, _)| *slot).collect::<HashSet<_>>();
        for row in &rows {
            let Some(cwd) = &row.cwd else { continue };
            for slot in row.slots.iter().filter(|slot| !reported.contains(slot)) {
                directories.push((*slot, cwd.clone()));
            }
        }
        let mut resolved = self.resolve_tab_directories(directories, refresh);
        for row in rows {
            let Some(title) = row.title else { continue };
            for slot in row.slots {
                resolved.entry(slot).or_default().respawn_title = Some(title.clone());
            }
        }
        resolved
    }
}
